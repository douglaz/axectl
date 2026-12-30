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

#[test]
fn test_bulk_update_bitcoin_address_rotates_fallback_and_refuses_non_address() -> Result<()> {
    use axectl::{Device, DeviceCache, DeviceStatus, DeviceType};
    use chrono::Utc;

    let old_addr = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";
    let new_addr = "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";

    // Device with a Bitcoin address fallback pool: both primary and fallback rotate.
    let mut server = mockito::Server::new();
    let before = serde_json::json!({
        "ASICModel": "BM1370",
        "deviceModel": "NerdQAxe++",
        "version": "v1.0.35",
        "macAddr": "AA:BB:CC:DD:EE:02",
        "hostname": "nerdqaxe12",
        "stratumURL": "pool.example.com",
        "stratumPort": 3333,
        "stratumUser": format!("{old_addr}.nerdqaxe12"),
        "fallbackStratumURL": "backup.example.com",
        "fallbackStratumPort": 3333,
        "fallbackStratumUser": format!("{old_addr}.nerdqaxe12"),
        "frequency": 600,
        "voltage": 12000.0,
        "fanspeed": 50,
        "temp": 55.0,
        "power": 80.0,
        "hashRate": 4800.0,
        "uptimeSeconds": 1000,
        "sharesAccepted": 100,
        "sharesRejected": 0
    });
    let mut after = before.clone();
    after["stratumUser"] = serde_json::json!(format!("{new_addr}.nerdqaxe12"));
    after["fallbackStratumUser"] = serde_json::json!(format!("{new_addr}.nerdqaxe12"));

    let _get_before = server
        .mock("GET", "/api/system/info")
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(before.to_string())
        .expect(1)
        .create();
    let patch_mock = server
        .mock("PATCH", "/api/system")
        .match_body(mockito::Matcher::PartialJson(serde_json::json!({
            "stratumUser": format!("{new_addr}.nerdqaxe12"),
            "fallbackStratumUser": format!("{new_addr}.nerdqaxe12")
        })))
        .with_status(200)
        .expect(1)
        .create();
    let _get_after = server
        .mock("GET", "/api/system/info")
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(after.to_string())
        .expect(1)
        .create();

    let cache_dir = tempfile::tempdir()?;
    let mut cache = DeviceCache::new();
    cache.add_device(Device {
        name: "nerdqaxe12".to_string(),
        ip_address: server.host_with_port(),
        device_type: DeviceType::NerdqaxePlus,
        serial_number: Some("AA:BB:CC:DD:EE:02".to_string()),
        status: DeviceStatus::Online,
        discovered_at: Utc::now(),
        last_seen: Utc::now(),
        stats: None,
    });
    cache.save(cache_dir.path())?;

    let out = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--no-color", "--cache-dir"])
        .arg(cache_dir.path())
        .args([
            "bulk",
            "update-bitcoin-address",
            new_addr,
            "--all",
            "--force",
        ])
        .output()?;
    assert!(
        out.status.success(),
        "stdout: {}
stderr: {}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    patch_mock.assert();

    // Device with a non-address fallback user: refused before sending any PATCH, non-zero exit.
    let mut bad_server = mockito::Server::new();
    let mut bad_info = before.clone();
    bad_info["fallbackStratumUser"] = serde_json::json!("alice.worker1");
    let _bad_get = bad_server
        .mock("GET", "/api/system/info")
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(bad_info.to_string())
        .create();
    let bad_patch = bad_server.mock("PATCH", "/api/system").expect(0).create();

    let bad_cache_dir = tempfile::tempdir()?;
    let mut bad_cache = DeviceCache::new();
    bad_cache.add_device(Device {
        name: "nerdqaxe12".to_string(),
        ip_address: bad_server.host_with_port(),
        device_type: DeviceType::NerdqaxePlus,
        serial_number: Some("AA:BB:CC:DD:EE:02".to_string()),
        status: DeviceStatus::Online,
        discovered_at: Utc::now(),
        last_seen: Utc::now(),
        stats: None,
    });
    bad_cache.save(bad_cache_dir.path())?;

    let out = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--no-color", "--cache-dir"])
        .arg(bad_cache_dir.path())
        .args([
            "bulk",
            "update-bitcoin-address",
            new_addr,
            "--all",
            "--force",
        ])
        .output()?;
    assert!(
        !out.status.success(),
        "must fail when fallback user is not an address"
    );
    bad_patch.assert();

    // Device returns 200 on PATCH but read-back still reports the old fallback user:
    // command must fail non-zero and must not report fallback_pool_user as applied.
    let mut stale_server = mockito::Server::new();
    let mut stale_after = before.clone();
    stale_after["stratumUser"] = serde_json::json!(format!("{new_addr}.nerdqaxe12"));
    // fallbackStratumUser intentionally stays at old_addr!
    let _stale_get1 = stale_server
        .mock("GET", "/api/system/info")
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(before.to_string())
        .expect(1)
        .create();
    let stale_patch = stale_server
        .mock("PATCH", "/api/system")
        .with_status(200)
        .expect(1)
        .create();
    let _stale_get2 = stale_server
        .mock("GET", "/api/system/info")
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(stale_after.to_string())
        .expect(1)
        .create();

    let stale_cache_dir = tempfile::tempdir()?;
    let mut stale_cache = DeviceCache::new();
    stale_cache.add_device(Device {
        name: "nerdqaxe12".to_string(),
        ip_address: stale_server.host_with_port(),
        device_type: DeviceType::NerdqaxePlus,
        serial_number: Some("AA:BB:CC:DD:EE:02".to_string()),
        status: DeviceStatus::Online,
        discovered_at: Utc::now(),
        last_seen: Utc::now(),
        stats: None,
    });
    stale_cache.save(stale_cache_dir.path())?;

    let out = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--format", "json", "--no-color", "--cache-dir"])
        .arg(stale_cache_dir.path())
        .args([
            "bulk",
            "update-bitcoin-address",
            new_addr,
            "--all",
            "--force",
        ])
        .output()?;
    assert!(
        !out.status.success(),
        "must exit non-zero when read-back keeps old fallback pool user"
    );
    stale_patch.assert();
    let report: serde_json::Value = serde_json::from_slice(&out.stdout)?;
    assert_eq!(report["results"][0]["success"], false);
    assert!(
        report["results"][0].get("fallback_pool_user").is_none(),
        "unverified fallback_pool_user must not be emitted: {report}"
    );
    Ok(())
}

#[test]
fn test_unconfirmed_bulk_and_conflicting_all_flags_fail() -> Result<()> {
    use axectl::{Device, DeviceCache, DeviceStatus, DeviceType};
    use chrono::Utc;

    let mut server = mockito::Server::new();
    let restart_mock = server
        .mock("POST", "/api/system/restart")
        .expect(0)
        .create();
    let cache_dir = tempfile::tempdir()?;
    let mut cache = DeviceCache::new();
    cache.add_device(Device {
        name: "nerdqaxe12".to_string(),
        ip_address: server.host_with_port(),
        device_type: DeviceType::NerdqaxePlus,
        serial_number: Some("AA:BB:CC:DD:EE:02".to_string()),
        status: DeviceStatus::Online,
        discovered_at: Utc::now(),
        last_seen: Utc::now(),
        stats: None,
    });
    cache.save(cache_dir.path())?;

    // Non-interactive stdin without --force must exit non-zero and send nothing.
    let out = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--no-color", "--cache-dir"])
        .arg(cache_dir.path())
        .args(["bulk", "restart", "--all"])
        .stdin(std::process::Stdio::null())
        .output()?;
    assert!(
        !out.status.success(),
        "unconfirmed bulk restart must exit non-zero"
    );

    // --all must conflict with --device-type and --ip-address.
    let out = Command::new(env!("CARGO_BIN_EXE_axectl"))
        .args(["--no-color", "--cache-dir"])
        .arg(cache_dir.path())
        .args([
            "bulk",
            "restart",
            "--all",
            "--device-type",
            "nerdqaxe-plus",
            "--force",
        ])
        .output()?;
    assert!(
        !out.status.success(),
        "--all with --device-type must be rejected"
    );
    restart_mock.assert();

    // Non-finite and non-positive alert thresholds must be rejected.
    for bad in ["nan", "0", "-5", "inf"] {
        let out = Command::new(env!("CARGO_BIN_EXE_axectl"))
            .args(["--no-color", "--cache-dir"])
            .arg(cache_dir.path())
            .args(["monitor", "--temp-alert", bad])
            .output()?;
        assert!(!out.status.success(), "--temp-alert {bad} must be rejected");
    }
    Ok(())
}
