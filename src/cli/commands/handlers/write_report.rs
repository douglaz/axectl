//! Reporting for settings writes: per-device status, restart notes and the exit status.

use crate::api::settings::restart_note;
use crate::api::{AxeOsClient, WriteOutcome, WriteStatus};
use crate::output::{print_error, print_info, print_success, print_warning};
use anyhow::{Result, bail};
use serde_json::{Map, Value, json};

/// The result of a settings write to one device, and any restart that followed it.
pub struct DeviceWrite {
    pub name: String,
    pub ip: String,
    pub outcome: WriteOutcome,
    /// `None` when no restart was asked for or the change did not apply.
    pub restarted: Option<bool>,
    pub restart_error: Option<String>,
    /// Command-specific JSON fields (for example the pool user that was set).
    pub extra: Map<String, Value>,
}

impl DeviceWrite {
    /// Record a write, restarting the device afterwards only when asked to and only
    /// when the device applied the change.
    pub async fn new(
        client: &AxeOsClient,
        name: &str,
        ip: &str,
        outcome: WriteOutcome,
        restart: bool,
    ) -> Self {
        let (restarted, restart_error) = if restart && outcome.is_updated() {
            match client.restart_system().await {
                Ok(result) if result.success => (Some(true), None),
                Ok(result) => (Some(false), Some(result.message)),
                Err(e) => (Some(false), Some(format!("{e:#}"))),
            }
        } else {
            (None, None)
        };
        Self {
            name: name.to_string(),
            ip: ip.to_string(),
            outcome,
            restarted,
            restart_error,
            extra: Map::new(),
        }
    }

    /// A requested target that no write was sent to.
    pub fn not_written(ip: &str, reason: &str) -> Self {
        Self::device_error(ip, ip, reason)
    }

    /// A known device that failed before a request could be sent.
    pub fn device_error(name: &str, ip: &str, reason: &str) -> Self {
        Self {
            name: name.to_string(),
            ip: ip.to_string(),
            outcome: WriteOutcome::error(reason),
            restarted: None,
            restart_error: None,
            extra: Map::new(),
        }
    }

    pub fn with_extra(mut self, key: &str, value: Value) -> Self {
        self.extra.insert(key.to_string(), value);
        self
    }

    /// Applied, and restarted if a restart was asked for.
    pub fn ok(&self) -> bool {
        self.outcome.is_updated() && self.restarted != Some(false)
    }

    pub fn to_json(&self) -> Value {
        let mut value = json!({
            "device": self.name,
            "ip": self.ip,
            "status": self.outcome.status,
            "success": self.ok(),
            "fields": self.outcome.fields,
            "restart_required_for": self.outcome.restart_required_for,
            "restarted": self.restarted,
            "restart_error": self.restart_error,
            "error": self.outcome.error,
        });
        if let Some(object) = value.as_object_mut() {
            object.extend(self.extra.clone());
        }
        value
    }

    pub fn print_text(&self, color: bool) {
        let label = format!(
            "{name} ({ip}): {status}",
            name = self.name,
            ip = self.ip,
            status = self.outcome.status.label()
        );
        match self.outcome.status {
            WriteStatus::Updated => print_success(&label, color),
            WriteStatus::NotApplied => print_error(&label, color),
            WriteStatus::Error => print_error(
                &format!(
                    "{label}: {error}",
                    error = self.outcome.error.as_deref().unwrap_or("unknown error")
                ),
                color,
            ),
        }
        for field in &self.outcome.fields {
            eprintln!("    {line}", line = field.describe());
        }
        match (self.restarted, &self.restart_error) {
            (Some(true), _) => print_info(
                &format!("{name} is restarting to apply the change", name = self.name),
                color,
            ),
            (Some(false), error) => print_error(
                &format!(
                    "{name} applied the change but the restart failed: {error}",
                    name = self.name,
                    error = error.as_deref().unwrap_or("unknown error")
                ),
                color,
            ),
            (None, _) if !self.outcome.restart_required_for.is_empty() => print_warning(
                &format!(
                    "{note}. Re-run with --restart, or run 'axectl control {name} restart'.",
                    note = restart_note(&self.outcome.restart_required_for, &self.name),
                    name = self.name
                ),
                color,
            ),
            _ => {}
        }
    }
}

/// Counts for JSON output.
pub fn summary_json(results: &[DeviceWrite]) -> Value {
    let count = |status: WriteStatus| {
        results
            .iter()
            .filter(|r| r.outcome.status == status)
            .count()
    };
    json!({
        "updated": count(WriteStatus::Updated),
        "not_applied": count(WriteStatus::NotApplied),
        "errors": count(WriteStatus::Error),
        "restart_failed": results.iter().filter(|r| r.restarted == Some(false)).count(),
        "success": results.iter().all(DeviceWrite::ok),
    })
}

/// Print the closing line in text mode and fail (exit non-zero) unless every device
/// applied the change and every requested restart was sent.
pub fn finish(results: &[DeviceWrite], text: bool, color: bool) -> Result<()> {
    let total = results.len();
    let not_applied = results.iter().filter(|r| !r.outcome.is_updated()).count();
    let restart_failed = results
        .iter()
        .filter(|r| r.restarted == Some(false))
        .count();
    if not_applied == 0 && restart_failed == 0 {
        if text {
            print_success(
                &format!(
                    "Updated {total} of {total} device(s), checked by reading the settings back"
                ),
                color,
            );
        }
        return Ok(());
    }
    let mut problems = Vec::new();
    if not_applied > 0 {
        problems.push(format!(
            "{not_applied} of {total} device(s) did not apply the change"
        ));
    }
    if restart_failed > 0 {
        problems.push(format!("{restart_failed} restart(s) failed"));
    }
    bail!("{problems}", problems = problems.join("; "))
}
