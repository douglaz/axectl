import AxectlFormal.Client
import AxectlFormal.Controller
import AxectlFormal.FleetControl

/-!
# Operating envelope and thermal safety

`Axectl.Rust`: the fixed ranges `check_value` enforces, on every write path, and the settings it
still lets through. `Axectl.Spec`: a guard with limits per board, placed between `patch_body` and
the wire, and the thermal behaviour of the reference controller.
-/

namespace Axectl.Rust

/-! ## The envelope axectl enforces -/

def WholeIn (lo hi : Nat) (v : Value) : Prop := ∃ n : Nat, v = .sc (.int n) ∧ lo ≤ n ∧ n ≤ hi

/-- Every setting with a hardware limit, at the top level, in a `fans` entry or in its `pid`. -/
def envelopeKeys : List String := [
  "coreVoltage", "frequency", "overheat_temp", "overheatTemp", "temptarget", "pidTargetTemp",
  "targetTemp", "fanspeed", "manualFanSpeed", "minFanSpeed", "manualSpeed",
  "pidP", "pidI", "pidD", "p", "i", "d"]

/-- If `k` is a setting with a hardware limit, `v` is inside it. -/
structure SafeField (k : String) (v : Value) : Prop where
  /-- mV -/
  voltage : k = "coreVoltage" → WholeIn 900 1300 v
  /-- MHz -/
  frequency : k = "frequency" → ∃ q, v.asF64 = some q ∧ 50 ≤ q ∧ q ≤ 1000
  /-- Shutdown temperature, °C. -/
  cutoff : k ∈ ["overheat_temp", "overheatTemp"] → WholeIn 40 85 v
  /-- Fan control target, °C. -/
  target : k ∈ ["temptarget", "pidTargetTemp", "targetTemp"] → WholeIn 35 75 v
  gain : k ∈ gainKeys → ∃ q, v.asF64 = some q ∧ 0 ≤ q
  percent : k ∈ ["fanspeed", "manualFanSpeed", "minFanSpeed", "manualSpeed"] → WholeIn 0 100 v

/-- One key of a body is safe, and so is everything inside it when it is `fans`. -/
def SafeEntry (kv : String × Value) : Prop :=
  SafeField kv.1 kv.2 ∧
  (kv.1 = "fans" → ∃ es, kv.2 = .entries es ∧ es ≠ [] ∧ ∀ fs ∈ es, ∀ f ∈ fs,
    SafeField f.1 (.sc f.2) ∧
    (f.1 = "pid" → ∃ ps, f.2 = .obj ps ∧ ∀ p ∈ ps, SafeField p.1 (.sc p.2.toScalar)))

def SafeBody (b : Obj) : Prop := ∀ kv ∈ b, SafeEntry kv

theorem fieldOk_safe {k : String} {v : Value} (h : fieldOk k v = true) : SafeField k v where
  voltage := by rintro rfl; exact fieldOk_integer h (by decide)
  frequency := by rintro rfl; exact fieldOk_frequency h
  cutoff := by
    intro hk
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hk
    rcases hk with rfl | rfl <;> exact fieldOk_integer h (by decide)
  target := by
    intro hk
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hk
    rcases hk with rfl | rfl | rfl <;> exact fieldOk_integer h (by decide)
  gain := fun hk => fieldOk_gain hk h
  percent := by
    intro hk
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hk
    rcases hk with rfl | rfl | rfl | rfl <;> exact fieldOk_integer h (by decide)

theorem safe_of_no_limit {k : String} (h : k ∉ envelopeKeys) (v : Value) : SafeField k v := by
  have sub : ∀ x ∈ ["overheat_temp", "overheatTemp"] ++ ["temptarget", "pidTargetTemp",
      "targetTemp"] ++ gainKeys ++ ["fanspeed", "manualFanSpeed", "minFanSpeed", "manualSpeed"],
      x ∈ envelopeKeys := by decide
  constructor
  · rintro rfl; exact absurd (by decide) h
  · rintro rfl; exact absurd (by decide) h
  all_goals intro hk; exact absurd (sub k (by simp only [List.mem_append, hk]; simp)) h

theorem safe_entry_of_no_limit {k : String} (h : k ∉ envelopeKeys) (hf : k ≠ "fans") (v : Value) :
    SafeEntry (k, v) := ⟨safe_of_no_limit h v, fun e => absurd e hf⟩

theorem entriesOk_fans_safe {v : Value} (h : entriesOk "fans" v = true) :
    ∃ es, v = .entries es ∧ es ≠ [] ∧ ∀ fs ∈ es, ∀ f ∈ fs,
      SafeField f.1 (.sc f.2) ∧
      (f.1 = "pid" → ∃ ps, f.2 = .obj ps ∧ ∀ p ∈ ps, SafeField p.1 (.sc p.2.toScalar)) := by
  unfold entriesOk at h
  split at h
  · rename_i es
    simp only [Bool.and_eq_true, Bool.not_eq_true', List.isEmpty_eq_false_iff,
      List.all_eq_true] at h
    refine ⟨es, rfl, h.1, fun fs hfs f hf => ?_⟩
    have hk := (h.2 fs hfs).1 f hf
    simp only [entryFieldOk, Bool.and_eq_true] at hk
    by_cases hp : f.1 = "pid"
    · refine ⟨hp ▸ safe_of_no_limit (by decide) _, fun _ => ?_⟩
      have hpid := hk.2
      simp only [hp, beq_self_eq_true, ite_true] at hpid
      unfold pidOk at hpid
      split at hpid
      · rename_i ps hps
        refine ⟨ps, hps, fun p hm => ?_⟩
        have := List.all_eq_true.1 hpid p hm
        simp only [Bool.and_eq_true] at this
        exact fieldOk_safe this.2
      · simp at hpid
    · have hfield := hk.2
      simp only [beq_eq_false_iff_ne.2 hp, Bool.false_eq_true, ite_false] at hfield
      exact ⟨fieldOk_safe hfield, fun e => absurd e hp⟩
  · simp at h

theorem fromValue_safe {o u : Obj} (h : fromValue o = some u) : SafeBody u := by
  obtain ⟨ha, rfl⟩ := fromValue_some h
  intro kv hm
  obtain ⟨⟨k, v⟩, hk, rfl⟩ := List.mem_map.1 hm
  by_cases hauto : k = "autofanspeed"
  · subst hauto
    exact safe_entry_of_no_limit (show "autofanspeed" ∉ envelopeKeys by decide)
      (show "autofanspeed" ≠ "fans" by decide) _
  · show SafeEntry (k, normalizeValue k v)
    rw [normalizeValue_other v hauto]
    by_cases hfb : isFallbackKey k = true
    · have : ∀ x ∈ "fans" :: envelopeKeys, isFallbackKey x = false := by decide
      refine safe_entry_of_no_limit ?_ ?_ _
      · intro hc; simp [this k (List.mem_cons_of_mem _ hc)] at hfb
      · rintro rfl; exact absurd hfb (by decide)
    · have hv := accepts_valueOk ha hk (by simpa using hfb)
      refine ⟨fieldOk_safe (valueOk_field hv), ?_⟩
      rintro rfl
      exact entriesOk_fans_safe (by
        simp only [valueOk, Bool.and_eq_true] at hv
        simpa using hv.2)

/-- Building the body for a device keeps it safe: it only renames the fan key and moves pool
fields. -/
theorem patchBody_safe {u : Obj} (h : SafeBody u) (info : Obj) : SafeBody (patchBody u info) := by
  rintro ⟨k, v⟩ hm
  rcases mem_patchBody hm with ⟨⟨k', v'⟩, hu, hf⟩ | ⟨rfl, _, _⟩
  · have hs := h _ hu
    unfold flatEntry at hf
    split at hf
    · rename_i hfan
      simp only [Option.some.injEq, Prod.mk.injEq] at hf
      obtain ⟨rfl, rfl⟩ := hf
      have hpc : WholeIn 0 100 v' := hs.1.percent (by
        have sub : ∀ x ∈ fanKeys,
            x ∈ ["fanspeed", "manualFanSpeed", "minFanSpeed", "manualSpeed"] := by decide
        exact sub k' (by simpa using hfan))
      have hmem := manualFanKey_mem info
      have hno : ∀ x ∈ fanKeys, x ≠ "coreVoltage" ∧ x ≠ "frequency" ∧ x ≠ "fans" ∧
          x ∉ ["overheat_temp", "overheatTemp"] ∧
          x ∉ ["temptarget", "pidTargetTemp", "targetTemp"] ∧ x ∉ gainKeys := by decide
      obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hno _ hmem
      exact ⟨⟨fun e => absurd e h1, fun e => absurd e h2, fun e => absurd e h4,
        fun e => absurd e h5, fun e => absurd e h6, fun _ => hpc⟩, fun e => absurd e h3⟩
    · split at hf
      · simp at hf
      · simp only [Option.some.injEq] at hf
        exact hf ▸ hs
  · exact safe_entry_of_no_limit (by decide) (by decide) _

/-- **P1-2 and P1-3.** Whatever settings are asked for and whatever the device reports, an
accepted update builds a body with core voltage in 900–1300 mV, frequency in 50–1000 MHz,
overheat shutdown in 40–85 °C, fan target in 35–75 °C, fan percentages in 0–100 and no negative
gain, also inside `fans[]` and `fans[].pid`. -/
theorem settings_within_safe_envelope {o u : Obj} (h : fromValue o = some u) (info : Obj) :
    SafeBody (patchBody u info) := patchBody_safe (fromValue_safe h) info

theorem fanSpeed_safe {n : Nat} {u : Obj} (h : fanSpeed n = some u) : SafeBody u := by
  unfold fanSpeed at h
  split at h
  · rename_i hn
    simp only [Option.some.injEq] at h
    subst h
    intro kv hm
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hm
    rcases hm with rfl | rfl
    · exact safe_entry_of_no_limit (by decide) (by decide) _
    · refine ⟨fieldOk_safe ?_, fun e => absurd e (show "fanspeed" ≠ "fans" by decide)⟩
      have : natIn 0 100 (.sc (.int n)) = true := natIn_iff.2 ⟨n, rfl, Nat.zero_le _, hn⟩
      simp only [fieldOk, show integerKeys.lookup "fanspeed" = some (0, 100) by decide,
        Option.all_some, this]
      rfl
  · simp at h

theorem btcUpdate_safe {a : String} {info u : Obj} (h : btcUpdate a info = some u) :
    SafeBody u := by
  unfold btcUpdate at h
  split at h
  · simp only [Option.some.injEq] at h
    subst h
    intro kv hm
    simp only [poolUser, List.mem_singleton] at hm
    subst hm
    exact safe_entry_of_no_limit (by decide) (by decide) _
  · simp at h

theorem perDevice_patch_safe {act : Action} {f : DeviceEnv → List Http} {e : DeviceEnv} {b : Obj}
    (hf : perDevice act = some f) (h : .patch b ∈ f e) : SafeBody b := by
  have write : ∀ {mk : Obj → Option Obj} {r : Bool}, (∀ info u, mk info = some u → SafeBody u) →
      .patch b ∈ deviceWrite mk r e → SafeBody b := by
    intro mk r hmk hw
    obtain ⟨info, u, _, hu, rfl⟩ := patch_from_current_info hw
    exact patchBody_safe (hmk info u hu) info
  cases act with
  | restart | wifiScan | firmware _ | axeos _ | showConfig =>
    simp only [perDevice, Option.some.injEq] at hf
    subst hf
    simp at h
  | setFan n r =>
    obtain ⟨u, hu, rfl⟩ := Option.map_eq_some_iff.1 hf
    exact write (fun _ _ e => by cases e; exact fanSpeed_safe hu) h
  | updateSettings s r =>
    obtain ⟨u, hu, rfl⟩ := Option.map_eq_some_iff.1 hf
    exact write (fun _ _ e => by cases e; exact fromValue_safe hu) h
  | bitcoinAddress a r =>
    simp only [perDevice] at hf
    split at hf
    · simp only [Option.some.injEq] at hf
      subst hf
      exact write (fun _ _ e => btcUpdate_safe e) h
    · simp at hf

/-- **P1-2 and P1-3, on the wire.** Every settings write sent by `axectl bulk`, by an MCP bulk
tool, or by `axectl control` and the MCP tools for one device is inside the envelope. Those are
all the callers of `write_settings` in the Rust code. -/
theorem every_write_within_safe_envelope {cache : List Device} {net : String → DeviceEnv}
    {b : Obj} :
    (∀ act o ip, (ip, .patch b) ∈ bulk cache act o net → SafeBody b) ∧
    (∀ act type ips all ip, (ip, .patch b) ∈ mcpBulk cache act type ips all net → SafeBody b) ∧
    (∀ act e, .patch b ∈ single act e → SafeBody b) := by
  refine ⟨?_, ?_, ?_⟩
  · intro act o ip h
    unfold bulk at h
    split at h
    · simp at h
    · rename_i f hf
      split at h
      · obtain ⟨d, _, hr⟩ := List.mem_flatMap.1 h
        obtain ⟨r, hr, he⟩ := List.mem_map.1 hr
        simp only [Prod.mk.injEq] at he
        exact perDevice_patch_safe hf (he.2 ▸ hr)
      · simp at h
  · intro act type ips all ip h
    unfold mcpBulk at h
    split at h
    · rename_i f ds un hf _
      obtain ⟨d, _, hr⟩ := List.mem_flatMap.1 h
      obtain ⟨r, hr, he⟩ := List.mem_map.1 hr
      simp only [Prod.mk.injEq] at he
      exact perDevice_patch_safe hf (he.2 ▸ hr)
    · simp at h
  · intro act e h
    unfold single at h
    split at h
    · simp at h
    · rename_i f hf
      exact perDevice_patch_safe hf h

/-- The ranges are tight: each limit is accepted and the next value out is refused, at the top
level and in `fans[]`. -/
theorem envelope_edges :
    (∀ o ∈ ([
      [("coreVoltage", .sc (.int 900)), ("frequency", .sc (.int 50))],
      [("coreVoltage", .sc (.int 1300)), ("frequency", .sc (.int 1000))],
      [("overheat_temp", .sc (.int 40)), ("temptarget", .sc (.int 35))],
      [("overheat_temp", .sc (.int 85)), ("pidTargetTemp", .sc (.int 75)), ("pidP", .sc (.int 0))],
      [("fans", .entries [[("overheatTemp", .int 85), ("manualSpeed", .int 100),
        ("pid", .obj [("targetTemp", .int 75), ("p", .int 6), ("i", .flt (1 / 10))])]])]] :
        List Obj), (fromValue o).isSome = true) ∧
    (∀ o ∈ ([
      [("coreVoltage", .sc (.int 899))], [("coreVoltage", .sc (.int 1301))],
      [("frequency", .sc (.int 49))], [("frequency", .sc (.flt (2001 / 2)))],
      [("overheat_temp", .sc (.int 39))], [("overheat_temp", .sc (.int 86))],
      [("overheat_temp", .sc (.str "off"))], [("overheat_mode", .sc (.int 5))],
      [("temptarget", .sc (.int 76))], [("pidTargetTemp", .sc (.int 34))],
      [("pidD", .sc (.int (-1)))], [("minFanSpeed", .sc (.int 101))],
      [("fans", .entries [])],
      [("fans", .entries [[("overheatTemp", .int 9999), ("manualSpeed", .int 0)]])],
      [("fans", .entries [[("overheatTemp", .int 70)], [("manualSpeed", .int 101)]])],
      [("fans", .entries [[("pid", .obj [("targetTemp", .int 76)])]])],
      [("fans", .entries [[("pid", .obj [("p", .flt (-1 / 2))])]])]] : List Obj),
        fromValue o = none) := by decide +kernel

/-! ## What still gets through -/

theorem fromValue_single {k : String} {v : Value} (h1 : k ∉ aliases) (h2 : k ∈ knownKeys)
    (h3 : valueOk k v = true) (h4 : k ≠ "autofanspeed") :
    fromValue [(k, v)] = some [(k, v)] := by
  have hp : ((k == "pools") && (poolTarget k).isSome) = false := by
    by_cases h : k = "pools"
    · subst h; decide
    · simp [h]
  have hl : (List.filter (fun kv : String × Value => fanKeys.contains kv.1) [(k, v)]).length
      ≤ 1 := List.length_filter_le _ _
  have ha : accepts [(k, v)] = true := by
    simp only [accepts, List.isEmpty_cons, List.all_cons, List.all_nil, List.any_cons,
      List.any_nil, Bool.or_false, Bool.and_true, hp, decide_eq_true hl, h3, Bool.or_true]
    simp [h1, h2]
  simp [fromValue, ha, normalizeValue_other v h4]

/-- A setting that is neither a pool field nor a fan speed reaches the wire unchanged. -/
theorem patchBody_passthrough {u info : Obj} {k : String} {v : Value} (hm : (k, v) ∈ u)
    (hf : k ∉ fanKeys) (hp : poolTarget k = none) : (k, v) ∈ patchBody u info := by
  refine List.mem_append.2 (.inl (List.mem_filterMap.2 ⟨(k, v), hm, ?_⟩))
  simp [flatEntry, hf, hp]

/-- Hardware settings with no value check at all. -/
def uncheckedKeys : List String :=
  ["overclockEnabled", "invertfanpolarity", "autofanpolarity", "vrFrequency"]

/-- **Gap.** Any JSON value is still accepted and sent for the overclock switch, both fan
polarity settings and the regulator frequency. -/
theorem hardware_settings_still_unchecked {k : String} (hk : k ∈ uncheckedKeys) (v : Value)
    (info : Obj) :
    fromValue [(k, v)] = some [(k, v)] ∧ (k, v) ∈ patchBody [(k, v)] info := by
  have all : ∀ k ∈ uncheckedKeys, k ∉ aliases ∧ k ∈ knownKeys ∧ k ≠ "autofanspeed" ∧
      stringKeys.contains k = false ∧ integerKeys.lookup k = none ∧ (k != "frequency") = true ∧
      (k != "overheat_mode") = true ∧ gainKeys.contains k = false ∧
      ["stratumURL", "fallbackStratumURL"].contains k = false ∧
      ["stratumUser", "fallbackStratumUser"].contains k = false ∧
      (k != "autofanspeed") = true ∧ ["pools", "fans"].contains k = false ∧
      k ∉ fanKeys ∧ poolTarget k = none := by decide
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := all k hk
  exact ⟨fromValue_single h1 h2
    (by simp only [valueOk, fieldOk, h4, h5, h6, h7, h8, h9, h10, h11, h12]; rfl) h3,
    patchBody_passthrough List.mem_cons_self h13 h14⟩

/-- **Gap.** Nor is the `mode` of a `fans` entry checked. -/
theorem fan_mode_still_unchecked (mode : Scalar) :
    valueOk "fans" (.entries [[("mode", mode)]]) = true := by
  have : fieldOk "mode" (.sc mode) = true := by
    simp only [fieldOk, show stringKeys.contains "mode" = false by decide,
      show integerKeys.lookup "mode" = none by decide,
      show gainKeys.contains "mode" = false by decide,
      show ["stratumURL", "fallbackStratumURL"].contains "mode" = false by decide,
      show ["stratumUser", "fallbackStratumUser"].contains "mode" = false by decide]
    rfl
  simp only [valueOk, entriesOk, entryFieldOk, List.all_cons, List.all_nil, this]
  rfl

end Axectl.Rust

namespace Axectl.Spec

open Axectl.Rust

/-! ## A guard on the PATCH body -/

/-- The hardware settings a device has stored. -/
structure Config where
  mV : Rat
  mhz : Rat
  /-- Stored manual fan percentage, whether or not manual control is on. -/
  fanPct : Rat
  /-- Temperature at which the firmware shuts the ASIC down. -/
  cutoff : Rat

def Config.load (c : Config) : Rat := c.mV * c.mV * c.mhz

/-- How a device stores one key of a PATCH body. -/
def setKey (c : Config) (kv : String × Value) : Config :=
  match kv.2.asF64 with
  | none => c
  | some q =>
    if kv.1 = "coreVoltage" then { c with mV := q }
    else if kv.1 = "frequency" then { c with mhz := q }
    else if kv.1 ∈ fanKeys then { c with fanPct := q }
    else if kv.1 = "overheat_temp" then { c with cutoff := q }
    else c

def applyBody (c : Config) (body : Obj) : Config := body.foldl setKey c

/-- Every setting is within the board's own limits. -/
structure InBox (p : Profile) (c : Config) : Prop where
  mV_min : (p.mVMin : Rat) ≤ c.mV
  mV_max : c.mV ≤ (p.mVMax : Rat)
  mhz_min : (p.mhzMin : Rat) ≤ c.mhz
  mhz_max : c.mhz ≤ (p.mhzMax : Rat)
  fan_floor : (p.fanFloor : Rat) ≤ c.fanPct
  cutoff_max : c.cutoff ≤ (p.cutoffMax : Rat)

/-- The full envelope: the box plus the `V² f` limit that couples voltage and frequency. -/
structure InEnvelope (p : Profile) (c : Config) : Prop where
  box : InBox p c
  load : c.load ≤ (p.loadMax : Rat)

def inRange (lo hi : Nat) (v : Value) : Bool :=
  match v.asF64 with
  | some q => decide ((lo : Rat) ≤ q) && decide (q ≤ (hi : Rat))
  | none => false

/-- The settings that control the firmware's own thermal protection and fan curve. -/
def protectionKeys : List String := [
  "overheat_temp", "overheat_mode", "overclockEnabled", "minFanSpeed", "temptarget",
  "pidTargetTemp", "pidP", "pidI", "pidD", "invertfanpolarity", "autofanpolarity",
  "vrFrequency"]

/-- Settings the guard refuses outright: protection switches it cannot bound with one number. -/
def refusedKeys : List String := "fans" :: protectionKeys.filter (· != "overheat_temp")

def keyOk (p : Profile) (kv : String × Value) : Bool :=
  !refusedKeys.contains kv.1
  && (kv.1 != "coreVoltage" || inRange p.mVMin p.mVMax kv.2)
  && (kv.1 != "frequency" || inRange p.mhzMin p.mhzMax kv.2)
  && (!fanKeys.contains kv.1 || inRange p.fanFloor 100 kv.2)
  && (kv.1 != "overheat_temp" || inRange 0 p.cutoffMax kv.2)

/-- Validate as axectl does today, build the body, then refuse the whole write unless every key
and the resulting operating point are inside the board's envelope. Nothing is clamped. -/
def guarded (p : Profile) (c : Config) (info o : Obj) : Option Obj :=
  (fromValue o).bind fun u =>
    if (patchBody u info).all (keyOk p)
        && decide ((applyBody c (patchBody u info)).load ≤ (p.loadMax : Rat))
    then some (patchBody u info) else none

theorem guarded_some {p : Profile} {c : Config} {info o b : Obj}
    (h : guarded p c info o = some b) :
    (∀ kv ∈ b, keyOk p kv = true) ∧ (applyBody c b).load ≤ (p.loadMax : Rat) ∧
    ∃ u, fromValue o = some u ∧ b = patchBody u info := by
  obtain ⟨u, hu, hb⟩ := Option.bind_eq_some_iff.1 h
  split at hb
  · rename_i hc
    simp only [Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq] at hc
    have := Option.some.inj hb
    subst this
    exact ⟨hc.1, hc.2, u, hu, rfl⟩
  · simp at hb

theorem inRange_iff {lo hi : Nat} {v : Value} (h : inRange lo hi v = true) :
    ∃ q, v.asF64 = some q ∧ (lo : Rat) ≤ q ∧ q ≤ (hi : Rat) := by
  unfold inRange at h
  split at h
  · rename_i q hq
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    exact ⟨q, hq, h.1, h.2⟩
  · simp at h

/-- One accepted key keeps every setting inside the box. -/
theorem setKey_box {p : Profile} {c : Config} {kv : String × Value}
    (h : InBox p c) (hk : keyOk p kv = true) : InBox p (setKey c kv) := by
  simp only [keyOk, Bool.and_eq_true] at hk
  obtain ⟨⟨⟨⟨_, hv⟩, hf⟩, hfan⟩, hcut⟩ := hk
  unfold setKey
  split
  · exact h
  · rename_i q hq
    split
    · rename_i e
      simp only [e, bne_self_eq_false, Bool.false_or] at hv
      obtain ⟨q', hq', hlo, hhi⟩ := inRange_iff hv
      rw [hq] at hq'; cases hq'
      exact { h with mV_min := hlo, mV_max := hhi }
    · split
      · rename_i e
        simp only [e, bne_self_eq_false, Bool.false_or] at hf
        obtain ⟨q', hq', hlo, hhi⟩ := inRange_iff hf
        rw [hq] at hq'; cases hq'
        exact { h with mhz_min := hlo, mhz_max := hhi }
      · split
        · rename_i e
          have e' : fanKeys.contains kv.1 = true := by simpa using e
          simp only [e', Bool.not_true, Bool.false_or] at hfan
          obtain ⟨q', hq', hlo, _⟩ := inRange_iff hfan
          rw [hq] at hq'; cases hq'
          exact { h with fan_floor := hlo }
        · split
          · rename_i e
            simp only [e, bne_self_eq_false, Bool.false_or] at hcut
            obtain ⟨q', hq', _, hhi⟩ := inRange_iff hcut
            rw [hq] at hq'; cases hq'
            exact { h with cutoff_max := hhi }
          · exact h

theorem foldl_box {p : Profile} {b : Obj} {c : Config} (h : InBox p c)
    (hb : ∀ kv ∈ b, keyOk p kv = true) : InBox p (applyBody c b) := by
  induction b generalizing c with
  | nil => exact h
  | cons kv t ih =>
    exact ih (setKey_box h (hb kv List.mem_cons_self))
      (fun x hx => hb x (List.mem_cons_of_mem _ hx))

/-- **No out-of-envelope command is ever emitted**: whatever settings are asked for, a guarded
write leaves the device inside its board's envelope. -/
theorem apply_preserves_envelope {p : Profile} {c : Config} {info o b : Obj}
    (hc : InEnvelope p c) (h : guarded p c info o = some b) :
    InEnvelope p (applyBody c b) :=
  ⟨foldl_box hc.box (guarded_some h).1, (guarded_some h).2.1⟩

/-- The firmware stores keys one at a time. If it stops part way (power loss, reset), voltage,
frequency, fan and cutoff are still each inside their limits. -/
theorem partial_apply_stays_in_box {p : Profile} {c : Config} {info o pre post : Obj}
    (hc : InEnvelope p c) (h : guarded p c info o = some (pre ++ post)) :
    InBox p (applyBody c pre) :=
  foldl_box hc.box fun kv hk => (guarded_some h).1 kv (List.mem_append.2 (.inl hk))

/-- One guarded write; a refused one changes nothing. -/
def execGuarded (p : Profile) (c : Config) (r : Obj × Obj) : Config :=
  match guarded p c r.1 r.2 with
  | some b => applyBody c b
  | none => c

/-- The envelope survives any sequence of requests, valid or not. -/
theorem any_requests_preserve_envelope {p : Profile} {c : Config} (hc : InEnvelope p c)
    (rs : List (Obj × Obj)) : InEnvelope p (rs.foldl (execGuarded p) c) := by
  induction rs generalizing c with
  | nil => exact hc
  | cons r t ih =>
    refine ih ?_
    unfold execGuarded
    split
    · rename_i b hb; exact apply_preserves_envelope hc hb
    · exact hc

/-- Every core voltage on the wire is inside the board's limits. -/
theorem emitted_voltage_in_limits {p : Profile} {c : Config} {info o b : Obj}
    (h : guarded p c info o = some b) {v : Value} (hm : ("coreVoltage", v) ∈ b) :
    ∃ q, v.asF64 = some q ∧ (p.mVMin : Rat) ≤ q ∧ q ≤ (p.mVMax : Rat) := by
  have hk := (guarded_some h).1 _ hm
  simp only [keyOk, Bool.and_eq_true, bne_self_eq_false, Bool.false_or] at hk
  exact inRange_iff hk.1.1.1.2

/-- No guarded write switches off or retunes the firmware's own protection. -/
theorem protection_keys_never_emitted {p : Profile} {c : Config} {info o b : Obj}
    (h : guarded p c info o = some b) {k : String} {v : Value} (hm : (k, v) ∈ b) :
    k ∉ refusedKeys := by
  have hk := (guarded_some h).1 _ hm
  simp only [keyOk, Bool.and_eq_true] at hk
  intro hc
  have := hk.1.1.1.1
  simp [hc] at this

/-! ## One board's settings cannot reach another board -/

/-- Pick limits from the board the device reports *now*, and refuse if the cache disagrees. -/
def guardedFor {Board : Type} [DecidableEq Board] (prof : Board → Profile)
    (cached live : Board) (c : Config) (info o : Obj) : Option Obj :=
  if cached = live then guarded (prof live) c info o else none

/-- A stale or wrong cache entry stops the write. -/
theorem board_mismatch_refused {Board : Type} [DecidableEq Board] (prof : Board → Profile)
    {cached live : Board} (h : cached ≠ live) (c : Config) (info o : Obj) :
    guardedFor prof cached live c info o = none := by simp [guardedFor, h]

/-- A voltage above the live board's limit is refused, whatever other boards allow. -/
theorem tighter_board_refuses {Board : Type} [DecidableEq Board] (prof : Board → Profile)
    (cached live : Board) (c : Config) (info o : Obj) {v : Value} {q : Rat}
    (hm : ("coreVoltage", v) ∈ o) (hq : v.asF64 = some q)
    (hhigh : ((prof live).mVMax : Rat) < q) :
    guardedFor prof cached live c info o = none := by
  unfold guardedFor
  split
  · cases hg : guarded (prof live) c info o with
    | none => rfl
    | some b =>
      obtain ⟨u, hu, rfl⟩ := (guarded_some hg).2.2
      obtain ⟨_, rfl⟩ := fromValue_some hu
      have hmu : ("coreVoltage", v) ∈
          o.map (fun kv => (kv.1, normalizeValue kv.1 kv.2)) :=
        List.mem_map.2 ⟨_, hm, by
          simp [normalizeValue_other v (show "coreVoltage" ≠ "autofanspeed" by decide)]⟩
      obtain ⟨q', hq', _, hle⟩ := emitted_voltage_in_limits hg
        (patchBody_passthrough hmu (by decide) (by decide))
      rw [hq] at hq'; cases hq'
      exact absurd hle (Rat.not_le.2 hhigh)
  · rfl

/-- Sending one update to a mixed fleet: each board that takes it takes it within its own
limits. -/
theorem fleet_broadcast_respects_each_board {Board : Type} [DecidableEq Board]
    (prof : Board → Profile) (fleet : List (Board × Board × Config × Obj)) (o : Obj) :
    ∀ d ∈ fleet, InEnvelope (prof d.2.1) d.2.2.1 → ∀ b,
      guardedFor prof d.1 d.2.1 d.2.2.1 d.2.2.2 o = some b →
      InEnvelope (prof d.2.1) (applyBody d.2.2.1 b) := by
  intro d _ hc b hb
  unfold guardedFor at hb
  split at hb
  · exact apply_preserves_envelope hc hb
  · simp at hb

/-! ## The guard is not vacuous

Made-up limits, only to show that the guard both accepts and refuses. -/

def exampleBand : Band := ⟨60, 65, 70, by decide, by decide⟩

def exampleProfile : Profile where
  mVMin := 1000
  mVMax := 1200
  mhzMin := 400
  mhzMax := 600
  loadMax := 1200 * 1200 * 550
  fanFloor := 30
  cutoffMax := 75
  asicBand := exampleBand
  vrBand := exampleBand
  powerBand := exampleBand
  currentBand := exampleBand
  deadSensor := 0
  maxAge := 30
  cooldown := 5
  fanStep := 10
  mVMin_pos := by decide
  mhzMin_pos := by decide
  fanFloor_le := by decide
  fanStep_pos := by decide

def exampleConfig : Config := ⟨1100, 500, 50, 70⟩

theorem guard_accepts_example :
    guarded exampleProfile exampleConfig [] [("frequency", .sc (.int 550))]
      = some [("frequency", .sc (.int 550))] := by
  have h1 : fromValue [("frequency", .sc (.int 550))]
      = some [("frequency", .sc (.int 550))] := by decide
  have h2 : patchBody [("frequency", .sc (.int 550))] []
      = [("frequency", .sc (.int 550))] := by decide
  have h3 : ([("frequency", Value.sc (.int 550))] : Obj).all (keyOk exampleProfile) = true := by
    decide
  have h4 : (applyBody exampleConfig [("frequency", .sc (.int 550))]).load
      ≤ (exampleProfile.loadMax : Rat) := by
    show (1100 : Rat) * 1100 * ((550 : Int) : Rat) ≤ ((1200 * 1200 * 550 : Nat) : Rat)
    grind
  simp only [guarded, h1, Option.bind_some, h2, h3, decide_eq_true h4]
  rfl

theorem guard_refuses_example :
    guarded exampleProfile exampleConfig [] [("frequency", .sc (.int 601))] = none := by decide

/-- Each value is allowed alone, but not both together. -/
theorem guard_refuses_joint_overload :
    guarded exampleProfile exampleConfig []
      [("coreVoltage", .sc (.int 1200)), ("frequency", .sc (.int 600))] = none := by
  have h1 : fromValue [("coreVoltage", .sc (.int 1200)), ("frequency", .sc (.int 600))]
      = some [("coreVoltage", .sc (.int 1200)), ("frequency", .sc (.int 600))] := by decide
  have h2 : patchBody [("coreVoltage", .sc (.int 1200)), ("frequency", .sc (.int 600))] []
      = [("coreVoltage", .sc (.int 1200)), ("frequency", .sc (.int 600))] := by decide
  have h4 : ¬ (applyBody exampleConfig
      [("coreVoltage", .sc (.int 1200)), ("frequency", .sc (.int 600))]).load
      ≤ (exampleProfile.loadMax : Rat) := by
    show ¬ ((1200 : Int) : Rat) * ((1200 : Int) : Rat) * ((600 : Int) : Rat)
      ≤ ((1200 * 1200 * 550 : Nat) : Rat)
    grind
  simp only [guarded, h1, Option.bind_some, h2, decide_eq_false h4, Bool.and_false]
  rfl

/-- **What the fixed ranges leave open.** They are the same for every board, and each value is
checked alone: axectl accepts the highest voltage together with the highest frequency, which a
board with tighter limits must refuse. -/
theorem fixed_ranges_are_not_board_limits :
    (fromValue [("coreVoltage", .sc (.int 1300)), ("frequency", .sc (.int 1000))]).isSome = true ∧
    guarded exampleProfile exampleConfig []
      [("coreVoltage", .sc (.int 1300)), ("frequency", .sc (.int 1000))] = none := by
  decide +kernel

/-- A three-rung ladder inside the example limits, so theorems about ladders are not vacuous. -/
def exampleLadder : Ladder exampleProfile where
  top := 2
  pt := fun i => ⟨1050 + 25 * i, 450 + 25 * i⟩
  increasing := by intro i j h _; exact ⟨by show 1050 + 25 * i ≤ 1050 + 25 * j; omega,
    by show 450 + 25 * i < 450 + 25 * j; omega⟩
  mV_ok := by decide
  mhz_ok := by decide
  load_ok := by decide

/-! ## Thermal emergencies in the reference controller -/

theorem load_pos {p : Profile} (l : Ladder p) {i : Nat} (hi : i ≤ l.top) :
    0 < (l.pt i).load := by
  have hv := Nat.lt_of_lt_of_le p.mVMin_pos (l.mV_ok i hi).1
  have hf := Nat.lt_of_lt_of_le p.mhzMin_pos (l.mhz_ok i hi).1
  exact Nat.mul_pos (Nat.mul_pos hv hv) hf

/-- A higher rung always means strictly more dynamic power. -/
theorem load_strict {p : Profile} (l : Ladder p) {i j : Nat} (hij : i < j) (hj : j ≤ l.top) :
    (l.pt i).load < (l.pt j).load := by
  obtain ⟨hv, hf⟩ := l.increasing i j hij hj
  have hpos := Nat.lt_of_lt_of_le p.mVMin_pos (l.mV_ok j hj).1
  exact Nat.lt_of_le_of_lt (Nat.mul_le_mul_right _ (Nat.mul_le_mul hv hv))
    (Nat.mul_lt_mul_of_pos_left hf (Nat.mul_pos hpos hpos))

/-- Any sensor at its trip level is an emergency, even when other sensors are missing or the
reading is stale. -/
theorem trip_level_is_emergency {p : Profile} {r : Reading} {b : Band} {x : Int}
    (hs : (b, Sample.value x) ∈ r.samples p) (hx : b.trip ≤ x) :
    classify p (some r) = .trip := by
  have : (r.samples p).any (fun s => atLeast s.1.trip s.2) = true :=
    List.any_eq_true.2 ⟨_, hs, by simp [atLeast, hx]⟩
  simp [classify, this]

theorem ladder_mono {p : Profile} (l : Ladder p) {i j : Nat} (hij : i ≤ j) (hj : j ≤ l.top) :
    (l.pt i).mV ≤ (l.pt j).mV ∧ (l.pt i).mhz ≤ (l.pt j).mhz := by
  rcases Nat.lt_or_eq_of_le hij with h | rfl
  · exact ⟨(l.increasing i j h hj).1, Nat.le_of_lt (l.increasing i j h hj).2⟩
  · exact ⟨Nat.le_refl _, Nat.le_refl _⟩

/-- **Thermal emergency monotonicity.** Unless every sensor is fresh and cool, no step raises
voltage or frequency or slows the fan. -/
theorem never_steps_up_unless_cool {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    {z : Zone} (hz : z ≠ .cool) :
    (command l (step p s z)).mV ≤ (command l s).mV ∧
    (command l (step p s z)).mhz ≤ (command l s).mhz ∧
    s.fan ≤ (step p s z).fan := by
  have htop : s.idx ≤ l.top := Nat.le_trans h.idx_le h.ceiling_le
  have h0 := ladder_mono l (Nat.zero_le s.idx) htop
  have h1 := ladder_mono l (Nat.sub_le s.idx 1) htop
  have hfan := h.fan_le
  cases hp : s.phase <;> cases z <;> simp only [step, hp] <;> (try split) <;>
    simp_all [command, tripState, haltState, Ctl.tick] <;> omega

/-- In an emergency each step of the search does something: power strictly falls, or the fan
strictly speeds up. -/
theorem emergency_strictly_cools {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (hs : s.phase = .searching) :
    (command l (step p s .trip)).load < (command l s).load ∨
    ((command l (step p s .trip)).load = (command l s).load ∧
      s.fan < (step p s .trip).fan) := by
  have htop : s.idx ≤ l.top := Nat.le_trans h.idx_le h.ceiling_le
  simp only [step, hs]
  split
  · left
    simpa [command, haltState, hs, Point.load] using load_pos l htop
  · rename_i hc
    by_cases hi : s.idx = 0
    · right
      have : ¬ 100 ≤ s.fan := fun hf => hc ⟨hi, hf⟩
      simp only [command, tripState, hs, hi, reduceCtorEq, ite_false, true_and]
      omega
    · left
      simpa [command, tripState, hs] using load_strict l (Nat.pos_of_ne_zero hi) htop

theorem halted_stays {p : Profile} (zs : List Zone) {s : Ctl} (h : s.phase = .halted) :
    run p s zs = s := by
  induction zs with
  | nil => rfl
  | cons z t ih =>
    show run p (step p s z) t = s
    rw [show step p s z = s by simp [step, h]]
    exact ih

theorem tripped_halts {p : Profile} (n : Nat) {s : Ctl} (h : s.phase = .tripped)
    (hn : s.cooldown ≤ n) : (run p s (List.replicate (n + 1) .trip)).phase = .halted := by
  induction n generalizing s with
  | zero =>
    have : s.cooldown = 0 := Nat.le_zero.1 hn
    simp [run, step, h, this, haltState]
  | succ n ih =>
    show (run p (step p s .trip) (List.replicate (n + 1) .trip)).phase = .halted
    by_cases hc : s.cooldown = 0
    · rw [halted_stays _ (by simp [step, h, hc, haltState])]
      simp [step, h, hc, haltState]
    · apply ih
      · simp [step, h, hc, Ctl.tick]
      · simp only [step, h, hc, ite_false, Ctl.tick]; omega

/-- An emergency that does not clear stops hashing within `cooldown + 2` steps. -/
theorem persistent_emergency_halts {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) :
    (run p s (List.replicate (p.cooldown + 2) .trip)).phase = .halted := by
  show (run p (step p s .trip) (List.replicate (p.cooldown + 1) .trip)).phase = .halted
  have hinv := inv_step h .trip
  cases hp : (step p s .trip).phase with
  | halted => rw [halted_stays _ hp, hp]
  | tripped => exact tripped_halts _ hp hinv.cooldown_le
  | searching =>
    cases hs : s.phase <;> simp only [step, hs] at hp <;> (try split at hp) <;>
      simp_all [haltState, tripState, Ctl.tick]

end Axectl.Spec
