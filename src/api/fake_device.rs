//! A small stateful HTTP device for tests: serves `/api/system/info`, takes
//! `PATCH /api/system` like a given firmware and counts `POST /api/system/restart`.

use anyhow::{Context, Result, anyhow};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// Keys NerdQAxe++ v1.0.32-test2 `PATCH_update_settings` reads.
const NERDQAXE_V1_0_KEYS: &[&str] = &[
    "stratumURL",
    "stratumUser",
    "stratumPassword",
    "stratumPort",
    "fallbackStratumURL",
    "fallbackStratumUser",
    "fallbackStratumPassword",
    "fallbackStratumPort",
    "ssid",
    "wifiPass",
    "hostname",
    "coreVoltage",
    "frequency",
    "jobInterval",
    "stratumDifficulty",
    "flipscreen",
    "overheat_temp",
    "invertscreen",
    "invertfanpolarity",
    "autofanpolarity",
    "autofanspeed",
    "fanspeed",
    "autoscreenoff",
    "stratum_keep",
    "pidTargetTemp",
    "pidP",
    "pidI",
    "pidD",
];

/// How the fake device treats a PATCH body.
#[derive(Debug, Clone)]
pub enum FakeFirmware {
    /// Stores the keys NerdQAxe++ v1.0 reads and ignores the rest.
    NerdQaxeV1_0,
    /// AxeOS v2.15+: takes a `pools` array; flat stratum keys are ignored.
    AxeOsPools,
    /// Answers 200 and stores nothing.
    IgnoresEverything,
    /// Stores every key, but this key always ends up with this value.
    Clamps(&'static str, Value),
    /// Answers every PATCH with this HTTP status and stores nothing.
    PatchStatus(u16),
    /// Stores the write, then stops answering info requests.
    GoesAwayAfterPatch,
}

struct State {
    info: Value,
    firmware: FakeFirmware,
    patches: Vec<Value>,
    restarts: usize,
    gone: bool,
}

pub struct FakeDevice {
    pub url: String,
    /// Address without scheme, as stored in the device cache.
    pub address: String,
    state: Arc<Mutex<State>>,
}

impl FakeDevice {
    pub async fn start(info: Value, firmware: FakeFirmware) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let address = listener.local_addr()?.to_string();
        let state = Arc::new(Mutex::new(State {
            info,
            firmware,
            patches: Vec::new(),
            restarts: 0,
            gone: false,
        }));
        let server_state = Arc::clone(&state);
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let state = Arc::clone(&server_state);
                tokio::spawn(async move {
                    if let Err(e) = serve(stream, state).await {
                        tracing::debug!("fake device connection failed: {e}");
                    }
                });
            }
        });
        Ok(Self {
            url: format!("http://{address}"),
            address,
            state,
        })
    }

    /// PATCH bodies received, in order.
    pub fn patches(&self) -> Result<Vec<Value>> {
        Ok(self.lock()?.patches.clone())
    }

    pub fn restarts(&self) -> Result<usize> {
        Ok(self.lock()?.restarts)
    }

    pub fn info(&self) -> Result<Value> {
        Ok(self.lock()?.info.clone())
    }

    fn lock(&self) -> Result<std::sync::MutexGuard<'_, State>> {
        self.state
            .lock()
            .map_err(|_| anyhow!("fake device state lock poisoned"))
    }
}

async fn serve(mut stream: TcpStream, state: Arc<Mutex<State>>) -> Result<()> {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        let read = stream.read(&mut chunk).await?;
        if read == 0 {
            return Ok(());
        }
        buffer.extend_from_slice(&chunk[..read]);
        if let Some(pos) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let head = String::from_utf8_lossy(&buffer[..header_end]).to_string();
    let content_length = head
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse::<usize>().ok())
                .flatten()
        })
        .unwrap_or(0);
    while buffer.len() < header_end + content_length {
        let read = stream.read(&mut chunk).await?;
        if read == 0 {
            break;
        }
        buffer.extend_from_slice(&chunk[..read]);
    }
    let body = &buffer[header_end..];
    let mut request_line = head.lines().next().unwrap_or_default().split_whitespace();
    let method = request_line.next().unwrap_or_default().to_string();
    let path = request_line.next().unwrap_or_default().to_string();

    let (status, response) = {
        let mut state = state
            .lock()
            .map_err(|_| anyhow!("fake device state lock poisoned"))?;
        handle(&mut state, &method, &path, body)?
    };
    let reply = format!(
        "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n{response}",
        length = response.len()
    );
    stream.write_all(reply.as_bytes()).await?;
    stream.shutdown().await?;
    Ok(())
}

fn handle(state: &mut State, method: &str, path: &str, body: &[u8]) -> Result<(u16, String)> {
    match (method, path) {
        ("GET", "/api/system/info") => {
            if state.gone {
                Ok((503, String::new()))
            } else {
                Ok((200, state.info.to_string()))
            }
        }
        ("PATCH", "/api/system") => {
            let patch: Value = serde_json::from_slice(body).context("PATCH body is not JSON")?;
            state.patches.push(patch.clone());
            let Some(fields) = patch.as_object() else {
                return Ok((400, String::new()));
            };
            match state.firmware.clone() {
                FakeFirmware::NerdQaxeV1_0 => {
                    for (key, value) in fields {
                        if NERDQAXE_V1_0_KEYS.contains(&key.as_str()) {
                            state.info[key] = value.clone();
                        }
                    }
                }
                FakeFirmware::AxeOsPools => {
                    for (key, value) in fields {
                        if key == "pools" {
                            apply_pools(&mut state.info, value);
                        } else if !key.starts_with("stratum") && !key.starts_with("fallback") {
                            state.info[key] = value.clone();
                        }
                    }
                }
                FakeFirmware::IgnoresEverything => {}
                FakeFirmware::Clamps(clamped, stored) => {
                    for (key, value) in fields {
                        state.info[key] = if key == clamped {
                            stored.clone()
                        } else {
                            value.clone()
                        };
                    }
                }
                FakeFirmware::PatchStatus(status) => return Ok((status, "error".to_string())),
                FakeFirmware::GoesAwayAfterPatch => {
                    for (key, value) in fields {
                        state.info[key] = value.clone();
                    }
                    state.gone = true;
                }
            }
            Ok((200, String::new()))
        }
        ("POST", "/api/system/restart") => {
            state.restarts += 1;
            Ok((
                200,
                r#"{"message":"System will restart shortly."}"#.to_string(),
            ))
        }
        _ => Ok((404, String::new())),
    }
}

/// Like AxeOS: store each pool entry and report the primary and fallback pools flat.
fn apply_pools(info: &mut Value, pools: &Value) {
    let Some(entries) = pools.as_array() else {
        return;
    };
    for entry in entries {
        let Some(id) = entry.get("id").and_then(Value::as_u64) else {
            continue;
        };
        let Some(fields) = entry.as_object() else {
            continue;
        };
        if let Some(stored) = info
            .get_mut("pools")
            .and_then(Value::as_array_mut)
            .and_then(|list| list.iter_mut().find(|p| p["id"] == json!(id)))
        {
            for (key, value) in fields {
                if key != "stratumPassword" || value != "*****" {
                    stored[key] = value.clone();
                }
            }
        }
        let prefix = if Some(id) == info.get("primaryPoolIndex").and_then(Value::as_u64) {
            ""
        } else {
            "fallback"
        };
        for (key, value) in fields {
            if key == "id" || key == "stratumPassword" {
                continue;
            }
            let flat = if prefix.is_empty() {
                key.clone()
            } else {
                format!("fallbackS{rest}", rest = &key[1..])
            };
            info[flat] = value.clone();
        }
    }
}

/// `/api/system/info` as NerdQAxe++ v1.0.x answers it (trimmed).
pub fn nerdqaxe_v1_0_info() -> Value {
    json!({
        "deviceModel": "NerdQAxe++",
        "ASICModel": "BM1370",
        "asicCount": 4,
        "version": "v1.0.32-test2",
        "macAddr": "F0:9E:9E:00:00:12",
        "hostname": "nerdqaxe12",
        "hostip": "192.168.0.18",
        "ssid": "net",
        "wifiStatus": "Connected!",
        "wifiRSSI": -55,
        "power": 66.5,
        "voltage": 12187.5,
        "current": 5625,
        "temp": 53.7,
        "vrTemp": 55.1,
        "hashRate": 4138.2,
        "bestDiff": "13.4G",
        "coreVoltage": 1150,
        "defaultCoreVoltage": 1150,
        "coreVoltageActual": 998,
        "sharesAccepted": 33531,
        "sharesRejected": 159,
        "isUsingFallbackStratum": false,
        "isStratumConnected": true,
        "fanspeed": 60,
        "fanrpm": 1719,
        "stratumURL": "public-pool.io",
        "stratumPort": 21496,
        "stratumUser": "bc1qold.nerdqaxe12",
        "fallbackStratumURL": "",
        "fallbackStratumPort": 0,
        "fallbackStratumUser": "",
        "frequency": 600,
        "defaultFrequency": 600,
        "autofanspeed": 2,
        "uptimeSeconds": 1017891,
        "runningPartition": "ota_1"
    })
}

/// `/api/system/info` as AxeOS v2.15+ answers it (trimmed).
pub fn axeos_v2_15_info() -> Value {
    let mut info = json!({
        "ASICModel": "BM1370",
        "version": "v2.15.4",
        "boardVersion": "601",
        "macAddr": "AA:BB:CC:DD:EE:01",
        "hostname": "gamma",
        "ssid": "net",
        "wifiStatus": "Connected!",
        "wifiRSSI": -50,
        "power": 17.5,
        "voltage": 5100.0,
        "temp": 58.2,
        "hashRate": 1201.5,
        "coreVoltage": 1150,
        "coreVoltageActual": 1146.0,
        "frequency": 525.0,
        "fanspeed": 48.0,
        "fanrpm": 3900,
        "manualFanSpeed": 100,
        "autofanspeed": 1,
        "sharesAccepted": 1000,
        "sharesRejected": 10,
        "bestDiff": 1234567890,
        "uptimeSeconds": 3600,
        "poolConnectionInfo": "IPv4",
        "primaryPoolIndex": 0,
        "secondaryPoolIndex": 1,
        "useFallbackStratum": 0,
        "isUsingFallbackStratum": 0,
        "stratumURL": "pool.example.com",
        "stratumPort": 3333,
        "stratumUser": "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa.gamma",
        "fallbackStratumURL": "backup.example.com",
        "fallbackStratumPort": 4444,
        "fallbackStratumUser": "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa.gamma"
    });
    info["pools"] = json!([
        {"id": 0, "stratumProtocol": "v1", "stratumURL": "pool.example.com", "stratumPort": 3333,
         "stratumUser": "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa.gamma", "stratumPassword": "*****", "stratumTLS": 0},
        {"id": 1, "stratumProtocol": "v1", "stratumURL": "backup.example.com", "stratumPort": 4444,
         "stratumUser": "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa.gamma", "stratumPassword": "*****", "stratumTLS": 0}
    ]);
    info
}
