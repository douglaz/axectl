import AxectlFormal.Address

/-!
# Model of `src/api/settings.rs`

Everything in `Axectl.Rust` describes what the Rust code on this branch does, including its
gaps. Reference designs that the Rust code does not implement live in `Axectl.Spec`.

Abstractions: JSON numbers are exact (`Int` or `Rat`) rather than `f64`; a JSON object is an
association list, looked up by first match. An object inside a `pools`/`fans` entry keeps its
fields one level deep, which covers `fans[].pid`; arrays there are the opaque scalar `nested`.
-/

namespace Axectl.Rust

/-- A JSON value inside `fans[].pid`. Every field there must be a number, so all other values
are the same to the code. -/
inductive Leaf where
  | int (i : Int)
  | flt (q : Rat)
  | other
  deriving DecidableEq

/-- A JSON value in scalar position. -/
inductive Scalar where
  | null
  | bool (b : Bool)
  | int (i : Int)
  | flt (q : Rat)
  | str (s : String)
  | obj (fields : List (String × Leaf))
  | nested
  deriving DecidableEq

def Leaf.toScalar : Leaf → Scalar
  | .int i => .int i
  | .flt q => .flt q
  | .other => .nested

abbrev Fields := List (String × Scalar)

/-- A JSON value of a setting: a scalar, an array of objects, or any other shape. -/
inductive Value where
  | sc (s : Scalar)
  | entries (es : List Fields)
  | other
  deriving DecidableEq

/-- A JSON object (`SettingsMap`, `/api/system/info`, a PATCH body). -/
abbrev Obj := List (String × Value)

/-- `Value::as_u64`. -/
def Scalar.asU64 : Scalar → Option Nat
  | .int i => if 0 ≤ i then some i.toNat else none
  | _ => none

/-- `Value::as_f64`. -/
def Scalar.asF64 : Scalar → Option Rat
  | .int i => some i
  | .flt q => some q
  | _ => none

def Value.asU64 : Value → Option Nat
  | .sc s => s.asU64
  | _ => none

def Value.asF64 : Value → Option Rat
  | .sc s => s.asF64
  | _ => none

def Value.asStr : Value → Option String
  | .sc (.str s) => some s
  | _ => none

def Value.isBool : Value → Bool
  | .sc (.bool _) => true
  | _ => false

/-- `KNOWN_KEYS`, settings.rs:25. -/
def knownKeys : List String := [
  "ssid", "wifiPass", "hostname", "stratumURL", "stratumPort", "stratumUser",
  "stratumPassword", "fallbackStratumURL", "fallbackStratumPort", "fallbackStratumUser",
  "fallbackStratumPassword", "stratumProtocol", "fallbackStratumProtocol", "stratumTLS",
  "fallbackStratumTLS", "frequency", "coreVoltage", "autofanspeed", "fanspeed",
  "manualFanSpeed", "invertscreen", "otaButtonRequired", "useNTP", "pools",
  "primaryPoolIndex", "secondaryPoolIndex", "useFallbackStratum",
  "stratumSuggestedDifficulty", "stratumExtranonceSubscribe", "stratumCert",
  "stratumDecodeCoinbase", "stratumV2ChannelType", "stratumV2AuthorityPubkey",
  "fallbackStratumV2ChannelType", "fallbackStratumV2AuthorityPubkey", "stratumShareWarning",
  "stratumV2RequireAuth", "fallbackStratumShareWarning", "fallbackStratumV2RequireAuth",
  "fallbackStratumSuggestedDifficulty", "fallbackStratumExtranonceSubscribe",
  "fallbackStratumCert", "fallbackStratumDecodeCoinbase", "overclockEnabled", "display",
  "rotation", "displayOffset", "displayTimeout", "minFanSpeed", "temptarget",
  "overheat_mode", "useCustomWWW", "statsFrequency", "jobInterval", "stratumDifficulty",
  "flipscreen", "overheat_temp", "invertfanpolarity", "autofanpolarity", "autoscreenoff",
  "stratum_keep", "pidTargetTemp", "pidP", "pidI", "pidD", "vrFrequency", "fans", "poolMode",
  "poolBalance", "stratumEnonceSubscribe", "fallbackStratumEnonceSubscribe",
  "sv2AuthorityPubkey", "fallbackSv2AuthorityPubkey", "sv2ChannelType",
  "fallbackSv2ChannelType"]

/-- The refused names of `ALIASES`, settings.rs:110. -/
def aliases : List String := [
  "pool_url", "poolurl", "poolURL", "pool_port", "poolport", "poolPort", "pool_user",
  "pooluser", "poolUser", "pool_password", "poolpassword", "pool_pass", "password",
  "fallback_pool_url", "fallback_pool_port", "fallback_pool_user", "fallback_pool_password",
  "frequencyvalue", "frequency_value", "voltagevalue", "voltage_value", "voltage",
  "core_voltage", "corevoltage", "fan_speed", "fanSpeed", "auto_fan_speed", "wifi_ssid",
  "wifiSSID", "wifi_password", "wifi_pass", "wifipass"]

/-- `STRING_KEYS`, settings.rs:146. -/
def stringKeys : List String := [
  "ssid", "wifiPass", "hostname", "stratumURL", "stratumUser", "stratumPassword",
  "fallbackStratumURL", "fallbackStratumUser", "fallbackStratumPassword"]

/-- `INTEGER_KEYS`, settings.rs:161: smallest and largest value sent. -/
def integerKeys : List (String × Nat × Nat) := [
  ("stratumPort", 1, 65535), ("fallbackStratumPort", 1, 65535), ("coreVoltage", 900, 1300),
  ("fanspeed", 0, 100), ("manualFanSpeed", 0, 100), ("minFanSpeed", 0, 100),
  ("manualSpeed", 0, 100), ("overheat_temp", 40, 85), ("overheatTemp", 40, 85),
  ("temptarget", 35, 75), ("pidTargetTemp", 35, 75), ("targetTemp", 35, 75)]

/-- The gains checked in `check_value`, settings.rs:553. -/
def gainKeys : List String := ["pidP", "pidI", "pidD", "p", "i", "d"]

/-- `SECRET_KEYS`, settings.rs:184. -/
def secretKeys : List String := ["wifiPass", "stratumPassword", "fallbackStratumPassword"]

/-- `FAN_KEYS`, settings.rs:205. -/
def fanKeys : List String := ["fanspeed", "manualFanSpeed"]

/-- `FAN_ENTRY_FIELDS`, settings.rs:208. -/
def fanEntryFields : List String := ["mode", "manualSpeed", "overheatTemp", "pid"]

/-- `FAN_PID_FIELDS`, settings.rs:209. -/
def fanPidFields : List String := ["targetTemp", "p", "i", "d"]

/-- `KEEP_PASSWORD`, settings.rs:212. -/
def keepPassword : Scalar := .str "*****"

inductive PoolSlot where
  | primary
  | fallback
  deriving DecidableEq

/-- `POOL_FIELDS` (settings.rs:187), each with its `fallbackStratum*` flat key. -/
def poolFieldTable : List (String × String) := [
  ("stratumProtocol", "fallbackStratumProtocol"),
  ("stratumURL", "fallbackStratumURL"),
  ("stratumPort", "fallbackStratumPort"),
  ("stratumUser", "fallbackStratumUser"),
  ("stratumPassword", "fallbackStratumPassword"),
  ("stratumSuggestedDifficulty", "fallbackStratumSuggestedDifficulty"),
  ("stratumExtranonceSubscribe", "fallbackStratumExtranonceSubscribe"),
  ("stratumTLS", "fallbackStratumTLS"),
  ("stratumCert", "fallbackStratumCert"),
  ("stratumDecodeCoinbase", "fallbackStratumDecodeCoinbase"),
  ("stratumShareWarning", "fallbackStratumShareWarning"),
  ("stratumV2ChannelType", "fallbackStratumV2ChannelType"),
  ("stratumV2AuthorityPubkey", "fallbackStratumV2AuthorityPubkey"),
  ("stratumV2RequireAuth", "fallbackStratumV2RequireAuth")]

def poolFields : List String := poolFieldTable.map (·.1)

/-- The table agrees with the prefix rewriting `pool_target` does
(`fallbackStratum<rest>` to `stratum<rest>`). -/
theorem poolFieldTable_prefix_rewrite :
    ∀ p ∈ poolFieldTable,
      p.1.toList.take 7 = "stratum".toList ∧
      p.2.toList = "fallbackStratum".toList ++ p.1.toList.drop 7 := by decide

/-- `pool_target`, settings.rs:449. -/
def poolTarget (key : String) : Option (PoolSlot × String) :=
  if poolFields.contains key then some (.primary, key)
  else (poolFieldTable.find? (·.2 == key)).map fun p => (.fallback, p.1)

/-- What follows `://`, or `none` when the text has no scheme (`split_once`). -/
def afterScheme : List Char → Option (List Char)
  | [] => none
  | c :: t => if "://".toList.isPrefixOf (c :: t) then some ((c :: t).drop 3) else afterScheme t

/-- `is_pool_url`, settings.rs:578. -/
def isPoolUrl (url : String) : Bool :=
  (match (afterScheme url.toList).getD url.toList with
    | [] => false
    | c :: _ => c != ':' && c != '/')
  && url.toList.all (!isWs ·)

/-- `is_pool_user`, settings.rs:584. -/
def isPoolUser (user : String) : Bool :=
  (match user.toList with
    | [] => false
    | c :: _ => c != '.')
  && user.toList.all (!isWs ·)

def natIn (lo hi : Nat) (v : Value) : Bool := v.asU64.any fun n => decide (lo ≤ n ∧ n ≤ hi)

/-- `check_value`, settings.rs:530, without the `pools`/`fans` rule; `true` when Rust reports
no problem. -/
def fieldOk (key : String) (v : Value) : Bool :=
  (!stringKeys.contains key || v.asStr.isSome)
  && ((integerKeys.lookup key).all fun r => natIn r.1 r.2 v)
  && (key != "frequency" || v.asF64.any fun q => decide (50 ≤ q ∧ q ≤ 1000))
  && (key != "overheat_mode" || v.isBool || natIn 0 1 v)
  && (!gainKeys.contains key || v.asF64.any fun q => decide (0 ≤ q))
  && (!["stratumURL", "fallbackStratumURL"].contains key || v.asStr.any isPoolUrl)
  && (!["stratumUser", "fallbackStratumUser"].contains key || v.asStr.any isPoolUser)
  && (key != "autofanspeed" || v.isBool || natIn 0 2 v)

/-- The `pid` object of a `fans` entry, settings.rs:506. -/
def pidOk : Scalar → Bool
  | .obj ps => ps.all fun p => fanPidFields.contains p.1 && fieldOk p.1 (.sc p.2.toScalar)
  | _ => false

/-- One field of a `pools` or `fans` entry, settings.rs:497. -/
def entryFieldOk (key : String) (f : String × Scalar) : Bool :=
  (if key == "pools" then f.1 == "id" || poolFields.contains f.1 else fanEntryFields.contains f.1)
  && (if f.1 == "pid" then pidOk f.2 else fieldOk f.1 (.sc f.2))

/-- `check_entries`, settings.rs:484. -/
def entriesOk (key : String) : Value → Bool
  | .entries es => !es.isEmpty && es.all fun fs => fs.all (entryFieldOk key)
      && (key != "pools" || ((fs.lookup "id").bind Scalar.asU64).isSome)
  | _ => false

/-- `check_value`, settings.rs:530. -/
def valueOk (key : String) (v : Value) : Bool :=
  fieldOk key v && (!["pools", "fans"].contains key || entriesOk key v)

/-- Rust checks the fields of an entry with `check_value` itself. That is the same as `fieldOk`,
because no field of an entry is called `pools` or `fans`. -/
theorem valueOk_entry_field (v : Value) :
    ∀ f ∈ "id" :: poolFields ++ fanEntryFields ++ fanPidFields, valueOk f v = fieldOk f v := by
  intro f hf
  have : ∀ f ∈ "id" :: poolFields ++ fanEntryFields ++ fanPidFields,
      ["pools", "fans"].contains f = false := by decide
  simp only [valueOk, this f hf, Bool.not_false, Bool.true_or, Bool.and_true]

/-- `clears_fallback`, settings.rs:263: an empty fallback host turns the fallback pool off. -/
def clearsFallback (o : Obj) : Bool := o.lookup "fallbackStratumURL" == some (.sc (.str ""))

def isFallbackKey (key : String) : Bool := "fallbackStratum".toList.isPrefixOf key.toList

/-- The values that skip the checks when the fallback pool is turned off, settings.rs:278. -/
def fallbackOff (o : Obj) (kv : String × Value) : Bool :=
  clearsFallback o && isFallbackKey kv.1 && (kv.2 == .sc (.str "") || kv.2 == .sc (.int 0))

/-- The conditions under which `from_value` collects no problem, settings.rs:254. -/
def accepts (o : Obj) : Bool :=
  !o.isEmpty
  && o.all (fun kv => !aliases.contains kv.1 && knownKeys.contains kv.1
      && (fallbackOff o kv || valueOk kv.1 kv.2))
  && !(o.any (·.1 == "pools") && o.any (fun kv => (poolTarget kv.1).isSome))
  && decide ((o.filter (fun kv => fanKeys.contains kv.1)).length ≤ 1)

/-- `autofanspeed: true/false` is sent as `1`/`0`, settings.rs:311. -/
def normalizeValue (key : String) (v : Value) : Value :=
  match v with
  | .sc (.bool b) => if key == "autofanspeed" then .sc (.int (if b then 1 else 0)) else v
  | _ => v

/-- `SettingsUpdate::from_value`, settings.rs:254. -/
def fromValue (o : Obj) : Option Obj :=
  if accepts o then some (o.map fun kv => (kv.1, normalizeValue kv.1 kv.2)) else none

/-- `SettingsUpdate::fan_speed`, settings.rs:327. -/
def fanSpeed (percent : Nat) : Option Obj :=
  if percent ≤ 100 then
    some [("autofanspeed", .sc (.int 0)), ("fanspeed", .sc (.int percent))]
  else none

/-- `SettingsUpdate::pool_user`, settings.rs:320. The callers check the address first. -/
def poolUser (user : String) : Obj := [("stratumUser", .sc (.str user))]

/-! ## `patch_body` -/

/-- `Dialect::detect`, settings.rs:227. -/
def poolsArray (info : Obj) : Bool :=
  match info.lookup "pools" with
  | some (.entries _) => true
  | _ => false

def manualFanKey (info : Obj) : String :=
  if (info.lookup "manualFanSpeed").isSome then "manualFanSpeed" else "fanspeed"

/-- One key of the body that is not a `pools` override. -/
def flatEntry (info : Obj) (kv : String × Value) : Option (String × Value) :=
  if fanKeys.contains kv.1 then some (manualFanKey info, kv.2)
  else if poolsArray info && (poolTarget kv.1).isSome then none
  else some kv

def Value.toScalar : Value → Scalar
  | .sc s => s
  | _ => .nested

/-- The fields written to one pool slot. -/
def overrides (slot : PoolSlot) (u : Obj) : Fields :=
  u.filterMap fun kv => match poolTarget kv.1 with
    | some (s, f) => if s = slot then some (f, kv.2.toScalar) else none
    | none => none

def slotIndex (info : Obj) : PoolSlot → Nat
  | .primary => ((info.lookup "primaryPoolIndex").bind Value.asU64).getD 0
  | .fallback => ((info.lookup "secondaryPoolIndex").bind Value.asU64).getD 1

/-- The device's own entry for a pool slot, or an empty one when it lists none. -/
def currentEntry (info : Obj) (index : Nat) : Fields :=
  match info.lookup "pools" with
  | some (.entries es) =>
      (es.find? (fun e => (e.lookup "id").bind Scalar.asU64 == some index)).getD []
  | _ => []

/-- `Map::extend`: `new` wins, everything else in `old` stays. -/
def extend (new old : Fields) : Fields :=
  new ++ old.filter (fun kv => !new.any (·.1 == kv.1))

/-- `Map::entry(k).or_insert(v)`. -/
def orInsert (k : String) (v : Scalar) (m : Fields) : Fields :=
  if (m.lookup k).isSome then m else (k, v) :: m

/-- `pool_entry`, settings.rs:462. -/
def poolEntry (info : Obj) (index : Nat) (ov : Fields) : Fields :=
  extend ov (orInsert "stratumPassword" keepPassword
    (extend [("id", .int index)] (currentEntry info index)))

def poolPart (info u : Obj) : List Fields :=
  if poolsArray info then
    [PoolSlot.primary, PoolSlot.fallback].filterMap fun slot =>
      let ov := overrides slot u
      if ov.isEmpty then none else some (poolEntry info (slotIndex info slot) ov)
  else []

/-- `SettingsUpdate::patch_body`, settings.rs:362. -/
def patchBody (u info : Obj) : Obj :=
  u.filterMap (flatEntry info)
    ++ (if (poolPart info u).isEmpty then [] else [("pools", .entries (poolPart info u))])

/-! ## Lookup lemmas -/

theorem lookup_eq_none_of_any_false {α : Type} (k : String) (m : List (String × α))
    (h : m.any (·.1 == k) = false) : m.lookup k = none := by
  induction m with
  | nil => rfl
  | cons a t ih =>
    simp only [List.any_cons, Bool.or_eq_false_iff] at h
    have hk : (k == a.1) = false := by
      have := h.1
      simp only [beq_eq_false_iff_ne, ne_eq] at this ⊢
      exact fun e => this e.symm
    simp [List.lookup, hk, ih h.2]

theorem any_false_of_lookup_eq_none {α : Type} (k : String) (m : List (String × α))
    (h : m.lookup k = none) : m.any (·.1 == k) = false := by
  induction m with
  | nil => rfl
  | cons a t ih =>
    unfold List.lookup at h
    split at h
    · simp at h
    · rename_i hk
      simp only [beq_eq_false_iff_ne, ne_eq] at hk
      simp only [List.any_cons, ih h, Bool.or_false, beq_eq_false_iff_ne, ne_eq]
      exact fun e => hk e.symm

theorem lookup_append {α : Type} (k : String) (a b : List (String × α)) :
    (a ++ b).lookup k = (a.lookup k).or (b.lookup k) := by
  induction a with
  | nil => simp
  | cons x t ih =>
    simp only [List.cons_append, List.lookup]
    split <;> simp_all

theorem lookup_filter_other {α : Type} (k : String) (m : List (String × α))
    (p : String → Bool) (h : p k = true) :
    (m.filter (fun kv => p kv.1)).lookup k = m.lookup k := by
  induction m with
  | nil => rfl
  | cons a t ih =>
    by_cases hk : a.1 = k
    · subst hk
      simp [List.filter, h, List.lookup]
    · have hne : (k == a.1) = false := by
        simp only [beq_eq_false_iff_ne, ne_eq]
        exact fun e => hk e.symm
      cases hp : p a.1 <;> simp [List.filter, hp, List.lookup, hne, ih]

theorem extend_lookup_new {new old : Fields} {k : String} {v : Scalar}
    (h : new.lookup k = some v) : (extend new old).lookup k = some v := by
  simp [extend, lookup_append, h]

theorem extend_lookup_old {new old : Fields} {k : String}
    (h : new.lookup k = none) : (extend new old).lookup k = old.lookup k := by
  have hp : (fun s : String => !new.any (·.1 == s)) k = true := by
    simp [any_false_of_lookup_eq_none k new h]
  have := lookup_filter_other k old (fun s => !new.any (·.1 == s)) hp
  simp only [extend, lookup_append, h, Option.none_or]
  exact this

theorem lookup_mem {α : Type} {k : String} {v : α} {m : List (String × α)}
    (h : m.lookup k = some v) : (k, v) ∈ m := by
  induction m with
  | nil => simp at h
  | cons a t ih =>
    unfold List.lookup at h
    split at h
    · rename_i hk
      simp only [beq_iff_eq] at hk
      simp only [Option.some.injEq] at h
      subst hk; subst h
      exact List.mem_cons_self
    · exact List.mem_cons_of_mem _ (ih h)

/-! ## What validation guarantees -/

theorem fromValue_some {o u : Obj} (h : fromValue o = some u) :
    accepts o = true ∧ u = o.map fun kv => (kv.1, normalizeValue kv.1 kv.2) := by
  unfold fromValue at h
  split at h
  · rename_i ha
    exact ⟨ha, (Option.some.inj h).symm⟩
  · simp at h

theorem accepts_mem {o : Obj} (h : accepts o = true) {k : String} {v : Value}
    (hm : (k, v) ∈ o) :
    k ∉ aliases ∧ k ∈ knownKeys ∧ (fallbackOff o (k, v) = true ∨ valueOk k v = true) := by
  simp only [accepts, Bool.and_eq_true, List.all_eq_true] at h
  have := h.1.1.2 (k, v) hm
  simp only [Bool.not_eq_true', Bool.or_eq_true] at this
  refine ⟨?_, ?_, this.2⟩
  · intro hc
    have := this.1.1
    simp [hc] at this
  · simpa using this.1.2

/-- Only `fallbackStratum*` settings can skip the value checks. -/
theorem accepts_valueOk {o : Obj} (h : accepts o = true) {k : String} {v : Value}
    (hm : (k, v) ∈ o) (hk : isFallbackKey k = false) : valueOk k v = true := by
  rcases (accepts_mem h hm).2.2 with hf | hv
  · simp [fallbackOff, hk] at hf
  · exact hv

theorem valueOk_field {k : String} {v : Value} (h : valueOk k v = true) : fieldOk k v = true := by
  simp only [valueOk, Bool.and_eq_true] at h
  exact h.1

theorem normalizeValue_other {k : String} (v : Value) (h : k ≠ "autofanspeed") :
    normalizeValue k v = v := by
  unfold normalizeValue
  split
  · simp [h]
  · rfl

/-- Accepted updates carry only names a supported firmware reads, never an old alias. -/
theorem accepted_keys_known {o u : Obj} (h : fromValue o = some u) :
    ∀ kv ∈ u, kv.1 ∈ knownKeys ∧ kv.1 ∉ aliases := by
  obtain ⟨ha, rfl⟩ := fromValue_some h
  intro kv hm
  obtain ⟨⟨k, v⟩, hk, rfl⟩ := List.mem_map.1 hm
  have := accepts_mem ha hk
  exact ⟨this.2.1, this.1⟩

/-- An update with nothing in it is refused, so an empty PATCH is never built. -/
theorem empty_update_refused : fromValue [] = none := by decide

/-- One unknown or aliased name refuses the whole update: there is no partial write. -/
theorem unknown_key_refuses_all {o : Obj} {k : String} {v : Value} (hm : (k, v) ∈ o)
    (hk : k ∉ knownKeys ∨ k ∈ aliases) : fromValue o = none := by
  unfold fromValue
  split
  · rename_i ha
    have := accepts_mem ha hm
    rcases hk with hk | hk
    · exact absurd this.2.1 hk
    · exact absurd hk this.1
  · rfl

/-- A value outside its rule refuses the whole update, unless it belongs to a fallback pool
that is being turned off. -/
theorem bad_value_refuses_all {o : Obj} {k : String} {v : Value} (hm : (k, v) ∈ o)
    (hv : valueOk k v = false) (hf : fallbackOff o (k, v) = false) : fromValue o = none := by
  unfold fromValue
  split
  · rename_i ha
    rcases (accepts_mem ha hm).2.2 with h | h
    · simp [hf] at h
    · simp [hv] at h
  · rfl

theorem natIn_iff {lo hi : Nat} {v : Value} :
    natIn lo hi v = true ↔ ∃ n : Nat, v = .sc (.int n) ∧ lo ≤ n ∧ n ≤ hi := by
  constructor
  · intro h
    simp only [natIn, Option.any_eq_true, decide_eq_true_eq] at h
    obtain ⟨n, hn, hr⟩ := h
    match v with
    | .sc (.int i) =>
      simp only [Value.asU64, Scalar.asU64] at hn
      split at hn
      · rename_i hi
        simp only [Option.some.injEq] at hn
        exact ⟨n, by rw [← hn, Int.toNat_of_nonneg hi], hr⟩
      · simp at hn
    | .sc .null | .sc (.bool _) | .sc (.flt _) | .sc (.str _) | .sc (.obj _) | .sc .nested =>
      simp [Value.asU64, Scalar.asU64] at hn
    | .entries _ | .other => simp [Value.asU64] at hn
  · rintro ⟨n, rfl, hr⟩
    simp [natIn, Value.asU64, Scalar.asU64, hr]

/-- A checked whole-number setting is inside its range. -/
theorem fieldOk_integer {k : String} {v : Value} {lo hi : Nat} (hv : fieldOk k v = true)
    (hk : integerKeys.lookup k = some (lo, hi)) :
    ∃ n : Nat, v = .sc (.int n) ∧ lo ≤ n ∧ n ≤ hi := by
  simp only [fieldOk, Bool.and_eq_true, hk, Option.all_some] at hv
  exact natIn_iff.1 hv.1.1.1.1.1.1.2

theorem fieldOk_frequency {v : Value} (hv : fieldOk "frequency" v = true) :
    ∃ q, v.asF64 = some q ∧ 50 ≤ q ∧ q ≤ 1000 := by
  simp only [fieldOk, Bool.and_eq_true, bne_self_eq_false, Bool.false_or] at hv
  simpa [Option.any_eq_true] using hv.1.1.1.1.1.2

theorem fieldOk_gain {k : String} {v : Value} (hk : k ∈ gainKeys) (hv : fieldOk k v = true) :
    ∃ q, v.asF64 = some q ∧ 0 ≤ q := by
  have hc : gainKeys.contains k = true := by simpa using hk
  simp only [fieldOk, Bool.and_eq_true, hc, Bool.not_true, Bool.false_or] at hv
  simpa [Option.any_eq_true] using hv.1.1.1.2

/-! ## What `patch_body` guarantees -/

theorem poolPart_isEmpty_of_flat {info u : Obj} (h : poolsArray info = false) :
    poolPart info u = [] := by simp [poolPart, h]

theorem mem_patchBody {u info : Obj} {k : String} {v : Value}
    (h : (k, v) ∈ patchBody u info) :
    (∃ kv ∈ u, flatEntry info kv = some (k, v)) ∨
    (k = "pools" ∧ v = .entries (poolPart info u) ∧ poolsArray info = true) := by
  unfold patchBody at h
  rcases List.mem_append.1 h with h | h
  · exact .inl (List.mem_filterMap.1 h)
  · split at h
    · simp at h
    · rename_i hne
      simp only [List.mem_singleton, Prod.mk.injEq] at h
      refine .inr ⟨h.1, h.2, ?_⟩
      cases hp : poolsArray info
      · simp [poolPart, hp] at hne
      · rfl

/-- `patch_body` adds nothing on its own: each key sent was asked for, is the device's name
for a requested fan speed, or is the `pools` array of a device that uses one. -/
theorem patchBody_only_requested {u info : Obj} {k : String} {v : Value}
    (h : (k, v) ∈ patchBody u info) :
    (k, v) ∈ u ∨
    (k = manualFanKey info ∧ ∃ k' ∈ fanKeys, (k', v) ∈ u) ∨
    (k = "pools" ∧ poolsArray info = true) := by
  rcases mem_patchBody h with ⟨⟨k', v'⟩, hm, hf⟩ | ⟨h1, _, h3⟩
  · unfold flatEntry at hf
    split at hf
    · rename_i hfan
      simp only [Option.some.injEq, Prod.mk.injEq] at hf
      refine .inr (.inl ⟨hf.1.symm, k', by simpa using hfan, ?_⟩)
      rw [← hf.2]; exact hm
    · split at hf
      · simp at hf
      · simp only [Option.some.injEq] at hf
        exact .inl (hf ▸ hm)
  · exact .inr (.inr ⟨h1, h3⟩)

theorem manualFanKey_mem (info : Obj) : manualFanKey info ∈ fanKeys := by
  unfold manualFanKey
  split <;> decide

/-- A fan speed always goes out under the one name this device reads. -/
theorem patchBody_fan_key {u info : Obj} {k : String} {v : Value}
    (h : (k, v) ∈ patchBody u info) (hk : k ∈ fanKeys) : k = manualFanKey info := by
  rcases mem_patchBody h with ⟨⟨k', v'⟩, _, hf⟩ | ⟨h1, _, _⟩
  · unfold flatEntry at hf
    split at hf
    · simp only [Option.some.injEq, Prod.mk.injEq] at hf
      exact hf.1.symm
    · rename_i hfan
      split at hf
      · simp at hf
      · simp only [Option.some.injEq, Prod.mk.injEq] at hf
        rw [hf.1] at hfan
        exact absurd (by simpa using hk) hfan
  · subst h1; exact absurd hk (by decide)

/-- On AxeOS v2.15+ no flat pool key is ever sent (that firmware ignores them silently). -/
theorem patchBody_no_flat_pool_keys {u info : Obj} (hd : poolsArray info = true)
    {k : String} {v : Value} (h : (k, v) ∈ patchBody u info) : poolTarget k = none := by
  rcases mem_patchBody h with ⟨⟨k', v'⟩, _, hf⟩ | ⟨h1, _, _⟩
  · unfold flatEntry at hf
    split at hf
    · simp only [Option.some.injEq, Prod.mk.injEq] at hf
      rw [← hf.1]
      have := manualFanKey_mem info
      simp only [fanKeys, List.mem_cons, List.not_mem_nil, or_false] at this
      rcases this with h' | h' <;> rw [h'] <;> decide
    · split at hf
      · simp at hf
      · rename_i hnp
        simp only [Option.some.injEq, Prod.mk.injEq] at hf
        rw [← hf.1]
        simpa [hd] using hnp
  · subst h1; decide

/-! ## `pool_entry`: unrequested pool fields survive -/

/-- A pool field that is not being changed is sent back with the value the device has. -/
theorem poolEntry_preserves {info : Obj} {index : Nat} {ov : Fields} {f : String} {x : Scalar}
    (hid : f ≠ "id") (hov : ov.lookup f = none)
    (hcur : (currentEntry info index).lookup f = some x) :
    (poolEntry info index ov).lookup f = some x := by
  have h1 : (extend [("id", Scalar.int index)] (currentEntry info index)).lookup f = some x := by
    rw [extend_lookup_old]
    · exact hcur
    · have : (f == "id") = false := by simpa using hid
      simp [List.lookup, this]
  unfold poolEntry
  rw [extend_lookup_old hov]
  unfold orInsert
  split
  · exact h1
  · rename_i hnone
    by_cases hp : f = "stratumPassword"
    · subst hp; rw [h1] at hnone; simp at hnone
    · have : (f == "stratumPassword") = false := by simpa using hp
      simp only [List.lookup, this]
      exact h1

/-- A requested pool field is sent with the requested value. -/
theorem poolEntry_applies {info : Obj} {index : Nat} {ov : Fields} {f : String} {x : Scalar}
    (hov : ov.lookup f = some x) : (poolEntry info index ov).lookup f = some x :=
  extend_lookup_new hov

/-- An unreported password is sent as the firmware's keep-the-old-one marker, never blank. -/
theorem poolEntry_keeps_password {info : Obj} {index : Nat} {ov : Fields}
    (hov : ov.lookup "stratumPassword" = none)
    (hcur : (currentEntry info index).lookup "stratumPassword" = none) :
    (poolEntry info index ov).lookup "stratumPassword" = some keepPassword := by
  have h1 : (extend [("id", Scalar.int index)] (currentEntry info index)).lookup
      "stratumPassword" = none := by
    rw [extend_lookup_old]
    · exact hcur
    · simp [List.lookup]
  unfold poolEntry
  rw [extend_lookup_old hov]
  simp [orInsert, h1]

/-- The entry sent names the pool slot it is for. -/
theorem poolEntry_id {info : Obj} {index : Nat} {ov : Fields} (hov : ov.lookup "id" = none) :
    (poolEntry info index ov).lookup "id" = some (.int index) := by
  have h1 : (extend [("id", Scalar.int index)] (currentEntry info index)).lookup "id"
      = some (.int index) := extend_lookup_new (by simp [List.lookup])
  unfold poolEntry
  rw [extend_lookup_old hov]
  unfold orInsert
  split
  · exact h1
  · simp only [List.lookup, show ("id" == "stratumPassword") = false by decide]
    exact h1

/-- `overrides` never produces an `id`, so `poolEntry_id` applies to every body. -/
theorem overrides_no_id (slot : PoolSlot) (u : Obj) : (overrides slot u).lookup "id" = none := by
  apply lookup_eq_none_of_any_false
  rw [List.any_eq_false]
  intro kv hm hc
  simp only [overrides, List.mem_filterMap] at hm
  obtain ⟨⟨k, v⟩, _, h⟩ := hm
  have key : ∀ s f, poolTarget k = some (s, f) → f ∈ poolFields := by
    intro s f ht
    unfold poolTarget at ht
    split at ht
    · rename_i hc'
      simp only [Option.some.injEq, Prod.mk.injEq] at ht
      rw [← ht.2]; simpa using hc'
    · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ht
      obtain ⟨p, hp, _, rfl⟩ := ht
      exact List.mem_map.2 ⟨p, List.mem_of_find?_eq_some hp, rfl⟩
  split at h
  · rename_i s f ht
    split at h
    · simp only [Option.some.injEq] at h
      have hf := key s f ht
      rw [← h] at hc
      simp only [beq_iff_eq] at hc
      rw [hc] at hf
      exact absurd hf (by decide)
    · simp at h
  · simp at h

end Axectl.Rust
