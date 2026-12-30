use super::config_view::print_config;
use super::write_report::{DeviceWrite, finish, summary_json};
use crate::api::address::ensure_payout_address;
use crate::api::client::OTA_REFUSED;
use crate::api::{
    AxeOsClient, CommandResult, Device, DeviceFilter, DeviceStatus, DeviceType, SettingsUpdate,
    WriteOutcome,
};
use crate::cache::DeviceCache;
use crate::cli::commands::{BulkAction, OutputFormat};
use crate::output::{print_error, print_info, print_json, print_success, print_warning};
use anyhow::{Result, bail};
use std::io::{self, IsTerminal, Write};
use std::path::Path;

pub async fn bulk(
    action: BulkAction,
    format: OutputFormat,
    color: bool,
    cache_dir: Option<&Path>,
) -> Result<()> {
    if matches!(
        action,
        BulkAction::UpdateFirmware { .. } | BulkAction::UpdateAxeOs { .. }
    ) {
        bail!(OTA_REFUSED);
    }

    // Get cache directory, using default if not provided
    let cache_path = crate::cache::get_cache_dir(cache_dir)?;
    let cache_path_ref = cache_path.as_ref();

    // Load cache
    let cache = DeviceCache::load(cache_path_ref)?;

    // A settings write to named addresses goes on so each address is reported.
    if cache.is_empty() && requested_write_targets(&action).is_empty() {
        match format {
            OutputFormat::Json => {
                let output = serde_json::json!({
                    "success": false,
                    "error": "No devices in cache",
                    "message": "Run 'axectl discover' first to find devices",
                    "timestamp": chrono::Utc::now()
                });
                print_json(&output, true)?;
            }
            OutputFormat::Text => {
                print_warning(
                    "No devices in cache. Run 'axectl discover' first to find devices.",
                    color,
                );
            }
        }
        bail!("No devices in cache");
    }

    // Filter devices based on action parameters
    let target_devices = match &action {
        BulkAction::Restart {
            device_types,
            ip_addresses,
            all,
            ..
        }
        | BulkAction::SetFanSpeed {
            device_types,
            ip_addresses,
            all,
            ..
        }
        | BulkAction::UpdateSettings {
            device_types,
            ip_addresses,
            all,
            ..
        }
        | BulkAction::WifiScan {
            device_types,
            ip_addresses,
            all,
        }
        | BulkAction::UpdateFirmware {
            device_types,
            ip_addresses,
            all,
            ..
        }
        | BulkAction::UpdateAxeOs {
            device_types,
            ip_addresses,
            all,
            ..
        }
        | BulkAction::ShowConfig {
            device_types,
            ip_addresses,
            all,
        }
        | BulkAction::UpdateBitcoinAddress {
            device_types,
            ip_addresses,
            all,
            ..
        } => filter_devices(&cache, device_types, ip_addresses, *all)?,
    };

    // Settings writes report requested addresses that are not online in the cache
    // instead of leaving them out silently.
    // With none of them matched, the write still runs so each one gets an error result.
    let unmatched: Vec<String> = requested_write_targets(&action)
        .iter()
        .filter(|ip| !target_devices.iter().any(|d| &d.ip_address == *ip))
        .cloned()
        .collect();

    if target_devices.is_empty() && unmatched.is_empty() {
        match format {
            OutputFormat::Json => {
                let output = serde_json::json!({
                    "success": false,
                    "error": "No matching devices found",
                    "message": "Check your filters and try again",
                    "timestamp": chrono::Utc::now()
                });
                print_json(&output, true)?;
            }
            OutputFormat::Text => {
                print_warning(
                    "No matching devices found with the specified filters.",
                    color,
                );
            }
        }
        bail!("No matching devices found");
    }

    // Refuse bad settings before asking for confirmation or touching any device.
    let settings_update = match &action {
        BulkAction::UpdateSettings { settings, .. } => {
            Some(SettingsUpdate::from_json_str(settings)?)
        }
        BulkAction::SetFanSpeed { speed, .. } => Some(SettingsUpdate::fan_speed(*speed)?),
        BulkAction::UpdateBitcoinAddress {
            bitcoin_address, ..
        } => {
            ensure_payout_address(bitcoin_address)?;
            None
        }
        _ => None,
    };

    // Get confirmation if not forced
    let force = match &action {
        BulkAction::Restart { force, .. }
        | BulkAction::SetFanSpeed { force, .. }
        | BulkAction::UpdateSettings { force, .. }
        | BulkAction::UpdateFirmware { force, .. }
        | BulkAction::UpdateAxeOs { force, .. }
        | BulkAction::UpdateBitcoinAddress { force, .. } => *force,
        BulkAction::WifiScan { .. } | BulkAction::ShowConfig { .. } => true, // WifiScan and ShowConfig don't need confirmation
    };

    // JSON output is for scripts, which cannot answer a prompt.
    if !force && format == OutputFormat::Json {
        let output = serde_json::json!({
            "success": false,
            "error": "Confirmation required, nothing was sent",
            "message": "With --format json, add --force to confirm this change",
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
        bail!("Not confirmed: with --format json, add --force to confirm this change");
    }

    if !force {
        print_info(
            &format!(
                "About to perform action on {count} device(s):",
                count = target_devices.len()
            ),
            color,
        );
        for device in &target_devices {
            eprintln!(
                "  - {name} ({device_type:?}) at {ip_address}",
                name = device.name,
                device_type = device.device_type,
                ip_address = device.ip_address
            );
        }
        eprintln!();

        if !io::stdin().is_terminal() {
            bail!("Not confirmed: stdin is not a terminal; pass --force to confirm this change");
        }

        eprint!("Continue? [y/N]: ");
        io::stderr().flush()?;

        let mut input = String::new();
        io::stdin().read_line(&mut input)?;

        if !input.trim().eq_ignore_ascii_case("y") {
            print_info("Operation cancelled.", color);
            bail!("Not confirmed, nothing was sent");
        }
    }

    // Execute the action
    match action {
        BulkAction::Restart { .. } => {
            execute_restart(&target_devices, &unmatched, format, color).await
        }
        BulkAction::SetFanSpeed { speed, restart, .. } => {
            let update = match settings_update {
                Some(update) => update,
                None => SettingsUpdate::fan_speed(speed)?,
            };
            let targets = WriteTargets {
                devices: &target_devices,
                unmatched: &unmatched,
                restart,
            };
            execute_set_fan_speed(targets, speed, &update, format, color).await
        }
        BulkAction::UpdateSettings {
            settings, restart, ..
        } => {
            let update = match settings_update {
                Some(update) => update,
                None => SettingsUpdate::from_json_str(&settings)?,
            };
            let targets = WriteTargets {
                devices: &target_devices,
                unmatched: &unmatched,
                restart,
            };
            execute_update_settings(targets, &update, format, color).await
        }
        BulkAction::WifiScan { .. } => execute_wifi_scan(&target_devices, format, color).await,
        BulkAction::UpdateFirmware { .. } | BulkAction::UpdateAxeOs { .. } => bail!(OTA_REFUSED),
        BulkAction::ShowConfig { .. } => execute_show_config(&target_devices, format, color).await,
        BulkAction::UpdateBitcoinAddress {
            bitcoin_address,
            restart,
            ..
        } => {
            let targets = WriteTargets {
                devices: &target_devices,
                unmatched: &unmatched,
                restart,
            };
            execute_update_bitcoin_address(targets, &bitcoin_address, format, color).await
        }
    }
}

/// Addresses named with `--ip-address` on a bulk control/settings action.
fn requested_write_targets(action: &BulkAction) -> &[String] {
    match action {
        BulkAction::Restart { ip_addresses, .. }
        | BulkAction::SetFanSpeed { ip_addresses, .. }
        | BulkAction::UpdateSettings { ip_addresses, .. }
        | BulkAction::UpdateBitcoinAddress { ip_addresses, .. } => ip_addresses,
        _ => &[],
    }
}

/// Filter devices based on criteria
fn filter_devices(
    cache: &DeviceCache,
    device_types: &[DeviceType],
    ip_addresses: &[String],
    all: bool,
) -> Result<Vec<Device>> {
    if all {
        // Return all online devices
        return Ok(cache.get_devices_by_status(DeviceStatus::Online));
    }

    let mut devices = Vec::new();

    // Filter by device types
    for device_type in device_types {
        let filter = DeviceFilter::from(*device_type);
        let type_devices = cache.get_online_devices_by_filter(filter);
        for device in type_devices {
            if !devices
                .iter()
                .any(|d: &Device| d.ip_address == device.ip_address)
            {
                devices.push(device);
            }
        }
    }

    // Filter by IP addresses
    for ip_address in ip_addresses {
        if let Some(cached) = cache.get_device(ip_address)
            && cached.device.status == DeviceStatus::Online
            && !devices
                .iter()
                .any(|d: &Device| d.ip_address == cached.device.ip_address)
        {
            devices.push(cached.device.clone());
        }
    }

    Ok(devices)
}

/// Why a command failed, if it did: it was not delivered, or the device refused it.
fn command_error(result: Result<CommandResult>) -> Option<String> {
    match result {
        Ok(result) => (!result.success).then_some(result.message),
        Err(e) => Some(e.to_string()),
    }
}

/// Execute restart on all target devices
async fn execute_restart(
    devices: &[Device],
    unmatched: &[String],
    format: OutputFormat,
    color: bool,
) -> Result<()> {
    if format == OutputFormat::Text {
        print_info(
            &format!("Restarting {count} device(s)...", count = devices.len()),
            color,
        );
    }

    let mut results = Vec::new();
    let mut failed = 0usize;

    for device in devices {
        let message = match AxeOsClient::new(&device.ip_address) {
            Ok(client) => {
                let client = client.require_cached_serial(device.serial_number.as_deref());
                command_error(client.restart_system().await)
            }
            Err(e) => Some(format!("{e:#}")),
        };
        let success = message.is_none();
        if !success {
            failed += 1;
        }

        if format == OutputFormat::Text {
            if success {
                print_success(&format!("✓ {name} restarted", name = device.name), color);
            } else {
                print_error(
                    &format!(
                        "✗ {name} failed: {msg}",
                        name = device.name,
                        msg = message.as_ref().unwrap()
                    ),
                    color,
                );
            }
        }

        results.push(serde_json::json!({
            "device": device.name,
            "ip": device.ip_address,
            "success": success,
            "error": message
        }));
    }

    for ip in unmatched {
        failed += 1;
        let msg = "not found online in the device cache, nothing was sent (run 'axectl discover')";
        if format == OutputFormat::Text {
            print_error(&format!("✗ {ip} failed: {msg}"), color);
        }
        results.push(serde_json::json!({
            "device": ip,
            "ip": ip,
            "success": false,
            "error": msg
        }));
    }

    if format == OutputFormat::Json {
        let output = serde_json::json!({
            "action": "restart",
            "total_devices": results.len(),
            "results": results,
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
    }

    if failed > 0 {
        bail!("{failed} of {} device(s) failed to restart", results.len());
    }
    Ok(())
}

/// Devices a settings write goes to, the requested addresses that matched no online
/// device, and whether to restart devices that apply the change.
struct WriteTargets<'a> {
    devices: &'a [Device],
    unmatched: &'a [String],
    restart: bool,
}

impl WriteTargets<'_> {
    /// Error results for requested addresses that were not written to.
    fn unmatched_results(&self, format: OutputFormat, color: bool) -> Vec<DeviceWrite> {
        self.unmatched
            .iter()
            .map(|ip| {
                let result = DeviceWrite::not_written(
                    ip,
                    "not found online in the device cache, nothing was sent (run 'axectl discover')",
                );
                if format == OutputFormat::Text {
                    result.print_text(color);
                }
                result
            })
            .collect()
    }
}

/// Write settings to each device, check them by reading them back and report per device.
async fn write_to_devices(
    targets: &WriteTargets<'_>,
    update: &SettingsUpdate,
    format: OutputFormat,
    color: bool,
) -> Result<Vec<DeviceWrite>> {
    let mut results = Vec::new();
    for device in targets.devices {
        let result = match AxeOsClient::new(&device.ip_address) {
            Ok(client) => {
                let client = client.require_cached_serial(device.serial_number.as_deref());
                let outcome = client.write_settings(update).await;
                DeviceWrite::new(
                    &client,
                    &device.name,
                    &device.ip_address,
                    outcome,
                    targets.restart,
                )
                .await
            }
            Err(e) => DeviceWrite::device_error(
                &device.name,
                &device.ip_address,
                &format!("invalid device address, nothing was sent: {e:#}"),
            ),
        };
        if format == OutputFormat::Text {
            result.print_text(color);
        }
        results.push(result);
    }
    results.extend(targets.unmatched_results(format, color));
    Ok(results)
}

/// Execute set fan speed on all target devices
async fn execute_set_fan_speed(
    targets: WriteTargets<'_>,
    speed: u8,
    update: &SettingsUpdate,
    format: OutputFormat,
    color: bool,
) -> Result<()> {
    if format == OutputFormat::Text {
        print_info(
            &format!(
                "Setting fan speed to {speed}% (manual fan control) on {count} device(s)...",
                count = targets.devices.len()
            ),
            color,
        );
    }

    let results = write_to_devices(&targets, update, format, color).await?;

    if format == OutputFormat::Json {
        let output = serde_json::json!({
            "action": "set_fan_speed",
            "speed": speed,
            "total_devices": results.len(),
            "summary": summary_json(&results),
            "results": results.iter().map(DeviceWrite::to_json).collect::<Vec<_>>(),
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
    }

    finish(&results, format == OutputFormat::Text, color)
}

/// Execute update settings on all target devices
async fn execute_update_settings(
    targets: WriteTargets<'_>,
    update: &SettingsUpdate,
    format: OutputFormat,
    color: bool,
) -> Result<()> {
    if format == OutputFormat::Text {
        print_info(
            &format!(
                "Updating settings on {count} device(s)...",
                count = targets.devices.len()
            ),
            color,
        );
    }

    let results = write_to_devices(&targets, update, format, color).await?;

    if format == OutputFormat::Json {
        let output = serde_json::json!({
            "action": "update_settings",
            "settings": update.redacted(),
            "total_devices": results.len(),
            "summary": summary_json(&results),
            "results": results.iter().map(DeviceWrite::to_json).collect::<Vec<_>>(),
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
    }

    finish(&results, format == OutputFormat::Text, color)
}

/// Execute WiFi scan on all target devices
async fn execute_wifi_scan(devices: &[Device], format: OutputFormat, color: bool) -> Result<()> {
    if format == OutputFormat::Text {
        print_info(
            &format!(
                "Scanning WiFi on {count} device(s)...",
                count = devices.len()
            ),
            color,
        );
    }

    let mut results = Vec::new();

    for device in devices {
        let result = match AxeOsClient::new(&device.ip_address) {
            Ok(client) => client.scan_wifi().await,
            Err(e) => Err(e),
        };

        match result {
            Ok(scan_response) => {
                if format == OutputFormat::Text {
                    print_success(
                        &format!(
                            "✓ {name} found {count} networks",
                            name = device.name,
                            count = scan_response.networks.len()
                        ),
                        color,
                    );
                    for network in &scan_response.networks {
                        eprintln!(
                            "    - {ssid} ({rssi}dBm)",
                            ssid = if network.ssid.is_empty() {
                                "<hidden>"
                            } else {
                                &network.ssid
                            },
                            rssi = network.rssi
                        );
                    }
                }

                results.push(serde_json::json!({
                    "device": device.name,
                    "ip": device.ip_address,
                    "success": true,
                    "networks": scan_response.networks
                }));
            }
            Err(e) => {
                if format == OutputFormat::Text {
                    print_error(&format!("✗ {name} failed: {e}", name = device.name), color);
                }

                results.push(serde_json::json!({
                    "device": device.name,
                    "ip": device.ip_address,
                    "success": false,
                    "error": e.to_string()
                }));
            }
        }
    }

    let failed = results.iter().filter(|r| r["success"] != true).count();
    if format == OutputFormat::Json {
        let output = serde_json::json!({
            "action": "wifi_scan",
            "total_devices": devices.len(),
            "results": results,
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
    }

    if failed > 0 {
        bail!("{failed} of {} device(s) failed WiFi scan", devices.len());
    }
    Ok(())
}

/// Execute show config on all target devices
async fn execute_show_config(devices: &[Device], format: OutputFormat, color: bool) -> Result<()> {
    if format == OutputFormat::Text {
        print_info(
            &format!(
                "Fetching configuration for {count} device(s)...",
                count = devices.len()
            ),
            color,
        );
    }

    let mut results = Vec::new();
    let mut configs = Vec::new();

    for device in devices {
        let result = match AxeOsClient::new(&device.ip_address) {
            Ok(client) => client.get_system_info().await,
            Err(e) => Err(e),
        };

        match result {
            Ok(config) => {
                configs.push(serde_json::json!({
                    "device": device.name,
                    "ip": device.ip_address,
                    "type": device.device_type.as_str(),
                    "config": config,
                }));

                if format == OutputFormat::Text {
                    // Print configuration for each device
                    println!(
                        "\n📋 Configuration for {} ({}):",
                        device.name, device.ip_address
                    );
                    println!("───────────────────────────────────");
                    print_config(&config, "  ");
                }

                results.push(serde_json::json!({
                    "device": device.name,
                    "ip": device.ip_address,
                    "success": true,
                    "error": null
                }));
            }
            Err(e) => {
                if format == OutputFormat::Text {
                    print_error(&format!("✗ {} failed: {}", device.name, e), color);
                }

                results.push(serde_json::json!({
                    "device": device.name,
                    "ip": device.ip_address,
                    "success": false,
                    "error": e.to_string()
                }));
            }
        }
    }

    let failed = results.iter().filter(|r| r["success"] != true).count();
    if format == OutputFormat::Json {
        let output = serde_json::json!({
            "action": "show_config",
            "total_devices": devices.len(),
            "configs": configs,
            "results": results,
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
    } else if !configs.is_empty() {
        println!("\n───────────────────────────────────");
        print_success(
            &format!("Fetched configuration for {} device(s)", configs.len()),
            color,
        );
    }

    if failed > 0 {
        bail!("{failed} of {} device(s) failed show-config", devices.len());
    }
    Ok(())
}

/// Execute bitcoin address update on all target devices
async fn execute_update_bitcoin_address(
    targets: WriteTargets<'_>,
    bitcoin_address: &str,
    format: OutputFormat,
    color: bool,
) -> Result<()> {
    let devices = targets.devices;
    let restart = targets.restart;
    if format == OutputFormat::Text {
        print_info(
            &format!(
                "Updating bitcoin address to '{bitcoin_address}' on {count} device(s)...",
                count = devices.len()
            ),
            color,
        );
        print_info(
            "Note: Pool user will be set to '<bitcoin_address>.<hostname>' for each device",
            color,
        );
    }

    let mut results = Vec::new();

    for device in devices {
        let result = match AxeOsClient::new(&device.ip_address) {
            Ok(client) => {
                let client = client.require_cached_serial(device.serial_number.as_deref());
                // The current settings give the hostname and any configured fallback pool user.
                let (outcome, pool_user, fallback_pool_user) =
                    match client.get_info_json_retrying().await {
                        Ok(current) => {
                            match SettingsUpdate::for_payout_address(&current, bitcoin_address) {
                                Ok((update, pool_user, fallback_pool_user)) => (
                                    client.write_settings_with_current(&current, &update).await,
                                    Some(pool_user),
                                    fallback_pool_user,
                                ),
                                Err(e) => (WriteOutcome::error(format!("{e:#}")), None, None),
                            }
                        }
                        Err(e) => (
                            WriteOutcome::error(format!(
                                "failed to get device configuration, nothing was sent: {e:#}"
                            )),
                            None,
                            None,
                        ),
                    };

                let fallback_verified = fallback_pool_user.filter(|_| {
                    outcome.fields.iter().any(|f| {
                        f.key == "fallbackStratumUser"
                            && f.result == crate::api::settings::FieldResult::Applied
                    })
                });
                let mut write =
                    DeviceWrite::new(&client, &device.name, &device.ip_address, outcome, restart)
                        .await
                        .with_extra("pool_user", serde_json::json!(pool_user));
                if let Some(fb) = fallback_verified {
                    write = write.with_extra("fallback_pool_user", serde_json::json!(fb));
                }
                write
            }
            Err(e) => DeviceWrite::device_error(
                &device.name,
                &device.ip_address,
                &format!("invalid device address, nothing was sent: {e:#}"),
            )
            .with_extra("pool_user", serde_json::Value::Null),
        };
        if format == OutputFormat::Text {
            result.print_text(color);
        }
        results.push(result);
    }
    results.extend(targets.unmatched_results(format, color));

    if format == OutputFormat::Json {
        let updates: Vec<serde_json::Value> = results
            .iter()
            .filter(|r| r.outcome.is_updated())
            .map(|r| {
                serde_json::json!({
                    "device": r.name,
                    "pool_user": r.extra.get("pool_user"),
                })
            })
            .collect();
        let output = serde_json::json!({
            "action": "update_bitcoin_address",
            "bitcoin_address": bitcoin_address,
            "total_devices": results.len(),
            "successful": updates.len(),
            "summary": summary_json(&results),
            "results": results.iter().map(DeviceWrite::to_json).collect::<Vec<_>>(),
            "updates": updates,
            "timestamp": chrono::Utc::now()
        });
        print_json(&output, true)?;
    } else {
        println!("\n───────────────────────────────────");
    }

    finish(&results, format == OutputFormat::Text, color)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::fake_device::{FakeDevice, FakeFirmware, nerdqaxe_v1_0_info};
    use serde_json::json;

    const PAYOUT: &str = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";

    fn save_cache(dir: &Path, devices: &[&FakeDevice]) -> Result<()> {
        let mut cache = DeviceCache::new();
        for (index, device) in devices.iter().enumerate() {
            cache.add_device(Device {
                name: format!("miner{index}"),
                ip_address: device.address.clone(),
                device_type: DeviceType::NerdqaxePlus,
                serial_number: Some("F0:9E:9E:00:00:12".to_string()),
                status: DeviceStatus::Online,
                discovered_at: chrono::Utc::now(),
                last_seen: chrono::Utc::now(),
                stats: None,
            });
        }
        cache.save(dir)
    }

    fn update_bitcoin_address(devices: &[&FakeDevice], restart: bool) -> BulkAction {
        BulkAction::UpdateBitcoinAddress {
            bitcoin_address: PAYOUT.to_string(),
            device_types: Vec::new(),
            ip_addresses: devices.iter().map(|d| d.address.clone()).collect(),
            all: false,
            force: true,
            restart,
        }
    }

    #[tokio::test]
    async fn test_unsafe_writes_fail_before_any_device_is_contacted() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;
        let update_settings = |settings: &str| BulkAction::UpdateSettings {
            settings: settings.to_string(),
            device_types: Vec::new(),
            ip_addresses: Vec::new(),
            all: true,
            force: true,
            restart: false,
        };
        let mut actions = vec![
            update_settings(r#"{"coreVoltage": 65535, "frequency": 600}"#),
            update_settings(r#"{"coreVoltage": 1150, "frequency": 100000}"#),
            update_settings(r#"{"overheat_temp": 9999}"#),
            update_settings(r#"{"stratumURL": "", "stratumPort": 3333}"#),
        ];
        for address in ["", "bc1qnew"] {
            let mut action = update_bitcoin_address(&[&device], false);
            if let BulkAction::UpdateBitcoinAddress {
                bitcoin_address, ..
            } = &mut action
            {
                *bitcoin_address = address.to_string();
            }
            actions.push(action);
        }
        for action in actions {
            let result = bulk(action, OutputFormat::Json, false, Some(dir.path())).await;
            assert!(result.is_err());
        }
        assert!(device.patches()?.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn test_bitcoin_address_ignored_by_device_exits_non_zero() -> Result<()> {
        let device =
            FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::IgnoresEverything).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;

        let result = bulk(
            update_bitcoin_address(&[&device], true),
            OutputFormat::Json,
            false,
            Some(dir.path()),
        )
        .await;

        match result {
            Ok(()) => anyhow::bail!("an ignored write was reported as success"),
            Err(e) => assert!(e.to_string().contains("1 of 1 device(s) did not apply")),
        }
        assert_eq!(device.restarts()?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn test_bitcoin_address_applied_without_restart_by_default() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;

        bulk(
            update_bitcoin_address(&[&device], false),
            OutputFormat::Text,
            false,
            Some(dir.path()),
        )
        .await?;

        assert_eq!(
            device.patches()?,
            vec![json!({"stratumUser": format!("{PAYOUT}.nerdqaxe12")})]
        );
        assert_eq!(device.restarts()?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn test_restart_only_devices_that_applied() -> Result<()> {
        let applies = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let ignores =
            FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::IgnoresEverything).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&applies, &ignores])?;

        let result = bulk(
            update_bitcoin_address(&[&applies, &ignores], true),
            OutputFormat::Json,
            false,
            Some(dir.path()),
        )
        .await;

        assert!(result.is_err());
        assert_eq!(
            applies.info()?["stratumUser"],
            json!(format!("{PAYOUT}.nerdqaxe12"))
        );
        assert_eq!(applies.restarts()?, 1);
        assert_eq!(ignores.restarts()?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn test_requested_target_not_in_cache_fails_the_write() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;
        let mut action = update_bitcoin_address(&[&device], false);
        if let BulkAction::UpdateBitcoinAddress { ip_addresses, .. } = &mut action {
            ip_addresses.push("127.0.0.1:1".to_string());
        }

        let result = bulk(action, OutputFormat::Json, false, Some(dir.path())).await;

        match result {
            Ok(()) => anyhow::bail!("a requested device that got no write was not reported"),
            Err(e) => assert!(e.to_string().contains("1 of 2 device(s)"), "{e}"),
        }
        assert_eq!(device.patches()?.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn test_only_unknown_targets_fails_the_write() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;
        let action = BulkAction::SetFanSpeed {
            speed: 70,
            device_types: Vec::new(),
            ip_addresses: vec!["127.0.0.1:1".to_string()],
            all: false,
            force: true,
            restart: false,
        };
        assert!(
            bulk(action, OutputFormat::Text, false, Some(dir.path()))
                .await
                .is_err()
        );
        assert!(device.patches()?.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn test_set_fan_speed_restart_is_opt_in() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;
        let action = BulkAction::SetFanSpeed {
            speed: 70,
            device_types: Vec::new(),
            ip_addresses: vec![device.address.clone()],
            all: false,
            force: true,
            restart: true,
        };
        bulk(action, OutputFormat::Json, false, Some(dir.path())).await?;
        assert_eq!(device.info()?["fanspeed"], json!(70));
        assert_eq!(device.restarts()?, 1);
        Ok(())
    }

    #[tokio::test]
    async fn test_update_settings_refuses_old_names_before_writing() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;

        let result = bulk(
            BulkAction::UpdateSettings {
                settings: r#"{"pool_url": "stratum+tcp://new.pool:4334"}"#.to_string(),
                device_types: Vec::new(),
                ip_addresses: vec![device.address.clone()],
                all: false,
                force: true,
                restart: false,
            },
            OutputFormat::Text,
            false,
            Some(dir.path()),
        )
        .await;

        match result {
            Ok(()) => anyhow::bail!("old key name was accepted"),
            Err(e) => assert!(e.to_string().contains("use stratumURL"), "{e}"),
        }
        assert!(device.patches()?.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn test_update_settings_writes_firmware_keys() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;

        bulk(
            BulkAction::UpdateSettings {
                settings:
                    r#"{"stratumURL": "pool.example.com", "stratumPort": 3333, "frequency": 575}"#
                        .to_string(),
                device_types: Vec::new(),
                ip_addresses: vec![device.address.clone()],
                all: false,
                force: true,
                restart: false,
            },
            OutputFormat::Json,
            false,
            Some(dir.path()),
        )
        .await?;

        let info = device.info()?;
        assert_eq!(info["stratumURL"], json!("pool.example.com"));
        assert_eq!(info["stratumPort"], json!(3333));
        assert_eq!(info["frequency"], json!(575));
        Ok(())
    }

    #[tokio::test]
    async fn test_json_format_needs_force_to_change_a_device() -> Result<()> {
        let device = FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
        let dir = tempfile::tempdir()?;
        save_cache(dir.path(), &[&device])?;
        let restart = |force| BulkAction::Restart {
            device_types: Vec::new(),
            ip_addresses: Vec::new(),
            all: true,
            force,
        };
        let run = |action| bulk(action, OutputFormat::Json, false, Some(dir.path()));

        assert!(run(restart(false)).await.is_err());
        assert_eq!(device.restarts()?, 0);
        run(restart(true)).await?;
        assert_eq!(device.restarts()?, 1);
        // Reading needs no confirmation.
        run(BulkAction::ShowConfig {
            device_types: Vec::new(),
            ip_addresses: Vec::new(),
            all: true,
        })
        .await
    }
}
