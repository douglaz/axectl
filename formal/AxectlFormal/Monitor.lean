import AxectlFormal.FleetControl

/-!
# Model of the monitoring loop in `src/cli/commands/handlers/monitor_async.rs`

This is one of the two loops in axectl that look at temperature; `ListWatch.lean` has the other.
It prints alerts and never writes to a device. The model takes for granted that the loop keeps
running, which `LockOrder.lean` and `MdnsLeak.lean` show is not always so. It keeps each device's
address, type, online flag and last temperature, for a run with `--temp-alert` and
without `--no-stats`.
-/

namespace Axectl.Rust.Monitor

structure Dev where
  ip : String
  type : DeviceType
  online : Bool
  /-- `temperature_celsius` of the device's stats, if it has any. -/
  temp : Option Int
  /-- `last_seen`, in seconds. Only pruning in `CacheFile.lean` reads it. The monitor never does, so
  `afterPoll` leaves out that a good poll renews it. -/
  lastSeen : Int
  deriving DecidableEq

/-- Result of `collect_device_stats` for an address: `none` for an error or a timeout. A reply
whose `temp` is missing fails to parse, so it is `none` too. -/
abbrev Poll := String → Option Int

/-- The `--device-type` filter; `none` without one. -/
abbrev TypeFilter := Option Filter

def wanted (flt : TypeFilter) (d : Dev) : Bool := flt.all (·.matches d.type)

/-- Devices whose stats are requested, monitor_async.rs:425. The online flag does not matter. -/
def watched (flt : TypeFilter) (s : List Dev) : List Dev := s.filter (wanted flt)

/-- One poll updates the state, monitor_async.rs:518. -/
def afterPoll (flt : TypeFilter) (s : List Dev) (r : Poll) : List Dev :=
  s.map fun d => if wanted flt d then
    (match r d.ip with
      | some t => { d with online := true, temp := some t }
      | none => { d with online := false, temp := none })
  else d

/-- Background discovery adds only addresses the state does not hold, monitor_async.rs:342. -/
def afterDiscovery (s found : List Dev) : List Dev :=
  s ++ found.filter fun d => !s.any (·.ip == d.ip)

inductive Event where
  | poll (r : Poll)
  | discovery (found : List Dev)

def next (flt : TypeFilter) (s : List Dev) : Event → List Dev
  | .poll r => afterPoll flt s r
  | .discovery f => afterDiscovery s f

/-- Temperature alerts of one poll, monitor_async.rs:520. -/
def alerts (flt : TypeFilter) (s : List Dev) (r : Poll) (threshold : Int) : List String :=
  (watched flt s).filterMap fun d => match r d.ip with
    | some t => if threshold < t then some d.ip else none
    | none => none

/-- The alert is exact: a device is reported exactly when it is watched and answers with a
temperature above the threshold. Whether it was online before plays no part. -/
theorem alert_iff {flt : TypeFilter} {s : List Dev} {r : Poll} {threshold : Int} {ip : String} :
    ip ∈ alerts flt s r threshold ↔
      ∃ d ∈ s, wanted flt d = true ∧ d.ip = ip ∧ ∃ t, r ip = some t ∧ threshold < t := by
  constructor
  · intro h
    obtain ⟨d, hm, ha⟩ := List.mem_filterMap.1 h
    obtain ⟨hs, ho⟩ := List.mem_filter.1 hm
    split at ha
    · rename_i t ht
      split at ha
      · rename_i hlt
        have hip := Option.some.inj ha
        exact ⟨d, hs, ho, hip, t, hip ▸ ht, hlt⟩
      · simp at ha
    · simp at ha
  · rintro ⟨d, hs, ho, rfl, t, ht, hlt⟩
    exact List.mem_filterMap.2 ⟨d, List.mem_filter.2 ⟨hs, ho⟩, by simp [ht, hlt]⟩

/-- The state holds a device at `ip` that the filter wants. -/
def Watched (flt : TypeFilter) (ip : String) (s : List Dev) : Prop :=
  ∃ d ∈ s, d.ip = ip ∧ wanted flt d = true

/-- Neither a poll, failed or not, nor a discovery ends the watch on a device. -/
theorem watched_next {flt : TypeFilter} {ip : String} {s : List Dev} (h : Watched flt ip s)
    (e : Event) : Watched flt ip (next flt s e) := by
  obtain ⟨d, hd, hip, hw⟩ := h
  cases e with
  | poll r =>
    refine ⟨_, List.mem_map.2 ⟨d, hd, rfl⟩, ?_⟩
    simp only [hw, ite_true]
    split <;> exact ⟨hip, hw⟩
  | discovery f => exact ⟨d, List.mem_append.2 (.inl hd), hip, hw⟩

theorem watched_forever {flt : TypeFilter} {ip : String} {s : List Dev} (h : Watched flt ip s)
    (es : List Event) : Watched flt ip (es.foldl (next flt) s) := by
  induction es generalizing s with
  | nil => exact h
  | cons e t ih => exact ih (watched_next h e)

/-- **P1-5.** After any finite sequence of polls and discoveries, failed polls included, the next
poll that reads a temperature above the threshold raises the alert. -/
theorem alert_recovers_after_poll_failures {flt : TypeFilter} {ip : String} {s : List Dev}
    (h : Watched flt ip s) (es : List Event) {r : Poll} {t threshold : Int}
    (hr : r ip = some t) (ht : threshold < t) :
    ip ∈ alerts flt (es.foldl (next flt) s) r threshold := by
  obtain ⟨d, hd, hip, hw⟩ := watched_forever h es
  exact alert_iff.2 ⟨d, hd, hw, hip, t, hr, ht⟩

/-- The recovery is a real one: a watched device that failed a poll is offline with no
temperature, and the first poll it answers brings it back online with the new reading. -/
theorem failed_poll_then_recovery (flt : TypeFilter) (d : Dev) (hw : wanted flt d = true)
    (fail ok : Poll) (t : Int) (hf : fail d.ip = none) (ho : ok d.ip = some t) :
    afterPoll flt [d] fail = [{ d with online := false, temp := none }] ∧
    afterPoll flt (afterPoll flt [d] fail) ok = [{ d with online := true, temp := some t }] := by
  have h1 : afterPoll flt [d] fail = [{ d with online := false, temp := none }] := by
    simp [afterPoll, hw, hf]
  refine ⟨h1, ?_⟩
  rw [h1]
  have : wanted flt { d with online := false, temp := none } = true := hw
  simp [afterPoll, this, ho]

/-- **Gap.** Discovery never refreshes the type of an address it already knows. A device first
seen while it could not be read has type `unknown`, so with a type filter it is never watched
and never alerts, although later discoveries identify it. -/
theorem unwanted_type_never_alerts {flt : TypeFilter} {ip : String} {s : List Dev}
    (hk : ∃ d ∈ s, d.ip = ip) (hu : ∀ d ∈ s, d.ip = ip → wanted flt d = false)
    (es : List Event) (r : Poll) (threshold : Int) :
    ip ∉ alerts flt (es.foldl (next flt) s) r threshold := by
  have inv : (∃ d ∈ es.foldl (next flt) s, d.ip = ip) ∧
      ∀ d ∈ es.foldl (next flt) s, d.ip = ip → wanted flt d = false := by
    induction es generalizing s with
    | nil => exact ⟨hk, hu⟩
    | cons e t ih =>
      refine ih (s := next flt s e) ?_ ?_
      · obtain ⟨d, hd, hip⟩ := hk
        cases e with
        | poll r => exact ⟨d, List.mem_map.2 ⟨d, hd, by simp [hu d hd hip]⟩, hip⟩
        | discovery f => exact ⟨d, List.mem_append.2 (.inl hd), hip⟩
      · intro x hx hxip
        cases e with
        | poll r =>
          obtain ⟨y, hy, rfl⟩ := List.mem_map.1 hx
          cases hw : wanted flt y with
          | false => exact hw
          | true =>
            have hyip : y.ip = ip := by
              simp only [hw, ite_true] at hxip
              split at hxip <;> exact hxip
            rw [hu y hy hyip] at hw
            simp at hw
        | discovery f =>
          rcases List.mem_append.1 hx with hx | hx
          · exact hu x hx hxip
          · obtain ⟨d, hd, hip⟩ := hk
            have := (List.mem_filter.1 hx).2
            simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq] at this
            exact absurd (hip.trans hxip.symm) (this d hd)
  intro hc
  obtain ⟨d, hd, hw, hip, _⟩ := alert_iff.1 hc
  rw [inv.2 d hd hip] at hw
  simp at hw

/-- **Gap.** A dead sensor that reads `-1` looks cold, so no non-negative threshold alerts. -/
theorem dead_sensor_is_silent {flt : TypeFilter} {s : List Dev} {r : Poll} {ip : String}
    {threshold : Int} (hr : r ip = some (-1)) (ht : 0 ≤ threshold) :
    ip ∉ alerts flt s r threshold := by
  intro h
  obtain ⟨_, _, _, _, t, h1, h2⟩ := alert_iff.1 h
  rw [hr] at h1
  have := Option.some.inj h1
  omega

/-! ## JSON rows -/

/-- The devices printed after a poll, each with its own stats, monitor_async.rs:446. -/
def jsonRows (flt : TypeFilter) (all : Bool) (s : List Dev) (r : Poll) :
    List (String × Option Int) :=
  ((watched flt (afterPoll flt s r)).filter fun d => all || d.online).map fun d => (d.ip, d.temp)

/-- Every row shows that device's own answer to this poll, offline devices included. -/
theorem jsonRows_correct {flt : TypeFilter} {all : Bool} {s : List Dev} {r : Poll}
    {row : String × Option Int} (h : row ∈ jsonRows flt all s r) : row.2 = r row.1 := by
  obtain ⟨d, hd, rfl⟩ := List.mem_map.1 h
  obtain ⟨hw, _⟩ := List.mem_filter.1 hd
  obtain ⟨hm, hw⟩ := List.mem_filter.1 hw
  obtain ⟨y, _, rfl⟩ := List.mem_map.1 hm
  cases hy : wanted flt y with
  | true => simp only [ite_true]; split <;> simp_all
  | false => simp only [hy, Bool.false_eq_true, ite_false] at hw

/-- A device above the threshold is in the output of the poll that raised its alert. -/
theorem alerting_device_is_shown {flt : TypeFilter} {all : Bool} {s : List Dev} {r : Poll}
    {threshold : Int} {ip : String} (h : ip ∈ alerts flt s r threshold) :
    (ip, r ip) ∈ jsonRows flt all s r := by
  obtain ⟨d, hd, hw, rfl, t, ht, _⟩ := alert_iff.1 h
  have hm : { d with online := true, temp := some t } ∈ afterPoll flt s r :=
    List.mem_map.2 ⟨d, hd, by simp [hw, ht]⟩
  refine List.mem_map.2 ⟨_, List.mem_filter.2 ⟨List.mem_filter.2 ⟨hm, hw⟩, by simp⟩, ?_⟩
  simp [ht]

end Axectl.Rust.Monitor
