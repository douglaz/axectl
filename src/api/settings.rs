//! Settings writes for `PATCH /api/system`.
//!
//! The key names below come from the firmware PATCH handlers, not from guesses:
//! - AxeOS (ESP-Miner) `main/http_server/http_server.c` `PATCH_update_settings` and the
//!   `rest_name` table in `main/nvs_config.c`. Releases up to v2.14 take flat
//!   `stratumURL`/`stratumUser`/... keys; v2.15 and later take a `pools` array instead.
//!   The manual fan key is `fanspeed` up to v2.10 and `manualFanSpeed` from v2.11.
//! - NerdQAxe++ (ESP-Miner-NerdQAxePlus) `main/http_server/handler_system.cpp`
//!   `PATCH_update_settings` (and `StratumManager::saveSettings` on newer releases).
//!   v1.0.x takes `fanspeed` for the manual fan speed; v1.1 takes `manualFanSpeed`.
//!
//! Both firmwares ignore keys they do not know and still answer HTTP 200, so every write
//! is followed by a read of `/api/system/info` and a per-field comparison.

use anyhow::{Result, bail, ensure};
use serde::Serialize;
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashSet};

use super::models::{CommandResult, clean_text};

/// A JSON object of firmware setting names to values.
pub type SettingsMap = Map<String, Value>;

/// Every key read by a supported firmware's PATCH handler.
const KNOWN_KEYS: &[&str] = &[
    // Both firmwares
    "ssid",
    "wifiPass",
    "hostname",
    "stratumURL",
    "stratumPort",
    "stratumUser",
    "stratumPassword",
    "fallbackStratumURL",
    "fallbackStratumPort",
    "fallbackStratumUser",
    "fallbackStratumPassword",
    "stratumProtocol",
    "fallbackStratumProtocol",
    "stratumTLS",
    "fallbackStratumTLS",
    "frequency",
    "coreVoltage",
    "autofanspeed",
    "fanspeed",
    "manualFanSpeed",
    "invertscreen",
    // AxeOS
    "otaButtonRequired",
    "useNTP",
    "pools",
    "primaryPoolIndex",
    "secondaryPoolIndex",
    "useFallbackStratum",
    "stratumSuggestedDifficulty",
    "stratumExtranonceSubscribe",
    "stratumCert",
    "stratumDecodeCoinbase",
    "stratumV2ChannelType",
    "stratumV2AuthorityPubkey",
    "fallbackStratumV2ChannelType",
    "fallbackStratumV2AuthorityPubkey",
    // AxeOS v2.15+ pool entry fields, accepted flat and sent inside `pools`
    "stratumShareWarning",
    "stratumV2RequireAuth",
    "fallbackStratumShareWarning",
    "fallbackStratumV2RequireAuth",
    "fallbackStratumSuggestedDifficulty",
    "fallbackStratumExtranonceSubscribe",
    "fallbackStratumCert",
    "fallbackStratumDecodeCoinbase",
    "overclockEnabled",
    "display",
    "rotation",
    "displayOffset",
    "displayTimeout",
    "minFanSpeed",
    "temptarget",
    "overheat_mode",
    "useCustomWWW",
    "statsFrequency",
    // NerdQAxe++
    "jobInterval",
    "stratumDifficulty",
    "flipscreen",
    "overheat_temp",
    "invertfanpolarity",
    "autofanpolarity",
    "autoscreenoff",
    "stratum_keep",
    "pidTargetTemp",
    "pidP",
    "pidI",
    "pidD",
    "vrFrequency",
    "fans",
    "poolMode",
    "poolBalance",
    "stratumEnonceSubscribe",
    "fallbackStratumEnonceSubscribe",
    "sv2AuthorityPubkey",
    "fallbackSv2AuthorityPubkey",
    "sv2ChannelType",
    "fallbackSv2ChannelType",
];

/// Names that no firmware reads (older axectl names and common guesses), with the
/// firmware key to use instead. These are refused rather than mapped: a guess such as
/// `password` could mean the WiFi or the pool password.
const ALIASES: &[(&str, &str)] = &[
    ("pool_url", "stratumURL"),
    ("poolurl", "stratumURL"),
    ("poolURL", "stratumURL"),
    ("pool_port", "stratumPort"),
    ("poolport", "stratumPort"),
    ("poolPort", "stratumPort"),
    ("pool_user", "stratumUser"),
    ("pooluser", "stratumUser"),
    ("poolUser", "stratumUser"),
    ("pool_password", "stratumPassword"),
    ("poolpassword", "stratumPassword"),
    ("pool_pass", "stratumPassword"),
    ("password", "stratumPassword (pool) or wifiPass (WiFi)"),
    ("fallback_pool_url", "fallbackStratumURL"),
    ("fallback_pool_port", "fallbackStratumPort"),
    ("fallback_pool_user", "fallbackStratumUser"),
    ("fallback_pool_password", "fallbackStratumPassword"),
    ("frequencyvalue", "frequency"),
    ("frequency_value", "frequency"),
    ("voltagevalue", "coreVoltage"),
    ("voltage_value", "coreVoltage"),
    ("voltage", "coreVoltage"),
    ("core_voltage", "coreVoltage"),
    ("corevoltage", "coreVoltage"),
    ("fan_speed", "fanspeed"),
    ("fanSpeed", "fanspeed"),
    ("auto_fan_speed", "autofanspeed"),
    ("wifi_ssid", "ssid"),
    ("wifiSSID", "ssid"),
    ("wifi_password", "wifiPass"),
    ("wifi_pass", "wifiPass"),
    ("wifipass", "wifiPass"),
];

/// Keys whose value must be a JSON string.
const STRING_KEYS: &[&str] = &[
    "ssid",
    "wifiPass",
    "hostname",
    "stratumURL",
    "stratumUser",
    "stratumPassword",
    "fallbackStratumURL",
    "fallbackStratumUser",
    "fallbackStratumPassword",
];

/// Keys, including fields of `fans` entries, whose value must be a whole number, with the
/// smallest and largest value axectl sends. The voltage and temperature ranges leave room
/// around the stock settings of the supported boards; they are not a tuning recommendation.
const INTEGER_KEYS: &[(&str, u64, u64)] = &[
    ("stratumPort", 1, 65535),
    ("fallbackStratumPort", 1, 65535),
    // mV
    ("coreVoltage", 900, 1300),
    // percent
    ("fanspeed", MIN_FAN_PERCENT, 100),
    ("manualFanSpeed", MIN_FAN_PERCENT, 100),
    ("minFanSpeed", MIN_FAN_PERCENT, 100),
    ("manualSpeed", MIN_FAN_PERCENT, 100),
    // °C at which the firmware shuts the miner down
    ("overheat_temp", 40, 85),
    ("overheatTemp", 40, 85),
    // °C the automatic fan control aims for
    ("temptarget", 35, 75),
    ("pidTargetTemp", 35, 75),
    ("targetTemp", 35, 75),
    // telemetry sampling interval in seconds (0 disables)
    ("statsFrequency", 0, 86400),
    // NerdQAxe++ VRM switching frequency in Hz
    ("vrFrequency", 1, 100_000),
];

/// Lowest fan percentage axectl sends. Many 4-wire fans stall below about 20 %. That is a rule of
/// thumb, not a value measured on these boards.
const MIN_FAN_PERCENT: u64 = 20;

/// ASIC frequencies axectl sends, in MHz.
const FREQUENCY_MHZ: std::ops::RangeInclusive<f64> = 50.0..=1000.0;

/// Largest PID gain NerdQAxe++ v1.1 represents (scaled by 100 into uint16_t).
const MAX_PID_GAIN: f64 = 655.35;

/// Write-only keys: never shown in output and never present in `/api/system/info`.
const SECRET_KEYS: &[&str] = &["wifiPass", "stratumPassword", "fallbackStratumPassword"];

/// Fields of one AxeOS (v2.15+) `pools` entry (`validate_pool_json` / `update_pool_nvs`).
const POOL_FIELDS: &[&str] = &[
    "stratumProtocol",
    "stratumURL",
    "stratumPort",
    "stratumUser",
    "stratumPassword",
    "stratumSuggestedDifficulty",
    "stratumExtranonceSubscribe",
    "stratumTLS",
    "stratumCert",
    "stratumDecodeCoinbase",
    "stratumShareWarning",
    "stratumV2ChannelType",
    "stratumV2AuthorityPubkey",
    "stratumV2RequireAuth",
];

/// Both spellings of the manual fan speed; translated to the device's own key.
const FAN_KEYS: &[&str] = &["fanspeed", "manualFanSpeed"];

/// Fields of one NerdQAxe++ v1.1 `fans` entry, and of its `pid` object (`PATCH_update_settings`).
const FAN_ENTRY_FIELDS: &[&str] = &["mode", "manualSpeed", "overheatTemp", "pid"];
const FAN_PID_FIELDS: &[&str] = &["targetTemp", "p", "i", "d"];

/// AxeOS answers `*****` for a stored pool password and keeps the old one when it is sent back.
const KEEP_PASSWORD: &str = "*****";

/// Shown in place of a secret value.
const HIDDEN: &str = "(hidden)";

/// How a device expects settings, detected from its `/api/system/info` answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Dialect {
    /// AxeOS v2.15+: pool settings go in a `pools` array and apply without a restart.
    pub pools_array: bool,
    /// Key that sets the manual fan speed: `manualFanSpeed` or the older `fanspeed`.
    pub manual_fan_key: &'static str,
}

impl Dialect {
    pub fn detect(info: &Value) -> Self {
        Self {
            pools_array: info.get("pools").is_some_and(Value::is_array),
            manual_fan_key: if info.get("manualFanSpeed").is_some() {
                "manualFanSpeed"
            } else {
                "fanspeed"
            },
        }
    }
}

/// A validated set of settings, keyed by firmware setting names.
#[derive(Debug, Clone, PartialEq)]
pub struct SettingsUpdate {
    values: SettingsMap,
}

impl SettingsUpdate {
    /// Parse a JSON object string such as `{"stratumUser": "bc1q....worker"}`.
    pub fn from_json_str(settings: &str) -> Result<Self> {
        let value: Value = serde_json::from_str(settings)
            .map_err(|e| anyhow::anyhow!("Invalid settings JSON: {e}"))?;
        Self::from_value(&value)
    }

    /// Validate a JSON object of settings. Old axectl names and unknown keys are refused.
    pub fn from_value(value: &Value) -> Result<Self> {
        let Some(object) = value.as_object() else {
            bail!(
                "Settings must be a JSON object, for example {{\"stratumURL\": \"pool.example.com\", \"stratumPort\": 3333}}"
            );
        };
        ensure!(!object.is_empty(), "No settings given");

        // An empty fallback URL turns the fallback pool off, so its other fields may be blank.
        let clears_fallback = object.get("fallbackStratumURL") == Some(&json!(""));
        let mut problems = Vec::new();
        for (key, val) in object {
            if let Some((_, replacement)) = ALIASES.iter().find(|(alias, _)| alias == key) {
                problems.push(format!(
                    "'{key}' is not a firmware setting name; use {replacement}"
                ));
                continue;
            }
            if !KNOWN_KEYS.contains(&key.as_str()) {
                problems.push(format!(
                    "'{key}' is not a setting any supported firmware reads"
                ));
                continue;
            }
            if clears_fallback
                && key.starts_with("fallbackStratum")
                && (val == &json!("") || val == &json!(0))
            {
                continue;
            }
            if let Some(problem) = check_value(key, val) {
                problems.push(problem);
            }
        }
        if object.contains_key("pools") && object.keys().any(|k| pool_target(k).is_some()) {
            problems.push(
                "give either a 'pools' array or the flat stratum*/fallbackStratum* keys, not both"
                    .to_string(),
            );
        }
        let fan_keys = object
            .keys()
            .filter(|k| FAN_KEYS.contains(&k.as_str()))
            .count();
        if fan_keys > 1 {
            problems.push("give the manual fan speed once ('fanspeed' or 'manualFanSpeed')".into());
        }
        if clears_fallback && object.get("useFallbackStratum").is_some_and(is_truthy_flag) {
            problems.push(
                "cannot enable 'useFallbackStratum' while clearing 'fallbackStratumURL'".into(),
            );
        }
        // Otherwise the fan runs at whatever speed the device has stored, which can be 0.
        let manual = object
            .get("autofanspeed")
            .is_some_and(|v| v == &json!(0) || v == &json!(false));
        if manual && fan_keys == 0 {
            problems.push("manual fan control (autofanspeed 0) also needs 'fanspeed'".into());
        }
        if !problems.is_empty() {
            bail!(
                "Refusing settings, nothing was sent:\n  - {list}\nSetting names are the firmware's own, for example stratumURL, stratumPort, stratumUser, stratumPassword, fallbackStratumURL, ssid, wifiPass, hostname, frequency, coreVoltage, fanspeed, autofanspeed.",
                list = problems.join("\n  - ")
            );
        }

        let mut values = object.clone();
        // NerdQAxe++ reads autofanspeed as a number (0 manual, 1 auto, 2 PID); AxeOS takes
        // a bool or 0/1. Send a number so both accept it.
        if let Some(auto) = values.get_mut("autofanspeed")
            && let Some(flag) = auto.as_bool()
        {
            *auto = json!(u8::from(flag));
        }
        Ok(Self { values })
    }

    /// Set the primary pool user (worker name).
    pub fn pool_user(user: &str) -> Self {
        let mut values = SettingsMap::new();
        values.insert("stratumUser".to_string(), json!(user));
        Self { values }
    }

    /// Build a payout-address rotation update from the device's current `/api/system/info`.
    /// Updates `stratumUser` to `<new_address>.<hostname>` and, when a fallback pool user is
    /// configured with a different Bitcoin address, updates `fallbackStratumUser` in the same
    /// request. Fails closed if the hostname is missing/invalid or if a non-empty fallback user
    /// does not start with a recognizable Bitcoin address (so callers do not silently report
    /// success while the fallback pool keeps paying an old address or account).
    pub fn for_payout_address(
        current: &Value,
        new_address: &str,
    ) -> Result<(Self, String, Option<String>)> {
        crate::api::address::ensure_payout_address(new_address)?;
        let raw_hostname = current
            .get("hostname")
            .and_then(Value::as_str)
            .ok_or_else(|| {
                anyhow::anyhow!("the device did not report its hostname, nothing was sent")
            })?;
        let hostname = raw_hostname.trim();
        if !is_hostname(hostname) {
            bail!(
                "the device reported an invalid hostname '{}', nothing was sent",
                crate::api::clean_text(raw_hostname)
            );
        }
        let primary_user = format!("{new_address}.{hostname}");
        let mut map = serde_json::Map::new();
        map.insert("stratumUser".to_string(), json!(primary_user));

        let fallback_current = current_fallback_pool_user(current);
        let mut fallback_user = None;
        if let Some(fb) = fallback_current.filter(|s| !s.is_empty()) {
            let (fb_addr, fb_worker) = fb
                .split_once('.')
                .map_or((fb, None), |(addr, worker)| (addr, Some(worker)));
            if crate::api::address::ensure_payout_address(fb_addr).is_err() {
                bail!(
                    "fallback pool user '{}' is not a Bitcoin address; update primary and fallback pools explicitly with update-settings, nothing was sent",
                    crate::api::clean_text(fb)
                );
            }
            if !same_payout_address(fb_addr, new_address) {
                let new_fb = match fb_worker.map(str::trim).filter(|w| !w.is_empty()) {
                    Some(worker) => format!("{new_address}.{worker}"),
                    None => new_address.to_string(),
                };
                map.insert("fallbackStratumUser".to_string(), json!(new_fb));
                fallback_user = Some(new_fb);
            }
        }

        let update = Self::from_value(&Value::Object(map))?;
        Ok((update, primary_user, fallback_user))
    }

    /// Switch to manual fan control at a fixed percentage.
    pub fn fan_speed(percent: u8) -> Result<Self> {
        ensure!(
            (MIN_FAN_PERCENT..=100).contains(&u64::from(percent)),
            "Fan speed must be between {MIN_FAN_PERCENT} and 100 percent"
        );
        let mut values = SettingsMap::new();
        values.insert("autofanspeed".to_string(), json!(0));
        values.insert("fanspeed".to_string(), json!(percent));
        Ok(Self { values })
    }

    pub fn values(&self) -> &SettingsMap {
        &self.values
    }

    /// The settings with secrets replaced, safe to print.
    pub fn redacted(&self) -> Value {
        Value::Object(
            self.values
                .iter()
                .map(|(k, v)| (k.clone(), redact(k, v)))
                .collect(),
        )
    }

    /// Keys written that the firmware only applies at boot.
    pub fn boot_only_keys(&self) -> Vec<String> {
        self.values
            .keys()
            .filter(|k| applies_at_boot(k))
            .cloned()
            .collect()
    }

    /// Target pool slot for a flat stratum key, preferring an index changed in this same write.
    fn target_pool_index(&self, target: PoolTarget, info: &Value) -> u64 {
        let (index_key, default_index) = match target {
            PoolTarget::Primary => ("primaryPoolIndex", 0),
            PoolTarget::Fallback => ("secondaryPoolIndex", 1),
        };
        self.values
            .get(index_key)
            .and_then(Value::as_u64)
            .or_else(|| info.get(index_key).and_then(Value::as_u64))
            .unwrap_or(default_index)
    }

    /// Build the PATCH body for one device, from its current `/api/system/info` answer.
    pub fn patch_body(&self, info: &Value) -> Result<Value> {
        let dialect = Dialect::detect(info);
        if dialect.pools_array && self.values.get("fallbackStratumURL") == Some(&json!("")) {
            bail!(
                "clearing 'fallbackStratumURL' with \"\" is not supported on AxeOS v2.15+                  (pools array firmware); nothing was sent"
            );
        }

        let mut body = SettingsMap::new();
        let mut primary = SettingsMap::new();
        let mut secondary = SettingsMap::new();
        let mut explicit_pools: Option<Vec<Value>> = None;

        for (key, value) in &self.values {
            if FAN_KEYS.contains(&key.as_str()) {
                body.insert(dialect.manual_fan_key.to_string(), value.clone());
            } else if key == "pools"
                && let Some(entries) = value.as_array()
            {
                let mut merged = Vec::with_capacity(entries.len());
                for entry in entries {
                    let Some(fields) = entry.as_object() else {
                        merged.push(entry.clone());
                        continue;
                    };
                    let Some(id) = fields.get("id").and_then(Value::as_u64) else {
                        merged.push(entry.clone());
                        continue;
                    };
                    let mut overrides = SettingsMap::new();
                    for (k, v) in fields {
                        if k != "id" {
                            overrides.insert(k.clone(), v.clone());
                        }
                    }
                    merged.push(pool_entry(info, id, overrides));
                }
                explicit_pools = Some(merged);
            } else if dialect.pools_array
                && let Some((target, field)) = pool_target(key)
            {
                match target {
                    PoolTarget::Primary => primary.insert(field, value.clone()),
                    PoolTarget::Fallback => secondary.insert(field, value.clone()),
                };
            } else {
                body.insert(key.clone(), value.clone());
            }
        }

        if let Some(pools) = explicit_pools {
            body.insert("pools".to_string(), Value::Array(pools));
        } else {
            let mut by_slot: BTreeMap<u64, SettingsMap> = BTreeMap::new();
            for (overrides, target) in [
                (primary, PoolTarget::Primary),
                (secondary, PoolTarget::Fallback),
            ] {
                if overrides.is_empty() {
                    continue;
                }
                let index = self.target_pool_index(target, info);
                let slot = by_slot.entry(index).or_default();
                for (field, val) in overrides {
                    if let Some(existing) = slot.get(&field)
                        && existing != &val
                    {
                        bail!(
                            "conflicting primary and fallback values for pool slot {index}                              field '{field}', nothing was sent"
                        );
                    }
                    slot.insert(field, val);
                }
            }
            if !by_slot.is_empty() {
                let pools = by_slot
                    .into_iter()
                    .map(|(index, overrides)| pool_entry(info, index, overrides))
                    .collect();
                body.insert("pools".to_string(), Value::Array(pools));
            }
        }
        if dialect.pools_array
            && let Some(primary_idx) = self.values.get("primaryPoolIndex").and_then(Value::as_u64)
            && !slot_has_pool_url(
                primary_idx,
                info,
                body.get("pools").and_then(Value::as_array),
            )
        {
            bail!(
                "primaryPoolIndex {primary_idx} has no configured stratumURL in device info or this update, nothing was sent"
            );
        }
        Ok(Value::Object(body))
    }

    /// Compare what was written with what the device now reports.
    pub fn check(&self, info: &Value) -> Vec<FieldCheck> {
        self.values
            .iter()
            .map(|(key, sent)| {
                let slot = pool_target(key).map(|(t, _)| self.target_pool_index(t, info));
                check_field(key, sent, slot, info)
            })
            .collect()
    }

    /// Like `check`, and note fields that already had the written value before the write,
    /// since their read-back cannot show that the device took the write.
    pub fn check_against(&self, before: &Value, after: &Value) -> Vec<FieldCheck> {
        let mut checks = self.check(after);
        for check in &mut checks {
            let slot_after = pool_target(&check.key).map(|(t, _)| self.target_pool_index(t, after));
            let slot_before =
                pool_target(&check.key).map(|(t, _)| self.target_pool_index(t, before));
            check.changed = reported_value(&check.key, slot_before, before)
                != reported_value(&check.key, slot_after, after);
            if check.result != FieldResult::Applied || check.note.is_some() {
                continue;
            }
            let Some(sent) = self.values.get(&check.key) else {
                continue;
            };
            let unchanged = reported_value(&check.key, slot_before, before)
                .is_some_and(|old| values_match(&check.key, sent, old));
            if unchanged {
                check.note = Some("it already had this value".to_string());
            }
        }
        checks
    }
}

/// "X takes effect" / "X, Y take effect" after a restart.
pub fn restart_note(keys: &[String], device: &str) -> String {
    let verb = if keys.len() == 1 { "takes" } else { "take" };
    format!(
        "{keys} {verb} effect after {device} restarts",
        keys = keys.join(", ")
    )
}

#[derive(Debug, Clone, Copy)]
enum PoolTarget {
    Primary,
    Fallback,
}

/// Map a flat stratum key to the AxeOS `pools` entry and field it belongs to.
fn pool_target(key: &str) -> Option<(PoolTarget, String)> {
    if POOL_FIELDS.contains(&key) {
        return Some((PoolTarget::Primary, key.to_string()));
    }
    let rest = key.strip_prefix("fallbackStratum")?;
    let field = format!("stratum{rest}");
    POOL_FIELDS
        .contains(&field.as_str())
        .then_some((PoolTarget::Fallback, field))
}

/// Start from the device's current entry for this pool slot so fields not being changed keep
/// their value. AxeOS lists only configured slots, so a slot it does not list starts empty.
fn pool_entry(info: &Value, index: u64, overrides: SettingsMap) -> Value {
    let current = info
        .get("pools")
        .and_then(Value::as_array)
        .and_then(|pools| {
            pools
                .iter()
                .find(|p| p.get("id").and_then(Value::as_u64) == Some(index))
        });
    let mut entry = current
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    entry.insert("id".to_string(), json!(index));
    entry
        .entry("stratumPassword".to_string())
        .or_insert_with(|| json!(KEEP_PASSWORD));
    entry.extend(overrides);
    Value::Object(entry)
}

/// Problems with the fields of each object in a `pools` or `fans` array.
fn check_entries(key: &str, value: &Value) -> Option<String> {
    let Some(entries) = value.as_array() else {
        return Some(format!("'{key}' must be an array of objects"));
    };
    if entries.is_empty() {
        return Some(format!("'{key}' must have at least one entry"));
    }
    let mut problems = Vec::new();
    let mut seen_pool_ids = HashSet::new();
    for (position, entry) in entries.iter().enumerate() {
        let Some(fields) = entry.as_object() else {
            problems.push(format!("'{key}' entry {position} must be an object"));
            continue;
        };
        for (field, field_value) in fields {
            let known = match key {
                "pools" => field == "id" || POOL_FIELDS.contains(&field.as_str()),
                _ => FAN_ENTRY_FIELDS.contains(&field.as_str()),
            };
            if !known {
                problems.push(format!(
                    "'{field}' in '{key}' entry {position} is not a field the firmware reads"
                ));
            } else if field == "pid" {
                match field_value.as_object() {
                    Some(pid) => problems.extend(pid.iter().filter_map(|(k, v)| {
                        if FAN_PID_FIELDS.contains(&k.as_str()) {
                            check_value(k, v).map(|p| format!("'{key}' entry {position} pid: {p}"))
                        } else {
                            Some(format!("'{k}' in '{key}' entry {position} pid is not a field the firmware reads"))
                        }
                    })),
                    None => problems.push(format!("'pid' in '{key}' entry {position} must be an object")),
                }
            } else if let Some(problem) = check_value(field, field_value) {
                problems.push(format!("'{key}' entry {position}: {problem}"));
            }
        }
        if key == "pools" {
            match fields.get("id").and_then(Value::as_u64) {
                None => problems.push(format!(
                    "'pools' entry {position} needs a whole-number 'id'"
                )),
                Some(id) => {
                    if !seen_pool_ids.insert(id) {
                        problems.push(format!("'pools' contains duplicate id {id}"));
                    }
                }
            }
        }
        if key == "fans"
            && let Some(mode) = fields.get("mode")
        {
            let valid_mode = mode.as_u64().is_some_and(|v| v <= 2)
                || mode.is_boolean()
                || mode.as_str().is_some_and(|m| {
                    m.eq_ignore_ascii_case("manual")
                        || m.eq_ignore_ascii_case("auto")
                        || m.eq_ignore_ascii_case("pid")
                });
            if !valid_mode {
                problems.push(format!(
                    "'fans' entry {position}: 'mode' must be 0/1/2, true/false, or manual/auto/pid"
                ));
            } else {
                let manual = mode.as_u64() == Some(0)
                    || mode == &json!(false)
                    || mode
                        .as_str()
                        .is_some_and(|m| m.eq_ignore_ascii_case("manual"));
                if manual && !fields.contains_key("manualSpeed") {
                    problems.push(format!(
                        "'fans' entry {position}: manual fan mode also needs 'manualSpeed'"
                    ));
                }
            }
        }
    }
    (!problems.is_empty()).then(|| problems.join("; "))
}

/// Why axectl will not send this value: a type the firmware does not read, or a value that
/// could damage the board, switch off its thermal protection or leave it without a pool.
fn check_value(key: &str, value: &Value) -> Option<String> {
    if STRING_KEYS.contains(&key) && !value.is_string() {
        return Some(format!("'{key}' must be a string"));
    }
    if let Some((_, min, max)) = INTEGER_KEYS.iter().find(|(k, ..)| *k == key) {
        let ok = value.as_u64().is_some_and(|v| (*min..=*max).contains(&v));
        if !ok {
            return Some(format!(
                "'{key}' must be a whole number from {min} to {max}"
            ));
        }
    }
    if key == "frequency" && !value.as_f64().is_some_and(|f| FREQUENCY_MHZ.contains(&f)) {
        return Some(format!(
            "'frequency' must be a number of MHz from {min} to {max}",
            min = FREQUENCY_MHZ.start(),
            max = FREQUENCY_MHZ.end()
        ));
    }
    if matches!(
        key,
        "overheat_mode"
            | "invertfanpolarity"
            | "autofanpolarity"
            | "overclockEnabled"
            | "otaButtonRequired"
            | "useFallbackStratum"
    ) && !is_bool_or_flag(value)
    {
        return Some(format!("'{key}' must be true/false, 0 or 1"));
    }
    if key == "ssid"
        && !value
            .as_str()
            .is_some_and(|s| !s.is_empty() && s.len() <= 32)
    {
        return Some("'ssid' must be 1 to 32 bytes".to_string());
    }
    if key == "wifiPass"
        && !value
            .as_str()
            .is_some_and(|s| s.is_empty() || (8..=63).contains(&s.chars().count()))
    {
        return Some("'wifiPass' must be empty (open network) or 8 to 63 characters".to_string());
    }
    if key == "hostname" && !value.as_str().is_some_and(is_hostname) {
        return Some(
            "'hostname' must be 1 to 32 ASCII letters, digits or '-' (optional .local suffix)"
                .to_string(),
        );
    }
    if matches!(key, "primaryPoolIndex" | "secondaryPoolIndex") && value.as_u64().is_none() {
        return Some(format!("'{key}' must be a non-negative whole number"));
    }
    // A negative gain would slow the fan as the chip heats up, and values above 655.35
    // overflow NerdQAxe++ v1.1's uint16_t (gain * 100) representation.
    if matches!(key, "pidP" | "pidI" | "pidD" | "p" | "i" | "d")
        && !value
            .as_f64()
            .is_some_and(|gain| gain.is_finite() && (0.0..=MAX_PID_GAIN).contains(&gain))
    {
        return Some(format!("'{key}' must be a number from 0 to {MAX_PID_GAIN}"));
    }
    if matches!(key, "stratumURL" | "fallbackStratumURL")
        && !value.as_str().is_some_and(is_pool_url)
    {
        return Some(format!("'{key}' must name a pool host"));
    }
    if matches!(key, "stratumUser" | "fallbackStratumUser")
        && !value.as_str().is_some_and(is_pool_user)
    {
        return Some(format!("'{key}' must be a pool user name"));
    }
    if key == "autofanspeed" && !(value.is_boolean() || value.as_u64().is_some_and(|v| v <= 2)) {
        return Some("'autofanspeed' must be true/false or 0, 1 or 2".to_string());
    }
    if matches!(key, "pools" | "fans") {
        return check_entries(key, value);
    }
    None
}

fn is_bool_or_flag(value: &Value) -> bool {
    value.is_boolean() || value.as_u64().is_some_and(|v| v <= 1)
}

fn is_truthy_flag(value: &Value) -> bool {
    value == &json!(true) || value == &json!(1)
}

/// Valid hostname label (1-32 ASCII letters, digits or `-`, not starting/ending with `-`),
/// with an optional `.local` suffix that AxeOS accepts and strips.
fn is_hostname(host: &str) -> bool {
    let label = host.strip_suffix(".local").unwrap_or(host);
    !label.is_empty()
        && label.len() <= 32
        && !label.starts_with('-')
        && !label.ends_with('-')
        && label
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn same_payout_address(a: &str, b: &str) -> bool {
    let a_bech32 = a.to_ascii_lowercase();
    let b_bech32 = b.to_ascii_lowercase();
    if a_bech32.starts_with("bc1") || a_bech32.starts_with("tb1") || a_bech32.starts_with("bcrt1") {
        a_bech32 == b_bech32
    } else {
        a == b
    }
}

/// Current fallback pool user reported in `/api/system/info`, preferring the secondary `pools[]`
/// slot on AxeOS v2.15+ (unless primary and secondary point to the same slot) and falling back
/// to flat `fallbackStratumUser`.
fn current_fallback_pool_user(info: &Value) -> Option<&str> {
    if let Some(pools) = info.get("pools").and_then(Value::as_array) {
        let primary_idx = info
            .get("primaryPoolIndex")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let secondary_idx = info
            .get("secondaryPoolIndex")
            .and_then(Value::as_u64)
            .unwrap_or(1);
        if secondary_idx == primary_idx {
            return None;
        }
        if let Some(user) = pools
            .iter()
            .find(|p| p.get("id").and_then(Value::as_u64) == Some(secondary_idx))
            .and_then(|p| p.get("stratumUser"))
            .and_then(Value::as_str)
        {
            return Some(user);
        }
    }
    info.get("fallbackStratumUser").and_then(Value::as_str)
}

fn slot_has_pool_url(index: u64, info: &Value, updated_pools: Option<&Vec<Value>>) -> bool {
    fn slot_url(pools: &[Value], index: u64) -> Option<&Value> {
        pools
            .iter()
            .find(|p| p.get("id").and_then(Value::as_u64) == Some(index))
            .and_then(|p| p.get("stratumURL"))
    }
    if let Some(outgoing_url) = updated_pools.and_then(|p| slot_url(p, index)) {
        return outgoing_url.as_str().is_some_and(is_pool_url);
    }
    info.get("pools")
        .and_then(Value::as_array)
        .and_then(|p| slot_url(p, index))
        .and_then(Value::as_str)
        .is_some_and(is_pool_url)
}

/// A host, with or without a scheme and port.
fn is_pool_url(url: &str) -> bool {
    let host = url.split_once("://").map_or(url, |(_, rest)| rest);
    !host.is_empty() && !host.starts_with([':', '/']) && !url.contains(char::is_whitespace)
}

/// Not blank, and not the `.worker` that an empty address leaves.
fn is_pool_user(user: &str) -> bool {
    !user.is_empty() && !user.starts_with('.') && !user.contains(char::is_whitespace)
}

fn is_pool_key(key: &str) -> bool {
    key.starts_with("stratum")
        || key.starts_with("fallbackStratum")
        || key.starts_with("sv2")
        || key.starts_with("fallbackSv2")
        || matches!(
            key,
            "pools"
                | "poolMode"
                | "poolBalance"
                | "useFallbackStratum"
                | "primaryPoolIndex"
                | "secondaryPoolIndex"
        )
}

/// Settings the firmware may read only at boot, reported as needing a restart on every
/// firmware: NerdQAxe++ v1.0.x loads pool settings in `System::initSystem`, AxeOS up to
/// v2.15.4 stores pools without reconnecting, and WiFi settings are used when the network
/// starts. Newer firmware that applies some of these at once still gets the note.
fn applies_at_boot(key: &str) -> bool {
    matches!(key, "ssid" | "wifiPass" | "hostname") || is_pool_key(key)
}

/// Replace secret values, including inside `pools` entries.
fn redact(key: &str, value: &Value) -> Value {
    if SECRET_KEYS.contains(&key) {
        return json!(HIDDEN);
    }
    match value {
        Value::Object(fields) => Value::Object(
            fields
                .iter()
                .map(|(k, v)| (k.clone(), redact(k, v)))
                .collect(),
        ),
        Value::Array(items) => Value::Array(items.iter().map(|v| redact(key, v)).collect()),
        other => other.clone(),
    }
}

/// Key in `/api/system/info` that reports a written setting.
fn readback_key<'a>(key: &'a str, info: &Value) -> &'a str {
    if FAN_KEYS.contains(&key) {
        // Firmware that has no manualFanSpeed field reports the fan percentage in use,
        // which matches the manual setting once manual control is on.
        if info.get("manualFanSpeed").is_some() {
            "manualFanSpeed"
        } else {
            "fanspeed"
        }
    } else {
        key
    }
}

fn as_number(value: &Value) -> Option<f64> {
    match value {
        Value::Number(n) => n.as_f64(),
        Value::Bool(b) => Some(f64::from(u8::from(*b))),
        _ => None,
    }
}

fn is_json_integer(value: &Value) -> bool {
    value.is_boolean() || value.as_i64().is_some() || value.as_u64().is_some()
}

fn values_match(key: &str, sent: &Value, actual: &Value) -> bool {
    if sent.is_array() || sent.is_object() {
        return structured_match(sent, actual);
    }
    if let (Some(a), Some(b)) = (as_number(sent), as_number(actual)) {
        // Integer settings must match exactly (NerdQAxe++ ignores 600.00001 and keeps 600).
        // Two floats get a small relative tolerance for values AxeOS stores as 32-bit floats.
        if is_json_integer(sent) || is_json_integer(actual) {
            return a == b;
        }
        return (a - b).abs() <= 1e-7 * a.abs().max(b.abs()).max(1.0);
    }
    match (sent.as_str(), actual.as_str()) {
        (Some(sent), Some(actual)) if key == "hostname" => {
            // AxeOS drops a trailing ".local" when it stores the hostname.
            let cut = sent.len().saturating_sub(6);
            let trimmed = match (sent.get(..cut), sent.get(cut..)) {
                (Some(head), Some(tail)) if cut > 0 && tail.eq_ignore_ascii_case(".local") => head,
                _ => sent,
            };
            trimmed == actual
        }
        (Some(sent), Some(actual)) => sent == actual,
        _ => false,
    }
}

/// Every field sent is reported with the same value. Array entries with an `id` are matched
/// by id (AxeOS `pools`), others by position. Secret fields are skipped. A structured value
/// never matches a reported value of another JSON type.
fn structured_match(sent: &Value, actual: &Value) -> bool {
    match (sent, actual) {
        (Value::Object(sent_fields), Value::Object(actual_fields)) => {
            sent_fields.iter().all(|(field, value)| {
                SECRET_KEYS.contains(&field.as_str())
                    || actual_fields
                        .get(field)
                        .is_some_and(|reported| values_match(field, value, reported))
            })
        }
        (Value::Array(sent_items), Value::Array(actual_items)) => {
            sent_items.iter().enumerate().all(|(position, item)| {
                let reported = match item.get("id") {
                    Some(id) => actual_items.iter().find(|a| a.get("id") == Some(id)),
                    None => actual_items.get(position),
                };
                reported.is_some_and(|reported| values_match("", item, reported))
            })
        }
        _ => false,
    }
}

/// The value the device reports for a written key. On AxeOS v2.15+ pool fields are read from
/// the `pools` entry they were written to, since some exist only there. NerdQAxe++ v1.1
/// reports `poolMode` and `poolBalance` inside its `stratum` object.
fn reported_value<'a>(key: &str, target_slot: Option<u64>, info: &'a Value) -> Option<&'a Value> {
    if let Some(pools) = info.get("pools").and_then(Value::as_array)
        && let Some((target, field)) = pool_target(key)
    {
        let index = target_slot.unwrap_or_else(|| {
            let (index_key, default_index) = match target {
                PoolTarget::Primary => ("primaryPoolIndex", 0),
                PoolTarget::Fallback => ("secondaryPoolIndex", 1),
            };
            info.get(index_key)
                .and_then(Value::as_u64)
                .unwrap_or(default_index)
        });
        return pools
            .iter()
            .find(|p| p.get("id").and_then(Value::as_u64) == Some(index))
            .and_then(|entry| entry.get(&field));
    }
    info.get(readback_key(key, info)).or_else(|| {
        info.get("stratum")
            .filter(|_| matches!(key, "poolMode" | "poolBalance"))
            .and_then(|stratum| stratum.get(key))
    })
}

fn check_field(key: &str, sent: &Value, target_slot: Option<u64>, info: &Value) -> FieldCheck {
    let shown = redact(key, sent);
    let unchecked = |result: FieldResult, note: &str| FieldCheck {
        key: key.to_string(),
        sent: shown.clone(),
        read_back: None,
        result,
        note: Some(note.to_string()),
        changed: false,
    };
    if SECRET_KEYS.contains(&key) {
        return unchecked(
            FieldResult::NotReadable,
            "write-only; the device does not report it",
        );
    }
    let Some(actual) = reported_value(key, target_slot, info) else {
        // AxeOS v2.11+ (the release that added these keys and manualFanSpeed) stores them
        // without reporting them (system_api_json.c).
        let axeos_with_keys =
            info.get("deviceModel").is_none() && info.get("manualFanSpeed").is_some();
        if axeos_with_keys && matches!(key, "displayOffset" | "useFallbackStratum") {
            return unchecked(FieldResult::NotReadable, "the device does not report it");
        }
        // Otherwise both firmwares report every setting they store except passwords, so a
        // setting missing from the answer is one this firmware does not have.
        return unchecked(
            FieldResult::NotApplied,
            "this firmware does not report the setting, so it does not support it",
        );
    };
    let applied = values_match(key, sent, actual);
    let note = if !applied
        && FAN_KEYS.contains(&key)
        && info
            .get("autofanspeed")
            .and_then(as_number)
            .is_some_and(|mode| mode != 0.0)
    {
        Some("automatic fan control is on; set autofanspeed to 0 for a fixed speed".to_string())
    } else {
        None
    };
    FieldCheck {
        key: key.to_string(),
        sent: shown,
        read_back: Some(redact(key, actual)),
        result: if applied {
            FieldResult::Applied
        } else {
            FieldResult::NotApplied
        },
        note,
        changed: false,
    }
}

/// Per-device result of a settings write.
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WriteStatus {
    /// The device reports every readable written value.
    Updated,
    /// The device answered but at least one written value is not what it reports.
    NotApplied,
    /// The write or the read-back failed.
    Error,
}

impl WriteStatus {
    pub fn label(self) -> &'static str {
        match self {
            WriteStatus::Updated => "updated",
            WriteStatus::NotApplied => "not applied (device ignored it)",
            WriteStatus::Error => "error",
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum FieldResult {
    Applied,
    NotApplied,
    NotReadable,
}

#[derive(Debug, Clone, Serialize)]
pub struct FieldCheck {
    pub key: String,
    pub sent: Value,
    pub read_back: Option<Value>,
    pub result: FieldResult,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// The device reports a different value than before the write (set by `check_against`).
    #[serde(skip)]
    pub changed: bool,
}

impl FieldCheck {
    /// One line describing this field, for text output.
    pub fn describe(&self) -> String {
        let sent = display_value(&self.sent);
        let read_back = self
            .read_back
            .as_ref()
            .map(display_value)
            .unwrap_or_else(|| "-".to_string());
        let note = self
            .note
            .as_ref()
            .map(|note| format!("; {note}"))
            .unwrap_or_default();
        match self.result {
            FieldResult::Applied => {
                format!("{key}: {read_back} (read back{note})", key = self.key)
            }
            FieldResult::NotApplied => format!(
                "{key}: sent {sent}, device reports {read_back}{note}",
                key = self.key
            ),
            FieldResult::NotReadable => {
                let sent = if self.sent == json!(HIDDEN) {
                    HIDDEN.to_string()
                } else {
                    sent
                };
                format!("{key}: sent {sent}, not checked{note}", key = self.key)
            }
        }
    }
}

fn display_value(value: &Value) -> String {
    match value {
        Value::String(s) => format!("'{s}'", s = clean_text(s)),
        other => clean_text(&other.to_string()),
    }
}

/// What happened when settings were written to one device.
#[derive(Debug, Clone, Serialize)]
pub struct WriteOutcome {
    pub status: WriteStatus,
    pub fields: Vec<FieldCheck>,
    /// Written keys that take effect only after the device restarts.
    pub restart_required_for: Vec<String>,
    pub error: Option<String>,
}

impl WriteOutcome {
    pub fn error(message: impl Into<String>) -> Self {
        Self {
            status: WriteStatus::Error,
            fields: Vec::new(),
            restart_required_for: Vec::new(),
            error: Some(message.into()),
        }
    }

    pub fn from_checks(fields: Vec<FieldCheck>, boot_only: Vec<String>) -> Self {
        let status = if fields.iter().any(|f| f.result == FieldResult::NotApplied) {
            WriteStatus::NotApplied
        } else {
            WriteStatus::Updated
        };
        // Boot-only fields the device took (or whose reported value changed, as in a `pools`
        // entry where one field was ignored), even when another field failed.
        let restart_required_for = boot_only
            .into_iter()
            .filter(|key| {
                fields
                    .iter()
                    .any(|f| &f.key == key && (f.result != FieldResult::NotApplied || f.changed))
            })
            .collect();
        Self {
            status,
            fields,
            restart_required_for,
            error: None,
        }
    }

    pub fn is_updated(&self) -> bool {
        self.status == WriteStatus::Updated
    }

    /// One-line summary such as `updated: stratumUser: 'x' (read back)`.
    pub fn summary(&self) -> String {
        if let Some(error) = &self.error {
            return format!("{label}: {error}", label = self.status.label());
        }
        let fields = self
            .fields
            .iter()
            .map(FieldCheck::describe)
            .collect::<Vec<_>>()
            .join("; ");
        let mut text = format!("{label}: {fields}", label = self.status.label());
        if !self.restart_required_for.is_empty() {
            text.push_str(&format!(
                ". {note}",
                note = restart_note(&self.restart_required_for, "the device")
            ));
        }
        text
    }

    pub fn to_command_result(&self) -> CommandResult {
        CommandResult {
            success: self.is_updated(),
            message: self.summary(),
            data: serde_json::to_value(self).ok(),
            timestamp: chrono::Utc::now(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use anyhow::{Context, Result};

    fn nerdqaxe_info() -> Value {
        json!({
            "deviceModel": "NerdQAxe++",
            "hostname": "nerdqaxe12",
            "stratumURL": "public-pool.io",
            "stratumPort": 21496,
            "stratumUser": "bc1qold.nerdqaxe12",
            "fallbackStratumURL": "",
            "fallbackStratumPort": 0,
            "fallbackStratumUser": "",
            "frequency": 600,
            "coreVoltage": 1150,
            "fanspeed": 60,
            "autofanspeed": 2
        })
    }

    fn axeos_pools_info() -> Value {
        json!({
            "ASICModel": "BM1370",
            "hostname": "gamma",
            "manualFanSpeed": 100,
            "autofanspeed": 1,
            "primaryPoolIndex": 0,
            "secondaryPoolIndex": 1,
            "stratumURL": "pool.example.com",
            "stratumPort": 3333,
            "stratumUser": "bc1qold.gamma",
            "pools": [
                {"id": 0, "stratumURL": "pool.example.com", "stratumPort": 3333,
                 "stratumUser": "bc1qold.gamma", "stratumPassword": "*****", "stratumTLS": 0},
                {"id": 1, "stratumURL": "backup.example.com", "stratumPort": 4444,
                 "stratumUser": "bc1qold.gamma", "stratumPassword": "*****", "stratumTLS": 0}
            ]
        })
    }

    #[test]
    fn test_refuses_old_aliases_with_the_firmware_name() -> Result<()> {
        for (alias, replacement) in [
            ("pool_url", "stratumURL"),
            ("poolurl", "stratumURL"),
            ("pooluser", "stratumUser"),
            ("pool_user", "stratumUser"),
            ("frequencyvalue", "frequency"),
            ("voltagevalue", "coreVoltage"),
            ("password", "wifiPass"),
        ] {
            let input = json!({ alias: "x" });
            match SettingsUpdate::from_value(&input) {
                Ok(_) => anyhow::bail!("alias {alias} was accepted"),
                Err(e) => {
                    let message = e.to_string();
                    assert!(message.contains(alias), "{message}");
                    assert!(message.contains(replacement), "{message}");
                    assert!(message.contains("nothing was sent"), "{message}");
                }
            }
        }
        Ok(())
    }

    #[test]
    fn test_refuses_unknown_keys() {
        let result = SettingsUpdate::from_json_str(r#"{"stratumUser": "a", "bogusKey": 1}"#);
        assert!(result.is_err());
        if let Err(e) = result {
            assert!(e.to_string().contains("'bogusKey'"));
        }
    }

    #[test]
    fn test_refuses_wrong_value_types() {
        for input in [
            r#"{"stratumPort": "3333"}"#,
            r#"{"stratumUser": 5}"#,
            r#"{"fanspeed": 150}"#,
            r#"{"coreVoltage": -1}"#,
            r#"{"frequency": "fast"}"#,
            r#"{"autofanspeed": 7}"#,
            r#"[1, 2]"#,
            r#"{}"#,
            r#"not json"#,
        ] {
            assert!(SettingsUpdate::from_json_str(input).is_err(), "{input}");
        }
    }

    #[test]
    fn test_refuses_values_that_could_damage_the_board() -> Result<()> {
        for input in [
            r#"{"coreVoltage": 65535}"#,
            r#"{"coreVoltage": 1301}"#,
            r#"{"coreVoltage": 0}"#,
            r#"{"frequency": 100000}"#,
            r#"{"frequency": 1000.5}"#,
            r#"{"frequency": 1}"#,
            r#"{"overheat_temp": 9999}"#,
            r#"{"overheat_temp": 0}"#,
            r#"{"overheat_temp": "off"}"#,
            r#"{"overheat_mode": 5}"#,
            r#"{"temptarget": 200}"#,
            r#"{"pidTargetTemp": 86}"#,
            r#"{"pidP": -1}"#,
            r#"{"minFanSpeed": 101}"#,
            // A stopped or stalled fan
            r#"{"fanspeed": 0}"#,
            r#"{"manualFanSpeed": 19}"#,
            r#"{"minFanSpeed": 0}"#,
            r#"{"fans": [{"manualSpeed": 0}]}"#,
            // Manual control at whatever speed the device has stored, which can be 0
            r#"{"autofanspeed": 0}"#,
            r#"{"autofanspeed": false, "frequency": 525}"#,
            r#"{"fans": []}"#,
            r#"{"fans": [{"overheatTemp": 9999, "manualSpeed": 0}]}"#,
            r#"{"fans": [{"overheatTemp": 70}, {"manualSpeed": 101}]}"#,
            r#"{"fans": [{"pid": {"targetTemp": 120}}]}"#,
            r#"{"fans": [{"pid": {"p": -0.5}}]}"#,
        ] {
            assert!(SettingsUpdate::from_json_str(input).is_err(), "{input}");
        }
        for input in [
            r#"{"coreVoltage": 900, "frequency": 50}"#,
            r#"{"coreVoltage": 1300, "frequency": 1000}"#,
            r#"{"overheat_temp": 85, "pidTargetTemp": 55, "pidP": 6, "pidI": 0.1}"#,
            r#"{"overheat_mode": 0, "temptarget": 60, "minFanSpeed": 25}"#,
            r#"{"fans": [{"overheatTemp": 70, "manualSpeed": 80,
                "pid": {"targetTemp": 55, "p": 6, "i": 0.1, "d": 10}}]}"#,
        ] {
            SettingsUpdate::from_json_str(input).with_context(|| input.to_string())?;
        }
        Ok(())
    }

    #[test]
    fn test_refuses_settings_that_leave_no_working_pool() -> Result<()> {
        for input in [
            r#"{"stratumURL": ""}"#,
            r#"{"stratumURL": "stratum+tcp://"}"#,
            r#"{"stratumURL": ":3333"}"#,
            r#"{"stratumURL": "pool example.com"}"#,
            r#"{"stratumPort": 0}"#,
            r#"{"stratumUser": ""}"#,
            r#"{"stratumUser": " "}"#,
            r#"{"stratumUser": ".miner"}"#,
            r#"{"pools": []}"#,
            r#"{"pools": [{"id": 0, "stratumURL": ""}]}"#,
            r#"{"pools": [{"id": 0, "stratumPort": 0}]}"#,
            r#"{"pools": [{"id": 0, "stratumUser": ""}]}"#,
            r#"{"fallbackStratumPort": 0}"#,
            r#"{"fallbackStratumURL": "", "stratumUser": ""}"#,
        ] {
            assert!(SettingsUpdate::from_json_str(input).is_err(), "{input}");
        }
        // Turning the fallback pool off is a complete change, not a broken pool.
        for input in [
            r#"{"fallbackStratumURL": ""}"#,
            r#"{"fallbackStratumURL": "", "fallbackStratumPort": 0, "fallbackStratumUser": ""}"#,
            r#"{"stratumURL": "stratum+tcp://pool.example.com:3333", "stratumPort": 3333}"#,
        ] {
            SettingsUpdate::from_json_str(input).with_context(|| input.to_string())?;
        }
        Ok(())
    }

    #[test]
    fn test_accepts_firmware_keys() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"stratumURL": "pool.example.com", "stratumPort": 3333, "stratumUser": "bc1q.w",
                "stratumPassword": "x", "fallbackStratumURL": "b.example.com", "ssid": "net",
                "wifiPass": "secret123", "hostname": "miner", "frequency": 525, "coreVoltage": 1150,
                "autofanspeed": false, "fanspeed": 80, "overheat_temp": 70}"#,
        )?;
        assert_eq!(update.values().len(), 13);
        // bool autofanspeed is sent as a number so NerdQAxe++ accepts it
        assert_eq!(update.values()["autofanspeed"], json!(0));
        Ok(())
    }

    #[test]
    fn test_nerdqaxe_body_uses_flat_firmware_keys() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"stratumUser": "bc1qnew.nerdqaxe12", "stratumPort": 3333, "frequency": 525,
                "coreVoltage": 1150, "manualFanSpeed": 70}"#,
        )?;
        let body = update.patch_body(&nerdqaxe_info())?;
        assert_eq!(
            body,
            json!({
                "stratumUser": "bc1qnew.nerdqaxe12",
                "stratumPort": 3333,
                "frequency": 525,
                "coreVoltage": 1150,
                "fanspeed": 70
            })
        );
        Ok(())
    }

    #[test]
    fn test_fan_key_follows_the_device() -> Result<()> {
        let update = SettingsUpdate::fan_speed(55)?;
        let nerdqaxe_body = update.patch_body(&nerdqaxe_info())?;
        assert_eq!(nerdqaxe_body, json!({"autofanspeed": 0, "fanspeed": 55}));
        let axeos_body = update.patch_body(&axeos_pools_info())?;
        assert_eq!(axeos_body, json!({"autofanspeed": 0, "manualFanSpeed": 55}));
        for percent in [0, 19, 101] {
            assert!(SettingsUpdate::fan_speed(percent).is_err(), "{percent}");
        }
        SettingsUpdate::fan_speed(20)?;
        Ok(())
    }

    #[test]
    fn test_axeos_pools_body_keeps_other_pool_fields() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"stratumUser": "bc1qnew.gamma", "fallbackStratumPort": 5555, "hostname": "g2"}"#,
        )?;
        let body = update.patch_body(&axeos_pools_info())?;
        assert_eq!(
            body,
            json!({
                "hostname": "g2",
                "pools": [
                    {"id": 0, "stratumURL": "pool.example.com", "stratumPort": 3333,
                     "stratumUser": "bc1qnew.gamma", "stratumPassword": "*****", "stratumTLS": 0},
                    {"id": 1, "stratumURL": "backup.example.com", "stratumPort": 5555,
                     "stratumUser": "bc1qold.gamma", "stratumPassword": "*****", "stratumTLS": 0}
                ]
            })
        );
        Ok(())
    }

    #[test]
    fn test_boot_only_keys() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"stratumUser": "u", "hostname": "h", "ssid": "s", "frequency": 500}"#,
        )?;
        assert_eq!(
            update.boot_only_keys(),
            vec![
                "hostname".to_string(),
                "ssid".to_string(),
                "stratumUser".to_string()
            ]
        );
        Ok(())
    }

    #[test]
    fn test_unreported_key_is_not_applied() -> Result<()> {
        // NerdQAxe++ v1.0 neither reads nor reports AxeOS's temptarget.
        let update = SettingsUpdate::from_json_str(r#"{"temptarget": 60, "frequency": 600}"#)?;
        let checks = update.check(&nerdqaxe_info());
        let temp = checks
            .iter()
            .find(|c| c.key == "temptarget")
            .context("temptarget checked")?;
        assert_eq!(temp.result, FieldResult::NotApplied);
        let outcome = WriteOutcome::from_checks(checks, update.boot_only_keys());
        assert_eq!(outcome.status, WriteStatus::NotApplied);
        Ok(())
    }

    #[test]
    fn test_partial_write_keeps_restart_note_for_applied_fields() -> Result<()> {
        let update =
            SettingsUpdate::from_json_str(r#"{"stratumUser": "bc1qnew.x", "frequency": 650}"#)?;
        let mut after = nerdqaxe_info();
        after["stratumUser"] = json!("bc1qnew.x");
        let outcome = WriteOutcome::from_checks(update.check(&after), update.boot_only_keys());
        assert_eq!(outcome.status, WriteStatus::NotApplied);
        assert_eq!(
            outcome.restart_required_for,
            vec!["stratumUser".to_string()]
        );
        Ok(())
    }

    #[test]
    fn test_fractional_value_the_firmware_dropped_is_not_applied() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"frequency": 600.005}"#)?;
        assert_eq!(
            update.check(&nerdqaxe_info())[0].result,
            FieldResult::NotApplied
        );
        // a value AxeOS stores as a 32-bit float still matches
        let update = SettingsUpdate::from_json_str(r#"{"frequency": 512.3}"#)?;
        let mut info = axeos_pools_info();
        info["frequency"] = json!(f64::from(512.3_f32));
        assert_eq!(update.check(&info)[0].result, FieldResult::Applied);
        Ok(())
    }

    #[test]
    fn test_pools_passthrough_is_validated_compared_and_redacted() -> Result<()> {
        let bad = SettingsUpdate::from_json_str(r#"{"pools": [{"id": 0, "stratumUrl": "x"}]}"#);
        assert!(bad.is_err());
        let no_id = SettingsUpdate::from_json_str(r#"{"pools": [{"stratumURL": "x"}]}"#);
        assert!(no_id.is_err());

        let update = SettingsUpdate::from_json_str(
            r#"{"pools": [{"id": 1, "stratumUser": "bc1qnew.gamma", "stratumPassword": "s3cret"}]}"#,
        )?;
        assert!(!update.redacted().to_string().contains("s3cret"));
        let mut after = axeos_pools_info();
        let checks = update.check(&after);
        assert_eq!(checks[0].result, FieldResult::NotApplied);
        assert!(!serde_json::to_string(&checks)?.contains("s3cret"));
        after["pools"][1]["stratumUser"] = json!("bc1qnew.gamma");
        assert_eq!(update.check(&after)[0].result, FieldResult::Applied);
        // a NerdQAxe++ does not have pools
        assert_eq!(
            update.check(&nerdqaxe_info())[0].result,
            FieldResult::NotApplied
        );
        Ok(())
    }

    #[test]
    fn test_unlisted_pool_slot_starts_empty() -> Result<()> {
        // Slot 1 is not configured, so AxeOS lists only slots 0 and 3.
        let mut info = axeos_pools_info();
        info["pools"][1]["id"] = json!(3);
        let update = SettingsUpdate::from_json_str(r#"{"fallbackStratumUser": "bc1qnew.gamma"}"#)?;
        let body = update.patch_body(&info)?;
        assert_eq!(
            body,
            json!({"pools": [{"id": 1, "stratumUser": "bc1qnew.gamma", "stratumPassword": "*****"}]})
        );
        Ok(())
    }

    #[test]
    fn test_pool_fields_read_back_from_pool_entry_on_axeos_pools() -> Result<()> {
        // stratumV2RequireAuth exists only inside AxeOS v2.15+ pool entries
        let update = SettingsUpdate::from_json_str(
            r#"{"stratumV2RequireAuth": true, "fallbackStratumUser": "bc1qnew.gamma"}"#,
        )?;
        let mut after = axeos_pools_info();
        after["pools"][0]["stratumV2RequireAuth"] = json!(true);
        after["pools"][1]["stratumUser"] = json!("bc1qnew.gamma");
        let checks = update.check(&after);
        assert!(
            checks.iter().all(|c| c.result == FieldResult::Applied),
            "{checks:?}"
        );
        Ok(())
    }

    #[test]
    fn test_axeos_display_offset_is_not_checked_but_nerdqaxe_rejects_it() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"displayOffset": 10}"#)?;
        assert_eq!(
            update.check(&axeos_pools_info())[0].result,
            FieldResult::NotReadable
        );
        assert_eq!(
            update.check(&nerdqaxe_info())[0].result,
            FieldResult::NotApplied
        );
        Ok(())
    }

    #[test]
    fn test_structured_type_mismatch_is_not_applied() -> Result<()> {
        // A string mode never matches a numeric mode reported by NerdQAxe++ v1.1.
        let update = SettingsUpdate::from_json_str(r#"{"fans": [{"mode": "pid"}]}"#)?;
        let mut info = nerdqaxe_info();
        info["fans"] = json!([{"mode": 2, "manualSpeed": 60}]);
        assert_eq!(update.check(&info)[0].result, FieldResult::NotApplied);
        Ok(())
    }

    #[test]
    fn test_per_fan_manual_mode_requires_manual_speed_and_bounds_pid() -> Result<()> {
        for bad in [
            r#"{"fans": [{"mode": 0}]}"#,
            r#"{"fans": [{"mode": 0.0}]}"#,
            r#"{"fans": [{"mode": 0.0, "manualSpeed": 50}]}"#,
            r#"{"fans": [{"mode": {}}]}"#,
            r#"{"primaryPoolIndex": 1.0, "stratumUser": "bc1qnew.gamma"}"#,
            r#"{"secondaryPoolIndex": -1, "fallbackStratumUser": "bc1qnew.gamma"}"#,
            r#"{"pools": [{"id": 1, "stratumUser": "a"}, {"id": 1, "stratumPort": 3333}]}"#,
            r#"{"fans": [{"mode": false}]}"#,
            r#"{"fans": [{"mode": "manual"}]}"#,
            r#"{"fans": [{"mode": "MANUAL"}]}"#,
            r#"{"fans": [{"mode": 0, "manualSpeed": 10}]}"#,
            r#"{"fans": [{"pid": {"p": 655.36}}]}"#,
            r#"{"pidP": 655.36}"#,
            r#"{"pidI": 1000}"#,
        ] {
            assert!(SettingsUpdate::from_json_str(bad).is_err(), "{bad}");
        }
        for ok in [
            r#"{"fans": [{"mode": 0, "manualSpeed": 20}]}"#,
            r#"{"fans": [{"mode": "manual", "manualSpeed": 60}]}"#,
            r#"{"fans": [{"mode": 2, "pid": {"p": 655.35, "i": 0.1, "d": 10}}]}"#,
            r#"{"pidP": 655.35, "pidI": 0, "pidD": 10}"#,
        ] {
            assert!(SettingsUpdate::from_json_str(ok).is_ok(), "{ok}");
        }
        Ok(())
    }

    #[test]
    fn test_explicit_pools_update_merges_and_preserves_password() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"pools": [{"id": 1, "stratumUser": "bc1qnew.gamma"}]}"#,
        )?;
        let body = update.patch_body(&axeos_pools_info())?;
        let entry = &body["pools"][0];
        assert_eq!(entry["id"], json!(1));
        assert_eq!(entry["stratumUser"], json!("bc1qnew.gamma"));
        assert_eq!(entry["stratumPassword"], json!("*****"));
        assert_eq!(
            entry["stratumURL"],
            axeos_pools_info()["pools"][1]["stratumURL"]
        );
        Ok(())
    }

    #[test]
    fn test_pool_index_and_flat_user_write_to_requested_slot() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"primaryPoolIndex": 1, "stratumUser": "bc1qnew.gamma"}"#,
        )?;
        let info = axeos_pools_info();
        let body = update.patch_body(&info)?;
        assert_eq!(body["primaryPoolIndex"], json!(1));
        assert_eq!(body["pools"][0]["id"], json!(1));
        assert_eq!(body["pools"][0]["stratumUser"], json!("bc1qnew.gamma"));
        assert_eq!(body["pools"][0]["stratumPassword"], json!("*****"));

        let mut after = info.clone();
        after["primaryPoolIndex"] = json!(1);
        after["pools"][1]["stratumUser"] = json!("bc1qnew.gamma");
        assert!(
            update
                .check_against(&info, &after)
                .iter()
                .all(|c| c.result == FieldResult::Applied)
        );
        Ok(())
    }

    #[test]
    fn test_empty_fallback_url_is_refused_on_axeos_pools_dialect() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"fallbackStratumURL": ""}"#)?;
        assert!(update.patch_body(&nerdqaxe_info()).is_ok());
        assert!(update.patch_body(&axeos_pools_info()).is_err());
        Ok(())
    }

    #[test]
    fn test_integer_settings_compare_exactly() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"frequency": 600.00001}"#)?;
        // NerdQAxe++ reports the integer it kept
        assert_eq!(
            update.check(&nerdqaxe_info())[0].result,
            FieldResult::NotApplied
        );
        // an integer sent to AxeOS, which reports a float, still matches
        let update = SettingsUpdate::from_json_str(r#"{"frequency": 525}"#)?;
        let mut info = axeos_pools_info();
        info["frequency"] = json!(525.0);
        assert_eq!(update.check(&info)[0].result, FieldResult::Applied);
        Ok(())
    }

    #[test]
    fn test_nerdqaxe_v1_1_pool_mode_read_from_stratum_object() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"poolMode": 1, "poolBalance": 50}"#)?;
        let mut info = nerdqaxe_info();
        info["stratum"] = json!({"poolMode": 1, "poolBalance": 50, "pools": []});
        assert!(
            update
                .check(&info)
                .iter()
                .all(|c| c.result == FieldResult::Applied)
        );
        Ok(())
    }

    #[test]
    fn test_display_offset_on_axeos_without_it_is_not_applied() -> Result<()> {
        // AxeOS v2.10 and older: no manualFanSpeed, no displayOffset
        let update = SettingsUpdate::from_json_str(r#"{"displayOffset": 10}"#)?;
        let mut info = axeos_pools_info();
        if let Some(fields) = info.as_object_mut() {
            fields.remove("manualFanSpeed");
        }
        assert_eq!(update.check(&info)[0].result, FieldResult::NotApplied);
        Ok(())
    }

    #[test]
    fn test_partly_applied_pools_write_keeps_restart_note() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"pools": [{"id": 0, "stratumUser": "bc1qnew.gamma", "stratumShareWarning": false}]}"#,
        )?;
        let before = axeos_pools_info();
        let mut after = axeos_pools_info();
        after["pools"][0]["stratumUser"] = json!("bc1qnew.gamma");
        let checks = update.check_against(&before, &after);
        assert_eq!(checks[0].result, FieldResult::NotApplied);
        let outcome = WriteOutcome::from_checks(checks, update.boot_only_keys());
        assert_eq!(outcome.restart_required_for, vec!["pools".to_string()]);
        Ok(())
    }

    #[test]
    fn test_new_firmware_keys_accepted() -> Result<()> {
        SettingsUpdate::from_json_str(
            r#"{"stratumV2ChannelType": "extended", "fallbackStratumV2AuthorityPubkey": "k",
                "poolBalance": 50}"#,
        )?;
        Ok(())
    }

    #[test]
    fn test_check_compares_each_field() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"stratumUser": "bc1qnew.nerdqaxe12", "frequency": 525, "stratumPassword": "pw",
                "hostname": "nerdqaxe12.local"}"#,
        )?;
        let mut info = nerdqaxe_info();
        info["stratumUser"] = json!("bc1qnew.nerdqaxe12");
        info["frequency"] = json!(500);
        let checks = update.check(&info);
        let result = |key: &str| {
            checks
                .iter()
                .find(|c| c.key == key)
                .map(|c| c.result)
                .unwrap_or(FieldResult::NotReadable)
        };
        assert_eq!(result("stratumUser"), FieldResult::Applied);
        assert_eq!(result("frequency"), FieldResult::NotApplied);
        assert_eq!(result("stratumPassword"), FieldResult::NotReadable);
        assert_eq!(result("hostname"), FieldResult::Applied);
        let outcome = WriteOutcome::from_checks(checks, vec!["stratumUser".to_string()]);
        assert_eq!(outcome.status, WriteStatus::NotApplied);
        // the pool user did apply, so its restart note stays
        assert_eq!(
            outcome.restart_required_for,
            vec!["stratumUser".to_string()]
        );
        let summary = outcome.summary();
        assert!(
            summary.contains("frequency: sent 525, device reports 500"),
            "{summary}"
        );
        assert!(!summary.contains("pw'"), "{summary}");
        Ok(())
    }

    #[test]
    fn test_fan_readback_and_auto_hint() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"fanspeed": 80}"#)?;
        let checks = update.check(&nerdqaxe_info());
        assert_eq!(checks[0].result, FieldResult::NotApplied);
        assert!(
            checks[0]
                .note
                .as_deref()
                .is_some_and(|n| n.contains("automatic fan control"))
        );
        let mut info = axeos_pools_info();
        info["manualFanSpeed"] = json!(80);
        assert_eq!(update.check(&info)[0].result, FieldResult::Applied);
        Ok(())
    }

    #[test]
    fn test_check_against_notes_unchanged_values() -> Result<()> {
        let update = SettingsUpdate::from_json_str(r#"{"stratumUser": "bc1qold.nerdqaxe12"}"#)?;
        let info = nerdqaxe_info();
        let checks = update.check_against(&info, &info);
        assert_eq!(checks[0].result, FieldResult::Applied);
        assert_eq!(
            checks[0].describe(),
            "stratumUser: 'bc1qold.nerdqaxe12' (read back; it already had this value)"
        );

        let update = SettingsUpdate::pool_user("bc1qnew.nerdqaxe12");
        let mut after = nerdqaxe_info();
        after["stratumUser"] = json!("bc1qnew.nerdqaxe12");
        let checks = update.check_against(&nerdqaxe_info(), &after);
        assert_eq!(
            checks[0].describe(),
            "stratumUser: 'bc1qnew.nerdqaxe12' (read back)"
        );
        Ok(())
    }

    #[test]
    fn test_restart_note_wording() {
        assert_eq!(
            restart_note(&["stratumUser".to_string()], "nerdqaxe12"),
            "stratumUser takes effect after nerdqaxe12 restarts"
        );
        assert_eq!(
            restart_note(&["ssid".to_string(), "wifiPass".to_string()], "m"),
            "ssid, wifiPass take effect after m restarts"
        );
    }

    #[test]
    fn test_redacted_hides_secrets() -> Result<()> {
        let update = SettingsUpdate::from_json_str(
            r#"{"wifiPass": "hunter22", "stratumPassword": "x", "ssid": "net"}"#,
        )?;
        let shown = update.redacted().to_string();
        assert!(!shown.contains("hunter2"));
        assert!(shown.contains("net"));
        Ok(())
    }

    #[test]
    fn test_for_payout_address_rotates_fallback_and_refuses_non_address_fallback() -> Result<()> {
        let old_addr = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";
        let new_addr = "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";

        // Flat firmware with fallback paying old address: rotates both primary and fallback.
        let mut flat = nerdqaxe_info();
        flat["fallbackStratumUser"] = json!(format!("{old_addr}.nerdqaxe12"));
        let (update, primary, fallback) = SettingsUpdate::for_payout_address(&flat, new_addr)?;
        assert_eq!(primary, format!("{new_addr}.nerdqaxe12"));
        assert_eq!(
            fallback.as_deref(),
            Some(format!("{new_addr}.nerdqaxe12").as_str())
        );
        assert_eq!(update.values()["stratumUser"], json!(primary));
        assert_eq!(
            update.values()["fallbackStratumUser"],
            json!(format!("{new_addr}.nerdqaxe12"))
        );

        // AxeOS v2.15+ pools array with secondary slot paying old address: updates both slots.
        let mut axeos = axeos_pools_info();
        axeos["pools"][1]["stratumUser"] = json!(format!("{old_addr}.backup"));
        let (update, _, fallback) = SettingsUpdate::for_payout_address(&axeos, new_addr)?;
        assert_eq!(
            fallback.as_deref(),
            Some(format!("{new_addr}.backup").as_str())
        );
        let body = update.patch_body(&axeos)?;
        let pools = body["pools"].as_array().unwrap();
        assert_eq!(pools.len(), 2);
        assert_eq!(pools[0]["stratumUser"], json!(format!("{new_addr}.gamma")));
        assert_eq!(pools[1]["stratumUser"], json!(format!("{new_addr}.backup")));

        // Fallback already paying the new address: updates primary only.
        flat["fallbackStratumUser"] = json!(format!("{new_addr}.nerdqaxe12"));
        let (update, _, fallback) = SettingsUpdate::for_payout_address(&flat, new_addr)?;
        assert!(fallback.is_none());
        assert!(!update.values().contains_key("fallbackStratumUser"));

        // Non-address fallback username (e.g. account name): refuses cleanly rather than guessing.
        flat["fallbackStratumUser"] = json!("alice.worker1");
        let err = SettingsUpdate::for_payout_address(&flat, new_addr)
            .unwrap_err()
            .to_string();
        assert!(err.contains("alice.worker1"), "{err}");

        // Bare fallback address keeps the bare format (no worker suffix added).
        flat["fallbackStratumUser"] = json!(old_addr);
        let (update, _, fallback) = SettingsUpdate::for_payout_address(&flat, new_addr)?;
        assert_eq!(fallback.as_deref(), Some(new_addr));
        assert_eq!(update.values()["fallbackStratumUser"], json!(new_addr));

        // Blank and malformed hostnames are refused before sending.
        flat["fallbackStratumUser"] = json!("");
        for bad_host in ["", "-bad", "miner 1"] {
            flat["hostname"] = json!(bad_host);
            assert!(
                SettingsUpdate::for_payout_address(&flat, new_addr).is_err(),
                "hostname {bad_host:?} must be refused"
            );
        }
        Ok(())
    }

    #[test]
    fn test_hardware_wifi_hostname_and_blank_pool_guards() -> Result<()> {
        for bad in [
            r#"{"invertfanpolarity": "yes"}"#,
            r#"{"autofanpolarity": 2}"#,
            r#"{"overclockEnabled": -1}"#,
            r#"{"otaButtonRequired": "off"}"#,
            r#"{"useFallbackStratum": 3}"#,
            r#"{"vrFrequency": 0}"#,
            r#"{"vrFrequency": "fast"}"#,
            r#"{"statsFrequency": 999999}"#,
        ] {
            assert!(SettingsUpdate::from_json_str(bad).is_err(), "{bad}");
        }
        assert!(
            SettingsUpdate::from_json_str(
                r#"{"invertfanpolarity": 0, "autofanpolarity": true, "overclockEnabled": false,
                "otaButtonRequired": 1, "vrFrequency": 15000, "statsFrequency": 60}"#
            )
            .is_ok()
        );

        for bad in [
            r#"{"ssid": ""}"#,
            r#"{"ssid": "123456789012345678901234567890123"}"#,
            r#"{"wifiPass": "short"}"#,
            r#"{"hostname": ""}"#,
            r#"{"hostname": "-bad"}"#,
            r#"{"hostname": "bad host"}"#,
        ] {
            assert!(SettingsUpdate::from_json_str(bad).is_err(), "{bad}");
        }
        assert!(SettingsUpdate::from_json_str(r#"{"wifiPass": ""}"#).is_ok());
        assert!(SettingsUpdate::from_json_str(r#"{"hostname": "miner-01.local"}"#).is_ok());

        assert!(
            SettingsUpdate::from_json_str(
                r#"{"fallbackStratumURL": "", "useFallbackStratum": true}"#
            )
            .is_err()
        );
        let axeos = axeos_pools_info();
        let bad_slot = SettingsUpdate::from_json_str(r#"{"primaryPoolIndex": 5}"#)?;
        assert!(bad_slot.patch_body(&axeos).is_err());
        let good_slot = SettingsUpdate::from_json_str(r#"{"primaryPoolIndex": 1}"#)?;
        assert!(good_slot.patch_body(&axeos).is_ok());
        // Clearing a slot's URL in the same PATCH must not fall back to the old URL in info.
        let cleared_slot =
            SettingsUpdate::from_json_str(r#"{"primaryPoolIndex": 1, "fallbackStratumURL": ""}"#)?;
        assert!(cleared_slot.patch_body(&axeos).is_err());
        Ok(())
    }
}
