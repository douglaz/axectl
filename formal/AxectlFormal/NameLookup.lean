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

/-- `update_device` for one device found, cache.rs:152: only an entry with the same address is
replaced. -/
def updateDevice (cache : List Device) (d : Device) : List Device :=
  cache.filter (·.ip != d.ip) ++ [d]

/-- **Gap (A3).** `update_device` never looks at the serial number. So a miner that gets a new
address is listed twice under its name, also if both entries have the same serial number, and a
command for the name can go to the old address. -/
theorem moved_miner_is_listed_twice {old new : Device} (hn : new.name = old.name)
    (hip : old.ip ≠ new.ip)
    (h1 : old.ip ≠ old.name) (h2 : new.ip ≠ old.name) (net : String → DeviceEnv) :
    updateDevice [old] new = [old, new] ∧
    control (updateDevice [old] new) old.name .restart net = [(old.ip, .restart)] := by
  have : updateDevice [old] new = [old, new] := by simp [updateDevice, hip]
  exact ⟨this, by rw [this]; exact (shared_name_hits_either_miner hn h1 h2 net).2.1⟩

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

/-! ## Target: replace the old entry of a miner that moved

The refusal alone would block the name of a miner that got a new address, until its old entry is
pruned. The serial number tells that both entries are one miner. -/

/-- Both serial numbers are known and equal. An unknown one is equal to nothing. -/
def sameSerial (a b : Device) : Bool :=
  match a.serial_number, b.serial_number with
  | some s, some t => s == t
  | _, _ => false

/-- Store a device that was just found: it replaces the entries with its address or its serial. -/
def replace (cache : List Device) (d : Device) : List Device :=
  cache.filter (fun e => !(e.ip == d.ip || sameSerial e d)) ++ [d]

theorem sameSerial_iff {a b : Device} :
    sameSerial a b = true ↔ ∃ s, a.serial_number = some s ∧ b.serial_number = some s := by
  unfold sameSerial
  cases a.serial_number with
  | none => simp
  | some s =>
    cases b.serial_number with
    | none => simp
    | some t =>
      simp only [beq_iff_eq, Option.some.injEq]
      exact ⟨fun h => ⟨s, rfl, h.symm⟩, fun ⟨_, h1, h2⟩ => h1.trans h2.symm⟩

/-- **Nothing else is dropped.** An entry goes only if the new device has its address or its serial
number. -/
theorem mem_replace {cache : List Device} {d e : Device} :
    e ∈ replace cache d ↔ e = d ∨ (e ∈ cache ∧ e.ip ≠ d.ip ∧ sameSerial e d = false) := by
  simp [replace, or_comm]

/-- **A3 target.** After a miner with serial number `s` was found, its record is the only one with
that number: every entry under an older address is gone. -/
theorem moved_miner_replaces_old_entry {cache : List Device} {d : Device} {s : Serial}
    (hs : d.serial_number = some s) :
    (replace cache d).filter (·.serial_number == some s) = [d] := by
  have : (cache.filter fun e => !(e.ip == d.ip || sameSerial e d)).filter
      (·.serial_number == some s) = [] := by
    refine List.eq_nil_iff_forall_not_mem.2 fun e he => ?_
    obtain ⟨he, h2⟩ := List.mem_filter.1 he
    have h1 := (List.mem_filter.1 he).2
    simp only [Bool.not_eq_true', Bool.or_eq_false_iff] at h1
    have := sameSerial_iff.2 ⟨s, by simpa using h2, hs⟩
    rw [h1.2] at this
    simp at this
  rw [replace, List.filter_append, this]
  simp [hs]

/-- **A3 target.** So the move makes no duplicate name. If only this miner had the name before, the
name still finds it, and a command goes to the new address and nowhere else. An entry that is at the
new address already, for example one without a serial number, does no harm. -/
theorem moved_miner_keeps_its_name {isAddr : String → Bool} {cache : List Device} {d : Device}
    {s : Serial} (hs : d.serial_number = some s)
    (honly : ∀ e ∈ cache, e.name = d.name → e.serial_number = some s ∨ e.ip = d.ip)
    (hid : isAddr d.name = false) (act : Action) (net : String → DeviceEnv) :
    (replace cache d).filter (·.name == d.name) = [d] ∧
    control isAddr (replace cache d) d.name act net = (single act (net d.ip)).map (d.ip, ·) := by
  have h : (replace cache d).filter (·.name == d.name) = [d] := by
    have : (cache.filter fun e => !(e.ip == d.ip || sameSerial e d)).filter
        (·.name == d.name) = [] := by
      refine List.eq_nil_iff_forall_not_mem.2 fun e he => ?_
      obtain ⟨he, h2⟩ := List.mem_filter.1 he
      obtain ⟨hc, h1⟩ := List.mem_filter.1 he
      simp only [Bool.not_eq_true', Bool.or_eq_false_iff] at h1
      rcases honly e hc (by simpa using h2) with h | h
      · rw [sameSerial_iff.2 ⟨s, h, hs⟩] at h1
        simp at h1
      · simp [h] at h1
    rw [replace, List.filter_append, this]
    simp
  exact ⟨h, by simp [control, unique_name_is_found h hid]⟩

/-- Addresses and known serial numbers stay unique, whatever is found. -/
theorem replace_keeps_entries_distinct {cache : List Device}
    (h : cache.Pairwise fun a b => a.ip ≠ b.ip ∧ sameSerial a b = false) (d : Device) :
    (replace cache d).Pairwise fun a b => a.ip ≠ b.ip ∧ sameSerial a b = false := by
  refine List.pairwise_append.2 ⟨h.filter _, List.pairwise_singleton _ _, fun a ha b hb => ?_⟩
  rw [List.mem_singleton.1 hb]
  simpa using (List.mem_filter.1 ha).2

/-! ### Without a serial number

mDNS discovery stores `serial_number = none` when the info request fails. Then there is nothing to
compare, and the rule does what `5a4a1d5` does. -/

/-- **The limit of the target.** A device found without a serial number replaces only an entry with
its own address. -/
theorem missing_serial_replaces_by_address_only (cache : List Device) {d : Device}
    (hs : d.serial_number = none) : replace cache d = updateDevice cache d := by
  have : ∀ e, sameSerial e d = false := fun e => by
    unfold sameSerial; rw [hs]; cases e.serial_number <;> rfl
  simp [replace, updateDevice, this, bne]

/-- So the old entry of a miner that moved stays. The same holds if the old entry is the one without
a serial number. -/
theorem missing_serial_keeps_old_entry {cache : List Device} {old d : Device} (ho : old ∈ cache)
    (hip : old.ip ≠ d.ip) (hs : d.serial_number = none ∨ old.serial_number = none) :
    old ∈ replace cache d := by
  refine mem_replace.2 (.inr ⟨ho, hip, ?_⟩)
  cases h : sameSerial old d with
  | false => rfl
  | true =>
    obtain ⟨s, h1, h2⟩ := sameSerial_iff.1 h
    rcases hs with hs | hs <;> simp_all

/-- If both entries have the same name, a command for it is refused: safe, but blocked until the
info can be read or the old entry is pruned. -/
theorem missing_serial_blocks_shared_name {isAddr : String → Bool} {cache : List Device}
    {old d : Device} (ho : old ∈ cache) (hip : old.ip ≠ d.ip) (hs : d.serial_number = none)
    (hn : d.name = old.name) (hid : isAddr old.name = false) (act : Action)
    (net : String → DeviceEnv) : control isAddr (replace cache d) old.name act net = [] :=
  shared_name_sends_nothing (missing_serial_keeps_old_entry ho hip (.inl hs))
    (mem_replace.2 (.inl rfl)) (fun h => hip (congrArg _ h)) hn hid act net

/-- If the names differ, the old name still means the old address. That is the usual case: without
info the new entry has its mDNS host name, such as `miner.local.`, not the name in the info. -/
theorem missing_serial_old_name_means_old_address {isAddr : String → Bool} {old d : Device}
    (hip : old.ip ≠ d.ip) (hs : d.serial_number = none) (hn : d.name ≠ old.name)
    (hid : isAddr old.name = false) (act : Action) (net : String → DeviceEnv) :
    control isAddr (replace [old] d) old.name act net =
      (single act (net old.ip)).map (old.ip, ·) := by
  have h : (replace [old] d).filter (·.name == old.name) = [old] := by
    rw [missing_serial_replaces_by_address_only _ hs]
    simp [updateDevice, hip, hn]
  simp [control, unique_name_is_found h hid]

/-- The first discovery that reads the info at the new address removes both leftovers: the entry
without a serial number by its address, the old one by its serial number. -/
theorem later_answer_removes_old_entry {cache : List Device} {unread d : Device} {s : Serial}
    (hs : d.serial_number = some s) (hu : unread.ip = d.ip) :
    ∀ e ∈ replace (replace cache unread) d,
      e = d ∨ (e ∈ cache ∧ e.ip ≠ d.ip ∧ e.serial_number ≠ some s) := by
  intro e he
  rcases mem_replace.1 he with rfl | ⟨he, hip, hser⟩
  · exact .inl rfl
  · rcases mem_replace.1 he with rfl | ⟨he, _, _⟩
    · exact absurd hu hip
    · refine .inr ⟨he, hip, fun h => ?_⟩
      rw [sameSerial_iff.2 ⟨s, h, hs⟩] at hser
      simp at hser

/-- **Design constraint.** Comparing the two fields with `==` is wrong, because `none == none`. Each
device found without a serial number would then remove all others that have none. -/
theorem comparing_none_drops_other_miners {a b : Device} (ha : a.serial_number = none)
    (hb : b.serial_number = none) :
    [a].filter (fun e => !(e.ip == b.ip || e.serial_number == b.serial_number)) ++ [b] = [b] := by
  simp [ha, hb]

end Axectl.Spec.Names
