use super::config_view::print_config;
use super::write_report::{DeviceWrite, finish};
use crate::api::{AxeOsClient, Device, SettingsUpdate, SystemInfoResponse};
use crate::cli::commands::{ControlAction, OutputFormat};
use crate::output::print_json;
use anyhow::{Context, Result, bail};
use std::path::Path;
use std::time::Duration;

/// Write settings to one device, report the read-back result and fail unless it applied.
async fn write_one(
    client: &AxeOsClient,
    device: &Device,
    update: &SettingsUpdate,
    restart: bool,
    format: OutputFormat,
    color: bool,
) -> Result<()> {
    let outcome = client.write_settings(update).await;
    let result = DeviceWrite::new(client, &device.name, &device.ip_address, outcome, restart).await;
    match format {
        OutputFormat::Json => print_json(&result.to_json(), true)?,
        OutputFormat::Text => result.print_text(color),
    }
    finish(std::slice::from_ref(&result), false, color)
}

pub async fn control(
    device: String,
    action: ControlAction,
    format: OutputFormat,
    color: bool,
    cache_dir: Option<&Path>,
) -> Result<()> {
    use crate::cache::{DeviceCache, get_cache_dir};
    use crate::output::{print_error, print_info, print_success};

    // Get cache directory, using default if not provided
    let cache_path = get_cache_dir(cache_dir)?;
    let cache_path_ref = cache_path.as_ref();

    // Load cache to find device
    let cache = DeviceCache::load(cache_path_ref).unwrap_or_else(|_| DeviceCache::new());

    // Find the device
    let device_info = if let Some(dev) = cache.find_device(&device) {
        dev
    } else {
        match format {
            OutputFormat::Json => {
                let output = serde_json::json!({
                    "success": false,
                    "error": format!("Device not found: {device}"),
                    "timestamp": chrono::Utc::now()
                });
                print_json(&output, true)?;
            }
            OutputFormat::Text => {
                print_error(&format!("Device not found: {device}"), color);
                print_info("Use 'axectl list' to see available devices", color);
            }
        }
        // A settings write that reached no device must not exit as a success.
        if matches!(
            action,
            ControlAction::SetFanSpeed { .. } | ControlAction::UpdateSettings { .. }
        ) {
            bail!("No settings were written");
        }
        return Ok(());
    };

    let client = AxeOsClient::with_timeout(&device_info.ip_address, Duration::from_secs(60))?;

    let result = match action {
        ControlAction::SetFanSpeed { speed, restart } => {
            let update = SettingsUpdate::fan_speed(speed)?;
            if format == OutputFormat::Text {
                print_info(
                    &format!(
                        "Setting fan speed to {speed}% (manual fan control) on {name}",
                        name = device_info.name
                    ),
                    color,
                );
            }
            return write_one(&client, &device_info, &update, restart, format, color).await;
        }
        ControlAction::Restart => {
            print_info(
                &format!("Restarting device {name}", name = device_info.name),
                color,
            );
            client.restart_system().await
        }
        ControlAction::UpdateSettings { settings, restart } => {
            let update = SettingsUpdate::from_json_str(&settings)?;
            if format == OutputFormat::Text {
                print_info(
                    &format!("Updating settings on {name}", name = device_info.name),
                    color,
                );
            }
            return write_one(&client, &device_info, &update, restart, format, color).await;
        }
        ControlAction::WifiScan => {
            print_info(
                &format!("Scanning WiFi networks on {name}", name = device_info.name),
                color,
            );
            match client.scan_wifi().await {
                Ok(scan_result) => Ok(crate::api::CommandResult {
                    success: true,
                    message: format!("Found {} WiFi networks", scan_result.networks.len()),
                    data: Some(
                        serde_json::to_value(&scan_result)
                            .context("Failed to serialize WiFi scan result")?,
                    ),
                    timestamp: chrono::Utc::now(),
                }),
                Err(e) => Ok(crate::api::CommandResult {
                    success: false,
                    message: format!("WiFi scan failed: {e}"),
                    data: None,
                    timestamp: chrono::Utc::now(),
                }),
            }
        }
        ControlAction::UpdateFirmware { firmware } => {
            print_info(
                &format!(
                    "Updating firmware on {} from {}",
                    device_info.name, firmware
                ),
                color,
            );
            client.update_firmware(&firmware).await
        }
        ControlAction::UpdateAxeOs { axeos } => {
            print_info(
                &format!(
                    "Updating AxeOS on {name} from {axeos}",
                    name = device_info.name
                ),
                color,
            );
            client.update_axeos(&axeos).await
        }
        ControlAction::ShowConfig => {
            // Get the full system info which contains all configuration
            let system_info = client.get_system_info().await?;

            // Create a command result with the configuration data
            Ok(crate::api::CommandResult {
                success: true,
                message: format!("Configuration for {}", device_info.name),
                data: Some(
                    serde_json::to_value(&system_info).context("Failed to serialize config")?,
                ),
                timestamp: chrono::Utc::now(),
            })
        }
    };

    match result {
        Ok(command_result) => match format {
            OutputFormat::Json => {
                print_json(&command_result, true)?;
            }
            OutputFormat::Text => {
                if command_result.success {
                    print_success(&command_result.message, color);

                    // Special handling for configuration display
                    if let Some(data) = &command_result.data {
                        // Check if this is a configuration response
                        if data.get("hostname").is_some() && data.get("pool_url").is_some() {
                            let config: SystemInfoResponse =
                                serde_json::from_value(data.clone())
                                    .context("Failed to read configuration")?;
                            println!("\n📋 Device Configuration:");
                            println!("────────────────────────");
                            print_config(&config, "");
                            println!("────────────────────────");
                        }
                        // WiFi scan results
                        else if let Some(networks) = data.get("networks") {
                            println!("WiFi Networks:");
                            if let Some(networks_array) = networks.as_array() {
                                for network in networks_array {
                                    if let (Some(ssid), Some(rssi)) =
                                        (network.get("ssid"), network.get("rssi"))
                                    {
                                        println!(
                                            "  {} ({}dBm)",
                                            ssid.as_str().unwrap_or("Unknown"),
                                            rssi.as_i64().unwrap_or(0)
                                        );
                                    }
                                }
                            }
                        }
                    }
                } else {
                    print_error(&command_result.message, color);
                }
            }
        },
        Err(e) => match format {
            OutputFormat::Json => {
                let output = serde_json::json!({
                    "success": false,
                    "error": e.to_string(),
                    "device": device_info.name,
                    "timestamp": chrono::Utc::now()
                });
                print_json(&output, true)?;
            }
            OutputFormat::Text => {
                print_error(&format!("Control command failed: {e}"), color);
            }
        },
    }

    Ok(())
}
