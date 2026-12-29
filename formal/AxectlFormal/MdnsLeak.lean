import AxectlFormal.Monitor

/-!
# File descriptors of mDNS discovery, `src/discovery/mdns.rs`

`scan_mdns_services` creates a `ServiceDaemon` for every discovery (mdns.rs:78) and never calls
`shutdown()`. In the locked version, mdns-sd 0.17.2, dropping the handle does not end the daemon:
there is no `Drop`, and the daemon thread ignores a closed channel (`service_daemon.rs:1197`). It
keeps its sockets until the process ends.
-/

namespace Axectl.Rust.Mdns

open Axectl.Rust.Monitor

/-- File descriptors a new daemon keeps when `free` are left, from `new_with_port` and
`Zeroconf::new`: one signal socket and one poller, or it does not start; then two for each IP
version (a socket and its clone), skipped without an error if they do not fit. `versions` is 2
with IPv4 and IPv6. -/
def grab (versions free : Nat) : Nat :=
  if free < 2 then 0 else 2 + 2 * min versions ((free - 2) / 2)

theorem grab_le (versions free : Nat) : grab versions free ≤ free := by
  unfold grab; split <;> omega

/-- Descriptors left after `n` discoveries. -/
def freeAfter (versions : Nat) : Nat → Nat → Nat
  | 0, free => free
  | n + 1, free => freeAfter versions n (free - grab versions free)

/-- **Gap (A2).** Every discovery leaks, so after enough of them at most one descriptor is
left, whatever the limit was. -/
theorem leak_exhausts_descriptors (versions : Nat) {n free : Nat} (h : free ≤ 2 * n + 1) :
    freeAfter versions n free ≤ 1 := by
  induction n generalizing free with
  | zero => simpa [freeAfter] using h
  | succ n ih =>
    refine ih ?_
    unfold grab
    split <;> omega

/-- With IPv4 and IPv6 each discovery costs six. -/
theorem leak_is_six_each {n free : Nat} (h : 6 * n ≤ free) : freeAfter 2 n free = free - 6 * n := by
  induction n generalizing free with
  | zero => simp [freeAfter]
  | succ n ih =>
    have hg : grab 2 free = 6 := by unfold grab; split <;> omega
    rw [freeAfter, hg, ih (by omega)]
    omega

/-- With a limit of 1024, of which 20 are in use, and one discovery a minute (the default of
`--discover-interval`), 167 discoveries fit and the next one takes the rest: a little under three
hours. Both numbers are assumptions; nothing was measured. -/
theorem default_monitor_lasts_three_hours :
    freeAfter 2 167 (1024 - 20) = 2 ∧ freeAfter 2 168 (1024 - 20) = 0 := by
  have h : freeAfter 2 167 (1024 - 20) = 2 := leak_is_six_each (by decide)
  have next : ∀ n free, freeAfter 2 (n + 1) free = freeAfter 2 1 (freeAfter 2 n free) := by
    intro n
    induction n with
    | zero => intro free; rfl
    | succ n ih => intro free; rw [freeAfter, ih, ← freeAfter]
  exact ⟨h, by rw [next 167, h]; decide⟩

/-- A poll of one device needs two connections at once, client.rs:455. Without them it fails. -/
def pollWith (free : Nat) (r : Poll) : Poll := fun ip => if free < 2 then none else r ip

/-- **Gap (A2).** After enough discoveries `monitor --discover` raises no temperature alert, for
any fleet, any temperatures and any threshold. The devices are shown as offline. -/
theorem leak_silences_all_alerts (versions : Nat) {n free : Nat} (h : free ≤ 2 * n + 1)
    (flt : TypeFilter) (s : List Dev) (r : Poll) (threshold : Int) :
    alerts flt s (pollWith (freeAfter versions n free) r) threshold = [] := by
  have hf := leak_exhausts_descriptors versions h
  refine List.filterMap_eq_nil_iff.2 fun d _ => ?_
  simp [pollWith, show freeAfter versions n free < 2 by omega]

end Axectl.Rust.Mdns

namespace Axectl.Spec.Mdns

/-! ## Target: every daemon is shut down

`shutdown()` only asks the daemon thread to stop. The descriptors are closed when the thread
ends, a little later. So a daemon is running, then closing, then gone. -/

/-- How a discovery can end. -/
inductive End where
  | done
  /-- `?` after `browse` fails, mdns.rs:84. -/
  | browseError
  /-- The future is dropped, for example by a timeout or at shutdown. -/
  | cancelled
  | panicked
  deriving DecidableEq

structure State where
  running : Nat
  closing : Nat
  leaked : Nat

inductive Event where
  | start
  | finish (how : End)
  /-- A daemon thread that was asked to stop has closed its sockets. -/
  | closed

/-- Where the code calls `shutdown()`. -/
inductive Cleanup where
  /-- Nowhere, as in `5a4a1d5`. -/
  | never
  /-- As the last statement of the function. -/
  | atEnd
  /-- In the `Drop` of a guard that owns the daemon. -/
  | guard

def Cleanup.runs : Cleanup → End → Bool
  | .never, _ => false
  | .atEnd, how => how == .done
  | .guard, _ => true

/-- At most `cap` daemons may exist. `countClosing` says whether a daemon that is still closing
counts. A start over the limit waits, so nothing happens. -/
structure Design where
  cleanup : Cleanup
  cap : Nat
  countClosing : Bool

def step (d : Design) (s : State) : Event → State
  | .start => if s.running + (if d.countClosing then s.closing else 0) < d.cap
      then { s with running := s.running + 1 } else s
  | .finish how => if s.running = 0 then s
      else if d.cleanup.runs how then
        { s with running := s.running - 1, closing := s.closing + 1 }
      else { s with running := s.running - 1, leaked := s.leaked + 1 }
  | .closed => { s with closing := s.closing - 1 }

/-- Descriptors in use, with `cost` for each daemon. -/
def State.fds (cost : Nat) (s : State) : Nat := cost * (s.running + s.closing + s.leaked)

def idle : State := ⟨0, 0, 0⟩

/-- The design for the next Rust version. -/
def target (cap : Nat) : Design := ⟨.guard, cap, true⟩

/-- **A2 target.** With a guard, and a limit that counts closing daemons, the number of
descriptors stays bounded for every sequence of events: any number of discoveries, ending in any
way, and daemon threads that end as late as they like. -/
theorem guard_bounds_descriptors (cost cap : Nat) (events : List Event) :
    (events.foldl (step (target cap)) idle).fds cost ≤ cost * cap := by
  have inv : ∀ (es : List Event) (s : State), s.leaked = 0 → s.running + s.closing ≤ cap →
      (es.foldl (step (target cap)) s).leaked = 0 ∧
      (es.foldl (step (target cap)) s).running +
        (es.foldl (step (target cap)) s).closing ≤ cap := by
    intro es
    induction es with
    | nil => exact fun s h1 h2 => ⟨h1, h2⟩
    | cons e t ih =>
      intro s h1 h2
      refine ih (step (target cap) s e) ?_ ?_
      · cases e <;> simp only [step, target, Cleanup.runs, ite_true] <;>
          first | exact h1 | (split <;> exact h1)
      · cases e with
        | start =>
          simp only [step, target, ite_true]
          split
          · show s.running + 1 + s.closing ≤ cap; omega
          · exact h2
        | finish how =>
          simp only [step, target, Cleanup.runs, ite_true]
          split
          · exact h2
          · show s.running - 1 + (s.closing + 1) ≤ cap; omega
        | closed => simp only [step]; omega
  obtain ⟨h1, h2⟩ := inv events idle rfl (Nat.zero_le _)
  exact Nat.mul_le_mul_left _ (by omega)

/-- When every daemon has closed, everything is given back. -/
theorem guard_leaks_nothing (cap : Nat) (events : List Event) :
    (events.foldl (step (target cap)) idle).leaked = 0 := by
  have : ∀ (es : List Event) (s : State), s.leaked = 0 →
      (es.foldl (step (target cap)) s).leaked = 0 := by
    intro es
    induction es with
    | nil => exact fun s h => h
    | cons e t ih =>
      intro s h
      refine ih _ ?_
      cases e <;> simp only [step, target, Cleanup.runs, ite_true] <;>
        first | exact h | (split <;> exact h)
  exact this events idle rfl

/-- The code as it is, in this model: `n` discoveries leak `n` daemons, even when all go well. -/
theorem no_shutdown_leaks_every_daemon (countClosing : Bool) (n : Nat) :
    ((List.replicate n [Event.start, .finish .done]).flatten.foldl
      (step ⟨.never, 1, countClosing⟩) idle).leaked = n := by
  have : ∀ n k, ((List.replicate n [Event.start, .finish .done]).flatten.foldl
      (step ⟨.never, 1, countClosing⟩) ⟨0, 0, k⟩) = ⟨0, 0, k + n⟩ := by
    intro n
    induction n with
    | zero => intro k; rfl
    | succ n ih =>
      intro k
      rw [List.replicate_succ, List.flatten_cons, List.foldl_append]
      have : [Event.start, .finish .done].foldl (step ⟨.never, 1, countClosing⟩) ⟨0, 0, k⟩ =
          ⟨0, 0, k + 1⟩ := by cases countClosing <;> simp [step, Cleanup.runs]
      rw [this, ih]
      simp only [State.mk.injEq, true_and]
      omega
  simp [idle, this]

/-- **Design constraint.** A `shutdown()` at the end of the function is not enough. Every
discovery that leaves early, here through a browse error, still leaks. -/
theorem shutdown_at_end_still_leaks (countClosing : Bool) (n : Nat) :
    ((List.replicate n [Event.start, .finish .browseError]).flatten.foldl
      (step ⟨.atEnd, 1, countClosing⟩) idle).leaked = n := by
  have : ∀ n k, ((List.replicate n [Event.start, .finish .browseError]).flatten.foldl
      (step ⟨.atEnd, 1, countClosing⟩) ⟨0, 0, k⟩) = ⟨0, 0, k + n⟩ := by
    intro n
    induction n with
    | zero => intro k; rfl
    | succ n ih =>
      intro k
      rw [List.replicate_succ, List.flatten_cons, List.foldl_append]
      have : [Event.start, .finish .browseError].foldl (step ⟨.atEnd, 1, countClosing⟩) ⟨0, 0, k⟩ =
          ⟨0, 0, k + 1⟩ := by cases countClosing <;> simp [step, Cleanup.runs]
      rw [this, ih]
      simp only [State.mk.injEq, true_and]
      omega
  simp [idle, this]

/-- **Design constraint.** A guard that does not wait is not bounded either: if daemon threads
end late, the ones still closing pile up. -/
theorem guard_without_waiting_is_unbounded (n : Nat) :
    ((List.replicate n [Event.start, .finish .done]).flatten.foldl
      (step ⟨.guard, 1, false⟩) idle).closing = n := by
  have : ∀ n k, ((List.replicate n [Event.start, .finish .done]).flatten.foldl
      (step ⟨.guard, 1, false⟩) ⟨0, k, 0⟩) = ⟨0, k + n, 0⟩ := by
    intro n
    induction n with
    | zero => intro k; rfl
    | succ n ih =>
      intro k
      rw [List.replicate_succ, List.flatten_cons, List.foldl_append]
      have : [Event.start, .finish .done].foldl (step ⟨.guard, 1, false⟩) ⟨0, k, 0⟩ =
          ⟨0, k + 1, 0⟩ := by simp [step, Cleanup.runs]
      rw [this, ih]
      simp only [State.mk.injEq, true_and, and_true]
      omega
  simp [idle, this]

end Axectl.Spec.Mdns
