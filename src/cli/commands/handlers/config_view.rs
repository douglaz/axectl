//! Text view of a device's configuration, shared by `control show-config` and `bulk show-config`.

use crate::api::SystemInfoResponse;

fn or_dash<T: ToString>(value: Option<T>) -> String {
    value.map_or_else(|| "-".to_string(), |v| v.to_string())
}

fn yes_no(value: Option<bool>) -> &'static str {
    match value {
        Some(true) => "yes",
        Some(false) => "no",
        None => "-",
    }
}

/// Lines describing the configuration, grouped under section headings.
pub fn config_lines(info: &SystemInfoResponse) -> Vec<String> {
    let mut lines = Vec::new();

    lines.push("📱 Device Info:".to_string());
    lines.push(format!("  Hostname:       {value}", value = info.hostname));
    lines.push(format!(
        "  Firmware:       {value}",
        value = info.firmware_version
    ));
    lines.push(format!(
        "  ASIC Model:     {value}",
        value = info.asic_model
    ));

    lines.push(String::new());
    lines.push("🌐 Network:".to_string());
    lines.push(format!(
        "  WiFi SSID:      {value}",
        value = info.wifi_ssid.as_deref().unwrap_or("-")
    ));
    lines.push(format!(
        "  WiFi Status:    {value}",
        value = info.wifi_status.as_deref().unwrap_or("-")
    ));

    lines.push(String::new());
    lines.push("⛏️  Mining Pool:".to_string());
    lines.push(format!("  URL:            {value}", value = info.pool_url));
    lines.push(format!("  Port:           {value}", value = info.pool_port));
    lines.push(format!("  User:           {value}", value = info.pool_user));
    lines.push(format!(
        "  Connected:      {value}",
        value = yes_no(info.pool_connected)
    ));
    let fallback = match info.fallback_pool_url.as_deref() {
        Some(url) if !url.is_empty() => format!(
            "{url}:{port} ({user})",
            port = or_dash(info.fallback_pool_port),
            user = info.fallback_pool_user.as_deref().unwrap_or("-")
        ),
        Some(_) => "none".to_string(),
        None => "-".to_string(),
    };
    lines.push(format!("  Fallback pool:  {fallback}"));
    lines.push(format!(
        "  On fallback:    {value}",
        value = yes_no(info.using_fallback_pool)
    ));
    let shares = match (info.shares_accepted, info.shares_rejected) {
        (Some(accepted), Some(rejected)) => format!(
            "{accepted} accepted, {rejected} rejected ({percent} rejected)",
            percent = info
                .reject_percent
                .map_or_else(|| "-".to_string(), |p| format!("{p:.2}%"))
        ),
        _ => "-".to_string(),
    };
    lines.push(format!("  Shares:         {shares}"));

    lines.push(String::new());
    lines.push("⚙️  Hardware:".to_string());
    lines.push(format!(
        "  Frequency:      {value} MHz",
        value = info.frequency
    ));
    lines.push(format!(
        "  Core voltage:   {set} mV set, {actual} mV actual",
        set = info
            .core_voltage_mv
            .map_or_else(|| "-".to_string(), |v| format!("{v:.0}")),
        actual = info
            .core_voltage_actual_mv
            .map_or_else(|| "-".to_string(), |v| format!("{v:.0}"))
    ));
    lines.push(format!(
        "  Input voltage:  {value}",
        value = info.input_voltage_mv.map_or_else(
            || "-".to_string(),
            |mv| format!("{v:.2} V", v = mv / 1000.0)
        )
    ));
    lines.push(format!(
        "  Fan:            {percent}%, {rpm} rpm",
        percent = info
            .fan_percent
            .map_or_else(|| info.fanspeed.to_string(), |p| format!("{p:.0}")),
        rpm = or_dash(info.fan_rpm)
    ));
    lines
}

/// Print the configuration to stdout with each line indented by `indent`.
pub fn print_config(info: &SystemInfoResponse, indent: &str) {
    for line in config_lines(info) {
        if line.is_empty() {
            println!();
        } else {
            println!("{indent}{line}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::DeviceResponse;
    use crate::api::fake_device::nerdqaxe_v1_0_info;
    use anyhow::Result;

    #[test]
    fn test_labels_and_units() -> Result<()> {
        let info = DeviceResponse::from_json(&nerdqaxe_v1_0_info().to_string())?.to_unified_info();
        let text = config_lines(&info).join("\n");
        assert!(text.contains("Input voltage:  12.19 V"), "{text}");
        assert!(text.contains("Fan:            60%, 1719 rpm"), "{text}");
        assert!(
            text.contains("Core voltage:   1150 mV set, 998 mV actual"),
            "{text}"
        );
        assert!(text.contains("Connected:      yes"), "{text}");
        assert!(text.contains("Fallback pool:  none"), "{text}");
        assert!(
            text.contains("33531 accepted, 159 rejected (0.47% rejected)"),
            "{text}"
        );
        assert!(!text.contains("RPM"), "{text}");
        Ok(())
    }

    #[test]
    fn test_older_firmware_without_new_fields() -> Result<()> {
        let json = r#"{
            "deviceModel": "NerdQAxe+", "ASICModel": "BM1368", "macAddr": "11:22:33:44:55:66",
            "hostname": "old", "stratumURL": "pool.com", "stratumPort": 4334,
            "stratumUser": "user", "frequency": 450, "voltage": 5000, "fanspeed": 70,
            "temp": 58.0, "power": 16.2, "hashRate": 450.0, "uptimeSeconds": 3600,
            "sharesAccepted": 0, "sharesRejected": 0
        }"#;
        let info = DeviceResponse::from_json(json)?.to_unified_info();
        let text = config_lines(&info).join("\n");
        assert!(
            text.contains("Core voltage:   - mV set, - mV actual"),
            "{text}"
        );
        assert!(text.contains("Connected:      -"), "{text}");
        assert!(text.contains("Fallback pool:  -"), "{text}");
        assert!(text.contains("(- rejected)"), "{text}");
        assert!(text.contains("Fan:            70%, - rpm"), "{text}");
        Ok(())
    }
}
