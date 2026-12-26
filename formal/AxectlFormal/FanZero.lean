import AxectlFormal.HardwareSafety

/-!
# A fan fixed at 0 % (P2-1)

axectl still accepts manual fan control at 0 %. This module says what that does to thermal safety.
The board is a small model with free parameters; no figure for a real board is asserted.
-/

namespace Axectl.Rust

/-- **Gap.** Every way of stopping the fan is accepted: the fan command, the flat settings, a
`fans` entry, and a floor of 0 % for the automatic modes. -/
theorem fan_zero_accepted :
    fanSpeed 0 = some [("autofanspeed", .sc (.int 0)), ("fanspeed", .sc (.int 0))] ∧
    (∀ o ∈ ([
      [("autofanspeed", .sc (.int 0)), ("fanspeed", .sc (.int 0))],
      [("autofanspeed", .sc (.int 0)), ("manualFanSpeed", .sc (.int 0))],
      [("fans", .entries [[("mode", .int 0), ("manualSpeed", .int 0)]])],
      [("minFanSpeed", .sc (.int 0))]] : List Obj), (fromValue o).isSome = true) := by decide

/-- **Gap.** The same update may also ask for the highest voltage, frequency and shutdown
temperature. -/
theorem fan_zero_at_full_power_accepted :
    (fromValue [("autofanspeed", .sc (.int 0)), ("fanspeed", .sc (.int 0)),
      ("coreVoltage", .sc (.int 1300)), ("frequency", .sc (.int 1000)),
      ("overheat_temp", .sc (.int 85))]).isSome = true := by decide

/-- The fan command writes two settings and nothing else. In particular it leaves the shutdown
temperature the board has stored, whatever that is, and axectl never reads it. -/
theorem fan_command_leaves_cutoff {n : Nat} {u info : Obj} (hu : fanSpeed n = some u) :
    ∀ kv ∈ patchBody u info, kv.1 = "autofanspeed" ∨ kv.1 ∈ fanKeys := by
  unfold fanSpeed at hu
  split at hu
  · simp only [Option.some.injEq] at hu
    subst hu
    have hp : poolPart info [("autofanspeed", .sc (.int 0)), ("fanspeed", .sc (.int n))] = [] := by
      have h1 : poolTarget "autofanspeed" = none := by decide
      have h2 : poolTarget "fanspeed" = none := by decide
      simp [poolPart, overrides, h1, h2]
    rintro ⟨k, v⟩ hm
    rcases patchBody_only_requested hm with h | ⟨h, _⟩ | ⟨h, _⟩
    · simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false] at h
      rcases h with ⟨h, _⟩ | ⟨h, _⟩
      · exact .inl h
      · exact .inr (h ▸ (by decide : "fanspeed" ∈ fanKeys))
    · exact .inr (h ▸ manualFanKey_mem info)
    · simp only [patchBody, hp, List.isEmpty_nil, ite_true, List.append_nil] at hm
      obtain ⟨⟨k', v'⟩, hk, hf⟩ := List.mem_filterMap.1 hm
      simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false] at hk
      unfold flatEntry at hf
      split at hf
      · simp only [Option.some.injEq, Prod.mk.injEq] at hf
        exact .inr (hf.1 ▸ manualFanKey_mem info)
      · split at hf
        · simp at hf
        · simp only [Option.some.injEq, Prod.mk.injEq] at hf
          rcases hk with ⟨hk, _⟩ | ⟨hk, _⟩
          · exact .inl (hf.1 ▸ hk)
          · exact .inr (hf.1 ▸ hk ▸ (by decide : "fanspeed" ∈ fanKeys))
  · simp at hu

/-! ## What the board does -/

/-- One board at a fixed operating point, in whole degrees per time step. -/
structure Board where
  /-- Heating while hashing. -/
  heat : Int
  /-- Cooling at a fan percentage and a temperature. -/
  cool : Nat → Int → Int

structure Thermal where
  temp : Int
  hashing : Bool

/-- One time step. The firmware stops hashing for good at `cutoff`; `none` means that protection
is missing or not working. -/
def Board.step (b : Board) (cutoff : Option Int) (fan : Nat) (s : Thermal) : Thermal :=
  if s.hashing && !(cutoff.any fun c => decide (c ≤ s.temp)) then
    ⟨s.temp + b.heat - b.cool fan s.temp, true⟩
  else ⟨s.temp - b.cool fan s.temp, false⟩

def Board.run (b : Board) (cutoff : Option Int) (fan : Nat) : Nat → Thermal → Thermal
  | 0, s => s
  | n + 1, s => b.run cutoff fan n (b.step cutoff fan s)

/-- **P2-1 can still violate thermal safety.** If a board gains heat with the fan at 0 % at every
temperature up to `limit`, and its own shutdown is missing or set above `limit`, then it passes
`limit`, from any starting temperature. No axectl check prevents this. -/
theorem fan_zero_overheats {b : Board} {limit : Int} {cutoff : Option Int}
    (hgain : ∀ t ≤ limit, b.cool 0 t < b.heat) (hc : ∀ c, cutoff = some c → limit < c)
    (t : Int) : ∃ n, limit < (b.run cutoff 0 n ⟨t, true⟩).temp := by
  by_cases h : limit < t
  · exact ⟨0, h⟩
  · have hle : t ≤ limit := by omega
    have hg := hgain t hle
    obtain ⟨n, hn⟩ := fan_zero_overheats hgain hc (t + b.heat - b.cool 0 t)
    refine ⟨n + 1, ?_⟩
    have hs : b.step cutoff 0 ⟨t, true⟩ = ⟨t + b.heat - b.cool 0 t, true⟩ := by
      cases cutoff with
      | none => simp [Board.step]
      | some c =>
        have := hc c rfl
        have : ¬ c ≤ t := by omega
        simp [Board.step, this]
    simpa [Board.run, hs] using hn
termination_by (limit + 1 - t).toNat
decreasing_by omega

/-- With a working shutdown the board stays within one step of heating of it, at any fan speed.
So with the fan at 0 % the firmware's shutdown is the only protection left. -/
theorem working_cutoff_bounds_temperature {b : Board} {c : Int}
    (hcool : ∀ f t, 0 ≤ b.cool f t) (fan n : Nat) {s : Thermal} (hs : s.temp ≤ c + b.heat) :
    (b.run (some c) fan n s).temp ≤ c + b.heat := by
  induction n generalizing s with
  | zero => exact hs
  | succ n ih =>
    refine ih ?_
    have := hcool fan s.temp
    unfold Board.step
    split
    · rename_i h
      simp only [Option.any_some, Bool.and_eq_true, Bool.not_eq_true', decide_eq_false_iff_not] at h
      show s.temp + b.heat - b.cool fan s.temp ≤ c + b.heat
      omega
    · show s.temp - b.cool fan s.temp ≤ c + b.heat
      omega

/-- A cutoff written by axectl is at most 85 °C, so if the firmware honours it the board stays
below 85 °C plus one step of heating even with the fan stopped. -/
theorem cutoff_from_axectl_bounds_temperature {o u info : Obj} (hu : fromValue o = some u)
    {c : Int} (hk : ("overheat_temp", .sc (.int c)) ∈ patchBody u info) {b : Board}
    (hheat : 0 ≤ b.heat) (hcool : ∀ f t, 0 ≤ b.cool f t) (fan n : Nat) {t : Int} (ht : t ≤ c) :
    (b.run (some c) fan n ⟨t, true⟩).temp ≤ 85 + b.heat := by
  obtain ⟨m, hm, _, hhi⟩ := (settings_within_safe_envelope hu info _ hk).1.cutoff (by simp)
  simp only [Value.sc.injEq, Scalar.int.injEq] at hm
  have := working_cutoff_bounds_temperature (c := c) hcool fan n (s := ⟨t, true⟩)
    (show t ≤ c + b.heat by omega)
  omega

/-- The two theorems are not vacuous: a board that gains 5 degrees a step without a fan and loses
3 with it reaches 86 °C from 25 °C, and stays below 90 °C once a cutoff of 85 °C works. -/
theorem fan_zero_example :
    let b : Board := ⟨5, fun fan _ => if fan = 0 then 0 else 8⟩
    85 < (b.run none 0 13 ⟨25, true⟩).temp ∧ (b.run (some 85) 0 100 ⟨25, true⟩).temp ≤ 90 ∧
    (b.run none 100 13 ⟨25, true⟩).temp < 25 := by decide +kernel

end Axectl.Rust
