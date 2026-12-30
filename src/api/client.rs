use anyhow::{Context, Result, anyhow, bail, ensure};
use reqwest::{Client, ClientBuilder, Response, redirect::Policy};
use std::time::Duration;
use url::Url;

use super::models::*;
use super::settings::{FieldResult, SettingsUpdate, WriteOutcome};

/// Attempts for reads around a settings write, and for reading back a value that settles late.
const REQUEST_ATTEMPTS: u32 = 3;

/// Far above any real answer, and small enough that a rogue host cannot exhaust the memory.
const MAX_RESPONSE_BYTES: usize = 256 * 1024;

/// The update endpoints take the image itself as the request body. axectl used to send them a
/// JSON object with the URL, which a device can write to flash in place of the image.
pub const OTA_REFUSED: &str = "Firmware and AxeOS updates are not supported, nothing was sent: \
     axectl cannot upload an image yet. Use the web page of the device instead";

/// Read an answer of limited size.
async fn read_body(mut response: Response) -> Result<String> {
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .context("Failed to read the answer of the device")?
    {
        ensure!(
            body.len() + chunk.len() <= MAX_RESPONSE_BYTES,
            "The answer of the device is larger than {MAX_RESPONSE_BYTES} bytes"
        );
        body.extend_from_slice(&chunk);
    }
    Ok(String::from_utf8_lossy(&body).into_owned())
}

/// The start of an error answer, safe to print.
async fn error_text(response: Response) -> String {
    match read_body(response).await {
        Ok(body) => clean_text(&body).chars().take(200).collect(),
        Err(e) => e.to_string(),
    }
}

#[derive(Debug, Clone)]
enum IdentityCheck {
    /// Direct client (e.g. unit tests): no cached serial requirement.
    Unchecked,
    /// Cache-selected mutation: live `/api/system/info` must report this normalized serial.
    Require(String),
    /// Cache-selected mutation where the cache entry lacks a usable serial: fail closed.
    MissingCachedSerial,
}

#[derive(Debug, Clone)]
pub struct AxeOsClient {
    client: Client,
    base_url: String,
    timeout: Duration,
    retry_delay: Duration,
    identity: IdentityCheck,
}

impl AxeOsClient {
    pub fn new(ip_address: &str) -> Result<Self> {
        Self::with_timeout(ip_address, Duration::from_secs(60))
    }

    pub fn with_timeout(ip_address: &str, timeout: Duration) -> Result<Self> {
        let base_url = if ip_address.starts_with("http://") || ip_address.starts_with("https://") {
            ip_address.to_string()
        } else if let Ok(v6) = ip_address.parse::<std::net::Ipv6Addr>() {
            format!("http://[{v6}]")
        } else {
            format!("http://{ip_address}")
        };

        // Validate URL
        Url::parse(&base_url).context("Invalid IP address or URL")?;

        let client = ClientBuilder::new()
            .timeout(timeout)
            .connect_timeout(Duration::from_secs(5))
            // Following a redirect would take requests, passwords included, to a host the user
            // did not choose.
            .redirect(Policy::none())
            // Targets are always local LAN miners; never leak credentials via HTTP_PROXY.
            .no_proxy()
            .user_agent(concat!("axectl/", env!("CARGO_PKG_VERSION")))
            .build()
            .context("Failed to create HTTP client")?;

        Ok(Self {
            client,
            base_url,
            timeout,
            retry_delay: Duration::from_secs(2),
            identity: IdentityCheck::Unchecked,
        })
    }

    /// Pause between retried reads (default 2 s).
    pub fn with_retry_delay(mut self, retry_delay: Duration) -> Self {
        self.retry_delay = retry_delay;
        self
    }

    /// Require the live device at this address to match the cached `serial` before any mutating
    /// write or restart. Fails closed when the cached entry has no usable serial so a stale cache
    /// entry cannot send credentials or hardware settings to another miner after DHCP reassignment.
    pub fn require_cached_serial(mut self, serial: Option<&str>) -> Self {
        self.identity = match serial.and_then(crate::cache::normalize_serial) {
            Some(valid) => IdentityCheck::Require(valid.to_string()),
            None => IdentityCheck::MissingCachedSerial,
        };
        self
    }

    /// Fail closed if this client requires a cached serial number and either the cache lacks one
    /// or the live `/api/system/info` response does not match it.
    fn verify_identity(&self, current: &serde_json::Value) -> Result<()> {
        let expected = match &self.identity {
            IdentityCheck::Unchecked => return Ok(()),
            IdentityCheck::MissingCachedSerial => {
                bail!(
                    "cached device at {url} has no usable serial number, nothing was sent (run 'axectl discover')",
                    url = clean_text(&self.base_url)
                );
            }
            IdentityCheck::Require(expected) => expected.as_str(),
        };
        let actual = current
            .get("macAddr")
            .and_then(serde_json::Value::as_str)
            .and_then(crate::cache::normalize_serial);
        match actual {
            Some(found) if found.eq_ignore_ascii_case(expected) => Ok(()),
            Some(found) => bail!(
                "device at {url} reports serial '{found}', expected cached serial '{expected}', nothing was sent (run 'axectl discover')",
                url = clean_text(&self.base_url),
                found = clean_text(found),
                expected = clean_text(expected),
            ),
            None => bail!(
                "device at {url} did not report a valid serial number (expected '{expected}'), nothing was sent (run 'axectl discover')",
                url = clean_text(&self.base_url),
                expected = clean_text(expected),
            ),
        }
    }

    // Test if the device is reachable and running AxeOS
    pub async fn health_check(&self) -> Result<bool> {
        let url = format!("{}/api/system/info", self.base_url);

        match self.client.get(&url).send().await {
            Ok(response) => Ok(response.status().is_success()),
            Err(_) => Ok(false),
        }
    }

    /// The body of a successful answer to a GET request.
    async fn get(&self, path: &str) -> Result<String> {
        let response = self
            .client
            .get(format!("{base}{path}", base = self.base_url))
            .send()
            .await
            .context("Failed to send request to device")?;
        let status = response.status();
        ensure!(status.is_success(), "HTTP error: {status}");
        read_body(response).await
    }

    async fn get_device(&self) -> Result<DeviceResponse> {
        DeviceResponse::from_json(&self.get("/api/system/info").await?)
            .context("Failed to parse device response")
    }

    // Get system information with device type detection
    pub async fn get_system_info(&self) -> Result<SystemInfoResponse> {
        Ok(self.get_device().await?.to_unified_info())
    }

    /// Get complete device info with proper device type detection
    pub async fn get_complete_device_info(&self) -> Result<(SystemInfoResponse, DeviceType)> {
        let device = self.get_device().await?;
        Ok((device.to_unified_info(), device.get_device_type()))
    }

    // Get system statistics with device type detection
    pub async fn get_system_stats(&self) -> Result<SystemStatsResponse> {
        Ok(self.get_device().await?.to_unified_stats())
    }

    // Get dashboard statistics (usually more detailed)
    pub async fn get_dashboard_stats(&self) -> Result<SystemStatsResponse> {
        parse_untrusted_json(&self.get("/api/system/statistics/dashboard").await?)
            .context("Failed to parse dashboard stats response")
    }

    // Get ASIC information
    pub async fn get_asic_info(&self) -> Result<AsicResponse> {
        parse_untrusted_json(&self.get("/api/system/asic").await?)
            .context("Failed to parse ASIC info response")
    }

    /// Raw `/api/system/info` answer, as the firmware sent it. Its text can hold control
    /// characters: settings are compared with it and parts of it are sent back.
    pub async fn get_info_json(&self) -> Result<serde_json::Value> {
        serde_json::from_str(&self.get("/api/system/info").await?)
            .context("Failed to parse device info response")
    }

    /// `get_info_json` with retries, for links that drop for a few seconds.
    pub async fn get_info_json_retrying(&self) -> Result<serde_json::Value> {
        let mut last_error = anyhow!("device info was not requested");
        for attempt in 1..=REQUEST_ATTEMPTS {
            match self.get_info_json().await {
                Ok(info) => return Ok(info),
                Err(e) => last_error = e,
            }
            if attempt < REQUEST_ATTEMPTS {
                tokio::time::sleep(self.retry_delay).await;
            }
        }
        Err(last_error)
    }

    /// Send a PATCH body. Only a request that never reached the device is retried.
    async fn patch_settings(&self, body: &serde_json::Value) -> Result<()> {
        let url = format!("{base}/api/system", base = self.base_url);
        let mut attempt = 1;
        loop {
            match self.client.patch(&url).json(body).send().await {
                Ok(response) => {
                    let status = response.status();
                    if status.is_success() {
                        return Ok(());
                    }
                    let error_text = error_text(response).await;
                    bail!("device answered HTTP {status}: {error_text}");
                }
                Err(e) if e.is_connect() && attempt < REQUEST_ATTEMPTS => {
                    attempt += 1;
                    tokio::time::sleep(self.retry_delay).await;
                }
                Err(e) => {
                    return Err(anyhow::Error::new(e).context("Failed to send settings to device"));
                }
            }
        }
    }

    /// Write settings, then read them back and compare each written field.
    pub async fn write_settings(&self, update: &SettingsUpdate) -> WriteOutcome {
        match self.get_info_json_retrying().await {
            Ok(current) => self.write_settings_with_current(&current, update).await,
            Err(e) => WriteOutcome::error(format!(
                "could not read the current settings, nothing was sent: {e:#}"
            )),
        }
    }

    /// Like `write_settings`, given the device's current `/api/system/info` answer.
    pub async fn write_settings_with_current(
        &self,
        current: &serde_json::Value,
        update: &SettingsUpdate,
    ) -> WriteOutcome {
        if let Err(e) = self.verify_identity(current) {
            return WriteOutcome::error(format!("{e:#}"));
        }
        let body = match update.patch_body(current) {
            Ok(body) => body,
            Err(e) => return WriteOutcome::error(format!("{e:#}")),
        };

        if let Err(e) = self.patch_settings(&body).await {
            return WriteOutcome::error(format!("write failed: {e:#}"));
        }

        // Some values (the fan percentage in use) settle a moment after the write.
        let mut checks = Vec::new();
        let mut last_after = serde_json::Value::Null;
        for attempt in 1..=REQUEST_ATTEMPTS {
            let after = match self.get_info_json_retrying().await {
                Ok(info) => info,
                Err(e) => {
                    return WriteOutcome::error(format!(
                        "write sent, but reading the settings back failed: {e:#}"
                    ));
                }
            };
            checks = update.check_against(current, &after);
            last_after = after;
            let pending = checks.iter().any(|c| c.result == FieldResult::NotApplied);
            if !pending || attempt == REQUEST_ATTEMPTS {
                break;
            }
            tokio::time::sleep(self.retry_delay).await;
        }

        // If switching into manual fan mode applied while the requested manual fan speed did not
        // apply, re-verify identity, restore the previous numeric autofanspeed (preserving auto 1
        // and NerdQAxe++ PID mode 2), and confirm restoration via read-back.
        let switched_to_manual = update
            .values()
            .get("autofanspeed")
            .is_some_and(|v| v == &serde_json::json!(0) || v == &serde_json::json!(false));
        let auto_applied = checks
            .iter()
            .any(|c| c.key == "autofanspeed" && c.result == FieldResult::Applied && c.changed);
        let fan_not_applied = checks.iter().any(|c| {
            matches!(c.key.as_str(), "fanspeed" | "manualFanSpeed")
                && c.result == FieldResult::NotApplied
        });
        let prev_auto_num = current.get("autofanspeed").and_then(|v| match v {
            serde_json::Value::Bool(b) => Some(u64::from(*b)),
            serde_json::Value::Number(n) => n.as_u64(),
            _ => None,
        });
        if switched_to_manual
            && auto_applied
            && fan_not_applied
            && let Some(prev_auto) = prev_auto_num
        {
            let note = match self.verify_identity(&last_after) {
                Err(e) => {
                    format!("manual fan speed did not apply; skipped autofanspeed rollback: {e:#}")
                }
                Ok(()) => {
                    let rollback = serde_json::json!({ "autofanspeed": prev_auto });
                    match self.patch_settings(&rollback).await {
                        Ok(()) => match self.get_info_json_retrying().await {
                            Ok(verified) => {
                                let restored = self.verify_identity(&verified).is_ok()
                                    && verified.get("autofanspeed").and_then(|v| match v {
                                        serde_json::Value::Bool(b) => Some(u64::from(*b)),
                                        serde_json::Value::Number(n) => n.as_u64(),
                                        _ => None,
                                    }) == Some(prev_auto);
                                if restored {
                                    "rolled back to previous autofanspeed (verified by read-back) because manual fan speed did not apply"
                                        .to_string()
                                } else {
                                    "manual fan speed did not apply; attempted rollback to previous autofanspeed, but read-back did not confirm it"
                                        .to_string()
                                }
                            }
                            Err(e) => format!(
                                "manual fan speed did not apply; sent autofanspeed rollback, but read-back failed: {e:#}"
                            ),
                        },
                        Err(e) => format!(
                            "manual fan speed did not apply and restoring previous autofanspeed failed: {e:#}"
                        ),
                    }
                }
            };
            if let Some(auto_check) = checks.iter_mut().find(|c| c.key == "autofanspeed") {
                auto_check.note = Some(note);
            }
        }

        WriteOutcome::from_checks(checks, update.boot_only_keys())
    }

    // Restart the system
    pub async fn restart_system(&self) -> Result<CommandResult> {
        match &self.identity {
            IdentityCheck::Unchecked => {}
            IdentityCheck::MissingCachedSerial => {
                self.verify_identity(&serde_json::Value::Null)?;
            }
            IdentityCheck::Require(_) => {
                let current = self
                    .get_info_json_retrying()
                    .await
                    .context("could not verify device identity before restart, nothing was sent")?;
                self.verify_identity(&current)?;
            }
        }
        let url = format!("{}/api/system/restart", self.base_url);

        let response = self
            .client
            .post(&url)
            .send()
            .await
            .context("Failed to send restart request to device")?;

        let result = if response.status().is_success() {
            CommandResult {
                success: true,
                message: "System restart initiated".to_string(),
                data: None,
                timestamp: chrono::Utc::now(),
            }
        } else {
            let status = response.status();
            let error_text = error_text(response).await;
            CommandResult {
                success: false,
                message: format!("Failed to restart system: HTTP {status}: {error_text}"),
                data: None,
                timestamp: chrono::Utc::now(),
            }
        };

        Ok(result)
    }

    // Scan for WiFi networks
    pub async fn scan_wifi(&self) -> Result<WifiScanResponse> {
        parse_untrusted_json(&self.get("/api/system/wifi/scan").await?)
            .context("Failed to parse WiFi scan response")
    }

    /// Refused: see `OTA_REFUSED`.
    pub async fn update_firmware(&self, _firmware_url: &str) -> Result<CommandResult> {
        bail!(OTA_REFUSED)
    }

    /// Refused: see `OTA_REFUSED`.
    pub async fn update_axeos(&self, _axeos_url: &str) -> Result<CommandResult> {
        bail!(OTA_REFUSED)
    }

    /// Switch the device to manual fan control at `speed_percent`, verified by read-back.
    pub async fn set_fan_speed(&self, speed_percent: u8) -> Result<CommandResult> {
        let update = match SettingsUpdate::fan_speed(speed_percent) {
            Ok(update) => update,
            Err(e) => {
                return Ok(CommandResult {
                    success: false,
                    message: e.to_string(),
                    data: None,
                    timestamp: chrono::Utc::now(),
                });
            }
        };

        Ok(self.write_settings(&update).await.to_command_result())
    }

    // Helper method to get complete device info and stats
    pub async fn get_complete_info(&self) -> Result<(SystemInfoResponse, SystemStatsResponse)> {
        let (info_result, stats_result) =
            tokio::try_join!(self.get_system_info(), self.get_system_stats())?;

        Ok((info_result, stats_result))
    }

    // Get the base URL for this client
    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    // Get the timeout for this client
    pub fn timeout(&self) -> Duration {
        self.timeout
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::fake_device::{FakeDevice, FakeFirmware, axeos_v2_15_info, nerdqaxe_v1_0_info};
    use crate::api::settings::WriteStatus;
    use serde_json::json;

    #[test]
    fn test_client_creation() -> Result<()> {
        let client = AxeOsClient::new("192.168.1.100")?;
        assert_eq!(client.base_url(), "http://192.168.1.100");

        let client = AxeOsClient::new("http://192.168.1.100")?;
        assert_eq!(client.base_url(), "http://192.168.1.100");

        Ok(())
    }

    #[test]
    fn test_ipv6_address_is_bracketed() -> Result<()> {
        let client = AxeOsClient::new("fd00::1")?;
        assert_eq!(client.base_url(), "http://[fd00::1]");
        let client_loopback = AxeOsClient::new("::1")?;
        assert_eq!(client_loopback.base_url(), "http://[::1]");
        Ok(())
    }

    #[test]
    fn test_invalid_url() {
        let result = AxeOsClient::new("not a valid url");
        assert!(result.is_err());
    }

    #[test]
    fn test_fan_speed_validation() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let client = AxeOsClient::new("http://example.com").unwrap();
            let result = client.set_fan_speed(150).await.unwrap();
            assert!(!result.success);
            assert!(result.message.contains("must be between 20 and 100"));
        });
    }

    #[tokio::test]
    async fn test_get_system_info_success() {
        let mut server = mockito::Server::new_async().await;
        let mock = server
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(
                r#"{
                "ASICModel": "BM1368",
                "boardVersion": "204",
                "version": "2.0.0",
                "macAddr": "AA:BB:CC:DD:EE:FF",
                "hostname": "bitaxe-test",
                "ssid": "TestNetwork",
                "wifiStatus": "Connected",
                "wifiRSSI": -45,
                "stratumURL": "stratum+tcp://test.pool.com",
                "stratumPort": 4334,
                "stratumUser": "bc1qtest123",
                "frequency": 485,
                "voltage": 1200,
                "fanspeed": 75,
                "temp": 65.5,
                "power": 15.8,
                "hashRate": 485.2,
                "uptimeSeconds": 3600,
                "sharesAccepted": 150,
                "sharesRejected": 2,
                "bestDiff": "123.45K"
            }"#,
            )
            .create_async()
            .await;

        let client = AxeOsClient::new(&server.url()).unwrap();
        let result = client.get_system_info().await;

        mock.assert_async().await;
        assert!(result.is_ok());

        let info = result.unwrap();
        assert_eq!(info.hostname, "bitaxe-test");
        assert_eq!(info.asic_model, "BM1368");
    }

    #[tokio::test]
    async fn test_get_system_info_network_error() {
        let client = AxeOsClient::new("http://nonexistent.local").unwrap();
        let result = client.get_system_info().await;
        assert!(result.is_err());
    }

    #[tokio::test]
    async fn test_set_fan_speed_success() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let client = fast_client(&device)?;
        let result = client.set_fan_speed(75).await?;

        assert!(result.success, "{message}", message = result.message);
        assert!(result.message.starts_with("updated"), "{}", result.message);
        assert_eq!(
            device.patches()?,
            vec![json!({"autofanspeed": 0, "fanspeed": 75})]
        );
        Ok(())
    }

    fn fast_client(device: &FakeDevice) -> Result<AxeOsClient> {
        Ok(AxeOsClient::new(&device.url)?.with_retry_delay(Duration::from_millis(10)))
    }

    #[tokio::test]
    async fn test_pool_user_write_uses_real_key_and_reads_back() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let client = fast_client(&device)?;
        let outcome = client
            .write_settings(&SettingsUpdate::pool_user("bc1qnew.nerdqaxe12"))
            .await;

        assert_eq!(
            outcome.status,
            WriteStatus::Updated,
            "{}",
            outcome.summary()
        );
        assert_eq!(
            device.patches()?,
            vec![json!({"stratumUser": "bc1qnew.nerdqaxe12"})]
        );
        assert_eq!(
            outcome.fields[0].read_back,
            Some(json!("bc1qnew.nerdqaxe12"))
        );
        // NerdQAxe++ v1.0 loads pool settings at boot
        assert_eq!(
            outcome.restart_required_for,
            vec!["stratumUser".to_string()]
        );
        assert_eq!(device.restarts()?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn test_device_ignoring_keys_is_not_reported_as_success() -> Result<()> {
        // Answers 200 to every PATCH but stores nothing, like firmware given unknown keys.
        let device =
            FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::IgnoresEverything).await?;
        let client = fast_client(&device)?;
        let outcome = client
            .write_settings(&SettingsUpdate::pool_user("bc1qnew.nerdqaxe12"))
            .await;

        assert_eq!(outcome.status, WriteStatus::NotApplied);
        assert!(!outcome.is_updated());
        assert!(outcome.restart_required_for.is_empty());
        assert_eq!(
            outcome.fields[0].read_back,
            Some(json!("bc1qold.nerdqaxe12"))
        );
        let result = outcome.to_command_result();
        assert!(!result.success);
        assert!(
            result
                .message
                .starts_with("not applied (device ignored it)")
        );
        Ok(())
    }

    #[tokio::test]
    async fn test_readback_mismatch_reports_device_value() -> Result<()> {
        let mut info = nerdqaxe_v1_0_info();
        info["frequency"] = json!(600);
        // The device stores a different frequency from the one sent.
        let device = FakeDevice::start(info, FakeFirmware::Clamps("frequency", json!(575))).await?;
        let client = fast_client(&device)?;
        let update = SettingsUpdate::from_json_str(r#"{"frequency": 650, "coreVoltage": 1200}"#)?;
        let outcome = client.write_settings(&update).await;

        assert_eq!(outcome.status, WriteStatus::NotApplied);
        let frequency = outcome
            .fields
            .iter()
            .find(|f| f.key == "frequency")
            .context("frequency checked")?;
        assert_eq!(frequency.result, FieldResult::NotApplied);
        assert_eq!(frequency.read_back, Some(json!(575)));
        let voltage = outcome
            .fields
            .iter()
            .find(|f| f.key == "coreVoltage")
            .context("coreVoltage checked")?;
        assert_eq!(voltage.result, FieldResult::Applied);
        Ok(())
    }

    #[tokio::test]
    async fn test_failed_write_is_error() -> Result<()> {
        let device =
            FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::PatchStatus(500)).await?;
        let client = fast_client(&device)?;
        let outcome = client
            .write_settings(&SettingsUpdate::pool_user("bc1qnew.nerdqaxe12"))
            .await;
        assert_eq!(outcome.status, WriteStatus::Error);
        assert!(
            outcome.summary().contains("HTTP 500"),
            "{}",
            outcome.summary()
        );
        Ok(())
    }

    #[tokio::test]
    async fn test_failed_readback_is_error() -> Result<()> {
        let device =
            FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::GoesAwayAfterPatch).await?;
        let client = fast_client(&device)?;
        let outcome = client
            .write_settings(&SettingsUpdate::pool_user("bc1qnew.nerdqaxe12"))
            .await;
        assert_eq!(outcome.status, WriteStatus::Error);
        assert!(
            outcome
                .summary()
                .contains("reading the settings back failed"),
            "{}",
            outcome.summary()
        );
        Ok(())
    }

    #[tokio::test]
    async fn test_axeos_pools_write_and_readback() -> Result<()> {
        let device = FakeDevice::start(axeos_v2_15_info(), FakeFirmware::AxeOsPools).await?;
        let client = fast_client(&device)?;
        let outcome = client
            .write_settings(&SettingsUpdate::pool_user("bc1qnew.gamma"))
            .await;

        assert_eq!(
            outcome.status,
            WriteStatus::Updated,
            "{}",
            outcome.summary()
        );
        let patches = device.patches()?;
        assert_eq!(patches.len(), 1);
        assert_eq!(
            patches[0]["pools"][0]["stratumUser"],
            json!("bc1qnew.gamma")
        );
        assert_eq!(patches[0]["pools"][0]["stratumPassword"], json!("*****"));
        assert!(patches[0].get("stratumUser").is_none());
        // AxeOS v2.15.x stores pools without reconnecting, so the note stays
        assert_eq!(
            outcome.restart_required_for,
            vec!["stratumUser".to_string()]
        );
        Ok(())
    }

    #[tokio::test]
    async fn test_http_error_codes() {
        let mut server = mockito::Server::new_async().await;
        let mock = server
            .mock("GET", "/api/system/info")
            .with_status(404)
            .create_async()
            .await;

        let client = AxeOsClient::new(&server.url()).unwrap();
        let result = client.get_system_info().await;

        mock.assert_async().await;
        assert!(result.is_err());
    }

    #[tokio::test]
    async fn test_updates_are_refused_before_any_request() -> Result<()> {
        let mut server = mockito::Server::new_async().await;
        let any = server
            .mock("POST", mockito::Matcher::Any)
            .expect(0)
            .create_async()
            .await;
        let client = AxeOsClient::new(&server.url())?;

        assert!(client.update_firmware("http://x/esp.bin").await.is_err());
        assert!(client.update_axeos("http://x/www.bin").await.is_err());
        any.assert_async().await;
        Ok(())
    }

    #[tokio::test]
    async fn test_partial_manual_fan_write_rolls_back_and_verifies_readback() -> Result<()> {
        // 1. NerdQAxe++ in PID mode (autofanspeed: 2) accepts autofanspeed: 0, ignores
        // manualFanSpeed, and accepts rollback to autofanspeed: 2 confirmed by read-back.
        let mut server = mockito::Server::new_async().await;
        let before = json!({
            "ASICModel": "BM1370",
            "version": "v1.0.35",
            "macAddr": "AA:BB:CC:DD:EE:02",
            "hostname": "nerdqaxe12",
            "autofanspeed": 2,
            "fanspeed": 40,
            "manualFanSpeed": 40
        });
        let partial = json!({
            "ASICModel": "BM1370",
            "version": "v1.0.35",
            "macAddr": "AA:BB:CC:DD:EE:02",
            "hostname": "nerdqaxe12",
            "autofanspeed": 0,
            "fanspeed": 40,
            "manualFanSpeed": 40
        });
        let _get1 = server
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(before.to_string())
            .expect(1)
            .create_async()
            .await;
        let patch_manual = server
            .mock("PATCH", "/api/system")
            .match_body(mockito::Matcher::PartialJson(json!({
                "autofanspeed": 0,
                "manualFanSpeed": 75
            })))
            .with_status(200)
            .expect(1)
            .create_async()
            .await;
        let _get_partial = server
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(partial.to_string())
            .expect(3)
            .create_async()
            .await;
        let patch_rollback = server
            .mock("PATCH", "/api/system")
            .match_body(mockito::Matcher::Json(json!({ "autofanspeed": 2 })))
            .with_status(200)
            .expect(1)
            .create_async()
            .await;
        let _get_restored = server
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(before.to_string())
            .expect(1)
            .create_async()
            .await;

        let client = AxeOsClient::new(&server.url())?
            .with_retry_delay(Duration::ZERO)
            .require_cached_serial(Some("AA:BB:CC:DD:EE:02"));
        let update = SettingsUpdate::fan_speed(75)?;
        let outcome = client.write_settings(&update).await;

        assert!(!outcome.is_updated());
        patch_manual.assert_async().await;
        patch_rollback.assert_async().await;
        let auto_field = outcome
            .fields
            .iter()
            .find(|f| f.key == "autofanspeed")
            .expect("autofanspeed field present");
        assert!(
            auto_field
                .note
                .as_deref()
                .is_some_and(|n| n.contains("verified by read-back")),
            "{auto_field:?}"
        );

        // 2. Legacy Bitaxe fixture (fanspeed key, autofanspeed: true -> normalized 1) where
        // rollback PATCH answers 200 but read-back still shows autofanspeed: 0.
        let mut s2 = mockito::Server::new_async().await;
        let legacy_before = json!({
            "ASICModel": "BM1368",
            "version": "v2.13.0",
            "macAddr": "AA:BB:CC:DD:EE:03",
            "hostname": "bitaxe-legacy",
            "autofanspeed": true,
            "fanspeed": 40
        });
        let legacy_stuck = json!({
            "ASICModel": "BM1368",
            "version": "v2.13.0",
            "macAddr": "AA:BB:CC:DD:EE:03",
            "hostname": "bitaxe-legacy",
            "autofanspeed": 0,
            "fanspeed": 40
        });
        let _g1 = s2
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(legacy_before.to_string())
            .expect(1)
            .create_async()
            .await;
        let _p1 = s2
            .mock("PATCH", "/api/system")
            .match_body(mockito::Matcher::PartialJson(json!({
                "autofanspeed": 0,
                "fanspeed": 75
            })))
            .with_status(200)
            .expect(1)
            .create_async()
            .await;
        let _g_after = s2
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(legacy_stuck.to_string())
            .expect(4)
            .create_async()
            .await;
        let p_rb = s2
            .mock("PATCH", "/api/system")
            .match_body(mockito::Matcher::Json(json!({ "autofanspeed": 1 })))
            .with_status(200)
            .expect(1)
            .create_async()
            .await;

        let c2 = AxeOsClient::new(&s2.url())?
            .with_retry_delay(Duration::ZERO)
            .require_cached_serial(Some("AA:BB:CC:DD:EE:03"));
        let out2 = c2.write_settings(&update).await;
        assert!(!out2.is_updated());
        p_rb.assert_async().await;
        let auto2 = out2
            .fields
            .iter()
            .find(|f| f.key == "autofanspeed")
            .expect("autofanspeed field present");
        assert!(
            auto2
                .note
                .as_deref()
                .is_some_and(|n| n.contains("did not confirm")),
            "{auto2:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn test_rollback_skipped_when_readback_identity_mismatches() -> Result<()> {
        let mut server = mockito::Server::new_async().await;
        let before = json!({
            "ASICModel": "BM1368",
            "version": "v2.13.0",
            "macAddr": "AA:BB:CC:DD:EE:04",
            "hostname": "bitaxe-a",
            "autofanspeed": 1,
            "fanspeed": 40
        });
        let wrong_miner = json!({
            "ASICModel": "BM1368",
            "version": "v2.13.0",
            "macAddr": "FF:FF:FF:FF:FF:FF",
            "hostname": "bitaxe-b",
            "autofanspeed": 0,
            "fanspeed": 40
        });
        let _g1 = server
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(before.to_string())
            .expect(1)
            .create_async()
            .await;
        let patch_only_once = server
            .mock("PATCH", "/api/system")
            .with_status(200)
            .expect(1)
            .create_async()
            .await;
        let _g_wrong = server
            .mock("GET", "/api/system/info")
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(wrong_miner.to_string())
            .expect(3)
            .create_async()
            .await;

        let client = AxeOsClient::new(&server.url())?
            .with_retry_delay(Duration::ZERO)
            .require_cached_serial(Some("AA:BB:CC:DD:EE:04"));
        let update = SettingsUpdate::fan_speed(75)?;
        let outcome = client.write_settings(&update).await;

        assert!(!outcome.is_updated());
        // Must NOT send a second rollback PATCH to the mismatched miner!
        patch_only_once.assert_async().await;
        let auto_field = outcome
            .fields
            .iter()
            .find(|f| f.key == "autofanspeed")
            .expect("autofanspeed field present");
        assert!(
            auto_field
                .note
                .as_deref()
                .is_some_and(|n| n.contains("skipped autofanspeed rollback")),
            "{auto_field:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn test_redirects_are_not_followed() -> Result<()> {
        let other = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let mut server = mockito::Server::new_async().await;
        for (method, path) in [
            ("GET", "/api/system/info"),
            ("PATCH", "/api/system"),
            ("POST", "/api/system/restart"),
        ] {
            server
                .mock(method, path)
                .with_status(307)
                .with_header("location", &format!("{url}{path}", url = other.url))
                .create_async()
                .await;
        }
        let client = AxeOsClient::new(&server.url())?.with_retry_delay(Duration::ZERO);

        assert!(!client.health_check().await?);
        assert!(client.get_complete_device_info().await.is_err());
        let update = SettingsUpdate::from_json_str(r#"{"wifiPass": "secret123"}"#)?;
        assert!(
            client
                .patch_settings(&update.patch_body(&json!({}))?)
                .await
                .is_err()
        );
        assert!(!client.restart_system().await?.success);
        assert!(other.patches()?.is_empty());
        assert_eq!(other.restarts()?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn test_identity_mismatch_refuses_write_and_restart() -> Result<()> {
        let mut server = mockito::Server::new_async().await;
        server
            .mock("GET", "/api/system/info")
            .with_body(nerdqaxe_v1_0_info().to_string())
            .create_async()
            .await;
        let patch_mock = server
            .mock("PATCH", "/api/system")
            .expect(0)
            .create_async()
            .await;
        let restart_mock = server
            .mock("POST", "/api/system/restart")
            .expect(0)
            .create_async()
            .await;

        let client = AxeOsClient::new(&server.url())?
            .with_retry_delay(Duration::ZERO)
            .require_cached_serial(Some("11:22:33:44:55:66"));

        let update = SettingsUpdate::from_json_str(r#"{"frequency": 525}"#)?;
        let outcome = client.write_settings(&update).await;
        assert!(!outcome.is_updated());
        assert!(
            outcome
                .error
                .as_deref()
                .unwrap_or("")
                .contains("expected cached serial")
        );

        let restart_err = client.restart_system().await.unwrap_err();
        assert!(restart_err.to_string().contains("expected cached serial"));

        patch_mock.assert_async().await;
        restart_mock.assert_async().await;
        Ok(())
    }

    #[tokio::test]
    async fn test_missing_cached_serial_fails_closed_on_write_and_restart() -> Result<()> {
        let mut server = mockito::Server::new_async().await;
        server
            .mock("GET", "/api/system/info")
            .with_body(nerdqaxe_v1_0_info().to_string())
            .create_async()
            .await;
        let patch_mock = server
            .mock("PATCH", "/api/system")
            .expect(0)
            .create_async()
            .await;
        let restart_mock = server
            .mock("POST", "/api/system/restart")
            .expect(0)
            .create_async()
            .await;

        for bad_serial in [None, Some(""), Some("AA\u{202e}BB")] {
            let client = AxeOsClient::new(&server.url())?
                .with_retry_delay(Duration::ZERO)
                .require_cached_serial(bad_serial);
            let update = SettingsUpdate::from_json_str(r#"{"frequency": 525}"#)?;
            let outcome = client.write_settings(&update).await;
            assert!(!outcome.is_updated());
            assert!(
                outcome
                    .error
                    .as_deref()
                    .unwrap_or("")
                    .contains("no usable serial number")
            );
            let err = client.restart_system().await.unwrap_err();
            assert!(err.to_string().contains("no usable serial number"));
        }

        patch_mock.assert_async().await;
        restart_mock.assert_async().await;
        Ok(())
    }
}
