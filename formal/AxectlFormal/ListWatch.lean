import AxectlFormal.Monitor

/-!
# The second alert loop: `axectl list --watch`, `src/cli/commands/handlers/list.rs`

`list --watch --temp-alert` has its own loop and its own alert code. Unlike the monitor it reads
the device list from the cache file in every round, and it stops when that list is empty or cannot
be read. The model covers a run with `--temp-alert` and without `--no-stats`.
-/

namespace Axectl.Rust.ListWatch

open Axectl.Rust.Monitor

/-- Result of `DeviceCache::load`, cache.rs:82. A missing file loads as an empty cache. -/
inductive Load where
  /-- The file is there but cannot be read or parsed. -/
  | failed
  | ok (devices : List Dev)

structure Cfg where
  filter : TypeFilter
  /-- `--all`. -/
  all : Bool
  threshold : Int

/-- The devices of one round, list.rs:172-183. -/
def selected (c : Cfg) (cache : List Dev) : List Dev :=
  cache.filter fun d => wanted c.filter d && (c.all || d.online)

/-- Temperature alerts of one round, list.rs:234-329. A device whose cached status is not online
is not asked, line 244. -/
def alerts (c : Cfg) (cache : List Dev) (r : Poll) : List String :=
  (selected c cache).filterMap fun d =>
    if d.online then
      match r d.ip with
      | some t => if c.threshold < t then some d.ip else none
      | none => none
    else none

/-- The alert is exact, as in the monitor: a device is reported exactly when it is wanted, marked
online in the cache, and answers with a temperature above the threshold. -/
theorem alert_iff {c : Cfg} {cache : List Dev} {r : Poll} {ip : String} :
    ip ∈ alerts c cache r ↔
      ∃ d ∈ cache, wanted c.filter d = true ∧ d.online = true ∧ d.ip = ip ∧
        ∃ t, r ip = some t ∧ c.threshold < t := by
  constructor
  · intro h
    obtain ⟨d, hm, ha⟩ := List.mem_filterMap.1 h
    obtain ⟨hs, hw⟩ := List.mem_filter.1 hm
    simp only [Bool.and_eq_true] at hw
    split at ha
    · rename_i hon
      split at ha
      · rename_i t ht
        split at ha
        · rename_i hlt
          have hip := Option.some.inj ha
          exact ⟨d, hs, hw.1, hon, hip, t, hip ▸ ht, hlt⟩
        · simp at ha
      · simp at ha
    · simp at ha
  · rintro ⟨d, hs, hw, hon, rfl, t, ht, hlt⟩
    exact List.mem_filterMap.2 ⟨d, List.mem_filter.2 ⟨hs, by simp [hw, hon]⟩, by
      simp [hon, ht, hlt]⟩

/-- On devices the cache marks online, both loops raise the same alerts for the same answers. -/
theorem list_and_monitor_agree {c : Cfg} {cache : List Dev} (h : ∀ d ∈ cache, d.online = true)
    (r : Poll) (ip : String) :
    ip ∈ alerts c cache r ↔ ip ∈ Monitor.alerts c.filter cache r c.threshold := by
  rw [alert_iff, Monitor.alert_iff]
  constructor
  · rintro ⟨d, hd, hw, _, hip, ht⟩; exact ⟨d, hd, hw, hip, ht⟩
  · rintro ⟨d, hd, hw, hip, ht⟩; exact ⟨d, hd, hw, h d hd, hip, ht⟩

/-! ## The loop -/

inductive Exit where
  | running
  /-- `return Ok(())`, exit code 0. -/
  | success
  /-- An error from `?`, non-zero exit code. -/
  | failure
  deriving DecidableEq

structure Round where
  load : Load
  poll : Poll

/-- The loop of `list --watch`, list.rs:141-765: the alerts of each round that ran, and how it
ended. Line 169 returns the load error, line 223 returns success for an empty selection. -/
def run (c : Cfg) : List Round → List (List String) × Exit
  | [] => ([], .running)
  | rd :: rest => match rd.load with
    | .failed => ([], .failure)
    | .ok cache =>
        if (selected c cache).isEmpty then ([], .success)
        else (alerts c cache rd.poll :: (run c rest).1, (run c rest).2)

/-- **Gap (A4).** One empty selection ends the watch with exit code 0. Whatever a miner does
afterwards, no alert is raised. -/
theorem empty_selection_ends_watch (c : Cfg) {cache : List Dev} (h : selected c cache = [])
    (r : Poll) (rest : List Round) : run c (⟨.ok cache, r⟩ :: rest) = ([], .success) := by
  simp [run, h]

/-- **Gap (A4).** One unreadable cache file ends the watch too, but with an error. -/
theorem unreadable_cache_ends_watch (c : Cfg) (r : Poll) (rest : List Round) :
    run c (⟨.failed, r⟩ :: rest) = ([], .failure) := rfl

/-- What a round at time `now` writes back, list.rs:332-350 and 750: only the stats and the time of
a miner that answered change. A failed poll leaves the cached status and time alone,
`mark_device_probed` in cache.rs:183. -/
def saved (c : Cfg) (now : Int) (cache : List Dev) (r : Poll) : List Dev :=
  cache.map fun d => if wanted c.filter d && d.online then
    (match r d.ip with
      | some t => { d with temp := some t, lastSeen := now }
      | none => d)
  else d

/-- The rounds of a watch without `--discover` while no other process writes the file: each one
loads what the one before it saved. A round is its time and its poll. `ListDiscover.lean` has the
rounds with `--discover`, where the watch itself also rewrites the file through discovery. -/
def closedRounds (c : Cfg) : List Dev → List (Int × Poll) → List Round
  | _, [] => []
  | cache, (now, r) :: rs => ⟨.ok cache, r⟩ :: closedRounds c (saved c now cache r) rs

theorem saved_keeps {c : Cfg} {cache : List Dev} {ip : String} (now : Int) (r : Poll)
    (h : ∃ d ∈ cache, wanted c.filter d = true ∧ d.online = true ∧ d.ip = ip) :
    ∃ d ∈ saved c now cache r, wanted c.filter d = true ∧ d.online = true ∧ d.ip = ip := by
  obtain ⟨d, hd, hw, hon, hip⟩ := h
  refine ⟨_, List.mem_map.2 ⟨d, hd, rfl⟩, ?_⟩
  simp only [hw, hon, Bool.and_self, ite_true]
  split
  · exact ⟨hw, rfl, hip⟩
  · exact ⟨hw, hon, hip⟩

/-- **P1-5 for the second loop, without `--discover`.** If in addition no other process writes the
cache file, the watch survives any finite run of polls, failed ones included, and the next reading
above the threshold raises the alert. With `--discover` this is false: see
`ListDiscover.unread_info_ends_watch`. -/
theorem list_alert_recovers_after_poll_failures {c : Cfg} {cache : List Dev} {ip : String}
    (h : ∃ d ∈ cache, wanted c.filter d = true ∧ d.online = true ∧ d.ip = ip)
    (polls : List (Int × Poll)) (now : Int) {r : Poll} {t : Int} (hr : r ip = some t)
    (ht : c.threshold < t) :
    (run c (closedRounds c cache (polls ++ [(now, r)]))).2 = .running ∧
    ∃ before last, (run c (closedRounds c cache (polls ++ [(now, r)]))).1 = before ++ [last] ∧
      before.length = polls.length ∧ ip ∈ last := by
  have sel : ∀ cache, (∃ d ∈ cache, wanted c.filter d = true ∧ d.online = true ∧ d.ip = ip) →
      (selected c cache).isEmpty = false := by
    rintro cache ⟨d, hd, hw, hon, _⟩
    have : d ∈ selected c cache := List.mem_filter.2 ⟨hd, by simp [hw, hon]⟩
    cases hs : selected c cache with
    | nil => rw [hs] at this; simp at this
    | cons _ _ => rfl
  induction polls generalizing cache with
  | nil =>
    obtain ⟨d, hd, hw, hon, hip⟩ := h
    have ha : ip ∈ alerts c cache r := alert_iff.2 ⟨d, hd, hw, hon, hip, t, hr, ht⟩
    simp only [List.nil_append, closedRounds, run, sel cache ⟨d, hd, hw, hon, hip⟩,
      Bool.false_eq_true, ite_false, true_and]
    exact ⟨[], _, rfl, rfl, ha⟩
  | cons p ps ih =>
    obtain ⟨h1, before, last, h2, h3, h4⟩ := ih (saved_keeps p.1 p.2 h)
    simp only [List.cons_append, closedRounds, run, sel cache h, Bool.false_eq_true, ite_false]
    exact ⟨h1, alerts c cache p.2 :: before, last, by rw [h2]; rfl, by simp [h3], h4⟩

end Axectl.Rust.ListWatch

namespace Axectl.Spec.ListWatch

open Axectl.Rust.Monitor Axectl.Rust.ListWatch

/-! ## Target loop

Two changes. A round that cannot load the cache, or selects nothing, is reported and does not end
the watch. And an address that was selected once stays watched, so its alerts do not depend on
the cache file any more. -/

structure Output where
  alerts : List String
  /-- The user is told that this round had no usable device list. -/
  degraded : Bool

def loadedIps (c : Cfg) : Load → List String
  | .failed => []
  | .ok cache => (selected c cache).map (·.ip)

/-- Addresses watched from this round on. -/
def watch (c : Cfg) (known : List String) (l : Load) : List String :=
  known ++ (loadedIps c l).filter (!known.contains ·)

def hot (c : Cfg) (r : Poll) (ip : String) : Bool := (r ip).any (c.threshold < ·)

def round (c : Cfg) (known : List String) (rd : Round) : Output :=
  ⟨(watch c known rd.load).filter (hot c rd.poll), (loadedIps c rd.load).isEmpty⟩

/-- One output for every round. -/
def run (c : Cfg) : List String → List Round → List Output
  | _, [] => []
  | known, rd :: rest => round c known rd :: run c (watch c known rd.load) rest

/-- The target loop never ends by itself: every round produces an output. -/
theorem watch_never_ends (c : Cfg) (known : List String) (rounds : List Round) :
    (run c known rounds).length = rounds.length := by
  induction rounds generalizing known with
  | nil => rfl
  | cons rd rest ih => simp [run, ih]

theorem mem_watch {c : Cfg} {known : List String} {l : Load} {ip : String} :
    ip ∈ watch c known l ↔ ip ∈ known ∨ ip ∈ loadedIps c l := by
  by_cases h : ip ∈ known <;> simp [watch, h]

/-- **A4 target.** Once an address was selected, every later round in which it answers above the
threshold raises the alert, whatever happened to the cache file in between: unreadable, empty, or
with the miner missing. -/
theorem alert_survives_cache_failures {c : Cfg} {known : List String} {ip : String}
    (hk : ip ∈ known) (rounds : List Round) (i : Nat) {rd : Round} (hi : rounds[i]? = some rd)
    {t : Int} (hr : rd.poll ip = some t) (ht : c.threshold < t) :
    ∃ out, (run c known rounds)[i]? = some out ∧ ip ∈ out.alerts := by
  induction rounds generalizing known i with
  | nil => simp at hi
  | cons r rest ih =>
    cases i with
    | zero =>
      simp only [List.getElem?_cons_zero, Option.some.injEq] at hi
      subst hi
      exact ⟨_, rfl, List.mem_filter.2 ⟨mem_watch.2 (.inl hk), by simp [hot, hr, ht]⟩⟩
    | succ i =>
      simp only [List.getElem?_cons_succ] at hi
      exact ih (mem_watch.2 (.inl hk)) i hi

/-- The same from an empty start, for a miner first selected in round `rd₀`. -/
theorem first_selection_starts_watch {c : Cfg} {rd₀ : Round} {ip : String}
    (h₀ : ip ∈ loadedIps c rd₀.load) (rounds : List Round) (i : Nat) {rd : Round}
    (hi : rounds[i]? = some rd) {t : Int} (hr : rd.poll ip = some t) (ht : c.threshold < t) :
    ∃ out, (run c [] (rd₀ :: rounds))[i + 1]? = some out ∧ ip ∈ out.alerts :=
  alert_survives_cache_failures (mem_watch.2 (.inr h₀)) rounds i hi hr ht

/-- No false alerts: an alert means the address answered above the threshold in that round. -/
theorem alert_sound {c : Cfg} {known : List String} {rd : Round} {ip : String}
    (h : ip ∈ (round c known rd).alerts) : ∃ t, rd.poll ip = some t ∧ c.threshold < t := by
  have := (List.mem_filter.1 h).2
  simpa [hot, Option.any_eq_true] using this

/-- A round without a usable device list says so. -/
theorem unusable_list_is_reported (c : Cfg) (known : List String) (r : Poll) :
    (round c known ⟨.failed, r⟩).degraded = true ∧
    ∀ cache, selected c cache = [] → (round c known ⟨.ok cache, r⟩).degraded = true := by
  refine ⟨rfl, fun cache h => ?_⟩
  simp [round, loadedIps, h]

/-- **Design constraint.** Only retrying is not enough. A loop that keeps going but polls just
what the file lists now raises nothing while the list is empty, however hot the miner is. -/
theorem retry_alone_is_silent (c : Cfg) {cache : List Dev} (h : selected c cache = [])
    (r : Poll) : Rust.ListWatch.alerts c cache r = [] := by
  simp [Rust.ListWatch.alerts, h]

end Axectl.Spec.ListWatch
