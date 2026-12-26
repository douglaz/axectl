import AxectlFormal.FleetControl

/-!
# Finding a miner by name, `DeviceCache::find_device` in `src/cache.rs`

`axectl control` (control.rs:46) and the MCP tools for one device (mcp_server.rs:159) take a name
or an address. The cache is a `HashMap` keyed by address, and its iteration order changes from run
to run. Here the cache is the list of devices in the order of one run.
-/

namespace Axectl.Rust.Names

/-- `find_device`, cache.rs:212: the address first, then the first device with that name. -/
def findDevice (order : List Device) (id : String) : Option Device :=
  match order.find? (·.ip == id) with
  | some d => some d
  | none => order.find? (·.name == id)

/-- Requests of one command for one device, as (address, request). -/
def control (order : List Device) (id : String) (act : Action) (net : String → DeviceEnv) :
    List (String × Http) :=
  match findDevice order id with
  | none => []
  | some d => (single act (net d.ip)).map (d.ip, ·)

/-- **Gap (A3).** If two miners share a name, the iteration order alone decides which one is
used. The same command can restart either. -/
theorem shared_name_hits_either_miner {a b : Device} (hn : b.name = a.name)
    (ha : a.ip ≠ a.name) (hb : b.ip ≠ a.name) (net : String → DeviceEnv) :
    [a, b].Perm [b, a] ∧
    control [a, b] a.name .restart net = [(a.ip, .restart)] ∧
    control [b, a] a.name .restart net = [(b.ip, .restart)] := by
  refine ⟨List.Perm.swap .., ?_, ?_⟩ <;>
    simp [control, findDevice, single, perDevice, ha, hb, hn]

/-- **Gap (A3).** A name that looks like an address is matched too. If the address that was typed
is not in the cache, the command goes to another miner that has this address as its name. -/
theorem address_falls_back_to_name {d : Device} {ip : String} (hn : d.name = ip) (hi : d.ip ≠ ip)
    (net : String → DeviceEnv) : control [d] ip .restart net = [(d.ip, .restart)] := by
  simp [control, findDevice, single, perDevice, hn, hi]

end Axectl.Rust.Names

namespace Axectl.Spec.Names

open Axectl.Rust Axectl.Rust.Names

/-! ## Target: refuse an ambiguous name -/

inductive Found where
  | one (d : Device)
  | ambiguous
  | notFound

def Found.ofMatches : List Device → Found
  | [] => .notFound
  | [d] => .one d
  | _ :: _ :: _ => .ambiguous

/-- An address matches by address only. Any other text matches by name, and must match one
device. `isAddr` is the test for an IP address. -/
def resolve (isAddr : String → Bool) (cache : List Device) (id : String) : Found :=
  if isAddr id then .ofMatches (cache.filter (·.ip == id))
  else .ofMatches (cache.filter (·.name == id))

def control (isAddr : String → Bool) (cache : List Device) (id : String) (act : Action)
    (net : String → DeviceEnv) : List (String × Http) :=
  match resolve isAddr cache id with
  | .one d => (single act (net d.ip)).map (d.ip, ·)
  | .ambiguous | .notFound => []

theorem ofMatches_one {l : List Device} {d : Device} (h : Found.ofMatches l = .one d) :
    l = [d] := by
  match l, h with
  | [x], h => simp only [Found.ofMatches, Found.one.injEq] at h; rw [h]

/-- The only match really is the only one. -/
theorem resolve_unique {isAddr : String → Bool} {cache : List Device} {id : String} {d : Device}
    (h : resolve isAddr cache id = .one d) :
    d ∈ cache ∧
    if isAddr id then d.ip = id ∧ ∀ e ∈ cache, e.ip = id → e = d
    else d.name = id ∧ ∀ e ∈ cache, e.name = id → e = d := by
  unfold resolve at h
  split at h
  · rename_i ha
    have hl := ofMatches_one h
    have hd : d ∈ cache.filter (·.ip == id) := by rw [hl]; simp
    obtain ⟨hm, hi⟩ := List.mem_filter.1 hd
    refine ⟨hm, ?_⟩
    simp only [ha, ite_true]
    refine ⟨by simpa using hi, fun e he hei => ?_⟩
    have : e ∈ cache.filter (·.ip == id) := List.mem_filter.2 ⟨he, by simpa using hei⟩
    rw [hl] at this
    simpa using this
  · rename_i ha
    have hl := ofMatches_one h
    have hd : d ∈ cache.filter (·.name == id) := by rw [hl]; simp
    obtain ⟨hm, hi⟩ := List.mem_filter.1 hd
    refine ⟨hm, ?_⟩
    simp only [ha, Bool.false_eq_true, ite_false]
    refine ⟨by simpa using hi, fun e he hei => ?_⟩
    have : e ∈ cache.filter (·.name == id) := List.mem_filter.2 ⟨he, by simpa using hei⟩
    rw [hl] at this
    simpa using this

/-- **A3 target.** Every request of a command goes to one cached device. If the user gave a name,
it is the only cached device with that name; if an address, it is that address. This covers
every action, so also every write and restart. -/
theorem request_needs_unique_target {isAddr : String → Bool} {cache : List Device} {id : String}
    {act : Action} {net : String → DeviceEnv} {p : String × Http}
    (h : p ∈ control isAddr cache id act net) :
    ∃ d ∈ cache, p.1 = d.ip ∧
      if isAddr id then d.ip = id else d.name = id ∧ ∀ e ∈ cache, e.name = id → e = d := by
  unfold control at h
  split at h
  · rename_i d hd
    obtain ⟨_, _, rfl⟩ := List.mem_map.1 h
    obtain ⟨hm, hu⟩ := resolve_unique hd
    refine ⟨d, hm, rfl, ?_⟩
    split
    · rename_i ha; simp only [ha, ite_true] at hu; exact hu.1
    · rename_i ha; simpa only [ha, Bool.false_eq_true, ite_false] using hu
  · simp at h
  · simp at h

/-- A name that two cached devices share sends nothing, whatever the action. -/
theorem shared_name_sends_nothing {isAddr : String → Bool} {cache : List Device} {a b : Device}
    (ha : a ∈ cache) (hb : b ∈ cache) (hab : a ≠ b) (hn : b.name = a.name)
    (hid : isAddr a.name = false) (act : Action) (net : String → DeviceEnv) :
    control isAddr cache a.name act net = [] := by
  refine List.eq_nil_iff_forall_not_mem.2 fun p hp => ?_
  obtain ⟨d, _, _, h⟩ := request_needs_unique_target hp
  simp only [hid, Bool.false_eq_true, ite_false] at h
  exact hab ((h.2 a ha rfl).trans (h.2 b hb hn).symm)

/-- An address outside the cache sends nothing, even if a miner has it as its name. -/
theorem unknown_address_sends_nothing {isAddr : String → Bool} {cache : List Device} {ip : String}
    (hip : isAddr ip = true) (h : ∀ d ∈ cache, d.ip ≠ ip) (act : Action)
    (net : String → DeviceEnv) : control isAddr cache ip act net = [] := by
  refine List.eq_nil_iff_forall_not_mem.2 fun p hp => ?_
  obtain ⟨d, hd, _, h'⟩ := request_needs_unique_target hp
  simp only [hip, ite_true] at h'
  exact h d hd h'

theorem ofMatches_perm {l l' : List Device} (h : l.Perm l') :
    Found.ofMatches l = Found.ofMatches l' := by
  have hlen := h.length_eq
  match l, l' with
  | [], [] => rfl
  | [a], [b] => rw [List.singleton_perm_singleton.1 h]
  | _ :: _ :: _, _ :: _ :: _ => rfl
  | [], _ :: _ | _ :: _, [] => simp at hlen
  | [_], _ :: _ :: _ | _ :: _ :: _, [_] => simp at hlen

/-- **A3 target.** The order in which the map is read never matters. -/
theorem order_does_not_matter {isAddr : String → Bool} {cache cache' : List Device}
    (h : cache.Perm cache') (id : String) (act : Action) (net : String → DeviceEnv) :
    control isAddr cache id act net = control isAddr cache' id act net := by
  have : resolve isAddr cache id = resolve isAddr cache' id := by
    unfold resolve
    split <;> exact ofMatches_perm (h.filter _)
  simp only [control, this]

/-- The refusal is not too strict: a name that one cached device has is found. -/
theorem unique_name_is_found {isAddr : String → Bool} {cache : List Device} {d : Device}
    (h : cache.filter (·.name == d.name) = [d]) (hid : isAddr d.name = false) :
    resolve isAddr cache d.name = .one d := by
  simp [resolve, hid, h, Found.ofMatches]

end Axectl.Spec.Names
