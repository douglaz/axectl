# Audit: formal model against the Rust code

## Current branch status

The baseline audit below was written against historical commit `5a4a1d5`, before the v2 hardening
commits on this branch. The eight hardware-safety and reliability defects listed in the table below
(P2-1, A1–A5, L1, R1) from that baseline are addressed on this branch (other lower-priority items
such as P2-11 remain open as noted in the baseline sections below):

| # | Historical baseline (`5a4a1d5`) | Disposition on current branch |
|---|---|---|
| P2-1 | Fan fixed at 0% allowed | Fixed: manual fan speed requires `>= 20%`, and switching to manual mode (top-level or `fans[]`) requires an explicit speed. |
| A1 | JSON posted to raw OTA endpoints | Fixed: firmware and AxeOS OTA endpoints are refused before any request is sent. |
| A2 | mDNS daemon thread/socket leak | Fixed: discoveries share one managed mDNS daemon instead of leaking per call. |
| A3 | Shared-name race, moved miners duplicated, address fallback to name | Fixed: ambiguous names fail closed, moved miners deduplicate by normalized serial number, live serial identity is checked before mutations, and addresses match addresses only. |
| A4 | Non-atomic cache saves, version mismatch wipes cache, watch ends on bad cache | Fixed: atomic temp-file + rename under a lock file (`DeviceCache::update`), version mismatch fails closed, and `list --watch` keeps polling and alerting. |
| A5 | mDNS failure overwrites known device type with `unknown` | Fixed: known cached device type is preserved and recovered types propagate into running monitors. |
| L1 | Opposite lock order (`cache` vs `state`) | Fixed: `state` is always locked before `cache`. |
| R1 | HTTP redirects followed on mutating requests | Fixed: HTTP client uses `Policy::none()`. |

The sections below preserve the original `5a4a1d5` baseline audit and Lean 4 specification.

---

The Rust code audited in the baseline below is historical commit `5a4a1d5`; line numbers refer to
it. The earlier audit was made on `1950638`. The formal model commits themselves did not modify
Rust files; the v2 fixes that close A1–A5, L1, R1, and P2-1 follow in later commits on this branch.

## Baseline result (`5a4a1d5`)

- **P1-1, P1-2, P1-4, P1-5 and P1-6 are closed**, each by a theorem about the fixed code.
- **P1-3 is closed for the limits the fix set**: shutdown temperature, fan target, fan percentages,
  gains and `fans[]`. Four of the twelve settings in the original finding still take any value;
  they are now P2-11.
- **P2-5, P2-7, P2-8 and P2-10 are closed.**
- **P2-1 is open and matters for heat.** With the fan fixed at 0 %, the firmware's own shutdown is
  the only protection left, and axectl never checks that it is set.
- **Seven more defects are open in `5a4a1d5`**: A1 to A5, a deadlock (L1) and redirects (R1). At `5a4a1d5`, none
  was fixed in Rust yet (see the current branch disposition table above). The model shows each one, and states what v2 must do.
- Several of them limit results above. The monitor can stop polling (A2, L1), so P1-5 holds only
  while it runs. `list --watch` can end by itself (A4, A5). Redirects (R1) can carry a request past
  the selected devices.

axectl still reads miners and sends settings. It has no autotune loop, no limits per board, no
action on overheating, no `--dry-run` and no rollback (`README.md:435` lists it as future work). So:

- **`Axectl.Rust`** models the code as it is. Its theorems are guarantees, or gaps marked **Gap**.
- **`Axectl.Spec`** is a design: the missing parts, and the requirements for v2. Its theorems are
  about that design. They model the v2 design target rather than proving Rust source equivalence directly.

## P1 findings

| # | What was wrong | What is now proved | Theorem |
|---|---|---|---|
| P1-1 | An unknown device type in an MCP bulk tool targeted the whole fleet. | An unknown type is an error and no device gets a request, even with `all`. Every type name axectl prints selects exactly that type. | `mcp_unknown_type_targets_none`, `printed_type_roundtrips`, `mcp_printed_type_targets_only_that_type` |
| P1-2 | No voltage or frequency limit. | Every write is within 900–1300 mV and 50–1000 MHz. | `settings_within_safe_envelope`, `every_write_within_safe_envelope` |
| P1-3 | Thermal protection settings were not checked. | Every write keeps shutdown at 40–85 °C, fan target at 35–75 °C, fan percentages at 0–100 and gains at 0 or above, also in `fans[]` and `fans[].pid`. | same, and `envelope_edges` |
| P1-4 | An empty address or pool replaced a working one. | A blank host, port or user, also in `pools[]`, and an address without a valid checksum are refused before any request is sent. An accepted update keeps a working primary pool working. | `pool_and_payout_guarded`, `payoutOk_checksum`, `working_pool_survives`, `working_pool_entry_survives` |
| P1-5 | One failed poll ended temperature alerts. | After any finite run of polls and discoveries, failed polls included, the next reading above the threshold raises the alert. | `alert_recovers_after_poll_failures`, `failed_poll_then_recovery` |
| P1-6 | mDNS labelled a NerdQAxe++ as a Bitaxe Gamma. | A device that reports `deviceModel` is never labelled as any Bitaxe, whatever its chip. mDNS and the IP scan agree. | `mdns_model_precedence`, `mdns_gamma_sound`, `mdns_agrees_with_scan` |

`every_write_within_safe_envelope` covers all callers of `write_settings`: `axectl bulk`,
`axectl control`, the MCP bulk tools and the MCP tools for one device.

Limits of these results:

- **P1-4:** a blank fallback pool is accepted on purpose when `fallbackStratumURL` is `""`. The
  checksum applies to `update-bitcoin-address` only; `stratumUser` set through `update-settings` is
  checked for blanks, not for a valid address, because some pools use other names.
- **P1-5:** needs `--temp-alert`, and a device that passes the type filter. See P2-13. It also
  takes for granted that polls keep coming; A2 and L1 break that. `list --watch` has a loop of its
  own, see below.
- **P1-6:** a NerdQAxe++ whose answer cannot be read is labelled `unknown`. The proof rests on the
  board reporting `deviceModel`.

## The second alert loop: `list --watch`

The first model covered only `axectl monitor`. `axectl list --watch --temp-alert` has separate alert
code (`src/cli/commands/handlers/list.rs:141-765`), now in `ListWatch.lean`.

| What is proved about `5a4a1d5` | Theorem |
|---|---|
| An alert is raised exactly for a wanted device, marked online in the cache, that answers above the threshold | `ListWatch.alert_iff` |
| For devices the cache marks online, both loops raise the same alerts for the same answers | `list_and_monitor_agree` |
| **Without `--discover`:** failed polls do not end the watch, if no other process writes the cache file | `list_alert_recovers_after_poll_failures` |
| **With `--discover`:** the same holds only while every discovery that finds the miner also reads its type, and the miner is never pruned | `watch_goes_on_while_type_is_read` |

Unlike the monitor, this loop reads the device list from the file in every round. That is where A4
comes in. With `--discover` the same process also rewrites that file at the start of every round. That
is where A5 comes in: the first of the two results says nothing about such a run.

## Open defects A1 to A5, L1 and R1

All were found by reading the code, and none was run. The table is about `5a4a1d5`.

| # | Defect | Where | Theorem |
|---|---|---|---|
| A1 | Firmware and AxeOS updates post `{"url": ...}` as JSON. An endpoint that writes the body to flash never gets the image. | `src/api/client.rs:359-434` | `json_is_never_firmware`, `json_never_stores_the_image` |
| A2 | Each mDNS discovery leaves a daemon thread and its sockets behind. When the descriptors run out, every poll fails and no temperature alert is raised. | `src/discovery/mdns.rs:78` | `leak_exhausts_descriptors`, `leak_silences_all_alerts` |
| A3 | If two miners share a name, the order of a `HashMap` picks which one is written to or restarted. | `src/cache.rs:212-226` | `shared_name_hits_either_miner` |
| A3 | A miner that gets a new address is listed twice, because `serial_number` is never compared. | `src/cache.rs:152-162` | `moved_miner_is_listed_twice` |
| A3 | An address that is not in the cache falls back to a miner that has it as its name. | same | `address_falls_back_to_name` |
| A4 | A save truncates the file first, so readers can find it empty or cut off. | `src/cache.rs:129` | `save_exposes_empty_file`, `save_exposes_partial_file` |
| A4 | `list --watch` ends for good on one empty selection, with exit code 0. | `src/cli/commands/handlers/list.rs:196-223` | `empty_selection_ends_watch` |
| A4 | Discovery treats an unreadable file as an empty one, and saves over it. Every device it does not find itself is forgotten. | `src/cli/commands/handlers/discovery.rs:52-56`, `174` | `torn_read_forgets_devices` |
| A4 | A file whose `version` is not 2 loads as an empty cache, with a warning in the log only. The watch then ends with exit code 0, and discovery saves over the file. | `src/cache.rs:104-110` | `unsupported_version_loads_empty`, `unsupported_version_ends_watch`, `unsupported_version_forgets_devices` |
| A5 | With `--device-type`, `list --watch --discover` can end itself with exit code 0. If a miner passes the health check but its info request fails, mDNS reports it as `unknown`, `update_device` puts that over the known type, and the selection is empty. | `src/discovery/mdns.rs:235-239`, `src/cache.rs:152-156`, `src/cli/commands/handlers/list.rs:143-223` | `unread_info_ends_watch`, `hot_miner_ends_its_own_watch` |
| L1 | `poll_devices` locks `state`, then `cache`; discovery locks `cache`, then `state`. With `monitor --discover` they can block each other for ever. | `src/cli/commands/handlers/monitor_async.rs:499-500`, `338-339` | `monitor_deadlocks`, `no_order_fits` |
| R1 | Redirects are followed to any host, up to ten times. A settings write keeps its method and body after a 301, 302, 307 or 308, also if it holds a WiFi or pool password. | `src/api/client.rs:35` | `settings_follow_redirect`, `restart_follows_redirect` |
| R1 | A host that redirects to a miner is listed as that miner. | same | `redirecting_host_looks_like_a_miner` |

Notes:

- **A1** depends on firmware behaviour that was not checked here: `RawEndpoint` assumes that the
  endpoint stores the body as it is.
- **A2**: in `mdns-sd` 0.17.2 a daemon keeps six descriptors with IPv4 and IPv6. With a limit of
  1024, 20 already in use and one discovery a minute, that lasts just under three hours
  (`default_monitor_lasts_three_hours`). This is arithmetic from the source, not a measurement.
  `list --watch --discover` and the MCP server leak in the same way.
- **A4**: a half-written file alone makes `list` fail with an error, not with exit code 0
  (`unreadable_cache_ends_watch`). Exit code 0 needs an empty list. With `--discover` one leads to the
  other: discovery reads the half-written file, finds nothing, saves an empty list, and `list`
  loads that (`torn_read_ends_watch_with_success`). `monitor --discover` can race with itself,
  because `perform_discovery` writes the file without taking the `cache` lock.
- **A4, another version**: here `list` needs no `--discover` to end with exit code 0. The file has to
  parse, so this is about a version that keeps the current fields.
- **A5** needs neither a second process nor a half-written file. mDNS runs before the probe of cached
  addresses and the scan, and its answer is kept even if they read the type a moment later
  (`mdns_answer_hides_the_scan`). The probe and the scan never report `unknown` for an info request
  that failed, so a run with `--no-mdns` is not affected. A miner whose info fails drops out without a
  word, and its alerts with it, until its info is read again; `bulk --device-type` leaves it out too.
  The watch ends in the round that leaves no miner selected. A discovery by another process does the
  same to a `list --watch --device-type` without `--discover`.
- **A4, one device**: `axectl control` also treats an unreadable file as an empty one
  (`control.rs:43`). It prints "Device not found", and a restart or update then exits with code 0
  (`control.rs:70`).
- **L1** needs both tasks within a few instructions of each other, so it is rare. How often it
  happens was not measured. Ctrl-C does not help then: the main task is not listening, and tokio
  has replaced the default handler. The process has to be killed.
- **R1** limits the two rows below that point to it. They are about the requests axectl starts, and
  one request can be passed on until it has reached eleven hosts (`at_most_eleven_hosts`).

## Requirements for v2

These are proved about the design in `Axectl.Spec`, not about Rust code. The last column lists what a
simpler fix would miss.

| # | Requirement | Theorem | Not enough |
|---|---|---|---|
| A1 | First refuse both updates before any request. Later, post the image itself, checked, in the format this firmware reads. | `refusal_never_flashes`, `upload_stores_exact_image`, `json_is_never_uploaded` | Multipart to an endpoint that expects raw bytes stores the multipart header too (`multipart_breaks_raw_endpoint`). The first byte does not reveal a download that was cut off (`magic_accepts_truncated_image`), so a digest is needed. |
| A2 | Shut every daemon down from a `Drop` guard, and count daemons that are still closing in the limit. | `guard_bounds_descriptors`, `guard_leaks_nothing` | `shutdown()` as the last statement misses early returns (`shutdown_at_end_still_leaks`). A guard that nobody waits for has no bound (`guard_without_waiting_is_unbounded`). |
| A3 | A device found with a serial number replaces every entry that has the same one. | `moved_miner_replaces_old_entry`, `moved_miner_keeps_its_name`, `replace_keeps_entries_distinct` | Comparing the two fields with `==` also matches `None` with `None`, and drops miners that were not identified (`comparing_none_drops_other_miners`). |
| A3 | A name must match exactly one cached device, or nothing is sent. An address matches addresses only. | `request_needs_unique_target`, `shared_name_sends_nothing`, `unknown_address_sends_nothing`, `order_does_not_matter` | |
| A4 | Save to a temporary file, then rename it. | `target_always_complete`, `open_file_never_changes`, `load_never_torn` | If two saves share the temporary name, an empty file can be published (`shared_temp_name_publishes_empty_file`). |
| A4 | Load, merge and save under one lock on the file. Never save after a failed load. Devices seen within the last seven days are then never lost. | `locked_updates_keep_devices`, `discovery_never_forgets`, `update_keeps_iff`, `retry_failure_is_not_empty` | Renaming alone still loses devices that another process added in between (`atomic_saves_still_lose_devices`). |
| A4 | `list --watch` keeps running, reports the bad round, and keeps polling every miner it has selected before. | `watch_never_ends`, `alert_survives_cache_failures`, `unusable_list_is_reported` | A loop that only retries raises no alert while the list is empty (`retry_alone_is_silent`). |
| A4 | Treat another `version` as a failed load, not as an empty cache. | `unsupported_version_is_kept` | |
| A5 | If mDNS cannot read the info, keep the type the cache has for the address. | `known_miner_stays_watched`, `hot_miner_stays_watched` | |
| L1 | Always lock `state` before `cache`. | `monitor_never_deadlocks`, `ordered_never_deadlocks` | The start-up code breaks this order too (`startup_breaks_the_order`). |
| R1 | Use `Policy::none()`. A redirect is then a failure. | `reaches_only_its_target`, `redirect_is_failure`, `bulk_reaches_only_selected` | |

Limits of these requirements:

- **A2**: `mdns-sd` reports `Shutdown` just before it closes its sockets, so even a guard that waits
  for the report can overlap for a moment. One daemon for the whole process avoids that.
- **A3**: "one device" means one *cached* device. A miner whose address changed stays in the cache
  under the old one until it has not been seen for seven days (`expired_entry_is_dropped`), and until
  then its name is refused. Replacing entries with the same `serial_number` prevents that, but only if
  both entries have one.
- **A3 without a serial number**: if the info request fails, mDNS stores `serial_number: None`, so
  there is nothing to compare, and the old entry stays as it does today
  (`missing_serial_replaces_by_address_only`, `missing_serial_keeps_old_entry`). If both entries
  have the same name, the name is refused (`missing_serial_blocks_shared_name`). More often the
  names differ, because the new entry gets its mDNS host name; the old name then still means the old
  address (`missing_serial_old_name_means_old_address`). The next discovery that reads the info
  removes both leftovers (`later_answer_removes_old_entry`). An answer without info also erases the
  serial number of an entry at the same address. The model does not require v2 to keep it, but it
  should, as with the type.
- **A4 and pruning**: `discovery_never_forgets` and `locked_updates_keep_devices` cover the seven days
  after a device was last seen. After that discovery drops it on purpose, unless it finds it again.
  The two theorems are about merging and pruning only: the replacement for A3 also removes the old
  address of a miner that moved, and nothing else (`mem_replace`).
- **A5**: the watch still loses a miner that is pruned, or whose address now answers as another type.
  A miner whose info was never read has no type to keep, and stays outside a `--device-type` selection
  (`first_unread_answer_stays_unknown`). A kept type can be wrong if another board took over the
  address and cannot be read, so a write still has to check the board first (P2-4).
- **A4**: a sudden power loss is not modelled. A miner that was removed on purpose is polled until
  `list --watch` is restarted.
- **L1**: the model covers these two locks. It does not cover waiting for a full channel, so no
  lock may be held while sending on one. The current code follows that rule.
- **R1**: a proxy set in the environment, such as `HTTP_PROXY`, is a separate way to another host, and
  is not modelled.

## P2 findings closed by the fix

| # | What is now true | Theorem |
|---|---|---|
| P2-5 | Each JSON row shows the device's own answer to that poll, offline devices included. | `jsonRows_correct`, `alerting_device_is_shown` |
| P2-7 | An HTTP error from a restart, firmware or AxeOS update is a failure. | `http_error_is_failure` (restates the rule; the evidence is the Rust test) |
| P2-8 | An address that matches nothing, or a device that fails, makes the MCP call an error. | `mcp_unmatched_is_error`, `mcp_success_means_all` |
| P2-10 | `--parallel 0` is refused. | `parallel_zero_refused` |

## Open findings

*Reproduced* means a test in a scratch copy of the fixed Rust code showed it, on loopback only.
*Read* means it was found by reading the code.

| # | Defect | Where | Theorem | Evidence |
|---|---|---|---|---|
| P2-1 | The fan can be fixed at 0 %, on one miner or all, even together with 1300 mV and 1000 MHz. See below. | `src/api/settings.rs:167-170`, `327` | `fan_zero_accepted`, `fan_zero_at_full_power_accepted`, `fan_zero_overheats` | Reproduced |
| P2-2 | `--format json` skips the confirmation prompt without `--force`, firmware updates included. | `src/cli/commands/handlers/bulk.rs:157` | `json_skips_confirmation` | Read |
| P2-3 | `--all` silently overrides `--ip-address` and `--device-type`. | `src/cli/commands/handlers/bulk.rs:276-279` | `all_overrides_other_filters` | Read |
| P2-4 | The board is not checked again before a write, so after an address change settings can reach another board. MCP bulk tools also target devices marked offline. | `src/api/client.rs:268`, `src/mcp_server.rs:185` | `cached_type_never_rechecked`, `mcp_all_includes_offline` | Read |
| P2-6 | A dead sensor reading `-1` raises no alert, and the regulator temperature `vrTemp` is never read. | `src/cli/commands/handlers/monitor_async.rs:520` | `dead_sensor_is_silent` | Read |
| P2-9 | A partly applied write is reported but not undone. | `src/api/client.rs:268-299` | none | Read |
| P2-11 **new** | `vrFrequency`, `invertfanpolarity`, `autofanpolarity`, `overclockEnabled` and the `mode` of a `fans[]` entry accept any JSON value. They were part of P1-3. | `src/api/settings.rs:530-575` | `hardware_settings_still_unchecked`, `fan_mode_still_unchecked` | Reproduced |
| P2-12 **new** | A miner can still end up on a blank pool: clearing the fallback is accepted together with `useFallbackStratum: true` or `primaryPoolIndex: 1`. If a device has its primary pool in slot 1 and does not report `secondaryPoolIndex`, clearing the fallback clears the primary. | `src/api/settings.rs:263`, `278-283`, `384-395` | `switch_to_cleared_fallback_accepted`, `clearing_fallback_can_clear_primary` | Reproduced (validation and body) |
| P2-13 **new** | With a type filter, a device first seen while it could not be read keeps the type `unknown` and never alerts, even after discovery identifies it. | `src/cli/commands/handlers/monitor_async.rs:342`, `430-435` | `unwanted_type_never_alerts` | Reproduced |
| P2-14 **new** | One range serves every board, voltage and frequency are not checked together, and any `deviceModel` text, such as a single-chip NerdAxe, is labelled NerdQAxe++. | `src/api/settings.rs:161-181`, `src/api/models.rs:642`, `674` | `fixed_ranges_are_not_board_limits`, `any_model_name_is_nerdqaxe` | Reproduced |
| P3-1 | `--temp-alert nan` should parse and would never alert. | `src/cli/commands.rs:145` | none | Read |
| P3-2 **new** | The address check accepts testnet addresses, and 32-byte SegWit addresses with non-zero padding bits. | `src/api/address.rs:27`, `54-57` | `nonzero_padding_accepted` | Reproduced |

### P2-1: can a fan at 0 % still break thermal safety?

Yes, under `autofanspeed = 0`, unless the firmware stops the board itself.

- `fan_zero_overheats`: if a board gains heat at 0 % fan at every temperature up to a limit, and its
  shutdown is missing or set above that limit, it passes the limit from any starting temperature.
- `working_cutoff_bounds_temperature`: with a working shutdown it stays within one time step of
  heating above it. If axectl set the shutdown, that is 85 °C plus one step
  (`cutoff_from_axectl_bounds_temperature`).
- `fan_command_leaves_cutoff`: the fan command does not set the shutdown, and axectl never reads it.
  A board that was given 9999 °C before the fix still has it, with no warning.

The board in these theorems is a simple model with free numbers. How a real board heats up, and
whether its firmware shuts down in time, was not measured. A floor for the manual speed, or a check
of the stored `overheat_temp` before a fan write, would close the gap.

## Other guarantees

| Guarantee | Theorem |
|---|---|
| One unknown or old name, or one bad value, refuses the whole update | `unknown_key_refuses_all`, `bad_value_refuses_all`, `invalid_settings_send_nothing` |
| The body holds only what was asked for, under the names this device reads | `patchBody_only_requested`, `patchBody_fan_key`, `patchBody_no_flat_pool_keys` |
| Changing one pool field keeps the others, and never blanks an unreported password | `poolEntry_preserves`, `poolEntry_keeps_password` |
| Nothing is written if the current settings cannot be read | `no_write_without_read` |
| A settings write is sent to its device at most once (but see R1) | `patch_delivered_at_most_once`, `at_most_one_patch` |
| "Updated" means every reportable field was read back with a matching value | `updated_sound`, `updated_coreVoltage_exact` |
| `--restart` restarts only devices that applied the change | `restart_only_after_updated` |
| Requests are addressed only to selected devices (but see R1) | `bulk_touches_only_selected`, `cli_targets_distinct`, `mcp_touches_only_selected` |
| An unconfirmed change in text mode sends nothing, and read-only actions change nothing | `unconfirmed_text_sends_nothing`, `read_only_actions_do_not_mutate` |

## What the reference design adds

None of this is in the Rust code.

| Property | Theorem |
|---|---|
| Writes stay inside the limits of the board the device reports now, `V² f` included | `apply_preserves_envelope`, `any_requests_preserve_envelope`, `tighter_board_refuses`, `board_mismatch_refused` |
| Unless all sensors are fresh and cool, nothing raises voltage or frequency or slows the fan | `never_steps_up_unless_cool`, `telemetry_loss_falls_back`, `ramp_needs_good_telemetry` |
| Each emergency step cools, and a lasting emergency stops hashing | `emergency_strictly_cools`, `persistent_emergency_halts` |
| The search ends, and never retries a setting that ran hot | `autotune_terminates`, `autotune_moves_bounded`, `hot_rung_never_revisited` |
| Dry run changes nothing and lists every change a real run makes | `dryRun_sends_no_mutation`, `dryRun_plan_covers_apply` |

## Limits of the model

- The model was written by hand from the Rust source, and nothing proves that the two agree. All nine
  tables in `settings.rs` were compared with it by script and were identical. The addresses, pool
  settings and most limit values of the Rust unit tests are also checked in Lean.
- The address check, SHA-256 included, is computed inside Lean. That a random error has a small
  chance of passing a checksum is not proved.
- Numbers are exact, not `f64`. Lower-casing covers ASCII only. The model leaves out the NerdQAxe++
  v1.1 `stratum` object, text output, HTTP timing and hashrate alerts.
- Redirects, descriptors and locks follow the source of the versions in the audited `5a4a1d5` `Cargo.lock`:
  reqwest 0.12.28, tower-http 0.6.11, mdns-sd 0.17.2 and tokio 1.54.2.
- Firmware was not examined. Limits describe what axectl sends, not what a board then does.
- Board limits in `Axectl.Spec` are parameters. The numbers in `exampleProfile` are made up.

## Checking it

With Lean 4.37.1 on the path, in `formal/`:

```sh
lake build
lake env leanchecker AxectlFormal AxectlFormal.Address AxectlFormal.Settings AxectlFormal.Client \
  AxectlFormal.Controller AxectlFormal.HardwareSafety AxectlFormal.Autotune AxectlFormal.Monitor \
  AxectlFormal.FleetControl AxectlFormal.PoolSafety AxectlFormal.FanZero AxectlFormal.LockOrder \
  AxectlFormal.ListWatch AxectlFormal.CacheFile AxectlFormal.ListDiscover AxectlFormal.MdnsLeak \
  AxectlFormal.NameLookup AxectlFormal.Redirect AxectlFormal.Ota AxectlFormal.AxiomAudit
```

There are 20 modules, and `leanchecker` gets all of them: 18 with the model, the root `AxectlFormal`,
which only imports, and `AxiomAudit`.

`AxiomAudit.lean` looks at every declaration of the 18 model modules. It fails the build if one uses
an axiom other than `propext`, `Classical.choice` or `Quot.sound`, if a theorem it lists by name is
missing, if this file cites an existing theorem that is not on that list, or if a `Theorem` table
column cites an unknown or misspelled theorem name. Lake does not notice a change to
this file alone, so run `lake clean` before the build after editing it.
