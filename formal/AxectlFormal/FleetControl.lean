import AxectlFormal.Client

/-!
# Device identification, fleet targeting and dry run

`Axectl.Rust` models device detection (`models.rs`), `bulk.rs` (CLI) and the bulk tools of
`mcp_server.rs`. `Axectl.Spec` holds what axectl does not have: a dry-run mode.
-/

namespace Axectl.Rust

/-! ## Device types and filters -/

inductive DeviceType where
  | bitaxeUltra
  | bitaxeMax
  | bitaxeGamma
  | nerdqaxePlus
  | unknown
  deriving DecidableEq

/-- `Display` and the only name `DeviceType::from_str` accepts (strum), models.rs:40. -/
def DeviceType.kebab : DeviceType → String
  | .bitaxeUltra => "bitaxe-ultra"
  | .bitaxeMax => "bitaxe-max"
  | .bitaxeGamma => "bitaxe-gamma"
  | .nerdqaxePlus => "nerdqaxe-plus"
  | .unknown => "unknown"

/-- The name in JSON output (serde), models.rs:42. The MCP tool `list_devices` returns this. -/
def DeviceType.serde : DeviceType → String
  | .bitaxeUltra => "bitaxe_ultra"
  | .bitaxeMax => "bitaxe_max"
  | .bitaxeGamma => "bitaxe_gamma"
  | .nerdqaxePlus => "nerdqaxe_plus"
  | .unknown => "unknown"

/-- `as_str`, models.rs:60: the name in tables. -/
def DeviceType.label : DeviceType → String
  | .bitaxeUltra => "Bitaxe Ultra"
  | .bitaxeMax => "Bitaxe Max"
  | .bitaxeGamma => "Bitaxe Gamma"
  | .nerdqaxePlus => "NerdQaxe++"
  | .unknown => "Unknown"

/-- `cli_name`, models.rs:71. -/
def DeviceType.cliName : DeviceType → String
  | .nerdqaxePlus => "nerdqaxe"
  | t => t.kebab

/-- Every spelling of a device type that axectl prints. -/
def DeviceType.printed (t : DeviceType) : List String := [t.serde, t.label, t.cliName, t.kebab]

def allTypes : List DeviceType :=
  [.bitaxeUltra, .bitaxeMax, .bitaxeGamma, .nerdqaxePlus, .unknown]

inductive Filter where
  | all
  | anyBitaxe
  | anyNerdqaxe
  | specific (t : DeviceType)
  deriving DecidableEq

/-- `DeviceFilter::matches`, models.rs:134. -/
def Filter.matches : Filter → DeviceType → Bool
  | .all, _ => true
  | .anyBitaxe, t => t == .bitaxeUltra || t == .bitaxeMax || t == .bitaxeGamma
  | .anyNerdqaxe, t => t == .nerdqaxePlus
  | .specific t', t => t == t'

/-- `s.to_lowercase().replace(['_', ' '], "-")`. Lower-casing covers ASCII only, which is all the
known names use. -/
def filterName (s : String) : List Char :=
  s.toList.map fun c => if c = '_' ∨ c = ' ' then '-' else c.toLower

/-- `DeviceFilter::from_str`, models.rs:153. -/
def parseFilter (s : String) : Option Filter :=
  let l := filterName s
  if l = "all".toList then some .all
  else if l = "bitaxe".toList then some .anyBitaxe
  else if l = "nerdqaxe".toList ∨ l = "nerdqaxe++".toList then some .anyNerdqaxe
  else (allTypes.find? (·.kebab.toList == l)).map .specific

/-- `Display` for `DeviceFilter`, models.rs:172. -/
def Filter.display : Filter → String
  | .all => "all"
  | .anyBitaxe => "bitaxe"
  | .anyNerdqaxe => "nerdqaxe"
  | .specific t => t.kebab

/-- **P1-1.** Every device type name axectl prints parses back to a filter that selects that
type and no other. -/
theorem printed_type_roundtrips (t : DeviceType) :
    ∀ name ∈ t.printed, ∃ f, parseFilter name = some f ∧ ∀ t', f.matches t' = (t' == t) := by
  have key : ∀ t ∈ allTypes, ∀ name ∈ t.printed,
      (parseFilter name).any (fun f => allTypes.all fun t' => f.matches t' == (t' == t)) = true := by
    decide
  intro name hn
  obtain ⟨f, hf, hall⟩ := (Option.any_eq_true _ _).1 (key t (by cases t <;> decide) name hn)
  refine ⟨f, hf, fun t' => ?_⟩
  simpa using List.all_eq_true.1 hall t' (by cases t' <;> decide)

/-- A printed filter parses back to itself. -/
theorem printed_filter_roundtrips (f : Filter) : parseFilter f.display = some f := by
  cases f with
  | specific t => cases t <;> decide
  | _ => decide

/-- Misspelled, partial and combined names do not parse (the names of the Rust unit test). -/
theorem unknown_names_do_not_parse :
    ∀ name ∈ ["", "gamma", "bitaxe-gama", "bitaxe-gamma,nerdqaxe"], parseFilter name = none := by
  decide

/-! ## Identifying a device from `/api/system/info` -/

def containsSub (sub : List Char) : List Char → Bool
  | [] => sub.isEmpty
  | c :: t => sub.isPrefixOf (c :: t) || containsSub sub t

def asicHas (asic sub : String) : Bool :=
  containsSub sub.toList (asic.toList.map Char.toLower)

/-- The chip fallback in `DeviceResponse::get_device_type`, models.rs:636. -/
def chipType (asic : String) : DeviceType :=
  if asicHas asic "bm1366" then .bitaxeUltra
  else if asicHas asic "bm1368" then .bitaxeMax
  else if asicHas asic "bm1370" then .bitaxeGamma
  else .unknown

inductive Detected where
  | bitaxe
  | nerdqaxe
  | unknown
  deriving DecidableEq

/-- `detect_device_type`, models.rs:672. -/
def detect (info : Obj) : Detected :=
  if (info.lookup "deviceModel").isSome then .nerdqaxe
  else if (info.lookup "ASICModel").isSome && (info.lookup "hostname").isSome then .bitaxe
  else .unknown

/-- The type from `AxeOsClient::get_complete_device_info`, client.rs:94, used by the IP scan and
by mDNS discovery; `none` is an error. `parses` says whether serde can read the answer as that
kind of device. -/
def deviceType (parses : Detected → Obj → Bool) (info : Obj) : Option DeviceType :=
  if parses (detect info) info then
    match detect info, info.lookup "ASICModel" with
    | .nerdqaxe, _ => some .nerdqaxePlus
    | .bitaxe, some (.sc (.str asic)) => some (chipType asic)
    | _, _ => none
  else none

/-- The type mDNS discovery stores, mdns.rs:223: an answer it cannot read is `unknown`. -/
def mdnsType (parses : Detected → Obj → Bool) (info : Obj) : DeviceType :=
  (deviceType parses info).getD .unknown

/-- **P1-6.** A device that names its model is never classified by its chip. Whatever ASIC it
reports, mDNS files it as a NerdQAxe++, or as unknown when the answer cannot be read; never as a
Bitaxe. -/
theorem mdns_model_precedence (parses : Detected → Obj → Bool) {info : Obj}
    (h : (info.lookup "deviceModel").isSome = true) :
    mdnsType parses info = (if parses .nerdqaxe info then .nerdqaxePlus else .unknown) ∧
    Filter.anyBitaxe.matches (mdnsType parses info) = false := by
  have hd : detect info = .nerdqaxe := by simp [detect, h]
  have : mdnsType parses info = if parses .nerdqaxe info then .nerdqaxePlus else .unknown := by
    unfold mdnsType deviceType
    rw [hd]
    split <;> rfl
  refine ⟨this, ?_⟩
  rw [this]
  split <;> decide

/-- So a Bitaxe Gamma label means the device named no model and reported a BM1370. -/
theorem mdns_gamma_sound {parses : Detected → Obj → Bool} {info : Obj}
    (h : mdnsType parses info = .bitaxeGamma) :
    info.lookup "deviceModel" = none ∧
    ∃ asic, info.lookup "ASICModel" = some (.sc (.str asic)) ∧ asicHas asic "bm1370" = true := by
  constructor
  · cases hm : info.lookup "deviceModel" with
    | none => rfl
    | some _ =>
      have := (mdns_model_precedence parses (info := info) (by simp [hm])).2
      rw [h] at this
      exact absurd this (by decide)
  · unfold mdnsType deviceType at h
    split at h
    · split at h
      · simp at h
      · rename_i asic _ ha
        refine ⟨asic, ha, ?_⟩
        simp only [Option.getD_some, chipType] at h
        split at h
        · simp at h
        · split at h
          · simp at h
          · split at h
            · assumption
            · simp at h
      · simp at h
    · simp at h

/-- mDNS and the IP scan call the same function, so they never disagree on a device they can
both read. -/
theorem mdns_agrees_with_scan {parses : Detected → Obj → Bool} {info : Obj} {t : DeviceType}
    (h : deviceType parses info = some t) : mdnsType parses info = t := by simp [mdnsType, h]

/-- The two boards of the Rust test: both report a BM1370. -/
theorem same_chip_different_boards :
    mdnsType (fun _ _ => true) [("deviceModel", .sc (.str "NerdQAxe++")),
      ("ASICModel", .sc (.str "BM1370")), ("hostname", .sc (.str "a"))] = .nerdqaxePlus ∧
    mdnsType (fun _ _ => true) [("ASICModel", .sc (.str "BM1370")),
      ("hostname", .sc (.str "b"))] = .bitaxeGamma := by decide

/-- **Gap.** The text of `deviceModel` is never read: every board that has the field, for example
a single-chip NerdAxe, is filed as the four-chip NerdQAxe++. -/
theorem any_model_name_is_nerdqaxe (model asic : Value) :
    mdnsType (fun _ _ => true) [("deviceModel", model), ("ASICModel", asic)] = .nerdqaxePlus := by
  simp [mdnsType, deviceType, detect, List.lookup]

abbrev Serial := String

structure Device where
  name : String
  ip : String
  type : DeviceType
  online : Bool
  /-- The MAC address from the info answer, or `none` if mDNS discovery could not read that answer,
  mdns.rs:235-239. -/
  serial_number : Option Serial
  deriving DecidableEq

/-! ## CLI targeting: `filter_devices`, bulk.rs:270 -/

def pushNew (acc : List Device) (d : Device) : List Device :=
  if acc.any (·.ip == d.ip) then acc else acc ++ [d]

def filterDevices (cache : List Device) (types : List DeviceType) (ips : List String)
    (all : Bool) : List Device :=
  if all then cache.filter (·.online)
  else
    let byType := types.foldl (fun acc t =>
      (cache.filter fun d => d.online && d.type == t).foldl pushNew acc) []
    ips.foldl (fun acc ip => match cache.find? (·.ip == ip) with
      | some d => if d.online then pushNew acc d else acc
      | none => acc) byType

theorem foldl_invariant {α β : Type} {P : β → Prop} (f : β → α → β) (l : List α) (b : β)
    (hb : P b) (hs : ∀ a ∈ l, ∀ b, P b → P (f b a)) : P (l.foldl f b) := by
  induction l generalizing b with
  | nil => exact hb
  | cons a t ih =>
    exact ih _ (hs a List.mem_cons_self b hb) fun x hx => hs x (List.mem_cons_of_mem _ hx)

theorem pushNew_all {P : Device → Prop} {acc : List Device} {d : Device}
    (ha : ∀ x ∈ acc, P x) (hd : P d) : ∀ x ∈ pushNew acc d, P x := by
  intro x hx
  unfold pushNew at hx
  split at hx
  · exact ha x hx
  · rcases List.mem_append.1 hx with hx | hx
    · exact ha x hx
    · rw [List.mem_singleton.1 hx]; exact hd

/-- Every device the CLI targets is in the cache, online, and was asked for. -/
theorem cli_targets_sound {cache : List Device} {types : List DeviceType} {ips : List String}
    {all : Bool} {d : Device} (h : d ∈ filterDevices cache types ips all) :
    d ∈ cache ∧ d.online = true ∧ (all = true ∨ d.type ∈ types ∨ d.ip ∈ ips) := by
  unfold filterDevices at h
  split at h
  · rename_i ha
    obtain ⟨h1, h2⟩ := List.mem_filter.1 h
    exact ⟨h1, h2, .inl ha⟩
  · let P : Device → Prop := fun x =>
      x ∈ cache ∧ x.online = true ∧ (all = true ∨ x.type ∈ types ∨ x.ip ∈ ips)
    refine foldl_invariant (P := fun acc => ∀ x ∈ acc, P x) _ ips _ ?_ ?_ d h
    · refine foldl_invariant (P := fun acc => ∀ x ∈ acc, P x) _ types _ (by simp) ?_
      intro t ht acc hacc
      refine foldl_invariant (P := fun acc => ∀ x ∈ acc, P x) _ _ _ hacc ?_
      intro x hx acc' hacc'
      obtain ⟨h1, h2⟩ := List.mem_filter.1 hx
      simp only [Bool.and_eq_true, beq_iff_eq] at h2
      exact pushNew_all hacc' ⟨h1, h2.1, .inr (.inl (h2.2 ▸ ht))⟩
    · intro ip hip acc hacc
      show ∀ x ∈ (match cache.find? (·.ip == ip) with
        | some d => if d.online then pushNew acc d else acc
        | none => acc), P x
      split
      · rename_i x hx
        split
        · rename_i hon
          have hxip : x.ip = ip := by simpa using List.find?_some hx
          exact pushNew_all hacc
            ⟨List.mem_of_find?_eq_some hx, hon, .inr (.inr (hxip ▸ hip))⟩
        · exact hacc
      · exact hacc

/-- Overlapping `--device-type` and `--ip-address` filters never select an address twice. -/
theorem cli_targets_distinct (cache : List Device) (types : List DeviceType)
    (ips : List String) :
    (filterDevices cache types ips false).Pairwise (fun a b => a.ip ≠ b.ip) := by
  have push : ∀ acc d, acc.Pairwise (fun a b : Device => a.ip ≠ b.ip) →
      (pushNew acc d).Pairwise (fun a b => a.ip ≠ b.ip) := by
    intro acc d hacc
    unfold pushNew
    split
    · exact hacc
    · rename_i hn
      refine List.pairwise_append.2 ⟨hacc, List.pairwise_singleton _ _, ?_⟩
      intro a ha b hb
      rw [List.mem_singleton.1 hb]
      intro he
      exact hn (List.any_eq_true.2 ⟨a, ha, by simpa using he⟩)
  simp only [filterDevices, Bool.false_eq_true, ite_false]
  refine foldl_invariant _ ips _ ?_ ?_
  · refine foldl_invariant _ types _ List.Pairwise.nil ?_
    intro t _ acc hacc
    exact foldl_invariant _ _ _ hacc fun x _ acc' h => push acc' x h
  · intro ip _ acc hacc
    show List.Pairwise _ (match cache.find? (·.ip == ip) with
      | some d => if d.online then pushNew acc d else acc
      | none => acc)
    split
    · split
      · exact push _ _ hacc
      · exact hacc
    · exact hacc

/-- **Gap.** `--all` silently wins over `--ip-address` and `--device-type`. -/
theorem all_overrides_other_filters (cache : List Device) (types : List DeviceType)
    (ips : List String) : filterDevices cache types ips true = cache.filter (·.online) := rfl

/-! ## Bulk actions, bulk.rs:16 -/

inductive Action where
  | restart
  | setFan (percent : Nat) (restart : Bool)
  | updateSettings (settings : Obj) (restart : Bool)
  | wifiScan
  | firmware (url : String)
  | axeos (url : String)
  | showConfig
  | bitcoinAddress (address : String) (restart : Bool)

def Action.readOnly : Action → Bool
  | .wifiScan | .showConfig => true
  | _ => false

/-- The pool user set by `update-bitcoin-address`, bulk.rs:773. -/
def btcUpdate (address : String) (info : Obj) : Option Obj :=
  match info.lookup "hostname" with
  | some (.sc (.str h)) => some (poolUser (address ++ "." ++ h))
  | _ => none

/-- What an action sends to one device; `none` when the arguments are refused up front. -/
def perDevice : Action → Option (DeviceEnv → List Http)
  | .restart => some fun _ => [.restart]
  | .setFan n r => (fanSpeed n).map fun u => deviceWrite (fun _ => some u) r
  | .updateSettings o r => (fromValue o).map fun u => deviceWrite (fun _ => some u) r
  | .wifiScan => some fun _ => [.wifiScan]
  | .firmware url => some fun _ => [.ota url]
  | .axeos url => some fun _ => [.otaWww url]
  | .showConfig => some fun _ => [.getInfo]
  | .bitcoinAddress a r => if payoutOk a then some (deviceWrite (btcUpdate a) r) else none

structure Opts where
  types : List DeviceType
  ips : List String
  all : Bool
  force : Bool
  /-- `--format json`. -/
  json : Bool
  /-- The operator typed `y` at the prompt. -/
  answeredYes : Bool

/-- The prompt is shown only for `!force && format == Text`, bulk.rs:157. -/
def confirmed (act : Action) (o : Opts) : Bool :=
  act.readOnly || o.force || o.json || o.answeredYes

/-- Requests sent by `axectl bulk`, as (address, request) in order. -/
def bulk (cache : List Device) (act : Action) (o : Opts) (net : String → DeviceEnv) :
    List (String × Http) :=
  match perDevice act with
  | none => []
  | some f =>
    if confirmed act o then
      (filterDevices cache o.types o.ips o.all).flatMap fun d => (f (net d.ip)).map (d.ip, ·)
    else []

/-- **Unselected devices are untouched**: each request goes to an online cached device that the
flags selected. -/
theorem bulk_touches_only_selected {cache : List Device} {act : Action} {o : Opts}
    {net : String → DeviceEnv} {ip : String} {r : Http} (h : (ip, r) ∈ bulk cache act o net) :
    ∃ d ∈ cache, d.ip = ip ∧ d.online = true ∧
      (o.all = true ∨ d.type ∈ o.types ∨ d.ip ∈ o.ips) := by
  unfold bulk at h
  split at h
  · simp at h
  · split at h
    · obtain ⟨d, hd, hr⟩ := List.mem_flatMap.1 h
      obtain ⟨_, _, he⟩ := List.mem_map.1 hr
      simp only [Prod.mk.injEq] at he
      have := cli_targets_sound hd
      exact ⟨d, this.1, he.1, this.2⟩
    · simp at h

/-- An address outside the cache is never contacted, even when named explicitly. -/
theorem uncached_address_untouched {cache : List Device} {ip : String}
    (h : ∀ d ∈ cache, d.ip ≠ ip) (act : Action) (o : Opts) (net : String → DeviceEnv)
    (r : Http) : (ip, r) ∉ bulk cache act o net := by
  intro hc
  obtain ⟨d, hd, hip, _⟩ := bulk_touches_only_selected hc
  exact h d hd hip

/-- With no filter and no `--all`, nothing is sent. -/
theorem no_filter_sends_nothing (cache : List Device) (act : Action) (o : Opts)
    (net : String → DeviceEnv) (h1 : o.types = []) (h2 : o.ips = []) (h3 : o.all = false) :
    bulk cache act o net = [] := by
  unfold bulk
  split
  · rfl
  · split
    · simp [filterDevices, h1, h2, h3]
    · rfl

/-- `show-config` and `wifi-scan` never change a device. -/
theorem read_only_actions_do_not_mutate {cache : List Device} {act : Action} {o : Opts}
    {net : String → DeviceEnv} (ha : act.readOnly = true) :
    ∀ x ∈ bulk cache act o net, x.2.mutating = false := by
  intro x hx
  cases act <;> simp [Action.readOnly] at ha <;>
    simp only [bulk, perDevice] at hx <;> split at hx <;>
    simp only [List.map_cons, List.map_nil, List.mem_flatMap, List.mem_singleton,
      List.not_mem_nil] at hx <;>
    (obtain ⟨_, _, rfl⟩ := hx; rfl)

/-- Bad settings are refused for the whole fleet before any device is contacted. -/
theorem invalid_settings_send_nothing {settings : Obj} (h : fromValue settings = none)
    (cache : List Device) (r : Bool) (o : Opts) (net : String → DeviceEnv) :
    bulk cache (.updateSettings settings r) o net = [] := by simp [bulk, perDevice, h]

/-- In text mode an unconfirmed change sends nothing. -/
theorem unconfirmed_text_sends_nothing (cache : List Device) {act : Action} {o : Opts}
    (net : String → DeviceEnv) (ha : act.readOnly = false) (h1 : o.force = false)
    (h2 : o.json = false) (h3 : o.answeredYes = false) : bulk cache act o net = [] := by
  unfold bulk
  split
  · rfl
  · simp [confirmed, ha, h1, h2, h3]

/-- **Gap.** `--format json` acts as `--force`: no prompt, no refusal, same requests. -/
theorem json_skips_confirmation (cache : List Device) (act : Action) (o : Opts)
    (net : String → DeviceEnv) :
    bulk cache act { o with force := false, json := true } net
      = bulk cache act { o with force := true } net := by
  unfold bulk
  split
  · rfl
  · simp [confirmed]

/-- **Gap.** The device's type is not checked again before writing: the same requests go out
whatever type the cache holds for the address. -/
theorem cached_type_never_rechecked (d : Device) (t : DeviceType) (act : Action) (o : Opts)
    (net : String → DeviceEnv) (hall : o.all = true) :
    bulk [d] act o net = bulk [{ d with type := t }] act o net := by
  unfold bulk
  split
  · rfl
  · simp only [filterDevices, hall, ite_true, List.filter_cons, List.filter_nil]
    cases d.online <;> simp

/-! ## Bulk updates in batches -/

/-- `--parallel`, commands.rs:331: clap accepts 1 and up. Batches are made with
`slice::chunks(parallel)`, which panics on 0. -/
def parseParallel (n : Nat) : Option Nat := if 1 ≤ n then some n else none

theorem parallel_zero_refused {n p : Nat} (h : parseParallel n = some p) : p ≠ 0 := by
  unfold parseParallel at h
  split at h
  · simp only [Option.some.injEq] at h; omega
  · simp at h

/-! ## MCP bulk tools, mcp_server.rs:434, 470, 528 -/

/-- `bulk_targets`, mcp_server.rs:171: the devices to act on and the requested addresses that
matched none of them; `none` is an error result. -/
def mcpTargets (cache : List Device) (type : Option String) (ips : Option (List String))
    (all : Bool) : Option (List Device × List String) :=
  if !all && type.isNone && ips.isNone then none
  else match (match type with
      | none => some Filter.all
      | some name => parseFilter name) with
    | none => none
    | some f =>
      let byType := cache.filter fun d => f.matches d.type
      match ips with
      | none => some (byType, [])
      | some l =>
        let ds := byType.filter fun d => l.contains d.ip
        some (ds, l.filter fun ip => !ds.any (·.ip == ip))

/-- What one device answered to a command: `none` when it could not be reached, otherwise whether
the HTTP status was a success. -/
abbrev Reply := Option Bool

/-- `command_error(..).is_none()`, bulk.rs:313, and the same rule in `bulk_restart`,
mcp_server.rs:454. -/
def commandOk (r : Reply) : Bool := r == some true

/-- An HTTP error from the device is reported as a failure, not as a success. -/
theorem http_error_is_failure : commandOk (some false) = false ∧ commandOk none = false := by decide

/-- Requests sent by an MCP bulk tool, as (address, request) in order. -/
def mcpBulk (cache : List Device) (act : Action) (type : Option String)
    (ips : Option (List String)) (all : Bool) (net : String → DeviceEnv) :
    List (String × Http) :=
  match perDevice act, mcpTargets cache type ips all with
  | some f, some (ds, _) => ds.flatMap fun d => (f (net d.ip)).map (d.ip, ·)
  | _, _ => []

/-- `bulk_result`: the tool call is an error if any device failed or any address matched nothing,
mcp_server.rs:229. `ok` is the outcome for each device acted on. -/
def mcpIsError (targets : List Device × List String) (ok : Device → Bool) : Bool :=
  !targets.2.isEmpty || targets.1.any (!ok ·)

/-- **P1-1.** An unknown device type targets nothing: the call is an error and no device gets a
request, whatever else was asked for, `all` included. -/
theorem mcp_unknown_type_targets_none {name : String} (h : parseFilter name = none)
    (cache : List Device) (act : Action) (ips : Option (List String)) (all : Bool)
    (net : String → DeviceEnv) :
    mcpTargets cache (some name) ips all = none ∧
    mcpBulk cache act (some name) ips all net = [] := by
  have : mcpTargets cache (some name) ips all = none := by simp [mcpTargets, h]
  refine ⟨this, ?_⟩
  unfold mcpBulk
  rw [this]
  split
  · rename_i he; simp at he
  · rfl

/-- **P1-1.** A name copied from `list_devices`, or from any other axectl output, selects exactly
the devices of that type. -/
theorem mcp_printed_type_targets_only_that_type {t : DeviceType} {name : String}
    (h : name ∈ t.printed) (cache : List Device) (all : Bool) :
    mcpTargets cache (some name) none all = some (cache.filter fun d => d.type == t, []) := by
  obtain ⟨f, hf, hm⟩ := printed_type_roundtrips t name h
  simp [mcpTargets, hf, hm]

/-- Every device a bulk tool acts on is cached and passes each filter that was given. -/
theorem mcp_targets_sound {cache : List Device} {type : Option String}
    {ips : Option (List String)} {all : Bool} {ds : List Device} {un : List String}
    (h : mcpTargets cache type ips all = some (ds, un)) :
    (all = true ∨ type.isSome ∨ ips.isSome) ∧
    ∀ d ∈ ds, d ∈ cache ∧
      (∀ name, type = some name → ∃ f, parseFilter name = some f ∧ f.matches d.type = true) ∧
      (∀ l, ips = some l → d.ip ∈ l) := by
  unfold mcpTargets at h
  split at h
  · simp at h
  · rename_i hsel
    constructor
    · cases all <;> cases type <;> cases ips <;> simp_all
    · split at h
      · simp at h
      · rename_i f hf
        have hty : ∀ name, type = some name → parseFilter name = some f := by
          rintro name rfl; exact hf
        split at h <;> simp only [Option.some.injEq, Prod.mk.injEq] at h <;>
          obtain ⟨rfl, _⟩ := h <;> intro d hd
        · obtain ⟨h1, h2⟩ := List.mem_filter.1 hd
          exact ⟨h1, fun n hn => ⟨f, hty n hn, h2⟩, by simp⟩
        · obtain ⟨h0, h3⟩ := List.mem_filter.1 hd
          obtain ⟨h1, h2⟩ := List.mem_filter.1 h0
          refine ⟨h1, fun n hn => ⟨f, hty n hn, h2⟩, ?_⟩
          rintro l' ⟨⟩
          simpa using h3

/-- No request reaches a device outside the selection. -/
theorem mcp_touches_only_selected {cache : List Device} {act : Action} {type : Option String}
    {ips : Option (List String)} {all : Bool} {net : String → DeviceEnv} {ip : String} {r : Http}
    (h : (ip, r) ∈ mcpBulk cache act type ips all net) :
    ∃ d ∈ cache, d.ip = ip ∧
      (∀ name, type = some name → ∃ f, parseFilter name = some f ∧ f.matches d.type = true) ∧
      (∀ l, ips = some l → d.ip ∈ l) := by
  unfold mcpBulk at h
  split at h
  · rename_i ds un _ ht
    obtain ⟨d, hd, hr⟩ := List.mem_flatMap.1 h
    obtain ⟨_, _, he⟩ := List.mem_map.1 hr
    simp only [Prod.mk.injEq] at he
    have := (mcp_targets_sound ht).2 d hd
    exact ⟨d, this.1, he.1, this.2⟩
  · simp at h

/-- A requested address that matches no device is reported, and makes the call an error. -/
theorem mcp_unmatched_is_error {cache : List Device} {type : Option String} {l : List String}
    {all : Bool} {ds : List Device} {un : List String}
    (h : mcpTargets cache type (some l) all = some (ds, un)) {ip : String} (hip : ip ∈ l)
    (hn : ∀ d ∈ ds, d.ip ≠ ip) (ok : Device → Bool) :
    ip ∈ un ∧ mcpIsError (ds, un) ok = true := by
  have hmem : ip ∈ un := by
    unfold mcpTargets at h
    split at h
    · simp at h
    · split at h
      · simp at h
      · simp only [Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl⟩ := h
        refine List.mem_filter.2 ⟨hip, ?_⟩
        simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
        exact hn
  refine ⟨hmem, ?_⟩
  cases un with
  | nil => simp at hmem
  | cons _ _ => rfl

/-- A bulk tool succeeds only if every address matched and every device did what was asked. -/
theorem mcp_success_means_all {targets : List Device × List String} {ok : Device → Bool}
    (h : mcpIsError targets ok = false) : targets.2 = [] ∧ ∀ d ∈ targets.1, ok d = true := by
  simp only [mcpIsError, Bool.or_eq_false_iff, Bool.not_eq_false', List.isEmpty_iff] at h
  exact ⟨h.1, by simpa using h.2⟩

/-- The CLI targets online devices only; the MCP bulk tools do not look at the online flag. -/
theorem mcp_all_includes_offline (cache : List Device) :
    mcpTargets cache none none true = some (cache, []) := by
  simp [mcpTargets, Filter.matches]

/-- One action on one device: `axectl control` (control.rs:28) and the MCP tools for a single
device (mcp_server.rs:365, 385, 401), which never ask for a restart after a write. -/
def single (act : Action) (e : DeviceEnv) : List Http :=
  match perDevice act with
  | none => []
  | some f => f e

end Axectl.Rust

namespace Axectl.Spec

open Axectl.Rust

/-! ## Dry run

axectl has no `--dry-run`. This is the behaviour one should have: read what a real run would
read, send nothing that changes a device, and report the exact requests. -/

/-- The mutating requests an action would send to one device, if everything succeeds. -/
def planDevice (act : Action) (e : DeviceEnv) : List Http :=
  let write (mk : Obj → Option Obj) (restart : Bool) : List Http :=
    match e.before.bind fun info => (mk info).map (patchBody · info) with
    | some b => .patch b :: (if restart then [.restart] else [])
    | none => []
  match act with
  | .restart => [.restart]
  | .setFan n r => match fanSpeed n with
      | some u => write (fun _ => some u) r
      | none => []
  | .updateSettings o r => match fromValue o with
      | some u => write (fun _ => some u) r
      | none => []
  | .firmware url => [.ota url]
  | .axeos url => [.otaWww url]
  | .bitcoinAddress a r => if payoutOk a then write (Rust.btcUpdate a) r else []
  | .wifiScan | .showConfig => []

structure DryRun where
  sent : List (String × Http)
  plan : List (String × Http)

def dryRun (cache : List Device) (act : Action) (o : Opts) (net : String → DeviceEnv) :
    DryRun where
  sent := (filterDevices cache o.types o.ips o.all).map fun d => (d.ip, .getInfo)
  plan := (filterDevices cache o.types o.ips o.all).flatMap fun d =>
    (planDevice act (net d.ip)).map (d.ip, ·)

/-- **Dry run sends zero mutating requests**, for every action and every set of flags. -/
theorem dryRun_sends_no_mutation (cache : List Device) (act : Action) (o : Opts)
    (net : String → DeviceEnv) : ∀ x ∈ (dryRun cache act o net).sent, x.2.mutating = false := by
  intro x hx
  obtain ⟨_, _, rfl⟩ := List.mem_map.1 hx
  rfl

theorem deviceWrite_planned {mk : Obj → Option Obj} {restart : Bool} {e : DeviceEnv} {r : Http}
    (h : r ∈ deviceWrite mk restart e) (hm : r.mutating = true) :
    ∃ b, (e.before.bind fun info => (mk info).map (patchBody · info)) = some b ∧
      (r = .patch b ∨ (r = .restart ∧ restart = true)) := by
  cases r with
  | patch b =>
    obtain ⟨info, u, h1, h2, rfl⟩ := patch_from_current_info h
    exact ⟨_, by simp [h1, h2], .inl rfl⟩
  | restart =>
    obtain ⟨hr, info, u, _, h1, h2, _⟩ := restart_only_after_updated h
    exact ⟨_, by simp [h1, h2]; rfl, .inr ⟨rfl, hr⟩⟩
  | getInfo | wifiScan => simp [Http.mutating] at hm
  | ota _ | otaWww _ =>
    exfalso
    unfold deviceWrite at h
    simp only [List.mem_cons, reduceCtorEq, false_or] at h
    split at h
    · simp at h
    · split at h
      · simp at h
      · simp only [List.mem_append, List.mem_replicate, reduceCtorEq, and_false,
          false_or] at h
        split at h
        · simp only [List.mem_cons, reduceCtorEq, false_or] at h
          split at h
          · split at h <;> simp at h
          · simp at h
        · simp at h

/-- **The plan is complete**: every mutating request a real run sends was listed by the dry run,
with the same body and the same address. -/
theorem dryRun_plan_covers_apply {cache : List Device} {act : Action} {o : Opts}
    {net : String → DeviceEnv} {x : String × Http} (h : x ∈ bulk cache act o net)
    (hm : x.2.mutating = true) : x ∈ (dryRun cache act o net).plan := by
  unfold bulk at h
  split at h
  · simp at h
  · rename_i f hf
    split at h
    · obtain ⟨d, hd, hr⟩ := List.mem_flatMap.1 h
      obtain ⟨r, hr', rfl⟩ := List.mem_map.1 hr
      refine List.mem_flatMap.2 ⟨d, hd, List.mem_map.2 ⟨r, ?_, rfl⟩⟩
      have write : ∀ mk restart, r ∈ deviceWrite mk restart (net d.ip) →
          r ∈ (match (net d.ip).before.bind fun info => (mk info).map (patchBody · info) with
            | some b => Http.patch b :: (if restart = true then [.restart] else [])
            | none => []) := by
        intro mk restart hw
        obtain ⟨b, hb, hc⟩ := deviceWrite_planned hw hm
        rw [hb]
        rcases hc with rfl | ⟨rfl, rfl⟩ <;> simp
      cases act with
      | restart | firmware _ | axeos _ =>
        simp only [perDevice, Option.some.injEq] at hf; subst hf; exact hr'
      | wifiScan | showConfig =>
        simp only [perDevice, Option.some.injEq] at hf; subst hf
        rw [List.mem_singleton.1 hr'] at hm; simp [Http.mutating] at hm
      | bitcoinAddress a r' =>
        simp only [perDevice] at hf
        split at hf
        · rename_i ha
          simp only [Option.some.injEq] at hf; subst hf
          simp only [planDevice, ha, ite_true]
          exact write _ _ hr'
        · simp at hf
      | setFan n r' =>
        obtain ⟨u, hu, rfl⟩ := Option.map_eq_some_iff.1 hf
        simp only [planDevice, hu]
        exact write _ _ hr'
      | updateSettings s r' =>
        obtain ⟨u, hu, rfl⟩ := Option.map_eq_some_iff.1 hf
        simp only [planDevice, hu]
        exact write _ _ hr'
    · simp at h

end Axectl.Spec
