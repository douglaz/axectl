//! Runs the `axectl` binary against a hostile or failing miner on loopback.

use anyhow::Result;
use axectl::{Device, DeviceCache, DeviceStatus, DeviceType};
use mockito::{Server, ServerGuard};
use serde_json::{Value, json};
use std::process::{Command, Output};
use tempfile::TempDir;

/// Escape sequences in both encodings, a line break and a right-to-left override.
const EVIL: &str = "a\u{1b}]0;owned\u{7}\u{9b}2J\r\n\u{061c}\u{202e}b";

fn info(changes: Value) -> Value {
    let mut info = json!({
        "ASICModel": "BM1370", "version": "v2.10.0", "macAddr": "AA:BB:CC:DD:EE:FF",
        "hostname": "miner", "stratumURL": "pool.example.com", "stratumPort": 3333,
        "stratumUser": "user", "frequency": 525, "voltage": 5000.0, "fanspeed": 60, "temp": 55.0,
        "power": 15.0, "hashRate": 1000.0, "uptimeSeconds": 60, "sharesAccepted": 1,
        "sharesRejected": 0
    });
    if let (Some(info), Value::Object(changes)) = (info.as_object_mut(), changes) {
        info.extend(changes);
    }
    info
}

/// A miner that gives `answer` for its info and refuses every write with an evil error text.
fn miner(answer: &Value) -> ServerGuard {
    let mut server = Server::new();
    server
        .mock("GET", "/api/system/info")
        .with_body(answer.to_string())
        .create();
    for (method, path) in [("PATCH", "/api/system"), ("POST", "/api/system/restart")] {
        let refusal = server.mock(method, path).with_status(500);
        refusal.with_body(EVIL).create();
    }
    server
}

fn cache(name: &str, address: String) -> Result<TempDir> {
    let dir = tempfile::tempdir()?;
    let mut cache = DeviceCache::new();
    cache.add_device(Device {
        name: name.to_string(),
        ip_address: address,
        device_type: DeviceType::BitaxeGamma,
        serial_number: Some("AA:BB:CC:DD:EE:FF".to_string()),
        status: DeviceStatus::Online,
        discovered_at: chrono::Utc::now(),
        last_seen: chrono::Utc::now(),
        stats: None,
    });
    cache.save(dir.path())?;
    Ok(dir)
}

fn axectl(cache: &TempDir, args: &[&str]) -> Result<Output> {
    Ok(Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--no-color", "--cache-dir"])
        .arg(cache.path())
        .args(args)
        .output()?)
}

fn text(output: &Output) -> String {
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    format!("{stdout}\n{stderr}")
}

#[test]
fn test_device_text_cannot_control_the_terminal() -> Result<()> {
    let evil = json!({"hostname": EVIL, "stratumURL": EVIL, "ssid": EVIL});
    let mut server = miner(&info(evil));
    let networks = json!([{"ssid": EVIL, "rssi": -1, "channel": 1, "encryption": "x"}]);
    server
        .mock("GET", "/api/system/wifi/scan")
        .with_body(json!({ "networks": networks }).to_string())
        .create();
    // The name is as an older axectl cached it.
    let cache = cache(EVIL, server.host_with_port())?;
    let address = server.host_with_port();
    let settings = r#"{"hostname": "new"}"#;
    let mut unsafe_output = Vec::new();
    for args in [
        &["control", &address, "show-config"][..],
        &["control", &address, "wifi-scan"],
        &["control", &address, "restart"],
        &["control", &address, "update-settings", settings],
        &["bulk", "show-config", "--all"],
        &["bulk", "wifi-scan", "--all"],
        &["list"],
        &["list", "--no-stats"],
    ] {
        let output = text(&axectl(&cache, args)?);
        assert!(output.contains(['a', 'b']), "{args:?} printed nothing");
        if output.contains(|c: char| (c.is_control() && c != '\n') || c == '\u{202e}') {
            unsafe_output.push(args.join(" "));
        }
    }
    assert_eq!(unsafe_output, [""; 0]);
    Ok(())
}

#[test]
fn test_oversized_answers_are_refused() -> Result<()> {
    let padding = "x".repeat(4 * 1024 * 1024);
    let server = miner(&info(json!({ "pad": padding })));
    let cache = cache("m", server.host_with_port())?;
    let output = axectl(&cache, &["control", "m", "show-config"])?;
    assert!(!output.status.success(), "4 MiB were accepted");
    assert!(text(&output).contains("larger than"), "{}", text(&output));
    Ok(())
}

#[test]
fn test_refused_restart_exits_non_zero() -> Result<()> {
    let server = miner(&info(json!({})));
    let cache = cache("m", server.host_with_port())?;
    for format in ["text", "json"] {
        let output = axectl(&cache, &["--format", format, "control", "m", "restart"])?;
        assert!(!output.status.success(), "{format}: {}", text(&output));
        if format == "json" {
            let json: Value = serde_json::from_slice(&output.stdout)?;
            assert_eq!(json["success"], false);
        }
    }
    Ok(())
}

/// The refusal comes before anything is sent. TEST-NET-1 stands for a public network.
#[test]
fn test_public_networks_are_not_scanned() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let args = ["discover", "--no-mdns", "--network", "192.0.2.0/30"];
    let output = axectl(&dir, &args)?;
    assert!(!output.status.success(), "{}", text(&output));
    assert!(text(&output).contains("Refusing to scan"));
    Ok(())
}

#[test]
fn test_zero_intervals_are_refused() -> Result<()> {
    for args in [
        &["list", "--watch", "--interval", "0"][..],
        &["monitor", "--interval", "0"],
        &["monitor", "--discover", "--discover-interval", "0"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_axectl"))
            .args(args)
            .output()?;
        assert!(!output.status.success(), "{args:?} exited 0");
    }
    Ok(())
}
