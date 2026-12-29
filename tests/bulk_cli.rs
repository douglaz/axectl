//! Checks of the axectl binary that need its real stdout and exit status.

use anyhow::{Context, Result};
use std::process::Command;

/// A settings write to a named address with an empty device cache sends nothing, but still
/// reports that address in the JSON results and exits non-zero.
#[test]
fn test_write_to_named_address_with_empty_cache_fails() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let output = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(dir.path())
        .args([
            "bulk",
            "update-bitcoin-address",
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4",
            "--ip-address",
            "127.0.0.1:1",
            "--force",
        ])
        .output()?;

    assert!(
        !output.status.success(),
        "a write that reached no device exited 0"
    );
    let json: serde_json::Value =
        serde_json::from_slice(&output.stdout).context("stdout is one JSON document")?;
    assert_eq!(json["action"], "update_bitcoin_address");
    assert_eq!(json["total_devices"], 1);
    let results = json["results"].as_array().context("results is an array")?;
    assert_eq!(results.len(), 1);
    assert_eq!(results[0]["ip"], "127.0.0.1:1");
    assert_eq!(results[0]["status"], "error");
    assert_eq!(results[0]["success"], false);
    assert!(
        results[0]["error"]
            .as_str()
            .is_some_and(|e| e.contains("nothing was sent")),
        "{results:?}"
    );
    assert_eq!(json["summary"]["errors"], 1);
    assert_eq!(json["summary"]["success"], false);
    assert_eq!(json["successful"], 0);

    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("1 of 1 device(s) did not apply the change"),
        "{stderr}"
    );
    Ok(())
}

/// Firmware and AxeOS updates are refused with an error before any device gets a request, and
/// zero parallel updates is refused instead of crashing.
#[test]
fn test_updates_are_refused() -> Result<()> {
    let mut server = mockito::Server::new();
    let ota = server
        .mock("POST", mockito::Matcher::Any)
        .expect(0)
        .create();
    let dir = tempfile::tempdir()?;
    let mut cache = axectl::DeviceCache::new();
    cache.add_device(axectl::Device {
        name: "miner".to_string(),
        ip_address: server.host_with_port(),
        device_type: axectl::DeviceType::BitaxeGamma,
        serial_number: Some("AA:BB:CC:DD:EE:FF".to_string()),
        status: axectl::DeviceStatus::Online,
        discovered_at: chrono::Utc::now(),
        last_seen: chrono::Utc::now(),
        stats: None,
    });
    cache.save(dir.path())?;
    let refused = |args: &[&str]| -> Result<String> {
        let output = Command::new(env!("CARGO_BIN_EXE_axectl"))
            .args(["--format", "json", "--no-color", "--cache-dir"])
            .arg(dir.path())
            .args(args)
            .output()?;
        assert!(!output.status.success(), "{args:?} exited 0");
        Ok(String::from_utf8_lossy(&output.stderr).into_owned())
    };

    let url = "http://127.0.0.1/x.bin";
    for command in ["update-firmware", "update-axe-os"] {
        for args in [
            &["bulk", command, url, "--all", "--force"][..],
            &["control", "miner", command, url],
        ] {
            let stderr = refused(args)?;
            assert!(stderr.contains("nothing was sent"), "{stderr}");
        }
    }

    let stderr = refused(&["bulk", "update-firmware", url, "--all", "--parallel", "0"])?;
    assert!(stderr.contains("--parallel"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
    ota.assert();
    Ok(())
}

/// Every control command for a device that is not in the cache exits non-zero, also those that only
/// read, and still prints one JSON document.
#[test]
fn test_control_of_unknown_device_fails() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let url = "http://127.0.0.1/x.bin";
    let mut succeeded = Vec::new();
    for action in [
        &["wifi-scan"][..],
        &["show-config"],
        &["restart"],
        &["set-fan-speed", "50"],
        &["update-settings", r#"{"frequency": 525}"#],
        &["update-firmware", url],
        &["update-axe-os", url],
    ] {
        for format in ["json", "text"] {
            let output = Command::new(env!("CARGO_BIN_EXE_axectl"))
                .args(["--format", format, "--no-color", "--cache-dir"])
                .arg(dir.path())
                .args(["control", "missing"])
                .args(action)
                .output()?;
            if output.status.success() {
                succeeded.push((action[0], format));
            }
            if format == "json" {
                let json: serde_json::Value = serde_json::from_slice(&output.stdout)
                    .with_context(|| format!("{action:?} prints one JSON document"))?;
                assert_eq!(json["success"], false);
                assert_eq!(json["error"], "Device not found: missing");
            }
        }
    }
    assert_eq!(succeeded, [], "these exited 0");
    Ok(())
}

/// Empty bulk selections, failed restarts, and unmatched --ip-address on restart must exit non-zero.
#[test]
fn test_bulk_empty_and_restart_failures_exit_non_zero() -> Result<()> {
    let dir = tempfile::tempdir()?;
    // Empty cache
    let empty_cache = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(dir.path())
        .args(["bulk", "restart", "--all", "--force"])
        .output()?;
    assert!(!empty_cache.status.success(), "empty cache exited 0");

    // Failing miner in cache
    let mut server = mockito::Server::new();
    server
        .mock("GET", "/api/system/info")
        .with_body(r#"{"macAddr":"AA:BB:CC:DD:EE:FF"}"#)
        .create();
    server
        .mock("POST", "/api/system/restart")
        .with_status(500)
        .with_body("boom")
        .create();
    let mut cache = axectl::DeviceCache::new();
    cache.add_device(axectl::Device {
        name: "miner".to_string(),
        ip_address: server.host_with_port(),
        device_type: axectl::DeviceType::BitaxeGamma,
        serial_number: Some("AA:BB:CC:DD:EE:FF".to_string()),
        status: axectl::DeviceStatus::Online,
        discovered_at: chrono::Utc::now(),
        last_seen: chrono::Utc::now(),
        stats: None,
    });
    cache.save(dir.path())?;

    // Empty filter match (wrong type)
    let no_match = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(dir.path())
        .args(["bulk", "show-config", "--device-type", "nerdqaxe"])
        .output()?;
    assert!(!no_match.status.success(), "empty filter exited 0");

    // Failed restart
    let failed_restart = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(dir.path())
        .args(["bulk", "restart", "--all", "--force"])
        .output()?;
    assert!(!failed_restart.status.success(), "failed restart exited 0");

    // Unmatched explicit IP on restart
    let unmatched = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(dir.path())
        .args(["bulk", "restart", "--ip-address", "127.0.0.1:1", "--force"])
        .output()?;
    assert!(!unmatched.status.success(), "unmatched restart IP exited 0");
    let json: serde_json::Value = serde_json::from_slice(&unmatched.stdout)?;
    assert_eq!(json["results"][0]["ip"], "127.0.0.1:1");
    assert_eq!(json["results"][0]["success"], false);
    Ok(())
}
