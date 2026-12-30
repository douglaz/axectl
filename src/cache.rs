use anyhow::{Context, Result, bail, ensure};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::ErrorKind;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use uuid::Uuid;

use crate::api::{Device, DeviceFilter, DeviceStats, DeviceStatus, DeviceType};

const CACHE_FILE: &str = "devices.json";
const LOCK_FILE: &str = "devices.json.lock";
const CACHE_VERSION: u32 = 2;

/// Get the default cache directory for axectl
///
/// Returns ~/.cache/axectl/devices on Unix-like systems
/// Returns %LOCALAPPDATA%\axectl\devices on Windows
pub fn get_default_cache_dir() -> Result<PathBuf> {
    let cache_dir = if cfg!(target_os = "windows") {
        // Windows: Use %LOCALAPPDATA%\axectl
        PathBuf::from(
            std::env::var("LOCALAPPDATA").context("LOCALAPPDATA environment variable not set")?,
        )
        .join("axectl")
    } else if let Some(cache_dir) = dirs::cache_dir() {
        // Unix-like: Use ~/.cache/axectl (XDG base directory)
        cache_dir.join("axectl")
    } else {
        // Fallback to ~/.axectl
        dirs::home_dir()
            .context("Could not determine home directory")?
            .join(".axectl")
    };

    Ok(cache_dir.join("devices"))
}

/// Get the cache directory, using the provided path or falling back to default
pub fn get_cache_dir(cache_dir: Option<&Path>) -> Result<std::borrow::Cow<'_, Path>> {
    match cache_dir {
        Some(path) => Ok(std::borrow::Cow::Borrowed(path)),
        None => {
            let default_dir = get_default_cache_dir()?;
            // Ensure the directory exists
            std::fs::create_dir_all(&default_dir).with_context(|| {
                format!(
                    "Failed to create cache directory: {}",
                    default_dir.display()
                )
            })?;
            Ok(std::borrow::Cow::Owned(default_dir))
        }
    }
}

/// Enhanced cached device
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CachedDevice {
    /// Device with optional embedded stats
    pub device: Device,
    /// Recent statistics history (last 10 entries)
    pub stats_history: Vec<DeviceStats>,
    /// Last time device was probed (even if failed)
    pub last_probed: DateTime<Utc>,
}

/// Normalize a device serial number / MAC address. Blank, control-only, replacement-char,
/// or non-alphanumeric strings are treated as unknown so separate miners never collide.
pub(crate) fn normalize_serial(raw: &str) -> Option<&str> {
    let serial = raw.trim();
    if serial.is_empty()
        || serial.contains('\u{fffd}')
        || crate::api::clean_text(serial) != serial
        || !serial.chars().any(|c| c.is_ascii_alphanumeric())
    {
        return None;
    }
    Some(serial)
}

/// The serial number of a device without surrounding whitespace. A blank one is unknown.
pub(crate) fn known_serial(device: &Device) -> Option<&str> {
    device.serial_number.as_deref().and_then(normalize_serial)
}

/// Whether both devices report the same serial number. An unknown one is equal to nothing.
pub(crate) fn same_serial(a: &Device, b: &Device) -> bool {
    known_serial(a).is_some_and(|serial| {
        known_serial(b).is_some_and(|other| serial.eq_ignore_ascii_case(other))
    })
}

/// Device cache file structure
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceCache {
    pub version: u32,
    pub last_updated: DateTime<Utc>,
    pub devices: HashMap<String, CachedDevice>,
}

impl DeviceCache {
    /// Create a new empty cache
    pub fn new() -> Self {
        Self {
            version: CACHE_VERSION,
            last_updated: Utc::now(),
            devices: HashMap::new(),
        }
    }

    /// Load cache from directory
    ///
    /// No file is an empty cache. A file that cannot be read, or has another version, is an error,
    /// so that nobody takes it for an empty list and saves over it.
    pub fn load(cache_dir: &Path) -> Result<Self> {
        let cache_file = cache_dir.join(CACHE_FILE);

        let content = match fs::read_to_string(&cache_file) {
            Ok(content) => content,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Self::new()),
            Err(e) => {
                return Err(e).with_context(|| {
                    format!(
                        "Failed to read cache file: {path}",
                        path = cache_file.display()
                    )
                });
            }
        };

        // An older axectl saved names as the devices sent them.
        let cache: DeviceCache = crate::api::parse_untrusted_json(&content).with_context(|| {
            format!(
                "Failed to parse cache file: {path}",
                path = cache_file.display()
            )
        })?;

        ensure!(
            cache.version == CACHE_VERSION,
            "Unsupported version {version} of cache file {path}. The file is left as it is; \
             move it away to start with an empty device list",
            version = cache.version,
            path = cache_file.display()
        );

        Ok(cache)
    }

    /// Load the cache file, change it and save it, as one step under a lock that every axectl
    /// process takes. Returns what was saved. If the file cannot be loaded, it is left as it is.
    pub fn update(cache_dir: &Path, change: impl FnOnce(&mut Self)) -> Result<Self> {
        fs::create_dir_all(cache_dir).with_context(|| {
            format!(
                "Failed to create cache directory: {path}",
                path = cache_dir.display()
            )
        })?;

        // A file of its own, because each save puts a new file in the place of the cache file.
        let lock_path = cache_dir.join(LOCK_FILE);
        let lock_context = || format!("Failed to lock {path}", path = lock_path.display());
        let lock = File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(&lock_path)
            .with_context(lock_context)?;
        lock.lock().with_context(lock_context)?;

        let mut cache = Self::load(cache_dir)?;
        change(&mut cache);
        cache.replace_file(cache_dir)?;
        Ok(cache)
        // The lock is released here, when `lock` is closed.
    }

    /// Write a new file and rename it to the cache file, so readers always find a complete one.
    fn replace_file(&self, cache_dir: &Path) -> Result<()> {
        let content = serde_json::to_string_pretty(self).context("Failed to serialize cache")?;
        let cache_file = cache_dir.join(CACHE_FILE);
        let temp_file = cache_dir.join(format!(".{CACHE_FILE}.{id}.tmp", id = Uuid::new_v4()));

        let written =
            fs::write(&temp_file, content).and_then(|()| fs::rename(&temp_file, &cache_file));
        if written.is_err()
            && let Err(e) = fs::remove_file(&temp_file)
        {
            tracing::debug!("Failed to remove temporary cache file: {e}");
        }
        written.with_context(|| {
            format!(
                "Failed to write cache file: {path}",
                path = cache_file.display()
            )
        })
    }

    /// Replace the saved cache with this one, unless the saved one cannot be loaded.
    ///
    /// This drops what other processes saved in between; use `update` to change devices.
    pub fn save(&self, cache_dir: &Path) -> Result<()> {
        Self::update(cache_dir, |cache| *cache = self.clone())?;
        Ok(())
    }

    /// Add or update a device in the cache
    pub fn add_device(&mut self, device: Device) {
        let cached = CachedDevice {
            device,
            stats_history: Vec::new(),
            last_probed: Utc::now(),
        };
        self.devices
            .insert(cached.device.ip_address.clone(), cached);
        self.last_updated = Utc::now();
    }

    /// Store a device that was just found
    ///
    /// It replaces the entry at its address, and any entry of the same miner at an older address.
    pub fn update_device(&mut self, mut device: Device) {
        self.devices
            .retain(|ip, cached| *ip == device.ip_address || !same_serial(&cached.device, &device));

        if let Some(cached) = self.devices.get_mut(&device.ip_address) {
            // Preserve discovered_at time
            device.discovered_at = cached.device.discovered_at;
            // A device whose info could not be read is still the one known at this address.
            if device.device_type == DeviceType::Unknown {
                device.device_type = cached.device.device_type;
            }
            if known_serial(&device).is_none() {
                device.serial_number = cached.device.serial_number.take();
            }
            cached.device = device;
            cached.last_probed = Utc::now();
        } else {
            self.add_device(device);
        }
        self.last_updated = Utc::now();
    }

    /// Record a poll of a device: its statistics, or `None` if it did not answer
    pub fn record_poll(&mut self, ip_address: &str, stats: Option<&DeviceStats>) {
        match stats {
            Some(stats) => self.update_device_stats(ip_address, stats.clone()),
            None => self.mark_device_probed(ip_address, false),
        }
    }

    /// Update device stats
    pub fn update_device_stats(&mut self, device_id: &str, stats: DeviceStats) {
        if let Some(cached) = self.devices.get_mut(device_id) {
            // Update embedded stats in device
            cached.device.stats = Some(stats.clone());
            cached.device.status = DeviceStatus::Online;
            cached.device.last_seen = Utc::now();

            // Add to history (keep last 10 entries)
            cached.stats_history.push(stats);
            if cached.stats_history.len() > 10 {
                cached.stats_history.remove(0);
            }

            cached.last_probed = Utc::now();
        }
        self.last_updated = Utc::now();
    }

    /// Mark device as probed (even if failed)
    pub fn mark_device_probed(&mut self, ip_address: &str, success: bool) {
        if let Some(cached) = self.devices.get_mut(ip_address) {
            cached.last_probed = Utc::now();
            if success {
                cached.device.status = DeviceStatus::Online;
                cached.device.last_seen = Utc::now();
            } else {
                cached.device.status = DeviceStatus::Offline;
            }
        }
        self.last_updated = Utc::now();
    }

    /// Remove stale devices (not seen in specified duration)
    pub fn prune(&mut self, max_age: Duration) {
        let cutoff = Utc::now() - max_age;
        self.devices
            .retain(|_, cached| cached.device.last_seen > cutoff);
        self.last_updated = Utc::now();
    }

    /// Alias for prune (for backward compatibility)
    pub fn prune_old(&mut self, max_age: Duration) {
        self.prune(max_age);
    }

    /// Get a device by IP address
    pub fn get_device(&self, ip_address: &str) -> Option<&CachedDevice> {
        self.devices.get(ip_address)
    }

    /// Find device by name or IP
    ///
    /// An address matches addresses only, never a device that has it as its name. A name that
    /// several devices share is an error, because it does not say which one is meant.
    pub fn find_device(&self, identifier: &str) -> Result<Option<Device>> {
        if identifier.parse::<IpAddr>().is_ok() || identifier.parse::<SocketAddr>().is_ok() {
            return Ok(self.get_device(identifier).map(|c| c.device.clone()));
        }

        let mut matches: Vec<&Device> = self
            .devices
            .values()
            .map(|cached| &cached.device)
            .filter(|device| device.name == identifier)
            .collect();
        if matches.len() > 1 {
            matches.sort_by(|a, b| a.ip_address.cmp(&b.ip_address));
            let addresses: Vec<&str> = matches.iter().map(|d| d.ip_address.as_str()).collect();
            bail!(
                "{count} devices are named '{identifier}', nothing was sent. Use an address: {addresses}",
                count = matches.len(),
                addresses = addresses.join(", ")
            );
        }
        Ok(matches.first().map(|device| (*device).clone()))
    }

    /// Get all devices
    pub fn get_all_devices(&self) -> Vec<Device> {
        self.devices
            .values()
            .map(|cached| cached.device.clone())
            .collect()
    }

    /// Get devices by status
    pub fn get_devices_by_status(&self, status: DeviceStatus) -> Vec<Device> {
        self.devices
            .values()
            .filter(|cached| cached.device.status == status)
            .map(|cached| cached.device.clone())
            .collect()
    }

    /// Get devices by type filter
    pub fn get_devices_by_filter(&self, filter: DeviceFilter) -> Vec<Device> {
        self.devices
            .values()
            .filter(|cached| filter.matches(cached.device.device_type))
            .map(|cached| cached.device.clone())
            .collect()
    }

    /// Get online devices by type filter
    pub fn get_online_devices_by_filter(&self, filter: DeviceFilter) -> Vec<Device> {
        self.devices
            .values()
            .filter(|cached| {
                cached.device.status == DeviceStatus::Online
                    && filter.matches(cached.device.device_type)
            })
            .map(|cached| cached.device.clone())
            .collect()
    }

    /// Check if cache is empty
    pub fn is_empty(&self) -> bool {
        self.devices.is_empty()
    }

    /// Get number of devices in cache
    pub fn device_count(&self) -> usize {
        self.devices.len()
    }

    /// Get all known IP addresses
    pub fn get_known_ips(&self) -> Vec<String> {
        self.devices.keys().cloned().collect()
    }

    /// Get cache age in seconds
    pub fn age_seconds(&self) -> i64 {
        (Utc::now() - self.last_updated).num_seconds()
    }

    /// Get IP addresses that need refresh (older than specified duration)
    pub fn get_stale_addresses(&self, max_age: Duration) -> Vec<String> {
        let cutoff = Utc::now() - max_age;
        self.devices
            .iter()
            .filter(|(_, cached)| cached.last_probed < cutoff)
            .map(|(ip, _)| ip.clone())
            .collect()
    }

    /// Get type summaries for all device types with statistics
    pub fn get_type_summaries(&self) -> Vec<crate::api::TypeSummary> {
        // Get all devices with stats
        let devices_with_stats: Vec<Device> = self
            .devices
            .values()
            .map(|cached| cached.device.clone())
            .filter(|device| device.stats.is_some())
            .collect();

        crate::api::TypeSummary::from_all_devices(&devices_with_stats)
    }

    /// Clear all cached data
    pub fn clear(&mut self) {
        self.devices.clear();
        self.last_updated = Utc::now();
    }
}

impl Default for DeviceCache {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::DeviceType;
    use tempfile::TempDir;

    #[test]
    fn test_empty_cache() {
        let cache = DeviceCache::new();
        assert_eq!(cache.version, 2);
        assert!(cache.is_empty());
        assert_eq!(cache.get_all_devices().len(), 0);
    }

    #[test]
    fn test_cache_save_load() -> Result<()> {
        let temp_dir = TempDir::new()?;
        let mut cache = DeviceCache::new();

        // Add a device
        let device = Device {
            name: "Test Device".to_string(),
            ip_address: "192.168.1.100".to_string(),
            device_type: DeviceType::BitaxeUltra,
            serial_number: Some("ABC123".to_string()),
            status: DeviceStatus::Online,
            discovered_at: Utc::now(),
            last_seen: Utc::now(),
            stats: None,
        };
        cache.add_device(device.clone());

        // Save cache
        cache.save(temp_dir.path())?;

        // Load cache
        let loaded_cache = DeviceCache::load(temp_dir.path())?;
        assert_eq!(loaded_cache.version, 2);
        assert_eq!(loaded_cache.devices.len(), 1);
        assert!(loaded_cache.get_device("192.168.1.100").is_some());

        Ok(())
    }

    #[test]
    fn test_cache_load_nonexistent() -> Result<()> {
        let temp_dir = TempDir::new()?;
        let cache = DeviceCache::load(temp_dir.path())?;
        assert!(cache.is_empty());
        Ok(())
    }

    #[test]
    fn test_cache_prune() {
        let mut cache = DeviceCache::new();

        // Add devices with different last_seen times
        let old_device = Device {
            name: "Old Device".to_string(),
            ip_address: "192.168.1.100".to_string(),
            device_type: DeviceType::BitaxeUltra,
            serial_number: Some("OLD123".to_string()),
            status: DeviceStatus::Online,
            discovered_at: Utc::now() - Duration::days(10),
            last_seen: Utc::now() - Duration::days(10),
            stats: None,
        };

        let new_device = Device {
            name: "New Device".to_string(),
            ip_address: "192.168.1.101".to_string(),
            device_type: DeviceType::BitaxeMax,
            serial_number: Some("NEW123".to_string()),
            status: DeviceStatus::Online,
            discovered_at: Utc::now(),
            last_seen: Utc::now(),
            stats: None,
        };

        cache.add_device(old_device);
        // Manually set the last_seen to be old
        if let Some(cached) = cache.devices.get_mut("192.168.1.100") {
            cached.device.last_seen = Utc::now() - Duration::days(10);
        }
        cache.add_device(new_device);

        assert_eq!(cache.devices.len(), 2);

        // Prune devices older than 7 days
        cache.prune(Duration::days(7));
        assert_eq!(cache.devices.len(), 1);
        assert!(cache.get_device("192.168.1.101").is_some());
        assert!(cache.get_device("192.168.1.100").is_none());
    }

    fn found(name: &str, ip_address: &str, serial_number: Option<&str>) -> Device {
        Device {
            name: name.to_string(),
            ip_address: ip_address.to_string(),
            device_type: DeviceType::BitaxeGamma,
            serial_number: serial_number.map(str::to_string),
            status: DeviceStatus::Online,
            discovered_at: Utc::now(),
            last_seen: Utc::now(),
            stats: None,
        }
    }

    #[test]
    fn test_moved_miner_replaces_only_its_own_old_entry() {
        let mut cache = DeviceCache::new();
        cache.update_device(found("moved", "10.0.0.1", Some("AA")));
        cache.update_device(found("other", "10.0.0.2", Some("BB")));
        cache.update_device(found("unread", "10.0.0.3", None));
        cache.update_device(found("blank", "10.0.0.4", Some("")));

        cache.update_device(found("moved", "10.0.0.5", Some("AA")));
        // Unknown serial numbers are not equal to each other.
        cache.update_device(found("unread too", "10.0.0.6", None));
        cache.update_device(found("blank too", "10.0.0.7", Some("")));

        let mut ips = cache.get_known_ips();
        ips.sort();
        assert_eq!(
            ips,
            ["2", "3", "4", "5", "6", "7"].map(|n| format!("10.0.0.{n}"))
        );
    }

    #[test]
    fn test_whitespace_is_not_a_serial_number() -> Result<()> {
        let mut cache = DeviceCache::new();
        cache.update_device(found("first", "10.0.0.1", Some("   ")));
        cache.update_device(found("second", "10.0.0.2", Some("   ")));
        cache.update_device(found("third", "10.0.0.3", Some("\t")));
        cache.update_device(found("fourth", "10.0.0.4", Some("\t")));
        assert_eq!(cache.device_count(), 4);

        // Whitespace around a serial number does not make it another one.
        cache.update_device(found("first", "10.0.0.1", Some("AA")));
        cache.update_device(found("first", "10.0.0.5", Some(" AA\n")));
        assert!(cache.get_device("10.0.0.1").is_none());

        // A blank one does not replace the known one.
        cache.update_device(found("second", "10.0.0.2", Some("BB")));
        cache.update_device(found("second", "10.0.0.2", Some("   ")));
        let cached = cache.get_device("10.0.0.2").context("still cached")?;
        assert_eq!(cached.device.serial_number.as_deref(), Some("BB"));
        Ok(())
    }

    #[test]
    fn test_unread_info_keeps_the_known_type_and_serial_number() -> Result<()> {
        let mut cache = DeviceCache::new();
        cache.update_device(found("miner", "10.0.0.1", Some("AA")));

        let mut unread = found("miner.local.", "10.0.0.1", None);
        unread.device_type = DeviceType::Unknown;
        cache.update_device(unread);
        let cached = cache.get_device("10.0.0.1").context("still cached")?;
        assert_eq!(cached.device.device_type, DeviceType::BitaxeGamma);
        assert_eq!(cached.device.serial_number.as_deref(), Some("AA"));

        // Another board that says what it is does replace it.
        let mut other = found("other", "10.0.0.1", Some("BB"));
        other.device_type = DeviceType::NerdqaxePlus;
        cache.update_device(other);
        let cached = cache.get_device("10.0.0.1").context("still cached")?;
        assert_eq!(cached.device.device_type, DeviceType::NerdqaxePlus);
        assert_eq!(cached.device.serial_number.as_deref(), Some("BB"));
        Ok(())
    }

    #[test]
    fn test_unusable_file_is_an_error_and_is_not_overwritten() -> Result<()> {
        let version_3 = r#"{"version": 3, "last_updated": "2026-01-01T00:00:00Z", "devices": {}}"#;
        for content in ["", r#"{"version": 2, "dev"#, version_3] {
            let dir = TempDir::new()?;
            let file = dir.path().join("devices.json");
            fs::write(&file, content)?;

            assert!(DeviceCache::load(dir.path()).is_err(), "{content}");
            assert!(DeviceCache::new().save(dir.path()).is_err(), "{content}");
            assert_eq!(fs::read_to_string(&file)?, content);
        }
        Ok(())
    }

    #[test]
    fn test_save_does_not_disturb_a_reader() -> Result<()> {
        use std::io::Read;

        let dir = TempDir::new()?;
        let mut cache = DeviceCache::new();
        cache.add_device(found("miner", "10.0.0.1", None));
        cache.save(dir.path())?;
        let before = fs::read_to_string(dir.path().join("devices.json"))?;

        let mut reader = fs::File::open(dir.path().join("devices.json"))?;
        DeviceCache::new().save(dir.path())?;
        let mut read = String::new();
        reader.read_to_string(&mut read)?;
        assert_eq!(read, before);
        assert!(DeviceCache::load(dir.path())?.is_empty());

        // No temporary file is left behind.
        let mut names = Vec::new();
        for entry in fs::read_dir(dir.path())? {
            names.push(entry?.file_name());
        }
        names.sort();
        assert_eq!(names, ["devices.json", "devices.json.lock"]);
        Ok(())
    }

    #[test]
    fn test_save_waits_for_the_lock_of_another_process() -> Result<()> {
        use std::sync::mpsc;
        use std::time::Duration;

        let dir = TempDir::new()?;
        let lock = fs::File::create(dir.path().join("devices.json.lock"))?;
        lock.lock()?;

        let (tx, rx) = mpsc::channel();
        let path = dir.path().to_path_buf();
        std::thread::spawn(move || tx.send(DeviceCache::new().save(&path)));
        assert!(rx.recv_timeout(Duration::from_millis(300)).is_err());
        assert!(!dir.path().join("devices.json").exists());

        lock.unlock()?;
        rx.recv_timeout(Duration::from_secs(10))??;
        assert!(dir.path().join("devices.json").exists());
        Ok(())
    }

    #[test]
    fn test_sanitized_whitespace_serial_from_json_does_not_collapse_devices() {
        let json = r#"{
            "ASICModel": "BM1370", "boardVersion": "601", "version": "2.0.0",
            "macAddr": "\t\n", "hostname": "m", "ssid": "x",
            "wifiStatus": "Connected", "wifiRSSI": -45, "stratumURL": "pool.example.com",
            "stratumPort": 3333, "stratumUser": "user", "frequency": 525, "voltage": 1200,
            "fanspeed": 75, "temp": 55.0, "power": 15.8, "hashRate": 485.2, "uptimeSeconds": 3600,
            "sharesAccepted": 150, "sharesRejected": 2, "bestDiff": "1K"
        }"#;
        let info = crate::api::DeviceResponse::from_json(json)
            .unwrap()
            .to_unified_info();
        let mut cache = DeviceCache::new();
        for (name, ip) in [("a", "192.168.1.10"), ("b", "192.168.1.11")] {
            cache.update_device(Device {
                name: name.to_string(),
                ip_address: ip.to_string(),
                device_type: DeviceType::BitaxeGamma,
                serial_number: Some(info.mac_address.clone()),
                status: DeviceStatus::Online,
                discovered_at: Utc::now(),
                last_seen: Utc::now(),
                stats: None,
            });
        }
        assert_eq!(cache.device_count(), 2);
    }

    #[test]
    fn test_failed_probe_marks_offline_and_stats_restore_online() {
        let mut cache = DeviceCache::new();
        let device = Device {
            name: "miner1".to_string(),
            ip_address: "192.168.1.50".to_string(),
            device_type: DeviceType::BitaxeGamma,
            serial_number: Some("AA:BB:CC:DD:EE:50".to_string()),
            status: DeviceStatus::Online,
            discovered_at: Utc::now(),
            last_seen: Utc::now(),
            stats: None,
        };
        cache.add_device(device);
        assert_eq!(cache.get_devices_by_status(DeviceStatus::Online).len(), 1);

        cache.mark_device_probed("192.168.1.50", false);
        assert_eq!(cache.get_devices_by_status(DeviceStatus::Online).len(), 0);
        assert_eq!(
            cache.get_device("192.168.1.50").unwrap().device.status,
            DeviceStatus::Offline
        );

        let stats = crate::api::DeviceStats {
            timestamp: Utc::now(),
            hashrate_mhs: 1000.0,
            temperature_celsius: 55.0,
            power_watts: 15.0,
            fan_speed_rpm: 50,
            shares_accepted: 10,
            shares_rejected: 0,
            uptime_seconds: 100,
            pool_url: None,
            wifi_rssi: None,
            voltage: None,
            frequency: None,
            core_voltage_mv: None,
            core_voltage_actual_mv: None,
            pool_connected: Some(true),
        };
        cache.update_device_stats("192.168.1.50", stats);
        assert_eq!(cache.get_devices_by_status(DeviceStatus::Online).len(), 1);
        assert_eq!(
            cache.get_device("192.168.1.50").unwrap().device.status,
            DeviceStatus::Online
        );
    }
}
