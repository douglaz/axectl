import AxectlFormal.HardwareSafety

/-!
# Convergence, hysteresis and fail-closed behaviour of the reference controller

axectl has no autotune, so nothing here describes current behaviour. The theorems quantify over
every telemetry sequence, or over every feedback from the hardware, not over a thermal model.
-/

namespace Axectl.Spec

/-! ## Boundedness -/

/-- Whatever the telemetry does, the controller commands either an operating point inside the
board's limits or a full stop, with the fan at or above its floor. -/
theorem autotune_stays_in_envelope {p : Profile} (l : Ladder p) (zs : List Zone) :
    let s := run p (start p l) zs
    (s.phase = .halted ∧ command l s = ⟨0, 0⟩ ∨
      (p.mVMin ≤ (command l s).mV ∧ (command l s).mV ≤ p.mVMax ∧
       p.mhzMin ≤ (command l s).mhz ∧ (command l s).mhz ≤ p.mhzMax ∧
       (command l s).load ≤ p.loadMax)) ∧
    p.fanFloor ≤ s.fan ∧ s.fan ≤ 100 := by
  intro s
  have h : Inv p l s := inv_run (inv_start p l) zs
  have htop : s.idx ≤ l.top := Nat.le_trans h.idx_le h.ceiling_le
  refine ⟨?_, h.floor_le, h.fan_le⟩
  by_cases hp : s.phase = .halted
  · exact .inl ⟨hp, by simp [command, hp]⟩
  · right
    simp only [command, hp, ite_false]
    exact ⟨(l.mV_ok _ htop).1, (l.mV_ok _ htop).2, (l.mhz_ok _ htop).1, (l.mhz_ok _ htop).2,
      l.load_ok _ htop⟩

/-! ## Termination -/

def Phase.rank : Phase → Nat
  | .searching => 2
  | .tripped => 1
  | .halted => 0

/-- What is left to spend: climbs still allowed, fan headroom and phase. -/
def budget (s : Ctl) : Nat := (2 * s.ceiling - s.idx) + (100 - s.fan) + s.phase.rank

/-- The operating point, fan or phase changed. -/
def moved (s s' : Ctl) : Bool := s'.idx != s.idx || s'.fan != s.fan || s'.phase != s.phase

theorem budget_step {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) (z : Zone) :
    budget (step p s z) + (if moved s (step p s z) then 1 else 0) ≤ budget s := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hstep := p.fanStep_pos
  cases hp : s.phase <;> cases z <;> simp only [step, hp] <;> (try split) <;>
    simp_all [budget, moved, Phase.rank, tripState, haltState, Ctl.tick] <;>
    (try split) <;> omega

/-- How often the operating point, fan or phase changes over a run. -/
def moves (p : Profile) (s : Ctl) : List Zone → Nat
  | [] => 0
  | z :: t => (if moved s (step p s z) then 1 else 0) + moves p (step p s z) t

theorem moves_le_budget {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (zs : List Zone) : moves p s zs ≤ budget s := by
  induction zs generalizing s with
  | nil => simp [moves]
  | cons z t ih =>
    have h1 := budget_step h z
    have h2 := ih (inv_step h z)
    simp only [moves]
    omega

/-- **Finitely many changes, for every telemetry sequence**, including hostile ones: at most
two per rung, one per fan percent, and two phase changes. -/
theorem autotune_moves_bounded {p : Profile} (l : Ladder p) (zs : List Zone) :
    moves p (start p l) zs ≤ 2 * l.top + (100 - p.fanFloor) + 2 := by
  have := moves_le_budget (inv_start p l) zs
  simpa [budget, start, Phase.rank] using this

/-- `budget` weighted so that waiting out a cooldown also counts as progress. -/
def potential (p : Profile) (s : Ctl) : Nat := (p.cooldown + 1) * budget s + s.cooldown

theorem potential_step {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) (z : Zone) :
    step p s z = s ∨ potential p (step p s z) < potential p s := by
  have hb := budget_step h z
  have hcd := (inv_step h z).cooldown_le
  by_cases hlt : budget (step p s z) < budget s
  · right
    have := Nat.mul_le_mul_left (p.cooldown + 1) (Nat.succ_le_of_lt hlt)
    rw [Nat.mul_succ] at this
    unfold potential
    omega
  · have heq : budget (step p s z) = budget s := by split at hb <;> omega
    have hnm : moved s (step p s z) = false := by
      cases hm : moved s (step p s z)
      · rfl
      · simp only [hm, ite_true] at hb; omega
    unfold potential
    rw [heq]
    obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
    have hstep := p.fanStep_pos
    obtain ⟨phase, idx, ceiling, cooldown, fan⟩ := s
    cases phase <;> cases z <;> simp only [step] at * <;> (try split) <;>
      simp_all [budget, moved, Phase.rank, tripState, haltState, Ctl.tick] <;> omega

/-- The controller against a plant: `plant s` is the zone the hardware shows in state `s`. -/
def closedLoop (p : Profile) (plant : Ctl → Zone) (s : Ctl) : Nat → Ctl
  | 0 => s
  | n + 1 => step p (closedLoop p plant s n) (plant (closedLoop p plant s n))

theorem inv_closedLoop {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (plant : Ctl → Zone) (n : Nat) : Inv p l (closedLoop p plant s n) := by
  induction n with
  | zero => exact h
  | succ n ih => exact inv_step ih _

theorem closedLoop_fixed {p : Profile} {plant : Ctl → Zone} {s : Ctl} {n : Nat}
    (h : closedLoop p plant s (n + 1) = closedLoop p plant s n) :
    ∀ m, n ≤ m → closedLoop p plant s m = closedLoop p plant s n := by
  intro m hm
  induction m with
  | zero => rw [Nat.le_zero.1 hm]
  | succ m ih =>
    rcases Nat.lt_or_eq_of_le hm with hlt | rfl
    · have := ih (Nat.le_of_lt_succ hlt)
      show step p (closedLoop p plant s m) (plant (closedLoop p plant s m)) = _
      rw [this]; exact h
    · rfl

theorem settles_from {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (plant : Ctl → Zone) (b n : Nat) (hb : potential p (closedLoop p plant s n) ≤ b) :
    ∃ k ≤ n + b, closedLoop p plant s (k + 1) = closedLoop p plant s k := by
  induction b generalizing n with
  | zero =>
    refine ⟨n, by omega, ?_⟩
    rcases potential_step (inv_closedLoop h plant n) (plant (closedLoop p plant s n)) with e | e
    · exact e
    · omega
  | succ b ih =>
    rcases potential_step (inv_closedLoop h plant n) (plant (closedLoop p plant s n)) with e | e
    · exact ⟨n, by omega, e⟩
    · obtain ⟨k, hk, hk'⟩ := ih (n + 1) (by
        show potential p (step p _ _) ≤ b
        omega)
      exact ⟨k, by omega, hk'⟩

/-- **Guaranteed termination.** Against any plant the search reaches a state it never leaves,
within an explicit number of control steps. -/
theorem autotune_terminates {p : Profile} (l : Ladder p) (plant : Ctl → Zone) :
    ∃ n ≤ (p.cooldown + 1) * (2 * l.top + (100 - p.fanFloor) + 2) + p.cooldown,
      ∀ m, n ≤ m → closedLoop p plant (start p l) m = closedLoop p plant (start p l) n := by
  obtain ⟨k, hk, hfix⟩ := settles_from (inv_start p l) plant _ 0 (Nat.le_refl _)
  refine ⟨k, ?_, closedLoop_fixed hfix⟩
  simpa [closedLoop, potential, budget, start, Phase.rank] using hk

/-- The search is not trivially safe by never moving: with cool telemetry the example reaches
the top rung, and a hot reading then brings it down one. -/
theorem search_climbs_and_backs_off :
    (run exampleProfile (start exampleProfile exampleLadder) (List.replicate 12 .cool)).idx = 2 ∧
    (run exampleProfile (start exampleProfile exampleLadder)
      (List.replicate 12 .cool ++ [.hot])).idx = 1 := by decide

/-! ## No oscillation -/

/-- Inside the deadband nothing moves. -/
theorem deadband_holds {p : Profile} (s : Ctl) :
    moved s (step p s .hold) = false ∧ (step p s .hold).ceiling = s.ceiling := by
  cases hp : s.phase <;> simp [step, hp, moved, Ctl.tick]

theorem samples_same_bands {p : Profile} (r r' : Reading) (i : Nat) {b b' : Band}
    {x x' : Sample} (h : (r.samples p)[i]? = some (b, x)) (h' : (r'.samples p)[i]? = some (b', x')) :
    b = b' := by
  match i with
  | 0 | 1 | 2 | 3 =>
    simp only [Reading.samples, List.getElem?_cons_zero, List.getElem?_cons_succ,
      Option.some.injEq, Prod.mk.injEq] at h h'
    exact h.1.symm.trans h'.1
  | n + 4 => simp [Reading.samples] at h

/-- To go from "ramp up" to "back off", some sensor has to cross its whole deadband. -/
theorem flip_crosses_deadband {p : Profile} {r r' : Reading}
    (hc : classify p (some r) = .cool) (hh : classify p (some r') = .hot) :
    ∃ (b : Band) (x x' : Int), (b, Sample.value x) ∈ r.samples p ∧
      (b, Sample.value x') ∈ r'.samples p ∧ b.hi - b.lo < x' - x := by
  have hcool : (r.samples p).all (fun s => below s.1.lo s.2) = true := by
    unfold classify at hc
    dsimp only at hc
    repeat' split at hc
    all_goals first | assumption | cases hc
  have hhot : (r'.samples p).any (fun s => atLeast s.1.hi s.2) = true := by
    unfold classify at hh
    dsimp only at hh
    repeat' split at hh
    all_goals first | assumption | cases hh
  obtain ⟨⟨b, y'⟩, hm', hy'⟩ := List.any_eq_true.1 hhot
  obtain ⟨i, hi, hget⟩ := List.getElem_of_mem hm'
  have hlen : (r.samples p).length = (r'.samples p).length := rfl
  have hi' : i < (r.samples p).length := hlen ▸ hi
  have hbelow := List.all_eq_true.1 hcool _ (List.getElem_mem hi')
  have hg : (r.samples p)[i]? = some ((r.samples p)[i]'hi') := List.getElem?_eq_getElem hi'
  have hg' : (r'.samples p)[i]? = some (b, y') := by rw [List.getElem?_eq_getElem hi, hget]
  have hband := samples_same_bands (b := ((r.samples p)[i]'hi').1)
    (x := ((r.samples p)[i]'hi').2) r r' i hg hg'
  cases hx : ((r.samples p)[i]'hi').2 with
  | value x =>
    cases y' with
    | value x' =>
      refine ⟨b, x, x', ?_, hm', ?_⟩
      · rw [← hband, ← hx]; exact List.getElem_mem hi'
      · simp only [below, hx, hband, decide_eq_true_eq] at hbelow
        simp only [atLeast, decide_eq_true_eq] at hy'
        omega
    | nan | missing => simp [atLeast] at hy'
  | nan | missing => simp [below, hx] at hbelow

theorem ceiling_step_le {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) (z : Zone) :
    (step p s z).ceiling ≤ s.ceiling := by
  obtain ⟨h1, _, _, _, _, h6⟩ := h
  cases hp : s.phase <;> cases z <;> simp only [step, hp] <;> (try split) <;>
    simp_all [tripState, haltState, Ctl.tick] <;> omega

theorem ceiling_run_le {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (zs : List Zone) : (run p s zs).ceiling ≤ s.ceiling := by
  induction zs generalizing s with
  | nil => exact Nat.le_refl _
  | cons z t ih => exact Nat.le_trans (ih (inv_step h z)) (ceiling_step_le h z)

/-- **No oscillation.** A rung that ran hot is never tried again, under any later telemetry. -/
theorem hot_rung_never_revisited {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (hs : s.phase = .searching) (hi : 0 < s.idx) (zs : List Zone) :
    (run p (step p s .hot) zs).idx < s.idx := by
  have h' := inv_step h .hot
  have h1 := (inv_run h' zs).idx_le
  have h2 := ceiling_run_le h' zs
  have h3 : (step p s .hot).ceiling = s.idx - 1 := by
    have : ¬ (s.idx = 0 ∧ 100 ≤ s.fan) := fun hc => by omega
    simp [step, hs, this]
  omega

/-- After any change of rung the controller waits a full cooldown before ramping up. -/
theorem cooldown_blocks_ramp {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    (zs : List Zone) (hz : zs.length ≤ s.cooldown) : (run p s zs).idx ≤ s.idx := by
  induction zs generalizing s with
  | nil => exact Nat.le_refl _
  | cons z t ih =>
    simp only [List.length_cons] at hz
    have hs : (step p s z).idx ≤ s.idx ∧
        (t.length ≤ (step p s z).cooldown ∨ (step p s z).ceiling = 0) := by
      have hcd := h.cooldown_le
      cases hp : s.phase <;> cases z <;> simp only [step, hp] <;> (try split) <;>
        simp_all [tripState, haltState, Ctl.tick] <;> omega
    rcases hs.2 with hc | hc
    · exact Nat.le_trans (ih (inv_step h z) hc) hs.1
    · have := (inv_run (inv_step h z) t).idx_le
      have := ceiling_run_le (inv_step h z) t
      show (run p (step p s z) t).idx ≤ s.idx
      omega

/-! ## Fail closed on bad telemetry -/

/-- A failed poll is unknown, never cool. -/
theorem no_reading_is_unknown (p : Profile) : classify p none = .unknown := rfl

/-- A missing, NaN or dead sensor is never read as cool, hold or hot. -/
theorem bad_sensor_fails_closed {p : Profile} {r : Reading} {b : Band} {x : Sample}
    (hs : (b, x) ∈ r.samples p) (hx : usable p x = false) :
    classify p (some r) = .unknown ∨ classify p (some r) = .trip := by
  have : (r.samples p).all (fun s => usable p s.2) = false :=
    List.all_eq_false.2 ⟨_, hs, by simp [hx]⟩
  simp only [classify, this]
  split <;> simp

/-- A stale reading is never read as cool, hold or hot. -/
theorem stale_reading_fails_closed {p : Profile} {r : Reading} (h : p.maxAge < r.age) :
    classify p (some r) = .unknown ∨ classify p (some r) = .trip := by
  simp only [classify, h, decide_true, Bool.true_or]
  split <;> simp

/-- **Safe fallback.** One step without usable telemetry drops to the lowest rung with the fan
at full speed. -/
theorem telemetry_loss_falls_back {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) :
    (step p s .unknown).idx = 0 ∧ (step p s .unknown).fan = 100 := by
  have := h.parked
  cases hp : s.phase <;> simp_all [step, tripState, Ctl.tick]

/-- The fallback is latched: no later telemetry restarts the ramp without an operator. -/
theorem telemetry_loss_never_ramps_again {p : Profile} {l : Ladder p} {s : Ctl}
    (h : Inv p l s) (zs : List Zone) : (run p (step p s .unknown) zs).idx = 0 := by
  have h' := inv_step h .unknown
  have h1 := (inv_run h' zs).idx_le
  have h2 := ceiling_run_le h' zs
  have h3 : (step p s .unknown).ceiling = 0 := by
    have := h.parked
    cases hp : s.phase <;> simp_all [step, tripState, Ctl.tick]
  omega

/-- **Never a blind ramp-up.** Climbing a rung needs a reading that is present and recent, with
all four sensors alive and below their ramp threshold. -/
theorem ramp_needs_good_telemetry {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s)
    {t : Option Reading} (hup : s.idx < (step p s (classify p t)).idx) :
    ∃ r, t = some r ∧ r.age ≤ p.maxAge ∧
      ∀ x ∈ r.samples p, usable p x.2 = true ∧ below x.1.lo x.2 = true := by
  have hcool : classify p t = .cool := by
    have hpk := h.parked
    generalize classify p t = z at hup
    cases hp : s.phase <;> cases z <;> simp only [step, hp] at hup <;> (try split at hup) <;>
      simp_all [tripState, haltState, Ctl.tick] <;> omega
  cases t with
  | none => simp [classify] at hcool
  | some r =>
    simp only [classify] at hcool
    split at hcool
    · simp at hcool
    · split at hcool
      · simp at hcool
      · rename_i hfresh
        split at hcool
        · simp at hcool
        · split at hcool
          · rename_i hbelow
            simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.not_eq_true', not_or,
              Bool.not_eq_false, Nat.not_lt] at hfresh
            exact ⟨r, rfl, hfresh.1, fun x hx =>
              ⟨List.all_eq_true.1 hfresh.2 x hx, List.all_eq_true.1 hbelow x hx⟩⟩
          · simp at hcool

end Axectl.Spec
