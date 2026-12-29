import Lean.Elab.Command
import Lean.Util.CollectAxioms
import AxectlFormal.Address
import AxectlFormal.Settings
import AxectlFormal.Client
import AxectlFormal.Controller
import AxectlFormal.HardwareSafety
import AxectlFormal.Autotune
import AxectlFormal.Monitor
import AxectlFormal.FleetControl
import AxectlFormal.PoolSafety
import AxectlFormal.FanZero
import AxectlFormal.LockOrder
import AxectlFormal.ListWatch
import AxectlFormal.CacheFile
import AxectlFormal.ListDiscover
import AxectlFormal.MdnsLeak
import AxectlFormal.NameLookup
import AxectlFormal.Redirect
import AxectlFormal.Ota

/-!
# Axiom audit

Runs at build time over every declaration of the 18 model modules in `requiredModules`,
compiler-generated ones included. It cannot see this module itself, nor the root `AxectlFormal`,
which only imports; `leanchecker` checks all 20. The build fails if a module declares an axiom, or
if anything depends on an axiom other than `propext`, `Classical.choice` and `Quot.sound`. That
rules out `sorry` (`sorryAx`) and `native_decide` (`Lean.ofReduceBool`, `Lean.trustCompiler` or a
generated axiom). It also fails if a theorem of `requiredTheorems` is missing or is no longer a
theorem, or if `AUDIT_VS_RUST.md` cites a theorem that is not on that list.
-/

open Lean Elab Command

namespace Axectl.Audit

def allowed : List Name := [``propext, ``Classical.choice, ``Quot.sound]

/-- Modules the audit must see, so that dropping an import cannot shrink it silently. -/
def requiredModules : List Name := [
  `AxectlFormal.Address, `AxectlFormal.Settings, `AxectlFormal.Client, `AxectlFormal.Controller,
  `AxectlFormal.HardwareSafety, `AxectlFormal.Autotune, `AxectlFormal.Monitor,
  `AxectlFormal.FleetControl, `AxectlFormal.PoolSafety, `AxectlFormal.FanZero,
  `AxectlFormal.LockOrder, `AxectlFormal.ListWatch, `AxectlFormal.CacheFile,
  `AxectlFormal.ListDiscover, `AxectlFormal.MdnsLeak, `AxectlFormal.NameLookup,
  `AxectlFormal.Redirect, `AxectlFormal.Ota]

/-- Every theorem `AUDIT_VS_RUST.md` cites, and a few more, about the Rust code (`Axectl.Rust`) and
about the design and the next Rust version (`Axectl.Spec`). -/
def requiredTheorems : List Name := [
  ``Axectl.Rust.mcp_unknown_type_targets_none, ``Axectl.Rust.printed_type_roundtrips,
  ``Axectl.Rust.settings_within_safe_envelope, ``Axectl.Rust.every_write_within_safe_envelope,
  ``Axectl.Rust.pool_and_payout_guarded, ``Axectl.Rust.payoutOk_checksum,
  ``Axectl.Rust.Monitor.alert_recovers_after_poll_failures,
  ``Axectl.Rust.mdns_model_precedence, ``Axectl.Rust.fan_zero_overheats,
  -- `list --watch`
  ``Axectl.Rust.ListWatch.alert_iff, ``Axectl.Rust.ListWatch.list_and_monitor_agree,
  ``Axectl.Rust.ListWatch.list_alert_recovers_after_poll_failures,
  -- open gaps
  ``Axectl.Rust.Ota.json_is_never_firmware, ``Axectl.Rust.Ota.json_never_stores_the_image,
  ``Axectl.Rust.Mdns.leak_exhausts_descriptors, ``Axectl.Rust.Mdns.leak_silences_all_alerts,
  ``Axectl.Rust.Mdns.default_monitor_lasts_three_hours,
  ``Axectl.Rust.Names.shared_name_hits_either_miner,
  ``Axectl.Rust.Names.address_falls_back_to_name,
  ``Axectl.Rust.ListWatch.empty_selection_ends_watch,
  ``Axectl.Rust.ListWatch.unreadable_cache_ends_watch,
  ``Axectl.Rust.CacheFile.save_exposes_empty_file,
  ``Axectl.Rust.CacheFile.save_exposes_partial_file,
  ``Axectl.Rust.CacheFile.torn_read_forgets_devices,
  ``Axectl.Rust.CacheFile.torn_read_ends_watch_with_success,
  ``Axectl.Rust.CacheFile.atomic_saves_still_lose_devices,
  ``Axectl.Rust.Locks.monitor_deadlocks, ``Axectl.Rust.Locks.no_order_fits,
  ``Axectl.Rust.Locks.startup_breaks_the_order,
  ``Axectl.Rust.Redirect.settings_follow_redirect,
  ``Axectl.Rust.Redirect.restart_follows_redirect,
  ``Axectl.Rust.Redirect.redirecting_host_looks_like_a_miner,
  -- targets
  ``Axectl.Spec.Ota.refusal_never_flashes, ``Axectl.Spec.Ota.refusal_keeps_other_actions,
  ``Axectl.Spec.Ota.upload_stores_exact_image, ``Axectl.Spec.Ota.json_is_never_uploaded,
  ``Axectl.Spec.Ota.multipart_breaks_raw_endpoint, ``Axectl.Spec.Ota.magic_accepts_truncated_image,
  ``Axectl.Spec.Mdns.guard_bounds_descriptors, ``Axectl.Spec.Mdns.guard_leaks_nothing,
  ``Axectl.Spec.Mdns.shutdown_at_end_still_leaks,
  ``Axectl.Spec.Mdns.guard_without_waiting_is_unbounded,
  ``Axectl.Spec.Names.request_needs_unique_target, ``Axectl.Spec.Names.shared_name_sends_nothing,
  ``Axectl.Spec.Names.unknown_address_sends_nothing, ``Axectl.Spec.Names.order_does_not_matter,
  ``Axectl.Spec.ListWatch.watch_never_ends, ``Axectl.Spec.ListWatch.alert_survives_cache_failures,
  ``Axectl.Spec.ListWatch.first_selection_starts_watch, ``Axectl.Spec.ListWatch.alert_sound,
  ``Axectl.Spec.ListWatch.retry_alone_is_silent,
  ``Axectl.Spec.CacheFile.inv_initial, ``Axectl.Spec.CacheFile.target_always_complete,
  ``Axectl.Spec.CacheFile.open_file_never_changes, ``Axectl.Spec.CacheFile.load_never_torn,
  ``Axectl.Spec.CacheFile.target_never_disappears,
  ``Axectl.Spec.CacheFile.shared_temp_name_publishes_empty_file,
  ``Axectl.Spec.CacheFile.retry_succeeds, ``Axectl.Spec.CacheFile.retry_failure_is_not_empty,
  ``Axectl.Spec.CacheFile.discovery_never_forgets,
  ``Axectl.Spec.CacheFile.locked_updates_keep_devices,
  ``Axectl.Locks.ordered_never_deadlocks, ``Axectl.Locks.run_length,
  ``Axectl.Locks.greedy_workConserving, ``Axectl.Spec.Locks.monitor_never_deadlocks,
  ``Axectl.Spec.Redirect.reaches_only_its_target, ``Axectl.Spec.Redirect.redirect_is_failure,
  ``Axectl.Spec.Redirect.delivered_exactly, ``Axectl.Spec.Redirect.bulk_reaches_only_selected,
  -- A3 to A5: moved miners, file versions, pruning, `--discover`
  ``Axectl.Rust.CacheFile.unsupported_version_ends_watch,
  ``Axectl.Rust.CacheFile.unsupported_version_loads_empty,
  ``Axectl.Rust.CacheFile.unsupported_version_forgets_devices,
  ``Axectl.Spec.CacheFile.unsupported_version_is_kept,
  ``Axectl.Spec.CacheFile.expired_entry_is_dropped, ``Axectl.Spec.CacheFile.update_keeps_iff,
  ``Axectl.Rust.ListDiscover.watch_goes_on_while_type_is_read,
  ``Axectl.Spec.ListDiscover.known_miner_stays_watched,
  ``Axectl.Rust.ListDiscover.hot_miner_ends_its_own_watch,
  ``Axectl.Spec.ListDiscover.first_unread_answer_stays_unknown,
  ``Axectl.Rust.ListDiscover.mdns_answer_hides_the_scan,
  ``Axectl.Spec.ListDiscover.hot_miner_stays_watched,
  ``Axectl.Rust.ListDiscover.unread_info_ends_watch,
  ``Axectl.Spec.Names.missing_serial_keeps_old_entry,
  ``Axectl.Spec.Names.missing_serial_blocks_shared_name,
  ``Axectl.Spec.Names.comparing_none_drops_other_miners,
  ``Axectl.Spec.Names.missing_serial_old_name_means_old_address,
  ``Axectl.Spec.Names.moved_miner_keeps_its_name,
  ``Axectl.Spec.Names.moved_miner_replaces_old_entry,
  ``Axectl.Spec.Names.replace_keeps_entries_distinct,
  ``Axectl.Spec.Names.later_answer_removes_old_entry, ``Axectl.Spec.Names.mem_replace,
  ``Axectl.Spec.Names.missing_serial_replaces_by_address_only,
  ``Axectl.Rust.Names.moved_miner_is_listed_twice,
  -- other results about the code
  ``Axectl.Rust.nonzero_padding_accepted, ``Axectl.Rust.patchBody_no_flat_pool_keys,
  ``Axectl.Rust.poolEntry_preserves, ``Axectl.Rust.patchBody_only_requested,
  ``Axectl.Rust.patchBody_fan_key, ``Axectl.Rust.poolEntry_keeps_password,
  ``Axectl.Rust.unknown_key_refuses_all, ``Axectl.Rust.bad_value_refuses_all,
  ``Axectl.Rust.restart_only_after_updated, ``Axectl.Rust.no_write_without_read,
  ``Axectl.Rust.at_most_one_patch, ``Axectl.Rust.updated_sound,
  ``Axectl.Rust.patch_delivered_at_most_once, ``Axectl.Rust.updated_coreVoltage_exact,
  ``Axectl.Rust.http_error_is_failure, ``Axectl.Rust.mcp_unmatched_is_error,
  ``Axectl.Rust.mcp_success_means_all, ``Axectl.Rust.mcp_all_includes_offline,
  ``Axectl.Rust.json_skips_confirmation, ``Axectl.Rust.parallel_zero_refused,
  ``Axectl.Rust.cli_targets_distinct, ``Axectl.Rust.unconfirmed_text_sends_nothing,
  ``Axectl.Rust.read_only_actions_do_not_mutate, ``Axectl.Rust.mdns_gamma_sound,
  ``Axectl.Rust.invalid_settings_send_nothing, ``Axectl.Rust.mdns_agrees_with_scan,
  ``Axectl.Rust.bulk_touches_only_selected, ``Axectl.Rust.any_model_name_is_nerdqaxe,
  ``Axectl.Rust.all_overrides_other_filters, ``Axectl.Rust.mcp_touches_only_selected,
  ``Axectl.Rust.cached_type_never_rechecked, ``Axectl.Rust.mcp_printed_type_targets_only_that_type,
  ``Axectl.Rust.hardware_settings_still_unchecked, ``Axectl.Rust.fan_mode_still_unchecked,
  ``Axectl.Rust.envelope_edges, ``Axectl.Rust.Monitor.jsonRows_correct,
  ``Axectl.Rust.Monitor.failed_poll_then_recovery, ``Axectl.Rust.Monitor.alerting_device_is_shown,
  ``Axectl.Rust.Monitor.unwanted_type_never_alerts, ``Axectl.Rust.Monitor.dead_sensor_is_silent,
  ``Axectl.Rust.switch_to_cleared_fallback_accepted, ``Axectl.Rust.working_pool_entry_survives,
  ``Axectl.Rust.working_pool_survives, ``Axectl.Rust.clearing_fallback_can_clear_primary,
  ``Axectl.Rust.cutoff_from_axectl_bounds_temperature,
  ``Axectl.Rust.fan_zero_at_full_power_accepted, ``Axectl.Rust.fan_command_leaves_cutoff,
  ``Axectl.Rust.fan_zero_accepted, ``Axectl.Rust.working_cutoff_bounds_temperature,
  ``Axectl.Rust.Redirect.at_most_eleven_hosts,
  -- other results about the design
  ``Axectl.Spec.dryRun_plan_covers_apply, ``Axectl.Spec.dryRun_sends_no_mutation,
  ``Axectl.Spec.fixed_ranges_are_not_board_limits, ``Axectl.Spec.persistent_emergency_halts,
  ``Axectl.Spec.emergency_strictly_cools, ``Axectl.Spec.any_requests_preserve_envelope,
  ``Axectl.Spec.never_steps_up_unless_cool, ``Axectl.Spec.tighter_board_refuses,
  ``Axectl.Spec.board_mismatch_refused, ``Axectl.Spec.apply_preserves_envelope,
  ``Axectl.Spec.ramp_needs_good_telemetry, ``Axectl.Spec.autotune_moves_bounded,
  ``Axectl.Spec.telemetry_loss_falls_back, ``Axectl.Spec.autotune_terminates,
  ``Axectl.Spec.hot_rung_never_revisited, ``Axectl.Spec.ListWatch.unusable_list_is_reported]

/-- The document as it was when this module was compiled. -/
def auditDoc : String := include_str "../AUDIT_VS_RUST.md"

/-- Whether the document cites `c` in backticks, by its last name or with some of its namespace. -/
def cited (c : Name) : Bool :=
  (auditDoc.splitOn "`").any fun p => !p.isEmpty && (s!".{c}").endsWith s!".{p}"

/-- Whether backticked token `tok` matches theorem name `c` by exact last name or namespace suffix. -/
def citationMatches (tok : String) (c : Name) : Bool :=
  !tok.isEmpty && (s!".{c}").endsWith s!".{tok}"

/-- Whether `line` contains at least one unescaped `|` character. -/
def hasUnescapedPipe (line : String) : Bool :=
  let rec go : List Char → Bool
    | [] => false
    | '\\' :: '|' :: rest => go rest
    | '|' :: _ => true
    | _ :: rest => go rest
  go line.toList

/-- Split a GFM table row into trimmed cells, handling optional outer pipes and escaped `\|`. -/
def splitTableRow (line : String) : List String :=
  let rec go (cs : List Char) (cur : List Char) (acc : List String) : List String :=
    match cs with
    | [] => (String.ofList cur.reverse :: acc).reverse
    | '\\' :: '|' :: rest => go rest ('|' :: cur) acc
    | '|' :: rest => go rest [] (String.ofList cur.reverse :: acc)
    | c :: rest => go rest (c :: cur) acc
  let trimmed := line.trimAscii.toString
  let raw := go trimmed.toList [] []
  let raw := if raw.head? == some "" && trimmed.startsWith "|" then raw.drop 1 else raw
  let raw := if raw.getLast? == some "" then raw.dropLast else raw
  raw.map fun c => c.trimAscii.toString

/-- Whether `cells` is a valid GFM table delimiter row (each cell matches `:?-+ :?`). -/
def isDelimiterRow (cells : List String) : Bool :=
  !cells.isEmpty && cells.all fun c =>
    let cs := c.toList
    !cs.isEmpty && cs.any (· == '-') && cs.all fun ch => ch == '-' || ch == ':' || ch == ' '

/-- Extract all CommonMark code spans (single or multi-backtick) from a table cell. -/
def extractCodeSpans (cell : String) : List String := Id.run do
  let cs := cell.toList.toArray
  let mut i := 0
  let mut acc : Array String := #[]
  while i < cs.size do
    if cs[i]! == '`' then
      let mut ticks := 0
      while i + ticks < cs.size && cs[i + ticks]! == '`' do
        ticks := ticks + 1
      let contentStart := i + ticks
      let mut j := contentStart
      let mut found : Option Nat := none
      while j < cs.size do
        if cs[j]! == '`' then
          let mut closeTicks := 0
          while j + closeTicks < cs.size && cs[j + closeTicks]! == '`' do
            closeTicks := closeTicks + 1
          if closeTicks == ticks then
            found := some j
            break
          j := j + closeTicks
        else
          j := j + 1
      match found with
      | some endIdx =>
        let raw := String.ofList ((cs.extract contentStart endIdx).toList)
        let tok := raw.trimAscii.toString
        if !tok.isEmpty then
          acc := acc.push tok
        i := endIdx + ticks
      | none =>
        i := contentStart
    else
      i := i + 1
  return acc.toList

/-- Extract all code-span tokens inside every GFM table column whose header is `Theorem`. -/
def citedTheoremTokens (doc : String) : List String := Id.run do
  let lines := (doc.splitOn "\n").toArray
  let mut i := 0
  let mut inTable := false
  let mut thmCols : List Nat := []
  let mut acc : Array String := #[]
  while i < lines.size do
    let trimmed := lines[i]!.trimAscii.toString
    if !inTable then
      if i + 1 < lines.size then
        let sepLine := lines[i + 1]!
        if hasUnescapedPipe trimmed && hasUnescapedPipe sepLine then
          let header := splitTableRow trimmed
          let sep := splitTableRow sepLine
          if header.length == sep.length && isDelimiterRow sep then
            inTable := true
            thmCols := (header.zipIdx.filter fun (h, _) => h == "Theorem").map Prod.snd
            i := i + 2
            continue
      i := i + 1
    else if trimmed.isEmpty || !hasUnescapedPipe trimmed then
      inTable := false
      thmCols := []
      i := i + 1
    else
      let cells := splitTableRow trimmed
      for col in thmCols do
        if let some cell := cells[col]? then
          for tok in extractCodeSpans cell do
            acc := acc.push tok
      i := i + 1
  return acc.toList

-- Compile-time checks for GFM tables (pipe-less, escaped pipes, multiple Theorem cols, double backticks).
#guard citedTheoremTokens "Prop | Theorem\n---|---\nA \\| B | `foo`, ``bar``" == ["foo", "bar"]
#guard citedTheoremTokens "| Desc | Theorem | Theorem |\n|---|---|---|\n| x \\| y | `baz` | `` qux `` |" == ["baz", "qux"]

/-- Lemmas Lean generates for each type. They are checked, but not listed. -/
def generated (env : Environment) (c : Name) : Bool :=
  c.isInternalDetail || env.isProjectionFn c ||
    [`inj, `injEq, `sizeOf_spec, `eq_def, `ofNat_ctorIdx].any (·.isSuffixOf c)

elab "#audit_axioms" : command => do
  let env ← getEnv
  let mods := env.header.moduleNames
  for m in requiredModules do
    unless mods.contains m do throwError "axiom audit: module {m} is not imported"
  for t in requiredTheorems do
    unless (env.find? t) matches some (.thmInfo _) do
      throwError "axiom audit: {t} is not a theorem"
  let audited := mods.filter (`AxectlFormal).isPrefixOf
  unless audited.size = requiredModules.length do
    throwError "axiom audit: {audited.size} modules imported, {requiredModules.length} listed"
  let mut total := 0
  let mut lines : Array String := #[]
  let mut bad : Array String := #[]
  for i in [0:mods.size] do
    unless (`AxectlFormal).isPrefixOf mods[i]! do continue
    for c in env.header.moduleData[i]!.constNames do
      let some info := env.find? c | throwError "axiom audit: {c} is not in the environment"
      total := total + 1
      if info matches .axiomInfo _ then bad := bad.push s!"{c} is declared as an axiom"
      let axs ← liftCoreM (collectAxioms c)
      let extra := axs.toList.filter (!allowed.contains ·)
      unless extra.isEmpty do bad := bad.push s!"{c} depends on {extra}"
      if (info matches .thmInfo _) && !generated env c then
        lines := lines.push s!"{c}: {axs.toList}"
        if cited c && !requiredTheorems.contains c then
          bad := bad.push s!"AUDIT_VS_RUST.md cites {c}, which is not in requiredTheorems"
  for tok in citedTheoremTokens auditDoc do
    unless requiredTheorems.any (citationMatches tok) do
      bad := bad.push s!"AUDIT_VS_RUST.md cites unknown theorem `{tok}` in a Theorem column"
  unless bad.isEmpty do
    throwError "axiom audit failed:\n{"\n".intercalate bad.toList}"
  logInfo s!"axiom audit passed: {audited.size} modules, {total} declarations, {
    lines.size} theorems, {requiredTheorems.length} required by name\n{
    "\n".intercalate (lines.qsort (· < ·)).toList}"

#audit_axioms

end Axectl.Audit
