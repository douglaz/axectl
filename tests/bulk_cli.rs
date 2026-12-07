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
            "bc1qnew",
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
