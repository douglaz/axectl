//! `axectl list --watch` keeps polling whatever happens to the cache file.

use anyhow::{Context, Result};
use axectl::{Device, DeviceCache, DeviceStatus, DeviceType};
use serde_json::Value;
use std::path::Path;
use std::process::{Child, Command, Stdio};

/// Ends the watch when the test ends, also if it fails.
struct Watch(Child);

impl Drop for Watch {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn device(name: &str, ip_address: &str) -> Device {
    Device {
        name: name.to_string(),
        ip_address: ip_address.to_string(),
        device_type: DeviceType::BitaxeGamma,
        serial_number: None,
        status: DeviceStatus::Online,
        discovered_at: chrono::Utc::now(),
        last_seen: chrono::Utc::now(),
        stats: None,
    }
}

/// Start a watch, and return it with the JSON documents it prints, one for each round.
fn watch(cache_dir: &Path) -> Result<(Watch, impl Iterator<Item = serde_json::Result<Value>>)> {
    let mut child = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(cache_dir)
        .args(["list", "--watch", "--interval", "1", "--temp-alert", "50"])
        .args(["--device-type", "bitaxe-gamma"])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let stdout = child.stdout.take().context("stdout is piped")?;
    let rounds = serde_json::Deserializer::from_reader(stdout).into_iter();
    Ok((Watch(child), rounds))
}

const HOT_MINER: &str = r#"{
    "ASICModel": "BM1370", "boardVersion": "601", "version": "2.0.0",
    "macAddr": "AA:BB:CC:DD:EE:FF", "hostname": "miner", "ssid": "x",
    "wifiStatus": "Connected", "wifiRSSI": -45, "stratumURL": "pool.example.com",
    "stratumPort": 3333, "stratumUser": "user", "frequency": 525, "voltage": 1200,
    "fanspeed": 75, "temp": 90.0, "power": 15.8, "hashRate": 485.2, "uptimeSeconds": 3600,
    "sharesAccepted": 150, "sharesRejected": 2, "bestDiff": "1K"
}"#;

#[test]
fn test_alerts_survive_an_unusable_cache_file() -> Result<()> {
    let mut server = mockito::Server::new();
    server
        .mock("GET", "/api/system/info")
        .with_body(HOT_MINER)
        .create();
    let dir = tempfile::tempdir()?;
    let mut cache = DeviceCache::new();
    cache.add_device(device("miner", &server.host_with_port()));
    cache.save(dir.path())?;
    let (_watch, mut rounds) = watch(dir.path())?;

    let first = rounds.next().context("first round")??;
    assert_eq!(first["alerts"].as_array().map(Vec::len), Some(1), "{first}");
    assert_eq!(first.get("warning"), None);

    let empty = serde_json::to_string(&DeviceCache::new())?;
    for content in ["{", empty.as_str()] {
        std::fs::write(dir.path().join("devices.json"), content)?;
        // The round after the next one starts after the write.
        rounds.next().context("the watch ended")??;
        let round = rounds.next().context("the watch ended")??;
        assert_eq!(round["alerts"].as_array().map(Vec::len), Some(1), "{round}");
        assert!(round["warning"].is_string(), "{round}");
    }
    Ok(())
}

#[test]
fn test_watch_starts_without_devices_and_keeps_what_others_save() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().to_path_buf();
    let mut server = mockito::Server::new();
    // While the miner is polled, another process adds a device to the cache file.
    server
        .mock("GET", "/api/system/info")
        .with_body_from_request(move |_| {
            if let Ok(mut cache) = DeviceCache::load(&path)
                && cache.device_count() == 1
            {
                cache.add_device(device("other", "127.0.0.1:1"));
                let _ = cache.save(&path);
            }
            HOT_MINER.into()
        })
        .create();
    let (_watch, mut rounds) = watch(dir.path())?;

    let empty = rounds.next().context("first round")??;
    assert_eq!(empty["total"], 0);
    let mut cache = DeviceCache::new();
    cache.add_device(device("miner", &server.host_with_port()));
    cache.save(dir.path())?;

    for round in rounds.by_ref().take(5) {
        if round?["total"] == 2 {
            return Ok(());
        }
    }
    anyhow::bail!("the watch ended, or dropped the device that was added");
}
