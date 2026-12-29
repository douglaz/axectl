/-!
# Reference voltage/frequency controller

**axectl has no autotune loop, no per-board limits and no thermal response.** This module is a
reference design, in `Axectl.Spec`, for the controller the project would need before it could
tune hardware by itself. The theorems about it are in `HardwareSafety` and `Autotune`.

All limits are parameters. No electrical figure for a real board is asserted here.
-/

namespace Axectl.Spec

/-- One operating point: core voltage in mV and frequency in MHz. -/
structure Point where
  mV : Nat
  mhz : Nat
  deriving DecidableEq

/-- Dynamic power is proportional to `V² f`; this is that product. -/
def Point.load (p : Point) : Nat := p.mV * p.mV * p.mhz

/-- Thresholds for one sensor: ramp only below `lo`, back off from `hi`, trip from `trip`. -/
structure Band where
  lo : Int
  hi : Int
  trip : Int
  lo_lt_hi : lo < hi
  hi_le_trip : hi ≤ trip

/-- What a telemetry field can hold. -/
inductive Sample where
  | value (v : Int)
  | nan
  | missing
  deriving DecidableEq

structure Reading where
  asicTemp : Sample
  vrTemp : Sample
  power : Sample
  current : Sample
  /-- Seconds since the device was last heard from. -/
  age : Nat

/-- Limits for one hardware revision. -/
structure Profile where
  mVMin : Nat
  mVMax : Nat
  mhzMin : Nat
  mhzMax : Nat
  /-- Largest allowed `V² f`. -/
  loadMax : Nat
  /-- Lowest manual fan percentage. -/
  fanFloor : Nat
  /-- Highest value the firmware's own thermal cutoff may be set to. -/
  cutoffMax : Nat
  asicBand : Band
  vrBand : Band
  powerBand : Band
  currentBand : Band
  /-- A sample at or below this is a dead sensor (for example `0` or `-1`). -/
  deadSensor : Int
  maxAge : Nat
  /-- Control steps to wait after any change before ramping up. -/
  cooldown : Nat
  fanStep : Nat
  mVMin_pos : 0 < mVMin
  mhzMin_pos : 0 < mhzMin
  fanFloor_le : fanFloor ≤ 100
  fanStep_pos : 0 < fanStep

/-- The voltage/frequency pairs the search may use, in increasing order. -/
structure Ladder (p : Profile) where
  top : Nat
  pt : Nat → Point
  increasing : ∀ i j, i < j → j ≤ top → (pt i).mV ≤ (pt j).mV ∧ (pt i).mhz < (pt j).mhz
  mV_ok : ∀ i, i ≤ top → p.mVMin ≤ (pt i).mV ∧ (pt i).mV ≤ p.mVMax
  mhz_ok : ∀ i, i ≤ top → p.mhzMin ≤ (pt i).mhz ∧ (pt i).mhz ≤ p.mhzMax
  load_ok : ∀ i, i ≤ top → (pt i).load ≤ p.loadMax

/-! ## Classifying telemetry -/

def Reading.samples (p : Profile) (r : Reading) : List (Band × Sample) :=
  [(p.asicBand, r.asicTemp), (p.vrBand, r.vrTemp), (p.powerBand, r.power),
   (p.currentBand, r.current)]

def atLeast (limit : Int) : Sample → Bool
  | .value v => decide (limit ≤ v)
  | _ => false

def below (limit : Int) : Sample → Bool
  | .value v => decide (v < limit)
  | _ => false

def usable (p : Profile) : Sample → Bool
  | .value v => decide (p.deadSensor < v)
  | _ => false

inductive Zone where
  | trip
  | unknown
  | hot
  | hold
  | cool
  deriving DecidableEq

/-- Danger wins over missing data, and missing data wins over everything else. -/
def classify (p : Profile) : Option Reading → Zone
  | none => .unknown
  | some r =>
    if (r.samples p).any (fun s => atLeast s.1.trip s.2) then .trip
    else if p.maxAge < r.age || !(r.samples p).all (fun s => usable p s.2) then .unknown
    else if (r.samples p).any (fun s => atLeast s.1.hi s.2) then .hot
    else if (r.samples p).all (fun s => below s.1.lo s.2) then .cool
    else .hold

/-! ## The control step -/

inductive Phase where
  | searching
  /-- Pinned to the lowest point until an operator restarts the search. -/
  | tripped
  /-- Hashing stopped. -/
  | halted
  deriving DecidableEq

structure Ctl where
  phase : Phase
  idx : Nat
  /-- Highest index still allowed. It only ever goes down. -/
  ceiling : Nat
  cooldown : Nat
  fan : Nat
  deriving DecidableEq

def tripState (p : Profile) : Ctl := ⟨.tripped, 0, 0, p.cooldown, 100⟩
def haltState : Ctl := ⟨.halted, 0, 0, 0, 100⟩
def Ctl.tick (s : Ctl) : Ctl := { s with cooldown := s.cooldown - 1 }

/-- Start at the lowest point with the fan at its floor. -/
def start (p : Profile) (l : Ladder p) : Ctl := ⟨.searching, 0, l.top, p.cooldown, p.fanFloor⟩

def step (p : Profile) (s : Ctl) (z : Zone) : Ctl :=
  match s.phase, z with
  | .halted, _ => s
  | .tripped, .trip => if s.cooldown = 0 then haltState else s.tick
  | .tripped, _ => s.tick
  | .searching, .trip => if s.idx = 0 ∧ 100 ≤ s.fan then haltState else tripState p
  | .searching, .unknown => tripState p
  | .searching, .hot =>
      if s.idx = 0 ∧ 100 ≤ s.fan then { s with ceiling := 0, cooldown := s.cooldown - 1 }
      else { s with idx := s.idx - 1, ceiling := s.idx - 1, cooldown := p.cooldown,
                    fan := min 100 (s.fan + p.fanStep) }
  | .searching, .hold => s.tick
  | .searching, .cool =>
      if s.cooldown = 0 ∧ s.idx < s.ceiling then
        { s with idx := s.idx + 1, cooldown := p.cooldown }
      else s.tick

/-- What the controller commands: a halted controller commands zero volts and zero hertz. -/
def command {p : Profile} (l : Ladder p) (s : Ctl) : Point :=
  if s.phase = .halted then ⟨0, 0⟩ else l.pt s.idx

/-- Facts that hold in every reachable state. -/
structure Inv (p : Profile) (l : Ladder p) (s : Ctl) : Prop where
  idx_le : s.idx ≤ s.ceiling
  ceiling_le : s.ceiling ≤ l.top
  fan_le : s.fan ≤ 100
  floor_le : p.fanFloor ≤ s.fan
  cooldown_le : s.cooldown ≤ p.cooldown
  parked : s.phase ≠ .searching → s.idx = 0 ∧ s.ceiling = 0 ∧ s.fan = 100

theorem inv_start (p : Profile) (l : Ladder p) : Inv p l (start p l) := by
  constructor <;> simp [start, p.fanFloor_le]

theorem inv_step {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) (z : Zone) :
    Inv p l (step p s z) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hf := p.fanFloor_le
  cases hp : s.phase <;> cases z <;> simp only [step, hp] <;>
    (try split) <;>
    constructor <;>
    simp_all [tripState, haltState, Ctl.tick] <;> omega

def run (p : Profile) (s : Ctl) (zs : List Zone) : Ctl := zs.foldl (step p) s

theorem inv_run {p : Profile} {l : Ladder p} {s : Ctl} (h : Inv p l s) (zs : List Zone) :
    Inv p l (run p s zs) := by
  induction zs generalizing s with
  | nil => exact h
  | cons z t ih => exact ih (inv_step h z)

end Axectl.Spec
