import AxectlFormal.CacheFile

/-!
# `axectl list --watch --discover`: discovery inside the watch loop

With `--discover` each round first runs `perform_discovery` in the same process (list.rs:143), then
loads the file that discovery just saved. So the watch can empty its own selection, without any
other process and without a half-written file. This is finding A5.

The model takes for granted that every load and save works and that nobody else writes the file; for
the rest see `CacheFile.lean`.
-/

namespace Axectl.Rust.ListDiscover

open Axectl.Rust.Monitor Axectl.Rust.ListWatch Axectl.Rust.CacheFile

/-! ## What discovery learns about one address -/

/-- An address and the type found for it. -/
abbrev Seen := String × DeviceType

/-- `identify_device` of mDNS discovery, mdns.rs:223-250. `info` is `none` if the second request
failed or timed out. The device is kept with an unknown type then. -/
def identify (parses : Detected → Obj → Bool) (ip : String) (healthy : Bool)
    (info : Option Obj) : Option Seen :=
  if healthy then some (ip, (info.bind (deviceType parses)).getD .unknown) else none

/-- `scan_single_address` with `axeos_only`, scanner.rs:111-181, as the probe of cached addresses
and the IP scan call it: a device whose info cannot be read is left out. -/
def scan (parses : Detected → Obj → Bool) (ip : String) (healthy : Bool)
    (info : Option Obj) : Option Seen :=
  if healthy then (info.bind (deviceType parses)).map (ip, ·) else none

/-- Results for an address that is there already are dropped, discovery.rs:104-112 and 149-156. -/
def addNew (acc more : List Seen) : List Seen :=
  acc ++ more.filter fun x => !acc.any (·.1 == x.1)

theorem unread_info_is_unknown (parses : Detected → Obj → Bool) (ip : String) :
    identify parses ip true none = some (ip, .unknown) ∧ scan parses ip true none = none :=
  ⟨rfl, rfl⟩

/-- mDNS runs first, so its answer counts. An `unknown` from mDNS stays, even if the probe or the
scan reads the type a moment later. -/
theorem mdns_answer_hides_the_scan {mdns scanned : List Seen} {ip : String}
    (h : ∃ x ∈ mdns, x.1 = ip) : ∀ x ∈ addNew mdns scanned, x.1 = ip → x ∈ mdns := by
  intro x hx hip
  rcases List.mem_append.1 hx with hx | hx
  · exact hx
  · obtain ⟨y, hy, hyip⟩ := h
    have := (List.mem_filter.1 hx).2
    simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq] at this
    exact absurd (hyip.trans hip.symm) (this y hy)

/-- The record discovery makes: online, no stats, seen now. -/
def stamp (now : Int) (x : Seen) : Dev := ⟨x.1, x.2, true, none, now⟩

/-! ## The loop -/

structure DRound where
  now : Int
  /-- What discovery found. `none` if it was not run or failed; the file is left alone then,
  list.rs:162. -/
  found : Option (List Seen)
  poll : Poll

/-- The file after the discovery of one round. -/
def discover (cache : List Dev) (rd : DRound) : List Dev :=
  match rd.found with
  | none => cache
  | some f => discoverySaves rd.now (.ok cache) (f.map (stamp rd.now))

/-- The rounds of `ListWatch.run`, each starting with the discovery step `disc`. -/
def rounds (disc : List Dev → DRound → List Dev) (c : Cfg) : List Dev → List DRound → List Round
  | _, [] => []
  | cache, rd :: rest =>
      ⟨.ok (disc cache rd), rd.poll⟩ ::
        rounds disc c (saved c rd.now (disc cache rd) rd.poll) rest

/-- **Gap (A5).** With `--device-type`, a round ends the watch with exit code 0 if discovery finds
every selected miner but reads none of their types. `update_device` (cache.rs:152-156) has put
`unknown` over the types the cache knew. The miners answer, and may be as hot as they like. -/
theorem unread_info_ends_watch {c : Cfg} {f : Filter} (hc : c.filter = some f)
    (hu : f.matches .unknown = false) {cache : List Dev} {rd : DRound} {found : List Seen}
    (hf : rd.found = some found) (ht : ∀ x ∈ found, x.2 = .unknown)
    (hall : ∀ d ∈ selected c cache, ∃ x ∈ found, x.1 = d.ip) (rest : List DRound) :
    run c (rounds discover c cache (rd :: rest)) = ([], .success) := by
  refine empty_selection_ends_watch c (List.eq_nil_iff_forall_not_mem.2 fun d hd => ?_) _ _
  obtain ⟨hm, hw⟩ := List.mem_filter.1 hd
  simp only [discover, hf, discoverySaves] at hm
  rcases List.mem_append.1 (List.mem_filter.1 hm).1 with hm | hm
  · obtain ⟨hdc, hn⟩ := List.mem_filter.1 hm
    obtain ⟨x, hx, hxip⟩ := hall d (List.mem_filter.2 ⟨hdc, hw⟩)
    simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq] at hn
    exact hn (stamp rd.now x) (List.mem_map.2 ⟨x, hx, rfl⟩) hxip
  · obtain ⟨x, hx, rfl⟩ := List.mem_map.1 hm
    simp [wanted, hc, stamp, ht x hx, hu] at hw

/-- One Gamma at 90 °C that answers every poll. The info request of the second discovery fails. -/
def hotGamma (parses : Detected → Obj → Bool) : List DRound :=
  [⟨0, some [("miner", .bitaxeGamma)], fun _ => some 90⟩,
   ⟨60, some (identify parses "miner" true none).toList, fun _ => some 90⟩]

def gammaWatch : Cfg := ⟨some (.specific .bitaxeGamma), false, 70⟩

/-- **Gap (A5), one run.** The first round raises the alert. The second raises none and ends the
watch with exit code 0, whatever would have come after it. -/
theorem hot_miner_ends_its_own_watch (parses : Detected → Obj → Bool) (rest : List DRound) :
    run gammaWatch (rounds discover gammaWatch [] (hotGamma parses ++ rest)) =
      ([["miner"]], .success) := by
  rfl

/-! ## When the watch does go on -/

/-- The cache has a device at `ip`, and every entry for `ip` is online, has type `t`, and was last
seen at `seen`. -/
structure Known (ip : String) (t : DeviceType) (seen : Int) (cache : List Dev) : Prop where
  here : ∃ d ∈ cache, d.ip = ip
  same : ∀ d ∈ cache, d.ip = ip → d.type = t ∧ d.online = true ∧ d.lastSeen = seen

def DRound.finds (rd : DRound) (ip : String) : Bool := rd.found.any (·.any (·.1 == ip))

/-- `last_seen` of `ip` after the discovery of a round, before its poll. -/
def seenBefore (ip : String) (seen : Int) (rd : DRound) : Int :=
  if rd.finds ip then rd.now else seen

/-- `last_seen` of `ip` after the whole round. -/
def seenAfter (ip : String) (seen : Int) (rd : DRound) : Int :=
  if (rd.poll ip).isSome then rd.now else seenBefore ip seen rd

/-- No discovery of the run prunes `ip`: whenever one runs, it finds the miner, or the miner was
last seen, by discovery or by a poll, less than seven days before. -/
def NeverPruned (ip : String) : Int → List DRound → Prop
  | _, [] => True
  | seen, rd :: rest =>
      (rd.found = none ∨ rd.now - maxAge < seenBefore ip seen rd) ∧
        NeverPruned ip (seenAfter ip seen rd) rest

/-- For example, nothing is pruned in the first seven days, even if the miner is never seen
again. -/
theorem neverPruned_within_week {ip : String} {start seen : Int} (hs : start ≤ seen)
    {rds : List DRound} (h : ∀ rd ∈ rds, start ≤ rd.now ∧ rd.now < start + maxAge) :
    NeverPruned ip seen rds := by
  induction rds generalizing seen with
  | nil => trivial
  | cons rd rest ih =>
    obtain ⟨h1, h2⟩ := h rd List.mem_cons_self
    have hb : start ≤ seenBefore ip seen rd := by unfold seenBefore; split <;> assumption
    refine ⟨.inr (by omega), ih ?_ fun x hx => h x (List.mem_cons_of_mem _ hx)⟩
    unfold seenAfter; split <;> assumption

theorem known_after_merge {ip : String} {t : DeviceType} {seen now : Int} {cache found : List Dev}
    (h : Known ip t seen cache)
    (hf : ∀ d ∈ found, d.ip = ip → d.type = t ∧ d.online = true ∧ d.lastSeen = now)
    (hp : now - maxAge < if found.any (·.ip == ip) then now else seen) :
    Known ip t (if found.any (·.ip == ip) then now else seen) (prune now (merge cache found)) := by
  cases hx : found.any (·.ip == ip) with
  | true =>
    simp only [hx, ite_true] at hp ⊢
    obtain ⟨x, hx, hxip⟩ := List.any_eq_true.1 hx
    have hxip : x.ip = ip := by simpa using hxip
    refine ⟨⟨x, List.mem_filter.2 ⟨List.mem_append.2 (.inr hx), ?_⟩, hxip⟩, fun d hd hip => ?_⟩
    · simpa [withinPruneWindow, (hf x hx hxip).2.2] using hp
    · rcases List.mem_append.1 (List.mem_filter.1 hd).1 with hd | hd
      · have := (List.mem_filter.1 hd).2
        simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq] at this
        exact absurd (hxip.trans hip.symm) (this x hx)
      · exact hf d hd hip
  | false =>
    simp only [hx, Bool.false_eq_true, ite_false] at hp ⊢
    simp only [List.any_eq_false, beq_iff_eq] at hx
    obtain ⟨d, hd, hip⟩ := h.here
    refine ⟨⟨d, List.mem_filter.2 ⟨List.mem_append.2 (.inl (List.mem_filter.2 ⟨hd, ?_⟩)), ?_⟩,
      hip⟩, fun d hd hip => ?_⟩
    · simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
      exact fun x hx' e => hx x hx' (e.trans hip)
    · simpa [withinPruneWindow, (h.same d hd hip).2.2] using hp
    · rcases List.mem_append.1 (List.mem_filter.1 hd).1 with hd | hd
      · exact h.same d (List.mem_filter.1 hd).1 hip
      · exact absurd hip (hx d hd)

theorem known_after_poll {c : Cfg} {ip : String} {t : DeviceType} {seen now : Int}
    {cache : List Dev} (h : Known ip t seen cache)
    (hw : c.filter.all (·.matches t) = true) (r : Poll) :
    Known ip t (if (r ip).isSome then now else seen) (saved c now cache r) := by
  have at_ip : ∀ d ∈ cache, d.ip = ip →
      (wanted c.filter d && d.online) = true := fun d hd hip => by
    obtain ⟨h1, h2, _⟩ := h.same d hd hip
    simp [wanted, h1, h2, hw]
  constructor
  · obtain ⟨d, hd, hip⟩ := h.here
    refine ⟨_, List.mem_map.2 ⟨d, hd, rfl⟩, ?_⟩
    simp only [at_ip d hd hip, ite_true]
    split <;> exact hip
  · intro x hx hip
    obtain ⟨d, hd, rfl⟩ := List.mem_map.1 hx
    have hdip : d.ip = ip := by
      split at hip
      · split at hip <;> exact hip
      · exact hip
    obtain ⟨h1, h2, h3⟩ := h.same d hd hdip
    simp only [at_ip d hd hdip, ite_true, hdip]
    cases r ip with
    | none => exact ⟨h1, h2, h3⟩
    | some _ => exact ⟨h1, h2, rfl⟩

/-- A watch goes on, and raises every alert for `ip`, if its discovery step keeps `ip` known. -/
theorem watch_goes_on {disc : List Dev → DRound → List Dev} {c : Cfg} {ip : String}
    {t : DeviceType} (hw : c.filter.all (·.matches t) = true) {ok : DRound → Prop}
    (step : ∀ {cache : List Dev} {seen : Int} {rd : DRound}, Known ip t seen cache → ok rd →
      (rd.found = none ∨ rd.now - maxAge < seenBefore ip seen rd) →
      Known ip t (seenBefore ip seen rd) (disc cache rd))
    {cache : List Dev} {seen : Int} (h : Known ip t seen cache) {rds : List DRound}
    (hok : ∀ rd ∈ rds, ok rd) (hp : NeverPruned ip seen rds) :
    (run c (rounds disc c cache rds)).2 = .running ∧
    ∀ (i : Nat) (rd : DRound), rds[i]? = some rd → ∀ temp, rd.poll ip = some temp →
      c.threshold < temp →
      ∃ out, (run c (rounds disc c cache rds)).1[i]? = some out ∧ ip ∈ out := by
  induction rds generalizing cache seen with
  | nil => exact ⟨rfl, by simp⟩
  | cons rd rest ih =>
    have hk := step h (hok rd List.mem_cons_self) hp.1
    obtain ⟨hrun, halert⟩ := ih (known_after_poll hk hw rd.poll)
      (fun x hx => hok x (List.mem_cons_of_mem _ hx)) hp.2
    obtain ⟨d, hd, hip⟩ := hk.here
    obtain ⟨h1, h2, _⟩ := hk.same d hd hip
    have hwd : wanted c.filter d = true := by simpa [wanted, h1] using hw
    have hsel : (selected c (disc cache rd)).isEmpty = false := by
      have : d ∈ selected c (disc cache rd) := List.mem_filter.2 ⟨hd, by simp [hwd, h2]⟩
      cases hs : selected c (disc cache rd) with
      | nil => rw [hs] at this; simp at this
      | cons _ _ => rfl
    simp only [rounds, run, hsel, Bool.false_eq_true, ite_false]
    refine ⟨hrun, fun i x hi temp ht hlt => ?_⟩
    cases i with
    | zero =>
      simp only [List.getElem?_cons_zero, Option.some.injEq] at hi
      subst hi
      exact ⟨_, rfl, alert_iff.2 ⟨d, hd, hwd, h2, hip, temp, ht, hlt⟩⟩
    | succ i =>
      simp only [List.getElem?_cons_succ] at hi ⊢
      exact halert i x hi temp ht hlt

theorem finds_eq_any {rd : DRound} {f : List Seen} (hf : rd.found = some f) (ip : String) :
    rd.finds ip = (f.map (stamp rd.now)).any (·.ip == ip) := by
  simp [DRound.finds, hf, List.any_map, Function.comp_def, stamp]

/-- **What `5a4a1d5` does guarantee with `--discover`.** The watch goes on and raises every alert
for a selected miner while each discovery that finds the miner also reads its type, and the miner is
never pruned. A single answer that cannot be read breaks it (`unread_info_ends_watch`). -/
theorem watch_goes_on_while_type_is_read {c : Cfg} {ip : String} {t : DeviceType}
    (hw : c.filter.all (·.matches t) = true) {cache : List Dev} {seen : Int}
    (h : Known ip t seen cache) {rds : List DRound}
    (hread : ∀ rd ∈ rds, ∀ f, rd.found = some f → ∀ x ∈ f, x.1 = ip → x.2 = t)
    (hp : NeverPruned ip seen rds) :
    (run c (rounds discover c cache rds)).2 = .running ∧
    ∀ (i : Nat) (rd : DRound), rds[i]? = some rd → ∀ temp, rd.poll ip = some temp →
      c.threshold < temp →
      ∃ out, (run c (rounds discover c cache rds)).1[i]? = some out ∧ ip ∈ out := by
  refine watch_goes_on hw (ok := fun rd => ∀ f, rd.found = some f → ∀ x ∈ f, x.1 = ip → x.2 = t)
    ?_ h hread hp
  intro cache seen rd hk hok hpr
  cases hf : rd.found with
  | none => simpa [discover, seenBefore, DRound.finds, hf] using hk
  | some f =>
    simp only [hf, reduceCtorEq, false_or, seenBefore, finds_eq_any hf] at hpr
    simp only [discover, hf, seenBefore, finds_eq_any hf]
    refine known_after_merge hk (fun d hd hip => ?_) hpr
    obtain ⟨x, hx, rfl⟩ := List.mem_map.1 hd
    exact ⟨hok f hf x hx hip, rfl, rfl⟩

end Axectl.Rust.ListDiscover

namespace Axectl.Spec.ListDiscover

open Axectl.Rust Axectl.Rust.Monitor Axectl.Rust.ListWatch Axectl.Rust.CacheFile
open Axectl.Rust.ListDiscover
open Axectl.Spec.CacheFile (update keepType keepType_ip keepType_online keepType_lastSeen)

/-! ## Target: a failed info request does not erase a known type -/

/-- The discovery step with `Spec.CacheFile.update`. -/
def discover (cache : List Dev) (rd : DRound) : List Dev :=
  match rd.found with
  | none => cache
  | some f => update rd.now cache (f.map (stamp rd.now))

/-- With the known type kept, the miner stays known, whether its info was read or not. -/
theorem known_after_discover {ip : String} {t : DeviceType} {cache : List Dev} {seen : Int}
    {rd : DRound} (h : Known ip t seen cache)
    (hok : ∀ f, rd.found = some f → ∀ x ∈ f, x.1 = ip → x.2 = .unknown ∨ x.2 = t)
    (hp : rd.found = none ∨ rd.now - maxAge < seenBefore ip seen rd) :
    Known ip t (seenBefore ip seen rd) (discover cache rd) := by
  cases hf : rd.found with
  | none => simpa [discover, seenBefore, DRound.finds, hf] using h
  | some f =>
    have hany : rd.finds ip =
        ((f.map (stamp rd.now)).map (keepType cache)).any (·.ip == ip) := by
      rw [finds_eq_any hf, List.any_map (l := f.map (stamp rd.now))]
      simp [Function.comp_def, keepType_ip]
    simp only [hf, reduceCtorEq, false_or, seenBefore, hany] at hp
    simp only [discover, hf, seenBefore, hany, update]
    refine known_after_merge h (fun d hd hip => ?_) hp
    obtain ⟨y, hy, rfl⟩ := List.mem_map.1 hd
    obtain ⟨x, hx, rfl⟩ := List.mem_map.1 hy
    refine ⟨?_, keepType_online _ _, keepType_lastSeen _ _⟩
    rw [keepType_ip] at hip
    have hxip : x.1 = ip := hip
    by_cases hu : x.2 = .unknown
    · obtain ⟨d, hd, hdip⟩ := h.here
      cases hfind : cache.find? (·.ip == x.1) with
      | none =>
        have := List.find?_eq_none.1 hfind d hd
        simp [hdip, hxip] at this
      | some old =>
        have hold : old.ip = x.1 := by simpa using List.find?_some hfind
        have := (h.same old (List.mem_of_find?_eq_some hfind) (hold.trans hxip)).1
        simp [keepType, stamp, hu, hfind, this]
    · have ht := (hok f hf x hx hxip).resolve_left hu
      simp [keepType, stamp, hu, ← ht]

/-- **A5 target.** If discovery keeps a type it knows, `list --watch --discover` goes on and raises
every alert for a selected miner, whichever info requests fail. Two things are left that can still
take the miner out: pruning after seven days unseen (`NeverPruned`), and an answer that names
another type (`hok`), because then another board has the address. The loop itself is the one of
`5a4a1d5`. -/
theorem known_miner_stays_watched {c : Cfg} {ip : String} {t : DeviceType}
    (hw : c.filter.all (·.matches t) = true) {cache : List Dev} {seen : Int}
    (h : Known ip t seen cache) {rds : List DRound}
    (hok : ∀ rd ∈ rds, ∀ f, rd.found = some f → ∀ x ∈ f, x.1 = ip → x.2 = .unknown ∨ x.2 = t)
    (hp : NeverPruned ip seen rds) :
    (run c (rounds discover c cache rds)).2 = .running ∧
    ∀ (i : Nat) (rd : DRound), rds[i]? = some rd → ∀ temp, rd.poll ip = some temp →
      c.threshold < temp →
      ∃ out, (run c (rounds discover c cache rds)).1[i]? = some out ∧ ip ∈ out :=
  watch_goes_on hw
    (ok := fun rd => ∀ f, rd.found = some f → ∀ x ∈ f, x.1 = ip → x.2 = .unknown ∨ x.2 = t)
    known_after_discover h hok hp

/-- The run of `hot_miner_ends_its_own_watch` with the fix: both rounds raise the alert, and the
watch goes on. -/
theorem hot_miner_stays_watched (parses : Detected → Obj → Bool) :
    run gammaWatch (rounds discover gammaWatch [] (hotGamma parses)) =
      ([["miner"], ["miner"]], .running) := by
  rfl

/-- **The limit of the target.** A miner that no discovery has read yet has no type to keep. It is
stored as `unknown` and stays outside a `--device-type` selection until its info is read. -/
theorem first_unread_answer_stays_unknown {cache : List Dev} {ip : String} {now : Int}
    (h : ∀ d ∈ cache, d.ip ≠ ip) :
    (keepType cache (stamp now (ip, .unknown))).type = .unknown := by
  have : cache.find? (·.ip == ip) = none := List.find?_eq_none.2 fun d hd => by simpa using h d hd
  simp [keepType, stamp, this]

end Axectl.Spec.ListDiscover
