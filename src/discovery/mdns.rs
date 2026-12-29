use anyhow::{Context, Result};
use mdns_sd::{ServiceDaemon, ServiceEvent};
use std::collections::HashMap;
use std::net::IpAddr;
use std::time::Duration;
use tokio::sync::Mutex;
use tokio::time::timeout;

use crate::api::{AxeOsClient, Device, DeviceStatus, DeviceType, clean_text};
use crate::discovery::network::is_local_ip;

/// The one mDNS daemon of this process. A daemon is a thread with sockets of its own that dropping
/// the handle does not stop, so discoveries share it and take turns.
static DAEMON: Mutex<Option<ServiceDaemon>> = Mutex::const_new(None);

/// Send a command to the daemon, and try again for about 130 ms while its command queue is full.
/// This blocks the thread, because a search also has to be stopped when it is dropped.
fn retry_while_full<T>(mut send: impl FnMut() -> mdns_sd::Result<T>) -> mdns_sd::Result<T> {
    for delay_ms in [1, 2, 4, 8, 16, 32, 64] {
        match send() {
            Err(mdns_sd::Error::Again) => std::thread::sleep(Duration::from_millis(delay_ms)),
            sent => return sent,
        }
    }
    send()
}

/// Update the shared daemon slot after a browse failure using the outcome of `shutdown()`.
/// Keeps the daemon in place when `Error::Again` says it is still running and could not accept
/// shutdown; clears the slot when shutdown succeeded or the daemon had already ended.
fn finish_browse_failure<T>(slot: &mut Option<T>, shutdown_result: mdns_sd::Result<()>) {
    match shutdown_result {
        Ok(()) => *slot = None,
        // It did not get the command and runs on, so a new one would be a second.
        Err(mdns_sd::Error::Again) => {
            tracing::warn!("The mDNS daemon is too busy to be shut down");
        }
        // It has ended, or it has the command and only the wake-up call failed.
        Err(e) => {
            tracing::debug!("Failed to shut down mDNS daemon: {e}");
            *slot = None;
        }
    }
}

/// A search for one service type, which ends when this is dropped, also if discovery is cancelled.
struct Browse<'a> {
    daemon: &'a ServiceDaemon,
    service_name: &'a str,
}

impl<'a> Browse<'a> {
    fn start(
        daemon: &'a ServiceDaemon,
        service_name: &'a str,
    ) -> mdns_sd::Result<(Self, flume::Receiver<ServiceEvent>)> {
        let receiver = daemon.browse(service_name)?;
        let browse = Self {
            daemon,
            service_name,
        };
        Ok((browse, receiver))
    }
}

impl Drop for Browse<'_> {
    fn drop(&mut self) {
        if let Err(e) = retry_while_full(|| self.daemon.stop_browse(self.service_name)) {
            tracing::debug!("Failed to stop mDNS search: {e}");
        }
    }
}

#[derive(Debug, Clone)]
pub struct MdnsDiscovery {
    service_names: Vec<String>,
    discovery_timeout: Duration,
}

#[derive(Debug, Clone)]
pub struct MdnsDevice {
    pub hostname: String,
    pub ip_addresses: Vec<IpAddr>,
    pub port: u16,
    pub service_type: String,
    pub txt_records: HashMap<String, String>,
}

impl Default for MdnsDiscovery {
    fn default() -> Self {
        Self::new()
    }
}

impl MdnsDiscovery {
    pub fn new() -> Self {
        Self {
            service_names: vec![
                "_http._tcp.local.".to_string(),
                "_https._tcp.local.".to_string(),
                "_axeos._tcp.local.".to_string(), // If AxeOS advertises a specific service
                "_bitaxe._tcp.local.".to_string(), // Custom service names
                "_nerdqaxe._tcp.local.".to_string(), // Custom service names
            ],
            discovery_timeout: Duration::from_secs(5),
        }
    }

    pub fn with_timeout(timeout: Duration) -> Self {
        Self {
            discovery_timeout: timeout,
            ..Self::new()
        }
    }

    pub fn with_service_names(service_names: Vec<String>) -> Self {
        Self {
            service_names,
            ..Self::new()
        }
    }

    /// Discover devices using mDNS
    pub async fn discover_devices(&self) -> Result<Vec<Device>> {
        let mdns_devices = self.scan_mdns_services().await?;
        let mut devices = Vec::new();

        // Convert mDNS discoveries to device info by probing them
        for mdns_device in mdns_devices {
            for ip in &mdns_device.ip_addresses {
                if let Ok(Some(device)) = self.probe_mdns_device(ip, &mdns_device).await {
                    devices.push(device);
                    break; // Use first working IP
                }
            }
        }

        Ok(devices)
    }

    async fn scan_mdns_services(&self) -> Result<Vec<MdnsDevice>> {
        let mut slot = DAEMON.lock().await;
        let mdns = match slot.take() {
            Some(mdns) => mdns,
            None => ServiceDaemon::new().context("Failed to create mDNS daemon")?,
        };
        let mdns = slot.insert(mdns).clone();
        let mut discovered_devices = Vec::new();

        for service_name in &self.service_names {
            let (_browse, receiver) = match Browse::start(&mdns, service_name) {
                Ok(started) => started,
                Err(e) => {
                    // The next discovery starts a new daemon in place of one that shuts down.
                    finish_browse_failure(
                        &mut slot,
                        retry_while_full(|| mdns.shutdown()).map(|_| ()),
                    );
                    return Err(e).context("Failed to browse mDNS service");
                }
            };

            // Use timeout to limit discovery time
            let discovery_result = timeout(
                self.discovery_timeout,
                self.collect_service_events(receiver),
            )
            .await;

            match discovery_result {
                Ok(devices) => discovered_devices.extend(devices),
                Err(_) => {
                    // Timeout is expected - mDNS discovery has a time limit
                    tracing::debug!("mDNS discovery timeout for service: {service_name}");
                }
            }
        }

        Ok(discovered_devices)
    }

    async fn collect_service_events(
        &self,
        receiver: flume::Receiver<ServiceEvent>,
    ) -> Vec<MdnsDevice> {
        let mut devices = HashMap::new();

        // Collect events for a short period
        while let Ok(Ok(event)) = timeout(Duration::from_millis(500), receiver.recv_async()).await {
            self.process_service_event(event, &mut devices);
        }

        devices.into_values().collect()
    }

    fn process_service_event(
        &self,
        event: ServiceEvent,
        devices: &mut HashMap<String, MdnsDevice>,
    ) {
        match event {
            ServiceEvent::ServiceResolved(info) => {
                let device = MdnsDevice {
                    hostname: clean_text(info.get_hostname()),
                    ip_addresses: info
                        .get_addresses()
                        .iter()
                        .filter_map(|scoped_ip| {
                            // Convert ScopedIp to IpAddr via string parsing
                            // ScopedIp's Display implementation outputs a valid IP address string
                            scoped_ip.to_string().parse::<IpAddr>().ok()
                        })
                        .filter(is_local_ip)
                        .collect(),
                    port: info.get_port(),
                    service_type: info.get_fullname().to_string(),
                    txt_records: info
                        .get_properties()
                        .iter()
                        .map(|prop| {
                            (
                                prop.key().to_string(),
                                String::from_utf8_lossy(prop.val().unwrap_or(b"")).to_string(),
                            )
                        })
                        .collect(),
                };

                devices.insert(info.get_fullname().to_string(), device);
            }
            ServiceEvent::ServiceRemoved(_, _) => {
                // Handle service removal if needed
            }
            _ => {
                // Other events (ServiceFound, etc.)
            }
        }
    }

    async fn probe_mdns_device(
        &self,
        ip: &IpAddr,
        mdns_device: &MdnsDevice,
    ) -> Result<Option<Device>> {
        // Check if this looks like it could be an AxeOS device
        if !self.is_potential_axeos_device(mdns_device) {
            return Ok(None);
        }

        let ip_str = ip.to_string();
        let client = AxeOsClient::with_timeout(&ip_str, Duration::from_secs(2))?;
        Ok(identify_device(&client, ip_str, &mdns_device.hostname).await)
    }

    fn is_potential_axeos_device(&self, device: &MdnsDevice) -> bool {
        // Check hostname patterns
        let hostname_lower = device.hostname.to_lowercase();
        if hostname_lower.contains("bitaxe")
            || hostname_lower.contains("nerdqaxe")
            || hostname_lower.contains("axe")
        {
            return true;
        }

        // Check service type
        if device.service_type.contains("_axeos._tcp")
            || device.service_type.contains("_bitaxe._tcp")
            || device.service_type.contains("_nerdqaxe._tcp")
        {
            return true;
        }

        // Check TXT records for hints
        for (key, value) in &device.txt_records {
            let key_lower = key.to_lowercase();
            let value_lower = value.to_lowercase();

            if key_lower.contains("model")
                && (value_lower.contains("bitaxe") || value_lower.contains("nerdqaxe"))
            {
                return true;
            }

            if key_lower.contains("firmware") && value_lower.contains("axeos") {
                return true;
            }
        }

        // Check port - AxeOS typically runs on port 80
        if device.port == 80 {
            return true;
        }

        // Default to true for _http services to allow broader discovery
        device.service_type.contains("_http._tcp")
    }
}

/// Ask a responding device what it is. One that answers without usable system info may
/// still be an AxeOS device, so it is kept under its mDNS name with an unknown type.
async fn identify_device(
    client: &AxeOsClient,
    ip_address: String,
    mdns_name: &str,
) -> Option<Device> {
    let probe_timeout = Duration::from_secs(3);
    if !matches!(
        timeout(probe_timeout, client.health_check()).await,
        Ok(Ok(true))
    ) {
        return None;
    }
    let (name, device_type, serial_number) =
        match timeout(probe_timeout, client.get_complete_device_info()).await {
            Ok(Ok((info, device_type))) => (info.hostname, device_type, Some(info.mac_address)),
            _ => (mdns_name.to_string(), DeviceType::Unknown, None),
        };
    Some(Device {
        name,
        ip_address,
        device_type,
        serial_number,
        status: DeviceStatus::Online,
        discovered_at: chrono::Utc::now(),
        last_seen: chrono::Utc::now(),
        stats: None,
    })
}

/// Simple mDNS discovery function for quick use
pub async fn discover_axeos_devices(timeout: Duration) -> Result<Vec<Device>> {
    let discovery = MdnsDiscovery::with_timeout(timeout);
    discovery.discover_devices().await
}

/// Discover devices with specific service names
pub async fn discover_with_services(
    services: Vec<String>,
    timeout: Duration,
) -> Result<Vec<Device>> {
    let mut discovery = MdnsDiscovery::with_service_names(services);
    discovery.discovery_timeout = timeout;
    discovery.discover_devices().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::fake_device::{FakeDevice, FakeFirmware, axeos_v2_15_info, nerdqaxe_v1_0_info};
    use serial_test::serial;
    use std::net::{Ipv4Addr, UdpSocket};

    /// A daemon on a port of its own.
    fn local_daemon() -> Result<(ServiceDaemon, u16)> {
        let port = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))?
            .local_addr()?
            .port();
        Ok((ServiceDaemon::new_with_port(port)?, port))
    }

    #[test]
    fn test_finish_browse_failure_keeps_busy_daemon_and_clears_stopped() {
        let mut slot = Some("daemon");
        finish_browse_failure(&mut slot, Err(mdns_sd::Error::Again));
        assert!(slot.is_some(), "a still-running busy daemon must be kept");

        finish_browse_failure(&mut slot, Ok(()));
        assert!(slot.is_none(), "a shut-down daemon must be cleared");

        let mut slot = Some("daemon");
        finish_browse_failure(&mut slot, Err(mdns_sd::Error::DaemonShutdown));
        assert!(slot.is_none(), "an already-ended daemon must be cleared");
    }

    #[test]
    fn test_retry_while_full_retries_transient_again() -> Result<()> {
        let mut attempts = 0;
        let result = retry_while_full(|| {
            attempts += 1;
            if attempts < 3 {
                Err(mdns_sd::Error::Again)
            } else {
                Ok("sent")
            }
        })?;
        assert_eq!(result, "sent");
        assert_eq!(attempts, 3);
        Ok(())
    }

    struct RestoreDaemon(Option<ServiceDaemon>);

    impl Drop for RestoreDaemon {
        fn drop(&mut self) {
            if let Ok(mut slot) = DAEMON.try_lock() {
                *slot = self.0.take();
            }
        }
    }

    #[tokio::test]
    #[serial]
    async fn test_slow_subscriber_does_not_wedge_daemon_and_stopped_daemon_is_cleared() -> Result<()>
    {
        fn dns_name(name: &str) -> Vec<u8> {
            let mut bytes = Vec::new();
            for label in name.split('.') {
                bytes.push(label.len() as u8);
                bytes.extend(label.as_bytes());
            }
            bytes
        }

        let services = vec!["_test._tcp.local.".to_string()];
        let (daemon, port) = local_daemon()?;
        let _restore = RestoreDaemon(DAEMON.lock().await.replace(daemon.clone()));

        // Subscribe and confirm the daemon started browsing before flooding.
        let unread = daemon.browse("_flood._tcp.local.")?;
        let started = timeout(Duration::from_secs(3), unread.recv_async()).await??;
        assert!(
            matches!(started, ServiceEvent::SearchStarted(_)),
            "expected SearchStarted, got {started:?}"
        );

        // Flood the unread subscription past mdns-sd's 1,000-event channel capacity and confirm
        // the daemon disconnects the full subscriber instead of wedging.
        let sock = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))?;
        let mut batch = 0u32;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while !unread.is_disconnected() && tokio::time::Instant::now() < deadline {
            let mut response = vec![0, 0, 0x84, 0, 0, 0, 0, 20, 0, 0, 0, 0];
            for i in 0..20u32 {
                let id = batch * 20 + i;
                let instance = dns_name(&format!("m{id}._flood._tcp.local."));
                response.extend(dns_name("_flood._tcp.local."));
                response.extend([0, 12, 0, 1, 0, 0, 0, 120, 0, instance.len() as u8]);
                response.extend(instance);
            }
            sock.send_to(&response, (Ipv4Addr::LOCALHOST, port))?;
            batch += 1;
            if batch % 10 == 0 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }
        assert!(
            unread.is_disconnected(),
            "daemon did not close the full subscription channel after {batch} batches"
        );

        // The daemon remains responsive to commands and stays cached.
        timeout(
            Duration::from_secs(3),
            discover_with_services(services.clone(), Duration::from_millis(50)),
        )
        .await??;
        assert!(DAEMON.lock().await.is_some(), "healthy daemon stays cached");

        // A daemon that has ended is cleared so the next discovery starts a fresh one.
        let shutdown_rx = daemon.shutdown()?;
        timeout(Duration::from_secs(3), shutdown_rx.recv_async()).await??;
        let result = timeout(
            Duration::from_secs(3),
            discover_with_services(services, Duration::from_millis(50)),
        )
        .await?;
        assert!(result.is_err());
        assert!(DAEMON.lock().await.is_none());
        Ok(())
    }

    #[test]
    #[serial]
    fn test_browse_drop_stops_search() -> Result<()> {
        let (daemon, _port) = local_daemon()?;
        let (browse, events) = Browse::start(&daemon, "_test._tcp.local.")?;
        drop(browse);

        let stopped = std::iter::from_fn(|| events.recv_timeout(Duration::from_secs(3)).ok())
            .take(10)
            .any(|event| matches!(event, ServiceEvent::SearchStopped(_)));
        daemon.shutdown()?.recv()?;
        assert!(stopped, "dropping Browse must stop the mDNS search");
        Ok(())
    }

    #[tokio::test]
    async fn test_nerdqaxe_is_not_identified_by_its_chip_alone() -> Result<()> {
        // Both boards report a BM1370; only the NerdQAxe++ has four of them.
        for (info, expected) in [
            (nerdqaxe_v1_0_info(), DeviceType::NerdqaxePlus),
            (axeos_v2_15_info(), DeviceType::BitaxeGamma),
        ] {
            let fake = FakeDevice::start(info, FakeFirmware::IgnoresEverything).await?;
            let client = AxeOsClient::new(&fake.url)?;
            let device = identify_device(&client, fake.address.clone(), "miner.local.")
                .await
                .context("the device answers")?;
            assert_eq!(device.device_type, expected);
        }
        Ok(())
    }

    #[test]
    fn test_mdns_discovery_creation() {
        let discovery = MdnsDiscovery::new();
        assert!(!discovery.service_names.is_empty());
        assert_eq!(discovery.discovery_timeout, Duration::from_secs(5));
    }

    #[test]
    fn test_mdns_discovery_with_timeout() {
        let discovery = MdnsDiscovery::with_timeout(Duration::from_secs(10));
        assert_eq!(discovery.discovery_timeout, Duration::from_secs(10));
    }

    #[test]
    fn test_mdns_discovery_with_services() {
        let services = vec!["_test._tcp.local.".to_string()];
        let discovery = MdnsDiscovery::with_service_names(services.clone());
        assert_eq!(discovery.service_names, services);
    }

    #[test]
    fn test_is_potential_axeos_device() {
        let discovery = MdnsDiscovery::new();

        // Test hostname detection
        let device = MdnsDevice {
            hostname: "bitaxe-001.local".to_string(),
            ip_addresses: vec![],
            port: 80,
            service_type: "_http._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(discovery.is_potential_axeos_device(&device));

        // Test service type detection
        let device = MdnsDevice {
            hostname: "unknown.local".to_string(),
            ip_addresses: vec![],
            port: 80,
            service_type: "_axeos._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(discovery.is_potential_axeos_device(&device));

        // Test TXT record detection
        let mut txt_records = HashMap::new();
        txt_records.insert("model".to_string(), "Bitaxe Ultra".to_string());
        let device = MdnsDevice {
            hostname: "device.local".to_string(),
            ip_addresses: vec![],
            port: 8080,
            service_type: "_http._tcp.local.".to_string(),
            txt_records,
        };
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[tokio::test]
    #[serial]
    async fn test_discover_axeos_devices() {
        // This test will typically find no devices in CI environments
        // but verifies the function doesn't panic
        let result = discover_axeos_devices(Duration::from_millis(100)).await;
        assert!(result.is_ok());

        let devices = result.unwrap();
        // In most test environments, we expect to find no devices
        // but the function should complete successfully
        eprintln!("Found {} devices via mDNS", devices.len());
    }

    #[tokio::test]
    #[serial]
    async fn test_discover_with_services() {
        let services = vec!["_test._tcp.local.".to_string()];
        let result = discover_with_services(services, Duration::from_millis(100)).await;
        assert!(result.is_ok());
        // Should complete without error, even if no devices found
    }

    #[test]
    fn test_is_potential_axeos_device_negative_cases() {
        let discovery = MdnsDiscovery::new();

        // Test device that shouldn't be detected
        let device = MdnsDevice {
            hostname: "router.local".to_string(),
            ip_addresses: vec![],
            port: 22,
            service_type: "_ssh._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(!discovery.is_potential_axeos_device(&device));

        // Test with different port and no matching criteria
        let device = MdnsDevice {
            hostname: "printer.local".to_string(),
            ip_addresses: vec![],
            port: 631,
            service_type: "_ipp._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(!discovery.is_potential_axeos_device(&device));
    }

    #[test]
    fn test_is_potential_axeos_device_nerdqaxe() {
        let discovery = MdnsDiscovery::new();

        // Test NerdQAxe hostname detection
        let device = MdnsDevice {
            hostname: "nerdqaxe-plus.local".to_string(),
            ip_addresses: vec![],
            port: 80,
            service_type: "_http._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[test]
    fn test_is_potential_axeos_device_firmware_detection() {
        let discovery = MdnsDiscovery::new();

        // Test firmware version detection in TXT records
        let mut txt_records = HashMap::new();
        txt_records.insert("firmware".to_string(), "AxeOS v2.0.0".to_string());
        let device = MdnsDevice {
            hostname: "miner.local".to_string(),
            ip_addresses: vec![],
            port: 8080,
            service_type: "_http._tcp.local.".to_string(),
            txt_records,
        };
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[test]
    fn test_is_potential_axeos_device_port_80() {
        let discovery = MdnsDiscovery::new();

        // Test port 80 detection for generic device
        let device = MdnsDevice {
            hostname: "device123.local".to_string(),
            ip_addresses: vec![],
            port: 80,
            service_type: "_other._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[test]
    fn test_is_potential_axeos_device_http_service() {
        let discovery = MdnsDiscovery::new();

        // Test _http._tcp service detection (should return true by default)
        let device = MdnsDevice {
            hostname: "webserver.local".to_string(),
            ip_addresses: vec![],
            port: 8080,
            service_type: "_http._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[test]
    fn test_mdns_device_structure() {
        let mut txt_records = HashMap::new();
        txt_records.insert("version".to_string(), "2.0.0".to_string());
        txt_records.insert("model".to_string(), "Bitaxe Max".to_string());

        let device = MdnsDevice {
            hostname: "bitaxe-test.local".to_string(),
            ip_addresses: vec![IpAddr::V4(Ipv4Addr::new(192, 168, 1, 100))],
            port: 80,
            service_type: "_http._tcp.local.".to_string(),
            txt_records: txt_records.clone(),
        };

        assert_eq!(device.hostname, "bitaxe-test.local");
        assert_eq!(device.ip_addresses.len(), 1);
        assert_eq!(device.port, 80);
        assert_eq!(device.service_type, "_http._tcp.local.");
        assert_eq!(device.txt_records, txt_records);
    }

    #[test]
    fn test_mdns_discovery_default() {
        let discovery1 = MdnsDiscovery::default();
        let discovery2 = MdnsDiscovery::new();

        assert_eq!(discovery1.service_names, discovery2.service_names);
        assert_eq!(discovery1.discovery_timeout, discovery2.discovery_timeout);
    }

    #[test]
    fn test_mdns_discovery_builder_pattern() {
        let services = vec!["_custom._tcp.local.".to_string()];
        let timeout = Duration::from_secs(3);

        let mut discovery = MdnsDiscovery::with_service_names(services.clone());
        discovery.discovery_timeout = timeout;

        assert_eq!(discovery.service_names, services);
        assert_eq!(discovery.discovery_timeout, timeout);
    }

    #[test]
    fn test_mdns_discovery_service_list() {
        let discovery = MdnsDiscovery::new();

        // Verify default services include expected ones
        assert!(
            discovery
                .service_names
                .contains(&"_http._tcp.local.".to_string())
        );
        assert!(
            discovery
                .service_names
                .contains(&"_https._tcp.local.".to_string())
        );
        assert!(
            discovery
                .service_names
                .contains(&"_axeos._tcp.local.".to_string())
        );
        assert!(
            discovery
                .service_names
                .contains(&"_bitaxe._tcp.local.".to_string())
        );
        assert!(
            discovery
                .service_names
                .contains(&"_nerdqaxe._tcp.local.".to_string())
        );
        assert_eq!(discovery.service_names.len(), 5);
    }

    #[test]
    fn test_is_potential_axeos_device_case_insensitive() {
        let discovery = MdnsDiscovery::new();

        // Test case insensitive hostname matching
        let device = MdnsDevice {
            hostname: "BITAXE-ULTRA.local".to_string(),
            ip_addresses: vec![],
            port: 80,
            service_type: "_http._tcp.local.".to_string(),
            txt_records: HashMap::new(),
        };
        assert!(discovery.is_potential_axeos_device(&device));

        // Test case insensitive TXT record matching
        let mut txt_records = HashMap::new();
        txt_records.insert("MODEL".to_string(), "NERDQAXE PLUS".to_string());
        let device = MdnsDevice {
            hostname: "device.local".to_string(),
            ip_addresses: vec![],
            port: 8080,
            service_type: "_http._tcp.local.".to_string(),
            txt_records,
        };
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[test]
    fn test_is_potential_axeos_device_comprehensive() {
        let discovery = MdnsDiscovery::new();

        // Test all detection methods in a single device
        let mut txt_records = HashMap::new();
        txt_records.insert("model".to_string(), "Bitaxe Ultra".to_string());
        txt_records.insert("firmware".to_string(), "AxeOS v2.1.0".to_string());

        let device = MdnsDevice {
            hostname: "bitaxe-ultra-001.local".to_string(),
            ip_addresses: vec![],
            port: 80,
            service_type: "_axeos._tcp.local.".to_string(),
            txt_records,
        };

        // Should be detected by multiple criteria
        assert!(discovery.is_potential_axeos_device(&device));
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    #[serial]
    async fn test_repeated_discovery_does_not_leave_daemons_behind() -> Result<()> {
        let services = vec!["_test._tcp.local.".to_string()];
        for _ in 0..3 {
            discover_with_services(services.clone(), Duration::from_millis(50)).await?;
            // One that is cancelled half-way must not leave anything behind either.
            let _ = timeout(
                Duration::from_millis(10),
                discover_with_services(services.clone(), Duration::from_secs(5)),
            )
            .await;
        }

        let mut daemons = 0;
        for task in std::fs::read_dir("/proc/self/task")? {
            // Threads of other tests can end at any time.
            let name = std::fs::read_to_string(task?.path().join("comm")).unwrap_or_default();
            daemons += usize::from(name.trim() == "mDNS_daemon");
        }
        assert_eq!(daemons, 1);
        Ok(())
    }
}
