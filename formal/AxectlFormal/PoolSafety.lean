import AxectlFormal.HardwareSafety

/-!
# Pool and payout settings (P1-4)

What the fixed checks guarantee for the pool a miner is paid through, and the ways that are left
to end up on a blank fallback pool.
-/

namespace Axectl.Rust

/-! ## Broken pool settings are refused -/

/-- The fields without which a pool cannot work, by their name in a `pools` entry. -/
def criticalFields : List String := ["stratumURL", "stratumPort", "stratumUser"]

def criticalFallback : List String :=
  ["fallbackStratumURL", "fallbackStratumPort", "fallbackStratumUser"]

/-- Blank values fail the check, whichever of the four host and user keys they are for: nothing,
only whitespace, port 0, or the `.host` that an empty address leaves. -/
theorem blank_values_fail :
    (∀ s : String, s.toList.all isWs = true → isPoolUrl s = false ∧ isPoolUser s = false) ∧
    (∀ k ∈ ["stratumPort", "fallbackStratumPort"], fieldOk k (.sc (.int 0)) = false) ∧
    (∀ s : String, s.toList.head? = some '.' → isPoolUser s = false) := by
  refine ⟨?_, by decide, ?_⟩
  · intro s hs
    cases hl : s.toList with
    | nil => simp [isPoolUrl, isPoolUser, hl, afterScheme]
    | cons c t =>
      rw [hl] at hs
      have hc : isWs c = true := by simp only [List.all_cons, Bool.and_eq_true] at hs; exact hs.1
      simp [isPoolUrl, isPoolUser, hl, hc]
  · intro s hs
    cases hl : s.toList with
    | nil => simp [hl] at hs
    | cons c t =>
      rw [hl] at hs
      simp only [List.head?_cons, Option.some.injEq] at hs
      simp [isPoolUser, hl, hs]

/-- The check of the four host and user settings is `isPoolUrl` or `isPoolUser`. -/
theorem fieldOk_pool_text (s : String) :
    (∀ k ∈ ["stratumURL", "fallbackStratumURL"], fieldOk k (.sc (.str s)) = isPoolUrl s) ∧
    (∀ k ∈ ["stratumUser", "fallbackStratumUser"], fieldOk k (.sc (.str s)) = isPoolUser s) := by
  have url : ∀ k ∈ ["stratumURL", "fallbackStratumURL"], integerKeys.lookup k = none ∧
      (k != "frequency") = true ∧ (k != "overheat_mode") = true ∧ gainKeys.contains k = false ∧
      ["stratumURL", "fallbackStratumURL"].contains k = true ∧
      ["stratumUser", "fallbackStratumUser"].contains k = false ∧
      (k != "autofanspeed") = true := by decide
  have user : ∀ k ∈ ["stratumUser", "fallbackStratumUser"], integerKeys.lookup k = none ∧
      (k != "frequency") = true ∧ (k != "overheat_mode") = true ∧ gainKeys.contains k = false ∧
      ["stratumURL", "fallbackStratumURL"].contains k = false ∧
      ["stratumUser", "fallbackStratumUser"].contains k = true ∧
      (k != "autofanspeed") = true := by decide
  constructor
  · intro k hk
    obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := url k hk
    simp only [fieldOk, h1, h2, h3, h4, h5, h6, h7, Value.asStr, Option.isSome_some,
      Option.any_some, Option.all_none, Bool.or_true, Bool.true_or, Bool.not_true, Bool.not_false,
      Bool.false_or, Bool.and_true, Bool.true_and]
  · intro k hk
    obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := user k hk
    simp only [fieldOk, h1, h2, h3, h4, h5, h6, h7, Value.asStr, Option.isSome_some,
      Option.any_some, Option.all_none, Bool.or_true, Bool.true_or, Bool.not_true, Bool.not_false,
      Bool.false_or, Bool.and_true, Bool.true_and]

/-- The settings ask for a pool without a usable host, port or user: at the top level, in the
fallback pool while its host is not being cleared, or inside `pools[]`; or for no pools. -/
def BreaksPool (o : Obj) : Prop :=
  (∃ k ∈ criticalFields, ∃ v, (k, v) ∈ o ∧ fieldOk k v = false) ∨
  (clearsFallback o = false ∧ ∃ k ∈ criticalFallback, ∃ v, (k, v) ∈ o ∧ fieldOk k v = false) ∨
  ("pools", .entries []) ∈ o ∨
  (∃ es, ("pools", .entries es) ∈ o ∧ ∃ fs ∈ es, ∃ k ∈ criticalFields, ∃ s,
    (k, s) ∈ fs ∧ fieldOk k (.sc s) = false)

theorem breaksPool_refused {o : Obj} (h : BreaksPool o) : fromValue o = none := by
  have notOk : ∀ {k v}, fieldOk k v = false → valueOk k v = false := by
    intro k v hf; simp [valueOk, hf]
  have notOff : ∀ {k v}, isFallbackKey k = false → fallbackOff o (k, v) = false := by
    intro k v hk; simp [fallbackOff, hk]
  have entries : ∀ {es}, ("pools", .entries es) ∈ o → entriesOk "pools" (.entries es) = false →
      fromValue o = none := by
    intro es hm he
    refine bad_value_refuses_all hm ?_ (notOff (by decide))
    simp [valueOk, he]
  rcases h with ⟨k, hk, v, hm, hf⟩ | ⟨hc, k, _, v, hm, hf⟩ | hm | ⟨es, hm, fs, hfs, k, hk, s, hs, hf⟩
  · have : ∀ k ∈ criticalFields, isFallbackKey k = false := by decide
    exact bad_value_refuses_all hm (notOk hf) (notOff (this k hk))
  · exact bad_value_refuses_all hm (notOk hf) (by simp [fallbackOff, hc])
  · exact entries hm rfl
  · refine entries hm ?_
    cases he : entriesOk "pools" (.entries es) with
    | false => rfl
    | true =>
      simp only [entriesOk, Bool.and_eq_true, List.all_eq_true] at he
      have := (he.2 fs hfs).1 (k, s) hs
      have hpid : ∀ k ∈ criticalFields, (k == "pid") = false := by decide
      simp [entryFieldOk, hpid k hk, hf] at this

/-- **P1-4.** Settings that break a pool, and a payout address without a valid checksum, are
refused before any device is contacted: `axectl bulk`, the MCP bulk tools, `axectl control` and MCP
`update_settings` send no request at all, so nothing on a device changes. -/
theorem pool_and_payout_guarded (cache : List Device) (net : String → DeviceEnv) :
    (∀ o, BreaksPool o →
      (∀ r opts, bulk cache (.updateSettings o r) opts net = []) ∧
      (∀ r e, single (.updateSettings o r) e = [])) ∧
    (∀ address, payoutOk address = false →
      (∀ r opts, bulk cache (.bitcoinAddress address r) opts net = []) ∧
      (∀ r type ips all, mcpBulk cache (.bitcoinAddress address r) type ips all net = [])) := by
  constructor
  · intro o h
    have hn := breaksPool_refused h
    exact ⟨fun r opts => invalid_settings_send_nothing hn cache r opts net,
      fun r e => by simp [single, perDevice, hn]⟩
  · intro a h
    exact ⟨fun r opts => by simp [bulk, perDevice, h], fun r type ips all => by
      simp [mcpBulk, perDevice, h]⟩

/-- The inputs of the Rust unit tests: broken pools are refused, and turning the fallback pool off
or setting a complete pool is not. -/
theorem pool_examples :
    (∀ o ∈ ([
      [("stratumURL", .sc (.str ""))], [("stratumURL", .sc (.str "stratum+tcp://"))],
      [("stratumURL", .sc (.str ":3333"))], [("stratumURL", .sc (.str "pool example.com"))],
      [("stratumPort", .sc (.int 0))], [("stratumUser", .sc (.str ""))],
      [("stratumUser", .sc (.str " "))], [("stratumUser", .sc (.str ".miner"))],
      [("pools", .entries [])],
      [("pools", .entries [[("id", .int 0), ("stratumURL", .str "")]])],
      [("pools", .entries [[("id", .int 0), ("stratumPort", .int 0)]])],
      [("pools", .entries [[("id", .int 0), ("stratumUser", .str "")]])],
      [("fallbackStratumPort", .sc (.int 0))],
      [("fallbackStratumURL", .sc (.str "")), ("stratumUser", .sc (.str ""))]] : List Obj),
      fromValue o = none) ∧
    (∀ o ∈ ([
      [("fallbackStratumURL", .sc (.str ""))],
      [("fallbackStratumURL", .sc (.str "")), ("fallbackStratumPort", .sc (.int 0)),
        ("fallbackStratumUser", .sc (.str ""))],
      [("stratumURL", .sc (.str "stratum+tcp://pool.example.com:3333")),
        ("stratumPort", .sc (.int 3333))]] : List Obj), (fromValue o).isSome = true) := by
  decide +kernel

/-! ## The payout user -/

/-- The user that `update-bitcoin-address` writes is the checked address, a dot and the hostname,
and it is a usable pool user unless the hostname has whitespace in it. -/
theorem payout_user_ok {address h : String} (ha : payoutOk address = true)
    (hh : h.toList.all (!isWs ·) = true) :
    isPoolUser (address ++ "." ++ h) = true := by
  obtain ⟨hne, hall⟩ := payoutOk_plain ha
  cases hl : address.toList with
  | nil => exact absurd hl hne
  | cons c t =>
    rw [hl] at hall
    have hp : ∀ x ∈ c :: t, isWs x = false ∧ x ≠ '.' := by
      intro x hx
      have := hall x hx
      simpa [plainChar] using this
    have hc := hp c List.mem_cons_self
    have ht : t.all (!isWs ·) = true := by
      simp only [List.all_eq_true, Bool.not_eq_true']
      exact fun x hx => (hp x (List.mem_cons_of_mem _ hx)).1
    have hdot : isWs '.' = false := by decide
    simp only [isPoolUser, String.toList_append, hl, List.cons_append, List.all_cons,
      List.all_append, hc.1, ht, hh, show ".".toList = ['.'] by decide, hdot, List.all_nil]
    simp [hc.2]

/-- Every payout write carries an address that passed the checksum. -/
theorem payout_write_uses_checked_address {cache : List Device} {address : String} {r : Bool}
    {o : Opts} {net : String → DeviceEnv} {x : String × Http}
    (h : x ∈ bulk cache (.bitcoinAddress address r) o net) : payoutOk address = true := by
  cases ha : payoutOk address with
  | true => rfl
  | false => rw [((pool_and_payout_guarded cache net).2 address ha).1 r o] at h; simp at h

/-! ## A working pool stays working -/

/-- A pool can receive shares: host, port and user are all usable. -/
def Working (pool : String → Option Scalar) : Prop :=
  ∀ f ∈ criticalFields, ∃ s, pool f = some s ∧ fieldOk f (.sc s) = true

/-- Firmware without a `pools` array stores a primary pool field. -/
def setPool (pool : String → Option Scalar) (kv : String × Value) : String → Option Scalar :=
  match poolTarget kv.1 with
  | some (.primary, f) => fun g => if g = f then some kv.2.toScalar else pool g
  | _ => pool

theorem poolTarget_primary {k f : String} (h : poolTarget k = some (.primary, f)) :
    k = f ∧ isFallbackKey k = false := by
  have hno : ∀ x ∈ poolFields, isFallbackKey x = false := by decide
  unfold poolTarget at h
  split at h
  · rename_i hc
    simp only [Option.some.injEq, Prod.mk.injEq, true_and] at h
    exact ⟨h, hno k (by simpa using hc)⟩
  · simp only [Option.map_eq_some_iff, Prod.mk.injEq, reduceCtorEq, false_and, and_false,
      exists_false] at h

theorem fieldOk_toScalar {f : String} {v : Value} (hf : f ∈ criticalFields)
    (h : fieldOk f v = true) : fieldOk f (.sc v.toScalar) = true := by
  cases v with
  | sc s => exact h
  | entries _ | other =>
    exfalso
    simp only [criticalFields, List.mem_cons, List.not_mem_nil, or_false] at hf
    rcases hf with rfl | rfl | rfl
    · simp [fieldOk, Value.asStr] at h
    · obtain ⟨n, hn, _⟩ := fieldOk_integer h (show integerKeys.lookup "stratumPort"
        = some (1, 65535) by decide)
      simp at hn
    · simp [fieldOk, Value.asStr] at h

/-- What an accepted update does to a primary pool field is always usable. -/
theorem accepted_primary_ok {o u : Obj} (h : fromValue o = some u) {k f : String} {v : Value}
    (hm : (k, v) ∈ u) (ht : poolTarget k = some (.primary, f)) (hf : f ∈ criticalFields) :
    fieldOk f (.sc v.toScalar) = true := by
  obtain ⟨ha, rfl⟩ := fromValue_some h
  obtain ⟨⟨k', w⟩, hk, he⟩ := List.mem_map.1 hm
  simp only [Prod.mk.injEq] at he
  obtain ⟨rfl, rfl⟩ := he
  obtain ⟨rfl, hfb⟩ := poolTarget_primary ht
  have hne : ∀ x ∈ criticalFields, x ≠ "autofanspeed" := by decide
  rw [normalizeValue_other w (hne _ hf)]
  exact fieldOk_toScalar hf (valueOk_field (accepts_valueOk ha hk hfb))

/-- **An accepted update never breaks a working primary pool**, on firmware with flat keys. -/
theorem working_pool_survives {o u : Obj} (h : fromValue o = some u)
    {pool : String → Option Scalar} (hw : Working pool) : Working (u.foldl setPool pool) := by
  have hall : ∀ kv ∈ u, ∀ f ∈ criticalFields, poolTarget kv.1 = some (.primary, f) →
      fieldOk f (.sc kv.2.toScalar) = true := fun kv hm f hf ht => accepted_primary_ok h hm ht hf
  clear h
  induction u generalizing pool with
  | nil => exact hw
  | cons kv t ih =>
    refine ih ?_ fun x hx => hall x (List.mem_cons_of_mem _ hx)
    intro f hf
    cases hg : poolTarget kv.1 with
    | none => simpa only [setPool, hg] using hw f hf
    | some sg =>
      obtain ⟨slot, g⟩ := sg
      cases slot with
      | fallback => simpa only [setPool, hg] using hw f hf
      | primary =>
        by_cases e : f = g
        · subst e
          exact ⟨_, by simp [setPool, hg], hall kv List.mem_cons_self f hf hg⟩
        · obtain ⟨s, h1, h2⟩ := hw f hf
          exact ⟨s, by simp [setPool, hg, e, h1], h2⟩

/-- **The same on AxeOS v2.15+**: the `pools` entry sent for a working primary slot still has a
usable host, port and user. -/
theorem working_pool_entry_survives {o u info : Obj} {index : Nat} (h : fromValue o = some u)
    (hw : Working fun f => (currentEntry info index).lookup f) :
    Working fun f => (poolEntry info index (overrides .primary u)).lookup f := by
  intro f hf
  cases hl : (overrides .primary u).lookup f with
  | some s =>
    refine ⟨s, poolEntry_applies hl, ?_⟩
    have hm := lookup_mem hl
    simp only [overrides, List.mem_filterMap] at hm
    obtain ⟨⟨k, v⟩, hkv, he⟩ := hm
    split at he
    · rename_i slot g hg
      split at he
      · rename_i hs
        subst hs
        simp only [Option.some.injEq, Prod.mk.injEq] at he
        obtain ⟨rfl, rfl⟩ := he
        exact accepted_primary_ok h hkv hg hf
      · simp at he
    · simp at he
  | none =>
    obtain ⟨s, h1, h2⟩ := hw f hf
    have hid : f ≠ "id" := by rintro rfl; exact absurd hf (by decide)
    exact ⟨s, poolEntry_preserves hid hl h1, h2⟩

/-- Turning only the fallback pool off writes to the fallback slot and to no other. -/
theorem fallback_change_spares_primary {u info : Obj} (h : overrides .primary u = []) :
    ∀ e ∈ poolPart info u, e.lookup "id" = some (.int (slotIndex info .fallback)) := by
  intro e he
  unfold poolPart at he
  split at he
  · simp only [List.mem_filterMap, List.mem_cons, List.not_mem_nil, or_false] at he
    obtain ⟨slot, rfl | rfl, he⟩ := he
    · simp [h] at he
    · split at he
      · simp at he
      · simp only [Option.some.injEq] at he
        exact he ▸ poolEntry_id (overrides_no_id _ u)
  · simp at he

/-! ## What still gets through -/

/-- **Gap.** A blank fallback host may come with a switch to the fallback pool, or with a primary
index that points at the slot being cleared: neither setting is checked against it. -/
theorem switch_to_cleared_fallback_accepted :
    (fromValue [("fallbackStratumURL", .sc (.str "")),
      ("useFallbackStratum", .sc (.bool true))]).isSome = true ∧
    (fromValue [("fallbackStratumURL", .sc (.str "")),
      ("primaryPoolIndex", .sc (.int 1))]).isSome = true := by decide

/-- **Gap.** A device whose primary pool is in slot 1 and that does not report
`secondaryPoolIndex` has its primary pool cleared by turning the fallback pool off, because slot 1
is the assumed fallback. -/
theorem clearing_fallback_can_clear_primary :
    let info : Obj := [("primaryPoolIndex", .sc (.int 1)),
      ("pools", .entries [[("id", .int 1), ("stratumURL", .str "pool.example.com")]])]
    slotIndex info .primary = 1 ∧
    ((fromValue [("fallbackStratumURL", .sc (.str ""))]).map fun u =>
      (poolPart info u).map fun e => (e.lookup "id", e.lookup "stratumURL"))
      = some [(some (.int 1), some (.str ""))] := by decide

end Axectl.Rust
