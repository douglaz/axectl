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

/// A device that answers a firmware update with an HTTP error did not start one, and zero
/// parallel updates is refused instead of crashing.
#[test]
fn test_refused_firmware_update_is_reported_as_failed() -> Result<()> {
    let mut server = mockito::Server::new();
    let ota = server
        .mock("POST", "/api/system/OTA")
        .with_status(500)
        .with_body("no space")
        .expect(1)
        .create();
    let dir = tempfile::tempdir()?;
    let mut cache = axectl::DeviceCache::new();
    cache.add_device(axectl::Device {
        name: "miner".to_string(),
        ip_address: server.host_with_port(),
        device_type: axectl::DeviceType::BitaxeGamma,
        serial_number: None,
        status: axectl::DeviceStatus::Online,
        discovered_at: chrono::Utc::now(),
        last_seen: chrono::Utc::now(),
        stats: None,
    });
    cache.save(dir.path())?;
    let update = |parallel: &str| {
        Command::new(env!("CARGO_BIN_EXE_axectl"))
            .args(["--format", "json", "--no-color", "--cache-dir"])
            .arg(dir.path())
            .args(["bulk", "update-firmware", "http://127.0.0.1/x.bin"])
            .args(["--all", "--force", "--parallel", parallel])
            .output()
    };

    let output = update("1")?;
    let json: serde_json::Value =
        serde_json::from_slice(&output.stdout).context("stdout is one JSON document")?;
    assert_eq!(json["results"][0]["success"], false);
    assert!(
        json["results"][0]["error"]
            .as_str()
            .is_some_and(|e| e.contains("no space")),
        "{json}"
    );

    let refused = update("0")?;
    assert!(!refused.status.success());
    let stderr = String::from_utf8_lossy(&refused.stderr);
    assert!(stderr.contains("--parallel"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
    ota.assert();
    Ok(())
}
