use anyhow::{Result, anyhow};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;
use std::str::FromStr;
use strum::{Display, EnumString, IntoStaticStr, VariantNames};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Device {
    pub name: String,
    pub ip_address: String,
    pub device_type: DeviceType,
    pub serial_number: Option<String>,
    pub status: DeviceStatus,
    pub discovered_at: DateTime<Utc>,
    pub last_seen: DateTime<Utc>,

    /// Statistics for the device (present when online and responding)
    pub stats: Option<DeviceStats>,
}

// Compatibility alias during migration
pub type DeviceInfo = Device;

#[derive(
    Debug,
    Clone,
    Copy,
    Serialize,
    Deserialize,
    PartialEq,
    Eq,
    Hash,
    Display,
    EnumString,
    VariantNames,
    IntoStaticStr,
)]
#[strum(serialize_all = "kebab-case")]
pub enum DeviceType {
    #[serde(rename = "bitaxe_ultra")]
    #[strum(serialize = "bitaxe-ultra")]
    BitaxeUltra,
    #[serde(rename = "bitaxe_max")]
    #[strum(serialize = "bitaxe-max")]
    BitaxeMax,
    #[serde(rename = "bitaxe_gamma")]
    #[strum(serialize = "bitaxe-gamma")]
    BitaxeGamma,
    #[serde(rename = "nerdqaxe_plus")]
    #[strum(serialize = "nerdqaxe-plus")]
    NerdqaxePlus,
    #[serde(rename = "unknown")]
    #[strum(serialize = "unknown")]
    Unknown,
}

impl DeviceType {
    pub fn as_str(&self) -> &'static str {
        match self {
            DeviceType::BitaxeUltra => "Bitaxe Ultra",
            DeviceType::BitaxeMax => "Bitaxe Max",
            DeviceType::BitaxeGamma => "Bitaxe Gamma",
            DeviceType::NerdqaxePlus => "NerdQaxe++",
            DeviceType::Unknown => "Unknown",
        }
    }

    /// Get CLI-friendly name for device type filtering
    pub fn cli_name(&self) -> &'static str {
        match self {
            DeviceType::BitaxeUltra => "bitaxe-ultra",
            DeviceType::BitaxeMax => "bitaxe-max",
            DeviceType::BitaxeGamma => "bitaxe-gamma",
            DeviceType::NerdqaxePlus => "nerdqaxe",
            DeviceType::Unknown => "unknown",
        }
    }

    /// Parse CLI name to DeviceType
    pub fn from_cli_name(name: &str) -> Option<Self> {
        match name.to_lowercase().as_str() {
            "bitaxe-ultra" | "bitaxe_ultra" => Some(DeviceType::BitaxeUltra),
            "bitaxe-max" | "bitaxe_max" => Some(DeviceType::BitaxeMax),
            "bitaxe-gamma" | "bitaxe_gamma" => Some(DeviceType::BitaxeGamma),
            "nerdqaxe" | "nerdqaxe-plus" | "nerdqaxe_plus" => Some(DeviceType::NerdqaxePlus),
            "unknown" => Some(DeviceType::Unknown),
            "bitaxe" => None, // Ambiguous - let user specify which bitaxe
            _ => None,
        }
    }

    /// Get all device types for iteration
    pub fn all_types() -> Vec<Self> {
        vec![
            DeviceType::BitaxeUltra,
            DeviceType::BitaxeMax,
            DeviceType::BitaxeGamma,
            DeviceType::NerdqaxePlus,
            DeviceType::Unknown,
        ]
    }

    /// Check if this device type is a Bitaxe variant
    pub fn is_bitaxe(&self) -> bool {
        matches!(
            self,
            DeviceType::BitaxeUltra | DeviceType::BitaxeMax | DeviceType::BitaxeGamma
        )
    }

    /// Check if this device type is a NerdQaxe variant
    pub fn is_nerdqaxe(&self) -> bool {
        matches!(self, DeviceType::NerdqaxePlus)
    }
}

/// Device filter for querying devices by type or category
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DeviceFilter {
    /// Match all devices
    All,
    /// Match any Bitaxe variant
    AnyBitaxe,
    /// Match any NerdQaxe variant
    AnyNerdQaxe,
    /// Match a specific device type
    Specific(DeviceType),
}

impl DeviceFilter {
    /// Check if a device type matches this filter
    pub fn matches(&self, device_type: DeviceType) -> bool {
        match self {
            DeviceFilter::All => true,
            DeviceFilter::AnyBitaxe => device_type.is_bitaxe(),
            DeviceFilter::AnyNerdQaxe => device_type.is_nerdqaxe(),
            DeviceFilter::Specific(dt) => device_type == *dt,
        }
    }
}

impl From<DeviceType> for DeviceFilter {
    fn from(device_type: DeviceType) -> Self {
        DeviceFilter::Specific(device_type)
    }
}

impl FromStr for DeviceFilter {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        // Accept every spelling axectl prints: "bitaxe_gamma" (JSON), "Bitaxe Gamma" (tables).
        let name = s.to_lowercase().replace(['_', ' '], "-");
        match name.as_str() {
            "all" => Ok(DeviceFilter::All),
            "bitaxe" => Ok(DeviceFilter::AnyBitaxe),
            "nerdqaxe" | "nerdqaxe++" => Ok(DeviceFilter::AnyNerdQaxe),
            _ => DeviceType::from_str(&name)
                .map(DeviceFilter::Specific)
                .map_err(|_| {
                    format!(
                        "unknown device type '{s}'; use all, bitaxe, nerdqaxe, {types}",
                        types = DeviceType::VARIANTS.join(", ")
                    )
                }),
        }
    }
}

impl fmt::Display for DeviceFilter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DeviceFilter::All => write!(f, "all"),
            DeviceFilter::AnyBitaxe => write!(f, "bitaxe"),
            DeviceFilter::AnyNerdQaxe => write!(f, "nerdqaxe"),
            DeviceFilter::Specific(dt) => write!(f, "{}", dt),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub enum DeviceStatus {
    #[serde(rename = "online")]
    Online,
    #[serde(rename = "offline")]
    Offline,
    #[serde(rename = "error")]
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceStats {
    pub timestamp: DateTime<Utc>,
    pub hashrate_mhs: f64,
    pub temperature_celsius: f64,
    pub power_watts: f64,
    pub fan_speed_rpm: u32,
    pub shares_accepted: u64,
    pub shares_rejected: u64,
    pub uptime_seconds: u64,
    pub pool_url: Option<String>,
    pub wifi_rssi: Option<i32>,
    pub voltage: Option<f64>,
    pub frequency: Option<u32>,
    /// Core voltage setting in mV.
    #[serde(default)]
    pub core_voltage_mv: Option<f64>,
    /// Measured core voltage in mV.
    #[serde(default)]
    pub core_voltage_actual_mv: Option<f64>,
    #[serde(default)]
    pub pool_connected: Option<bool>,
}

impl DeviceStats {
    /// See [`health_warnings`].
    pub fn health_warnings(&self) -> Vec<String> {
        health_warnings(
            self.core_voltage_mv,
            self.core_voltage_actual_mv,
            self.pool_connected,
        )
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SwarmSummary {
    pub total_devices: usize,
    pub devices_online: usize,
    pub devices_offline: usize,
    pub total_hashrate_mhs: f64,
    pub total_power_watts: f64,
    pub average_temperature: f64,
    pub average_efficiency: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TypeSummary {
    pub device_type: DeviceType,
    pub type_name: String,
    pub total_devices: usize,
    pub devices_online: usize,
    pub devices_offline: usize,
    pub total_hashrate_mhs: f64,
    pub total_power_watts: f64,
    pub average_temperature: f64,
}

// API Response Models (matches AxeOS API)

/// Unified device info for internal use - converted from device-specific responses
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SystemInfoResponse {
    pub asic_model: String,
    pub board_version: String,
    pub firmware_version: String,
    pub mac_address: String,
    pub hostname: String,
    pub wifi_ssid: Option<String>,
    pub wifi_status: Option<String>,
    pub wifi_rssi: Option<i32>,
    pub pool_url: String,
    pub pool_port: u16,
    pub pool_user: String,
    pub frequency: u32,
    /// Input (supply) voltage in mV, as the firmware's `voltage` field reports it.
    pub voltage: f64,
    /// Fan speed in percent (firmware `fanspeed`).
    pub fanspeed: u32,
    pub temp: f64,
    pub power: f64,
    pub running_time: u64,
    /// Input (supply) voltage in mV; same value as `voltage`, named for what it is.
    #[serde(default)]
    pub input_voltage_mv: Option<f64>,
    /// Fan speed in percent; same value as `fanspeed`.
    #[serde(default)]
    pub fan_percent: Option<f64>,
    #[serde(default)]
    pub fan_rpm: Option<u32>,
    /// Core voltage setting in mV (firmware `coreVoltage`).
    #[serde(default)]
    pub core_voltage_mv: Option<f64>,
    /// Measured core voltage in mV (firmware `coreVoltageActual`).
    #[serde(default)]
    pub core_voltage_actual_mv: Option<f64>,
    #[serde(default)]
    pub pool_connected: Option<bool>,
    #[serde(default)]
    pub using_fallback_pool: Option<bool>,
    #[serde(default)]
    pub fallback_pool_url: Option<String>,
    #[serde(default)]
    pub fallback_pool_port: Option<u16>,
    #[serde(default)]
    pub fallback_pool_user: Option<String>,
    #[serde(default)]
    pub shares_accepted: Option<u64>,
    #[serde(default)]
    pub shares_rejected: Option<u64>,
    #[serde(default)]
    pub reject_percent: Option<f64>,
}

/// Unified device stats for internal use - converted from device-specific responses
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SystemStatsResponse {
    pub hashrate: f64,
    pub temp: f64,
    pub power: f64,
    pub fanspeed: u32,
    pub shares_accepted: u64,
    pub shares_rejected: u64,
    pub uptime: u64,
    pub best_difficulty: Option<String>,
    pub session_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct AsicResponse {
    #[serde(rename = "frequency")]
    pub frequency: u32,
    #[serde(rename = "voltage")]
    pub voltage: f64,
    #[serde(rename = "asic_count")]
    pub asic_count: u32,
    #[serde(rename = "small_core_count")]
    pub small_core_count: Option<u32>,
    #[serde(rename = "large_core_count")]
    pub large_core_count: Option<u32>,
}

/// Deserialize a whole number that newer firmware may send as a float (`525.0`).
pub(crate) fn de_u32_lenient<'de, D>(deserializer: D) -> Result<u32, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = f64::deserialize(deserializer)?;
    if value.is_finite() && value >= 0.0 && value <= f64::from(u32::MAX) {
        Ok(value.round() as u32)
    } else {
        Err(serde::de::Error::custom(format!(
            "expected a non-negative number, got {value}"
        )))
    }
}

/// Deserialize a flag that firmware sends as `true`/`false` or `1`/`0`; absent or other means unknown.
pub(crate) fn de_opt_flag<'de, D>(deserializer: D) -> Result<Option<bool>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(match value {
        Some(Value::Bool(b)) => Some(b),
        Some(Value::Number(n)) => n.as_f64().map(|f| f != 0.0),
        _ => None,
    })
}

/// Deserialize a value that firmware sends as a string ("13.4G") or a number (AxeOS 2.14+,
/// NerdQAxe++ v1.1 send `bestDiff` as a number).
pub(crate) fn de_opt_string_lenient<'de, D>(deserializer: D) -> Result<Option<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(match value {
        Some(Value::String(s)) => Some(s),
        Some(Value::Number(n)) => Some(n.to_string()),
        _ => None,
    })
}

/// Whether a pool is connected, from whichever field the firmware reports:
/// `isStratumConnected` (NerdQAxe++ v1.0), `stratum.pools[].connected` (NerdQAxe++ v1.1), or
/// AxeOS `poolConnectionInfo`. On AxeOS v2.15+ (which reports a `pools` array),
/// `poolConnectionInfo` holds "IPv4"/"IPv6" (plus a TLS suffix) while connected and is
/// overwritten with "Not Connected" or an error text on failure. On older AxeOS (`<= v2.14`,
/// without a `pools` array), "IPv4"/"IPv6" is never cleared after disconnect, so only explicit
/// error texts or "Not Connected" report disconnected and "IPv4"/"IPv6" stays unknown (`None`).
pub(crate) fn pool_connected_from(
    is_stratum_connected: Option<bool>,
    stratum: Option<&Value>,
    pool_connection_info: Option<&str>,
    has_pools_array: bool,
) -> Option<bool> {
    if is_stratum_connected.is_some() {
        return is_stratum_connected;
    }
    if let Some(pools) = stratum
        .and_then(|s| s.get("pools"))
        .and_then(Value::as_array)
        .filter(|pools| !pools.is_empty())
    {
        return Some(
            pools
                .iter()
                .any(|p| p.get("connected").and_then(Value::as_bool) == Some(true)),
        );
    }
    match pool_connection_info {
        Some(text) if text.starts_with("IPv4") || text.starts_with("IPv6") => {
            if has_pools_array {
                Some(true)
            } else {
                None
            }
        }
        Some(text) if !text.is_empty() => Some(false),
        _ => None,
    }
}

/// Share of rejected shares in percent, if any shares were submitted.
pub fn reject_percent(accepted: u64, rejected: u64) -> Option<f64> {
    let total = accepted + rejected;
    if total > 0 {
        Some(rejected as f64 * 100.0 / total as f64)
    } else {
        None
    }
}

/// `list` flags a device whose core voltage reads more than 5% below its setting.
pub const CORE_VOLTAGE_LOW_RATIO: f64 = 0.95;

/// Warnings that make a device stand out in `list`: core voltage well below its
/// setting (actual under 95% of set) or a disconnected pool.
pub fn health_warnings(
    core_voltage_mv: Option<f64>,
    core_voltage_actual_mv: Option<f64>,
    pool_connected: Option<bool>,
) -> Vec<String> {
    let mut warnings = Vec::new();
    if let (Some(set), Some(actual)) = (core_voltage_mv, core_voltage_actual_mv)
        && set > 0.0
        && actual < set * CORE_VOLTAGE_LOW_RATIO
    {
        warnings.push(format!("core voltage low: {actual:.0} of {set:.0} mV"));
    }
    if pool_connected == Some(false) {
        warnings.push("pool disconnected".to_string());
    }
    warnings
}

#[derive(Debug, Serialize, Deserialize)]
pub struct CommandResult {
    pub success: bool,
    pub message: String,
    pub data: Option<serde_json::Value>,
    pub timestamp: DateTime<Utc>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct WifiScanResponse {
    pub networks: Vec<WifiNetwork>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct WifiNetwork {
    pub ssid: String,
    pub rssi: i32,
    pub channel: u8,
    pub encryption: String,
}

// Helper functions for conversions

impl DeviceStats {
    pub fn from_api_responses(info: &SystemInfoResponse, stats: &SystemStatsResponse) -> Self {
        Self {
            timestamp: Utc::now(),
            hashrate_mhs: stats.hashrate,
            temperature_celsius: stats.temp,
            power_watts: stats.power,
            fan_speed_rpm: stats.fanspeed,
            shares_accepted: stats.shares_accepted,
            shares_rejected: stats.shares_rejected,
            uptime_seconds: stats.uptime,
            pool_url: Some(format!(
                "{url}:{port}",
                url = info.pool_url,
                port = info.pool_port
            )),
            wifi_rssi: info.wifi_rssi,
            voltage: Some(info.voltage),
            frequency: Some(info.frequency),
            core_voltage_mv: info.core_voltage_mv,
            core_voltage_actual_mv: info.core_voltage_actual_mv,
            pool_connected: info.pool_connected,
        }
    }
}

impl SwarmSummary {
    pub fn from_devices(devices: &[Device]) -> Self {
        let devices_online = devices
            .iter()
            .filter(|d| matches!(d.status, DeviceStatus::Online))
            .count();
        let devices_offline = devices.len() - devices_online;

        let online_with_stats: Vec<&DeviceStats> = devices
            .iter()
            .filter(|d| matches!(d.status, DeviceStatus::Online))
            .filter_map(|d| d.stats.as_ref())
            .collect();

        let total_hashrate_mhs = online_with_stats.iter().map(|s| s.hashrate_mhs).sum();
        let total_power_watts = online_with_stats.iter().map(|s| s.power_watts).sum();
        let average_temperature = if !online_with_stats.is_empty() {
            online_with_stats
                .iter()
                .map(|s| s.temperature_celsius)
                .sum::<f64>()
                / online_with_stats.len() as f64
        } else {
            0.0
        };
        let average_efficiency = if total_power_watts > 0.0 {
            total_hashrate_mhs / total_power_watts
        } else {
            0.0
        };

        Self {
            total_devices: devices.len(),
            devices_online,
            devices_offline,
            total_hashrate_mhs,
            total_power_watts,
            average_temperature,
            average_efficiency,
        }
    }
}

impl TypeSummary {
    pub fn from_devices(device_type: DeviceType, devices: &[Device]) -> Self {
        // Filter devices of this type
        let type_devices: Vec<&Device> = devices
            .iter()
            .filter(|d| d.device_type == device_type)
            .collect();

        // Get stats from online devices
        let online_with_stats: Vec<&DeviceStats> = type_devices
            .iter()
            .filter(|d| matches!(d.status, DeviceStatus::Online))
            .filter_map(|d| d.stats.as_ref())
            .collect();

        let devices_online = type_devices
            .iter()
            .filter(|d| matches!(d.status, DeviceStatus::Online))
            .count();
        let devices_offline = type_devices.len() - devices_online;

        let total_hashrate_mhs = online_with_stats.iter().map(|s| s.hashrate_mhs).sum();
        let total_power_watts = online_with_stats.iter().map(|s| s.power_watts).sum();
        let average_temperature = if !online_with_stats.is_empty() {
            online_with_stats
                .iter()
                .map(|s| s.temperature_celsius)
                .sum::<f64>()
                / online_with_stats.len() as f64
        } else {
            0.0
        };
        Self {
            device_type,
            type_name: device_type.as_str().to_string(),
            total_devices: type_devices.len(),
            devices_online,
            devices_offline,
            total_hashrate_mhs,
            total_power_watts,
            average_temperature,
        }
    }

    /// Get type summaries for all device types that have devices
    pub fn from_all_devices(devices: &[Device]) -> Vec<Self> {
        use std::collections::HashMap;

        // Group devices by type
        let mut by_type: HashMap<DeviceType, Vec<&Device>> = HashMap::new();
        for device in devices {
            by_type.entry(device.device_type).or_default().push(device);
        }

        // Create summary for each type that has devices
        by_type
            .into_iter()
            .map(|(device_type, type_devices)| {
                Self::from_devices(
                    device_type,
                    &type_devices.into_iter().cloned().collect::<Vec<_>>(),
                )
            })
            .collect()
    }
}

// Device detection and response parsing

/// Device type detected from API response
#[derive(Debug, Clone)]
pub enum DetectedDeviceType {
    Bitaxe,
    NerdQaxe,
    Unknown,
}

/// Replace the characters with which text from the network could control a terminal or reorder
/// what it shows.
pub fn clean_text(text: &str) -> String {
    text.replace(
        |c: char| {
            c.is_control()
                || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        },
        "\u{fffd}",
    )
}

fn clean_strings(value: &mut Value) {
    match value {
        Value::String(text) => *text = clean_text(text),
        Value::Array(items) => items.iter_mut().for_each(clean_strings),
        Value::Object(fields) => fields.values_mut().for_each(clean_strings),
        _ => {}
    }
}

/// Parse JSON that holds text from a device, with `clean_text` applied to every string value.
pub fn parse_untrusted_json<T: serde::de::DeserializeOwned>(json: &str) -> Result<T> {
    let mut value: Value = serde_json::from_str(json)?;
    clean_strings(&mut value);
    Ok(serde_json::from_value(value)?)
}

/// Unified device response that can handle different device types
#[derive(Debug, Clone)]
pub enum DeviceResponse {
    Bitaxe(super::bitaxe::BitaxeInfoResponse),
    NerdQaxe(super::nerdqaxe::NerdQaxeInfoResponse),
}

impl DeviceResponse {
    /// Parse a raw JSON response into the appropriate device response
    pub fn from_json(json: &str) -> Result<Self> {
        let value: Value = parse_untrusted_json(json)?;
        let device_type = detect_device_type(&value);

        match device_type {
            DetectedDeviceType::Bitaxe => {
                let response: super::bitaxe::BitaxeInfoResponse = serde_json::from_value(value)?;
                Ok(DeviceResponse::Bitaxe(response))
            }
            DetectedDeviceType::NerdQaxe => {
                let response: super::nerdqaxe::NerdQaxeInfoResponse =
                    serde_json::from_value(value)?;
                Ok(DeviceResponse::NerdQaxe(response))
            }
            DetectedDeviceType::Unknown => Err(anyhow!(
                "Unknown device type - could not identify from JSON response"
            )),
        }
    }

    /// Get the correct DeviceType for this device
    pub fn get_device_type(&self) -> DeviceType {
        match self {
            DeviceResponse::Bitaxe(bitaxe) => match bitaxe.asic_model.to_lowercase().as_str() {
                s if s.contains("bm1366") => DeviceType::BitaxeUltra,
                s if s.contains("bm1368") => DeviceType::BitaxeMax,
                s if s.contains("bm1370") => DeviceType::BitaxeGamma,
                _ => DeviceType::Unknown,
            },
            DeviceResponse::NerdQaxe(_) => DeviceType::NerdqaxePlus,
        }
    }

    /// Convert to unified SystemInfoResponse
    pub fn to_unified_info(&self) -> SystemInfoResponse {
        match self {
            DeviceResponse::Bitaxe(bitaxe) => bitaxe.to_unified_info(),
            DeviceResponse::NerdQaxe(nerdqaxe) => nerdqaxe.to_unified_info(),
        }
    }

    /// Convert to unified SystemStatsResponse
    pub fn to_unified_stats(&self) -> SystemStatsResponse {
        match self {
            DeviceResponse::Bitaxe(bitaxe) => bitaxe.to_unified_stats(),
            DeviceResponse::NerdQaxe(nerdqaxe) => nerdqaxe.to_unified_stats(),
        }
    }

    /// Get the device type
    pub fn device_type(&self) -> DetectedDeviceType {
        match self {
            DeviceResponse::Bitaxe(_) => DetectedDeviceType::Bitaxe,
            DeviceResponse::NerdQaxe(_) => DetectedDeviceType::NerdQaxe,
        }
    }
}

/// Detect device type from JSON response structure
pub fn detect_device_type(json: &Value) -> DetectedDeviceType {
    // Check for NerdQAxe first (most specific) - they have deviceModel field
    if json.get("deviceModel").is_some() {
        return DetectedDeviceType::NerdQaxe;
    }

    // Check for Bitaxe - they have ASICModel but no deviceModel
    if json.get("ASICModel").is_some() && json.get("hostname").is_some() {
        return DetectedDeviceType::Bitaxe;
    }

    DetectedDeviceType::Unknown
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_device_type_detection_bitaxe() {
        let json: serde_json::Value = serde_json::from_str(
            r#"{
            "ASICModel": "BM1368",
            "hostname": "bitaxe-test",
            "version": "2.0.0"
        }"#,
        )
        .unwrap();

        let detected = detect_device_type(&json);
        assert!(matches!(detected, DetectedDeviceType::Bitaxe));
    }

    #[test]
    fn test_device_type_detection_nerdqaxe() {
        let json: serde_json::Value = serde_json::from_str(
            r#"{
            "deviceModel": "NerdQAxe++",
            "ASICModel": "BM1368",
            "hostname": "nerdqaxe-test"
        }"#,
        )
        .unwrap();

        let detected = detect_device_type(&json);
        assert!(matches!(detected, DetectedDeviceType::NerdQaxe));
    }

    #[test]
    fn test_device_type_detection_unknown() {
        let json: serde_json::Value = serde_json::from_str(
            r#"{
            "unknown": "device",
            "someField": "value"
        }"#,
        )
        .unwrap();

        let detected = detect_device_type(&json);
        assert!(matches!(detected, DetectedDeviceType::Unknown));
    }

    #[test]
    fn test_device_response_from_bitaxe_json() -> anyhow::Result<()> {
        let bitaxe_json = r#"{
            "ASICModel": "BM1368",
            "boardVersion": "204",
            "version": "2.0.0",
            "macAddr": "AA:BB:CC:DD:EE:FF",
            "hostname": "bitaxe-test",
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
            "sharesRejected": 2
        }"#;

        let device_response = DeviceResponse::from_json(bitaxe_json)?;

        match device_response {
            DeviceResponse::Bitaxe(bitaxe) => {
                assert_eq!(bitaxe.hostname, "bitaxe-test");
                assert_eq!(bitaxe.asic_model, "BM1368");
            }
            _ => panic!("Expected Bitaxe response"),
        }

        Ok(())
    }

    #[test]
    fn test_device_response_from_nerdqaxe_json() -> anyhow::Result<()> {
        let nerdqaxe_json = r#"{
            "deviceModel": "NerdQAxe++",
            "ASICModel": "BM1368",
            "version": "1.5.2",
            "macAddr": "11:22:33:44:55:66",
            "hostname": "nerdqaxe-test",
            "stratumURL": "stratum+tcp://test.pool.com",
            "stratumPort": 4334,
            "stratumUser": "bc1qtest456",
            "frequency": 500,
            "voltage": 1250,
            "fanspeed": 80,
            "temp": 62.8,
            "power": 18.5,
            "hashRate": 512.7,
            "uptimeSeconds": 7200,
            "sharesAccepted": 225,
            "sharesRejected": 3
        }"#;

        let device_response = DeviceResponse::from_json(nerdqaxe_json)?;

        match device_response {
            DeviceResponse::NerdQaxe(nerdqaxe) => {
                assert_eq!(nerdqaxe.hostname, "nerdqaxe-test");
                assert_eq!(nerdqaxe.device_model, "NerdQAxe++");
            }
            _ => panic!("Expected NerdQaxe response"),
        }

        Ok(())
    }

    #[test]
    fn test_device_response_from_unknown_json() {
        let unknown_json = r#"{
            "unknown": "device",
            "someField": "value"
        }"#;

        let result = DeviceResponse::from_json(unknown_json);
        assert!(result.is_err());
    }

    #[test]
    fn test_device_response_to_unified_info() -> anyhow::Result<()> {
        let bitaxe_json = r#"{
            "ASICModel": "BM1368",
            "version": "2.0.0",
            "macAddr": "AA:BB:CC:DD:EE:FF",
            "hostname": "bitaxe-test",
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
            "sharesRejected": 2
        }"#;

        let device_response = DeviceResponse::from_json(bitaxe_json)?;
        let unified_info = device_response.to_unified_info();

        assert_eq!(unified_info.hostname, "bitaxe-test");
        assert_eq!(unified_info.asic_model, "BM1368");
        assert_eq!(unified_info.firmware_version, "2.0.0");
        assert_eq!(unified_info.pool_port, 4334);

        Ok(())
    }

    #[test]
    fn test_device_response_to_unified_stats() -> anyhow::Result<()> {
        let bitaxe_json = r#"{
            "ASICModel": "BM1368",
            "version": "2.0.0",
            "macAddr": "AA:BB:CC:DD:EE:FF",
            "hostname": "bitaxe-test",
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
            "sharesRejected": 2
        }"#;

        let device_response = DeviceResponse::from_json(bitaxe_json)?;
        let unified_stats = device_response.to_unified_stats();

        assert_eq!(unified_stats.hashrate, 485.2);
        assert_eq!(unified_stats.temp, 65.5);
        assert_eq!(unified_stats.power, 15.8);
        assert_eq!(unified_stats.fanspeed, 75);
        assert_eq!(unified_stats.shares_accepted, 150);

        Ok(())
    }

    #[test]
    fn test_device_stats_from_api_responses() {
        let system_info = SystemInfoResponse {
            asic_model: "BM1368".to_string(),
            board_version: "204".to_string(),
            firmware_version: "2.0.0".to_string(),
            mac_address: "AA:BB:CC:DD:EE:FF".to_string(),
            hostname: "bitaxe-test".to_string(),
            wifi_ssid: Some("TestNetwork".to_string()),
            wifi_status: Some("Connected".to_string()),
            wifi_rssi: Some(-45),
            pool_url: "stratum+tcp://test.pool.com".to_string(),
            pool_port: 4334,
            pool_user: "bc1qtest123".to_string(),
            frequency: 485,
            voltage: 1200.0,
            fanspeed: 75,
            temp: 65.5,
            power: 15.8,
            running_time: 3600,
            ..Default::default()
        };

        let system_stats = SystemStatsResponse {
            hashrate: 485.2,
            temp: 65.5,
            power: 15.8,
            fanspeed: 75,
            shares_accepted: 150,
            shares_rejected: 2,
            uptime: 3600,
            best_difficulty: Some("123.45K".to_string()),
            session_id: Some("session123".to_string()),
        };

        let device_stats = DeviceStats::from_api_responses(&system_info, &system_stats);
        assert_eq!(device_stats.hashrate_mhs, 485.2);
        assert_eq!(device_stats.temperature_celsius, 65.5);
        assert_eq!(device_stats.power_watts, 15.8);
        assert_eq!(device_stats.fan_speed_rpm, 75);
        assert_eq!(device_stats.shares_accepted, 150);
        assert_eq!(device_stats.shares_rejected, 2);
        assert_eq!(device_stats.uptime_seconds, 3600);
        assert_eq!(device_stats.wifi_rssi, Some(-45));
        assert_eq!(device_stats.voltage, Some(1200.0));
        assert_eq!(device_stats.frequency, Some(485));
        assert_eq!(
            device_stats.pool_url,
            Some("stratum+tcp://test.pool.com:4334".to_string())
        );
    }

    #[test]
    fn test_swarm_summary_calculation() {
        let mut devices = vec![
            Device {
                name: "bitaxe-1".to_string(),
                ip_address: "192.168.1.100".to_string(),
                device_type: DeviceType::BitaxeMax,
                serial_number: Some("BX001".to_string()),
                status: DeviceStatus::Online,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
            Device {
                name: "bitaxe-2".to_string(),
                ip_address: "192.168.1.101".to_string(),
                device_type: DeviceType::BitaxeMax,
                serial_number: Some("BX002".to_string()),
                status: DeviceStatus::Offline,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
        ];

        // Update first device with stats
        devices[0].stats = Some(DeviceStats {
            timestamp: chrono::Utc::now(),
            hashrate_mhs: 485.2,
            temperature_celsius: 65.5,
            power_watts: 15.8,
            fan_speed_rpm: 75,
            shares_accepted: 150,
            shares_rejected: 2,
            uptime_seconds: 3600,
            pool_url: None,
            wifi_rssi: None,
            voltage: None,
            frequency: None,
            core_voltage_mv: None,
            core_voltage_actual_mv: None,
            pool_connected: None,
        });

        let summary = SwarmSummary::from_devices(&devices);

        assert_eq!(summary.total_devices, 2);
        assert_eq!(summary.devices_online, 1);
        assert_eq!(summary.devices_offline, 1);
        assert_eq!(summary.total_hashrate_mhs, 485.2);
        assert_eq!(summary.total_power_watts, 15.8);
        assert_eq!(summary.average_temperature, 65.5);
        // Shares tracking removed, check efficiency instead
        assert!(summary.average_efficiency > 0.0);
    }

    #[test]
    fn test_health_warnings_threshold() {
        // nerdqaxe4 on 2026-12-07: 998 mV actual against 1150 mV set
        let low = health_warnings(Some(1150.0), Some(998.0), Some(true));
        assert_eq!(low, vec!["core voltage low: 998 of 1150 mV".to_string()]);
        // within 5% of the setting is normal regulation
        assert!(health_warnings(Some(1150.0), Some(1100.0), Some(true)).is_empty());
        assert_eq!(
            health_warnings(None, None, Some(false)),
            vec!["pool disconnected".to_string()]
        );
        // older firmware without these fields shows nothing
        assert!(health_warnings(None, None, None).is_empty());
    }

    #[test]
    fn test_live_field_names_parse() -> anyhow::Result<()> {
        let nerdqaxe = crate::api::fake_device::nerdqaxe_v1_0_info().to_string();
        let info = DeviceResponse::from_json(&nerdqaxe)?.to_unified_info();
        assert_eq!(info.core_voltage_mv, Some(1150.0));
        assert_eq!(info.core_voltage_actual_mv, Some(998.0));
        assert_eq!(info.input_voltage_mv, Some(12187.5));
        assert_eq!(info.fan_rpm, Some(1719));
        assert_eq!(info.pool_connected, Some(true));
        assert_eq!(info.using_fallback_pool, Some(false));
        assert_eq!(info.fallback_pool_url.as_deref(), Some(""));

        // AxeOS v2.15 reports frequency and fan percentage as floats and flags as 0/1
        let axeos = crate::api::fake_device::axeos_v2_15_info().to_string();
        let info = DeviceResponse::from_json(&axeos)?.to_unified_info();
        assert_eq!(info.frequency, 525);
        assert_eq!(info.fanspeed, 48);
        assert_eq!(info.using_fallback_pool, Some(false));
        // poolConnectionInfo "IPv4" means connected
        assert_eq!(info.pool_connected, Some(true));
        assert_eq!(
            info.fallback_pool_url.as_deref(),
            Some("backup.example.com")
        );
        let stats = DeviceResponse::from_json(&axeos)?.to_unified_stats();
        assert_eq!(stats.best_difficulty.as_deref(), Some("1234567890"));

        let mut disconnected = crate::api::fake_device::axeos_v2_15_info();
        for text in [
            "Not Connected",
            "SV2: Pool unreachable",
            "Connection failed",
        ] {
            disconnected["poolConnectionInfo"] = serde_json::json!(text);
            let info = DeviceResponse::from_json(&disconnected.to_string())?.to_unified_info();
            assert_eq!(info.pool_connected, Some(false), "{text}");
        }
        disconnected["poolConnectionInfo"] = serde_json::json!("IPv6 (TLS)");
        let info = DeviceResponse::from_json(&disconnected.to_string())?.to_unified_info();
        assert_eq!(info.pool_connected, Some(true));

        // AxeOS <= v2.14 (without a `pools` array) never clears "IPv4"/"IPv6" on disconnect,
        // so those texts must be treated as unknown while explicit error texts stay disconnected.
        let mut axeos_v2_14 = crate::api::fake_device::axeos_v2_15_info();
        if let Some(fields) = axeos_v2_14.as_object_mut() {
            fields.remove("pools");
        }
        axeos_v2_14["version"] = serde_json::json!("v2.14.0");
        for text in ["IPv4", "IPv6 (TLS)", ""] {
            axeos_v2_14["poolConnectionInfo"] = serde_json::json!(text);
            let info = DeviceResponse::from_json(&axeos_v2_14.to_string())?.to_unified_info();
            assert_eq!(info.pool_connected, None, "v2.14 {text}");
        }
        for text in ["Not Connected", "Connection failed"] {
            axeos_v2_14["poolConnectionInfo"] = serde_json::json!(text);
            let info = DeviceResponse::from_json(&axeos_v2_14.to_string())?.to_unified_info();
            assert_eq!(info.pool_connected, Some(false), "v2.14 {text}");
        }
        for bad_pools in [
            serde_json::Value::Null,
            serde_json::json!({}),
            serde_json::json!("pools"),
        ] {
            axeos_v2_14["pools"] = bad_pools.clone();
            axeos_v2_14["poolConnectionInfo"] = serde_json::json!("IPv4");
            let info = DeviceResponse::from_json(&axeos_v2_14.to_string())?.to_unified_info();
            assert_eq!(
                info.pool_connected, None,
                "non-array pools ({bad_pools}) fails closed"
            );
        }

        // NerdQAxe++ v1.1 reports pool state per pool under "stratum"
        let mut v1_1 = crate::api::fake_device::nerdqaxe_v1_0_info();
        if let Some(fields) = v1_1.as_object_mut() {
            fields.remove("isStratumConnected");
        }
        v1_1["bestDiff"] = serde_json::json!(13400000000u64);
        v1_1["stratum"] =
            serde_json::json!({"pools": [{"connected": false}, {"connected": false}]});
        let info = DeviceResponse::from_json(&v1_1.to_string())?.to_unified_info();
        assert_eq!(info.pool_connected, Some(false));
        Ok(())
    }

    #[test]
    fn test_device_type_cli_names() {
        assert_eq!(DeviceType::BitaxeUltra.cli_name(), "bitaxe-ultra");
        assert_eq!(DeviceType::BitaxeMax.cli_name(), "bitaxe-max");
        assert_eq!(DeviceType::BitaxeGamma.cli_name(), "bitaxe-gamma");
        assert_eq!(DeviceType::NerdqaxePlus.cli_name(), "nerdqaxe");
        assert_eq!(DeviceType::Unknown.cli_name(), "unknown");
    }

    #[test]
    fn test_device_type_from_cli_name() {
        assert_eq!(
            DeviceType::from_cli_name("bitaxe-ultra"),
            Some(DeviceType::BitaxeUltra)
        );
        assert_eq!(
            DeviceType::from_cli_name("bitaxe_ultra"),
            Some(DeviceType::BitaxeUltra)
        );
        assert_eq!(
            DeviceType::from_cli_name("nerdqaxe"),
            Some(DeviceType::NerdqaxePlus)
        );
        assert_eq!(
            DeviceType::from_cli_name("nerdqaxe-plus"),
            Some(DeviceType::NerdqaxePlus)
        );
        assert_eq!(DeviceType::from_cli_name("bitaxe"), None); // Ambiguous
        assert_eq!(DeviceType::from_cli_name("invalid"), None);
    }

    #[test]
    fn test_device_filter_parses_every_printed_type_name() -> Result<()> {
        for device_type in DeviceType::all_types() {
            let json_name = serde_json::to_value(device_type)?;
            for name in [
                json_name.as_str().unwrap_or_default(),
                device_type.as_str(),
                device_type.cli_name(),
                &device_type.to_string(),
            ] {
                let filter = DeviceFilter::from_str(name).map_err(anyhow::Error::msg)?;
                for other in DeviceType::all_types() {
                    assert_eq!(filter.matches(other), other == device_type, "{name}");
                }
            }
        }
        for name in ["", "gamma", "bitaxe-gama", "bitaxe-gamma,nerdqaxe"] {
            assert!(DeviceFilter::from_str(name).is_err(), "'{name}'");
        }
        Ok(())
    }

    #[test]
    fn test_device_filter_matching() {
        let bitaxe_ultra = DeviceType::BitaxeUltra;
        let nerdqaxe = DeviceType::NerdqaxePlus;

        // Test All filter
        assert!(DeviceFilter::All.matches(bitaxe_ultra));
        assert!(DeviceFilter::All.matches(nerdqaxe));

        // Test AnyBitaxe filter
        assert!(DeviceFilter::AnyBitaxe.matches(bitaxe_ultra));
        assert!(!DeviceFilter::AnyBitaxe.matches(nerdqaxe));

        // Test AnyNerdQaxe filter
        assert!(!DeviceFilter::AnyNerdQaxe.matches(bitaxe_ultra));
        assert!(DeviceFilter::AnyNerdQaxe.matches(nerdqaxe));

        // Test Specific filter
        assert!(DeviceFilter::Specific(DeviceType::BitaxeUltra).matches(bitaxe_ultra));
        assert!(!DeviceFilter::Specific(DeviceType::BitaxeUltra).matches(nerdqaxe));
    }

    #[test]
    fn test_type_summary_calculation() {
        let mut devices = [
            Device {
                name: "bitaxe-1".to_string(),
                ip_address: "192.168.1.100".to_string(),
                device_type: DeviceType::BitaxeMax,
                serial_number: Some("BX001".to_string()),
                status: DeviceStatus::Online,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
            Device {
                name: "bitaxe-2".to_string(),
                ip_address: "192.168.1.101".to_string(),
                device_type: DeviceType::BitaxeMax,
                serial_number: Some("BX002".to_string()),
                status: DeviceStatus::Offline,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
            Device {
                name: "nerdqaxe-1".to_string(),
                ip_address: "192.168.1.102".to_string(),
                device_type: DeviceType::NerdqaxePlus,
                serial_number: Some("NQ001".to_string()),
                status: DeviceStatus::Online,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
        ];

        // Add stats to first and third devices
        devices[0].stats = Some(DeviceStats {
            timestamp: chrono::Utc::now(),
            hashrate_mhs: 485.2,
            temperature_celsius: 65.5,
            power_watts: 15.8,
            fan_speed_rpm: 75,
            shares_accepted: 150,
            shares_rejected: 2,
            uptime_seconds: 3600,
            pool_url: None,
            wifi_rssi: None,
            voltage: None,
            frequency: None,
            core_voltage_mv: None,
            core_voltage_actual_mv: None,
            pool_connected: None,
        });

        devices[2].stats = Some(DeviceStats {
            timestamp: chrono::Utc::now(),
            hashrate_mhs: 512.7,
            temperature_celsius: 62.8,
            power_watts: 18.5,
            fan_speed_rpm: 80,
            shares_accepted: 225,
            shares_rejected: 3,
            uptime_seconds: 7200,
            pool_url: None,
            wifi_rssi: None,
            voltage: None,
            frequency: None,
            core_voltage_mv: None,
            core_voltage_actual_mv: None,
            pool_connected: None,
        });

        // Filter and create summary for BitaxeMax devices
        let bitaxe_devices: Vec<&Device> = devices
            .iter()
            .filter(|d| d.device_type == DeviceType::BitaxeMax)
            .collect();

        let bitaxe_summary = TypeSummary::from_devices(
            DeviceType::BitaxeMax,
            &bitaxe_devices
                .iter()
                .map(|d| (*d).clone())
                .collect::<Vec<_>>(),
        );

        assert_eq!(bitaxe_summary.device_type, DeviceType::BitaxeMax);
        assert_eq!(bitaxe_summary.type_name, "Bitaxe Max");
        assert_eq!(bitaxe_summary.total_devices, 2);
        assert_eq!(bitaxe_summary.devices_online, 1);
        assert_eq!(bitaxe_summary.devices_offline, 1);
        assert_eq!(bitaxe_summary.total_hashrate_mhs, 485.2);
        assert_eq!(bitaxe_summary.total_power_watts, 15.8);
        assert_eq!(bitaxe_summary.average_temperature, 65.5);
        // Shares tracking removed from summaries

        // Filter and create summary for NerdqaxePlus devices
        let nerdqaxe_devices: Vec<&Device> = devices
            .iter()
            .filter(|d| d.device_type == DeviceType::NerdqaxePlus)
            .collect();

        let nerdqaxe_summary = TypeSummary::from_devices(
            DeviceType::NerdqaxePlus,
            &nerdqaxe_devices
                .iter()
                .map(|d| (*d).clone())
                .collect::<Vec<_>>(),
        );

        assert_eq!(nerdqaxe_summary.device_type, DeviceType::NerdqaxePlus);
        assert_eq!(nerdqaxe_summary.type_name, "NerdQaxe++");
        assert_eq!(nerdqaxe_summary.total_devices, 1);
        assert_eq!(nerdqaxe_summary.devices_online, 1);
        assert_eq!(nerdqaxe_summary.devices_offline, 0);
        assert_eq!(nerdqaxe_summary.total_hashrate_mhs, 512.7);
        assert_eq!(nerdqaxe_summary.total_power_watts, 18.5);
        assert_eq!(nerdqaxe_summary.average_temperature, 62.8);
        // Shares tracking removed from summaries
    }

    #[test]
    fn test_type_summary_from_all_devices() {
        let devices = vec![
            Device {
                name: "bitaxe-1".to_string(),
                ip_address: "192.168.1.100".to_string(),
                device_type: DeviceType::BitaxeMax,
                serial_number: Some("BX001".to_string()),
                status: DeviceStatus::Online,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
            Device {
                name: "nerdqaxe-1".to_string(),
                ip_address: "192.168.1.101".to_string(),
                device_type: DeviceType::NerdqaxePlus,
                serial_number: Some("NQ001".to_string()),
                status: DeviceStatus::Online,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            },
        ];

        let summaries = TypeSummary::from_all_devices(&devices);

        // Should only include types that have devices
        assert_eq!(summaries.len(), 2);
        assert!(
            summaries
                .iter()
                .any(|s| s.device_type == DeviceType::BitaxeMax)
        );
        assert!(
            summaries
                .iter()
                .any(|s| s.device_type == DeviceType::NerdqaxePlus)
        );
        assert!(
            !summaries
                .iter()
                .any(|s| s.device_type == DeviceType::BitaxeUltra)
        );
    }
}
