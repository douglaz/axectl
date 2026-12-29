import AxectlFormal.Settings

/-!
# Model of the write path in `src/api/client.rs` and the read-back check in `settings.rs`

A device is described by what it answers: the info read before the write, the reply to each
PATCH attempt, and the info read after it. Each read stands for `get_info_json_retrying`
(up to three GETs), so it appears once in a trace.
-/

namespace Axectl.Rust

/-! ## Read-back comparison -/

/-- `as_number`, settings.rs:644: booleans compare as `0`/`1`. -/
def Scalar.asNumber : Scalar → Option Rat
  | .bool b => some (if b then 1 else 0)
  | s => s.asF64

/-- `is_json_integer`, settings.rs:652. -/
def Scalar.isInteger : Scalar → Bool
  | .bool _ | .int _ => true
  | _ => false

def ratAbs (q : Rat) : Rat := if q < 0 then -q else q

/-- The hostname without a trailing `.local`, settings.rs:670. -/
def trimLocal (s : String) : List Char :=
  let cs := s.toList
  let cut := cs.length - 6
  if 0 < cut ∧ (cs.drop cut).map Char.toLower = ".local".toList then cs.take cut else cs

/-- `values_match` on plain values, settings.rs:656. -/
def plainMatch (key : String) (sent actual : Scalar) : Bool :=
  match sent.asNumber, actual.asNumber with
  | some a, some b =>
      if sent.isInteger || actual.isInteger then a == b
      else decide (ratAbs (a - b) ≤ mkRat 1 10000000 * max (max (ratAbs a) (ratAbs b)) 1)
  | _, _ =>
      match sent, actual with
      | .str s, .str a => if key == "hostname" then trimLocal s == a.toList else s == a
      | _, _ => false

/-- `values_match` with the object case of `structured_match`, settings.rs:686. An object matches
when each field sent is reported with a matching value. -/
def scalarMatch (key : String) : Scalar → Scalar → Bool
  | .obj sent, .obj actual => sent.all fun kv =>
      (actual.lookup kv.1).any fun a => plainMatch kv.1 kv.2.toScalar a.toScalar
  | sent, actual => plainMatch key sent actual

/-- `structured_match` on one entry: secrets are skipped, every other field must match. -/
def fieldsMatch (sent actual : Fields) : Bool :=
  sent.all fun kv => secretKeys.contains kv.1 ||
    (match actual.lookup kv.1 with
      | some a => scalarMatch kv.1 kv.2 a
      | none => false)

/-- `structured_match` on arrays: by `id` when there is one, otherwise by position. -/
def entriesMatch (sent actual : List Fields) : Bool :=
  sent.zipIdx.all fun p =>
    let reported := match p.1.lookup "id" with
      | some i => actual.find? (fun a => a.lookup "id" == some i)
      | none => actual[p.2]?
    match reported with
    | some a => fieldsMatch p.1 a
    | none => false

def valuesMatch (key : String) : Value → Value → Bool
  | .sc a, .sc b => scalarMatch key a b
  | .entries a, .entries b => entriesMatch a b
  | _, _ => false

/-- `reported_value`, settings.rs:712 (without the v1.1 `stratum` object). -/
def reportedValue (key : String) (info : Obj) : Option Value :=
  match poolsArray info, poolTarget key with
  | true, some (slot, field) =>
      ((currentEntry info (slotIndex info slot)).lookup field).map Value.sc
  | _, _ => info.lookup (if fanKeys.contains key then manualFanKey info else key)

inductive FieldResult where
  | applied
  | notApplied
  | notReadable
  deriving DecidableEq

/-- AxeOS v2.11+ stores these two without reporting them, settings.rs:753. -/
def silentOnAxeos (key : String) (info : Obj) : Bool :=
  (info.lookup "deviceModel").isNone && (info.lookup "manualFanSpeed").isSome
    && (key == "displayOffset" || key == "useFallbackStratum")

/-- `check_field`, settings.rs:736. -/
def checkField (key : String) (sent : Value) (info : Obj) : FieldResult :=
  if secretKeys.contains key then .notReadable
  else match reportedValue key info with
    | none => if silentOnAxeos key info then .notReadable else .notApplied
    | some a => if valuesMatch key sent a then .applied else .notApplied

/-- `WriteStatus::Updated` from `WriteOutcome::from_checks`, settings.rs:897. -/
def updated (u after : Obj) : Bool :=
  u.all fun kv => checkField kv.1 kv.2 after != .notApplied

/-- "Updated" is honest: every field sent is either reported back with a matching value, or
belongs to the short list the device cannot report. -/
theorem updated_sound {u after : Obj} (h : updated u after = true) {k : String} {v : Value}
    (hm : (k, v) ∈ u) :
    k ∈ secretKeys ∨
    (reportedValue k after = none ∧ silentOnAxeos k after = true) ∨
    ∃ a, reportedValue k after = some a ∧ valuesMatch k v a = true := by
  have hc := List.all_eq_true.1 h (k, v) hm
  simp only [bne_iff_ne, ne_eq, checkField] at hc
  split at hc
  · rename_i hs; exact .inl (by simpa using hs)
  · split at hc
    · rename_i hr
      split at hc
      · rename_i hsil; exact .inr (.inl ⟨hr, hsil⟩)
      · simp at hc
    · rename_i a hr
      split at hc
      · rename_i hv; exact .inr (.inr ⟨a, hr, hv⟩)
      · simp at hc

/-- An "updated" core voltage is exactly the number of millivolts asked for: a clamped or
rounded value is reported as not applied. -/
theorem updated_coreVoltage_exact {u after : Obj} (h : updated u after = true) {n : Nat}
    (hm : ("coreVoltage", .sc (.int n)) ∈ u) :
    ∃ s, reportedValue "coreVoltage" after = some (.sc s) ∧ s.asNumber = some (n : Rat) := by
  rcases updated_sound h hm with hs | ⟨_, hs⟩ | ⟨a, hr, hv⟩
  · exact absurd hs (by decide)
  · simp [silentOnAxeos] at hs
  · match a with
    | .sc s =>
      refine ⟨s, hr, ?_⟩
      simp only [valuesMatch, scalarMatch, plainMatch, Scalar.asNumber, Scalar.asF64] at hv
      split at hv
      · rename_i x y hx hy
        simp only [Scalar.isInteger, Bool.true_or, ite_true, beq_iff_eq] at hv
        simp only [Option.some.injEq] at hx
        rw [show s.asNumber = some y from hy, ← hv, ← hx]
        rfl
      · simp at hv
    | .entries _ | .other => simp [valuesMatch] at hv

/-! ## HTTP requests -/

inductive Http where
  | getInfo
  | patch (body : Obj)
  | restart
  | wifiScan
  | ota (url : String)
  | otaWww (url : String)
  deriving DecidableEq

/-- Requests that change device state. -/
def Http.mutating : Http → Bool
  | .getInfo | .wifiScan => false
  | _ => true

inductive PatchReply where
  /-- `is_connect()`: the request never reached the device. -/
  | connectError
  /-- Any other transport error: the device may have taken the request. -/
  | otherError
  | status (success : Bool)
  deriving DecidableEq

structure DeviceEnv where
  /-- Info read before the write; `none` when every attempt failed. -/
  before : Option Obj
  reply : Nat → PatchReply
  /-- Info read back after the write. -/
  after : Option Obj

/-- `patch_settings`, client.rs:233, from attempt `i` with `n` attempts left. Returns how many
PATCH requests may have reached the device, and whether one was answered with success. -/
def patchLoop (reply : Nat → PatchReply) : (n i : Nat) → Nat × Bool
  | 0, _ => (0, false)
  | n + 1, i => match reply i with
    | .status ok => (1, ok)
    | .otherError => (1, false)
    | .connectError => patchLoop reply n (i + 1)

/-- Retries never deliver a settings write twice. -/
theorem patch_delivered_at_most_once (reply : Nat → PatchReply) (n i : Nat) :
    (patchLoop reply n i).1 ≤ 1 := by
  induction n generalizing i with
  | zero => simp [patchLoop]
  | succ n ih =>
    unfold patchLoop
    split
    · simp
    · simp
    · exact ih _

/-- `write_settings` followed by the optional restart of `DeviceWrite::new`. The update may
depend on the info just read (`UpdateBitcoinAddress` uses the hostname). -/
def deviceWrite (mk : Obj → Option Obj) (restart : Bool) (e : DeviceEnv) : List Http :=
  .getInfo :: match e.before with
    | none => []
    | some info => match mk info with
      | none => []
      | some u =>
        let r := patchLoop e.reply 3 1
        List.replicate r.1 (.patch (patchBody u info)) ++
          (if r.2 then
            .getInfo :: (match e.after with
              | some after => if restart && updated u after then [.restart] else []
              | none => [])
          else [])

/-- If the current settings cannot be read, nothing is sent. -/
theorem no_write_without_read (mk : Obj → Option Obj) (restart : Bool) (e : DeviceEnv)
    (h : e.before = none) : deviceWrite mk restart e = [.getInfo] := by
  simp [deviceWrite, h]

/-- Every PATCH body sent was built by `patch_body` from the settings read just before. -/
theorem patch_from_current_info {mk : Obj → Option Obj} {restart : Bool} {e : DeviceEnv}
    {b : Obj} (h : .patch b ∈ deviceWrite mk restart e) :
    ∃ info u, e.before = some info ∧ mk info = some u ∧ b = patchBody u info := by
  unfold deviceWrite at h
  simp only [List.mem_cons, reduceCtorEq, false_or] at h
  split at h
  · simp at h
  · rename_i info hi
    split at h
    · simp at h
    · rename_i u hu
      refine ⟨info, u, hi, hu, ?_⟩
      rcases List.mem_append.1 h with h | h
      · have := (List.mem_replicate.1 h).2
        exact Http.patch.inj this
      · split at h
        · simp only [List.mem_cons, reduceCtorEq, false_or] at h
          split at h
          · split at h <;> simp at h
          · simp at h
        · simp at h

def Http.isPatch : Http → Bool
  | .patch _ => true
  | _ => false

/-- One settings write sends the device at most one PATCH. -/
theorem at_most_one_patch (mk : Obj → Option Obj) (restart : Bool) (e : DeviceEnv) :
    ((deviceWrite mk restart e).filter Http.isPatch).length ≤ 1 := by
  have hl := patch_delivered_at_most_once e.reply 3 1
  unfold deviceWrite
  split
  · simp [Http.isPatch]
  · split
    · simp [Http.isPatch]
    · rename_i info _ _ u _
      have htail : ∀ (c : Bool) (l : List Http), (∀ x ∈ l, x.isPatch = false) →
          (if c then l else []).filter Http.isPatch = [] := by
        intro c l hl'
        cases c
        · rfl
        · simpa [List.filter_eq_nil_iff] using hl'
      rw [List.filter_cons_of_neg (by simp [Http.isPatch]), List.filter_append,
        List.filter_replicate_of_pos rfl, htail]
      · simpa using hl
      · intro x hx
        simp only [List.mem_cons] at hx
        rcases hx with rfl | hx
        · rfl
        · split at hx
          · split at hx
            · simp only [List.mem_singleton] at hx; subst hx; rfl
            · simp at hx
          · simp at hx

/-- `--restart` restarts a device only after it reported every written value back. -/
theorem restart_only_after_updated {mk : Obj → Option Obj} {restart : Bool} {e : DeviceEnv}
    (h : Http.restart ∈ deviceWrite mk restart e) :
    restart = true ∧ ∃ info u after, e.before = some info ∧ mk info = some u ∧
      e.after = some after ∧ updated u after = true := by
  unfold deviceWrite at h
  simp only [List.mem_cons, reduceCtorEq, false_or] at h
  split at h
  · simp at h
  · rename_i info hi
    split at h
    · simp at h
    · rename_i u hu
      rcases List.mem_append.1 h with h | h
      · have := (List.mem_replicate.1 h).2
        simp at this
      · split at h
        · simp only [List.mem_cons, reduceCtorEq, false_or] at h
          split at h
          · rename_i after ha
            split at h
            · rename_i hr
              simp only [Bool.and_eq_true] at hr
              exact ⟨hr.1, info, u, after, hi, hu, ha, hr.2⟩
            · simp at h
          · simp at h
        · simp at h

end Axectl.Rust
