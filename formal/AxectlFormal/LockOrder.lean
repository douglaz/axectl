/-!
# Lock order in `src/cli/commands/handlers/monitor_async.rs`

The monitor shares two `tokio::sync::RwLock`s between its main task and the background discovery
task: `state` and `cache`. `Axectl.Locks` models tasks that take and release such locks.
`Axectl.Rust.Locks` holds the order in the code as it is, which can deadlock. `Axectl.Spec.Locks`
holds the order required of the next Rust version.

Steps in the model grant a lock whenever no holder conflicts. Tokio grants less than that, because
it queues waiters, so a state that is stuck here is stuck in tokio too.
-/

namespace Axectl.Locks

inductive Mode where
  | read
  | write
  deriving DecidableEq

inductive Op (L : Type) where
  | acquire (lock : L) (mode : Mode)
  | release (lock : L)
  deriving DecidableEq

structure Task (L : Type) where
  held : List (L × Mode)
  todo : List (Op L)
  deriving DecidableEq

abbrev Sys (L : Type) := List (Task L)

variable {L : Type} [DecidableEq L]

/-- No holder conflicts with taking `l` in mode `m`. Two readers do not conflict. A task that
already holds `l` counts as a holder, as in tokio. -/
def Compatible (s : Sys L) (l : L) (m : Mode) : Prop :=
  ∀ t ∈ s, ∀ h ∈ t.held, h.1 = l → h.2 = .read ∧ m = .read

/-- Nobody holds `l`. -/
def Free (s : Sys L) (l : L) : Prop := ∀ t ∈ s, ∀ h ∈ t.held, h.1 ≠ l

def Enabled (s : Sys L) (t : Task L) : Prop :=
  match t.todo with
  | [] => False
  | .acquire l m :: _ => Compatible s l m
  | .release _ :: _ => True

instance (s : Sys L) (t : Task L) : Decidable (Enabled s t) := by
  unfold Enabled Compatible
  split <;> infer_instance

/-- The task after its next operation. -/
def Task.exec (t : Task L) : Task L :=
  match t.todo with
  | [] => t
  | .acquire l m :: r => ⟨(l, m) :: t.held, r⟩
  | .release l :: r => ⟨t.held.filter (·.1 ≠ l), r⟩

inductive Step : Sys L → Sys L → Prop where
  | mk {s : Sys L} (i : Nat) (t : Task L) (hi : s[i]? = some t) (en : Enabled s t) :
      Step s (s.set i t.exec)

inductive Reach (s : Sys L) : Sys L → Prop where
  | refl : Reach s s
  | step {a b : Sys L} : Reach s a → Step a b → Reach s b

def Finished (s : Sys L) : Prop := ∀ t ∈ s, t.todo = []

/-- A deadlock: work is left and no task can take a step, now or ever. -/
def Deadlock (s : Sys L) : Prop := ¬Finished s ∧ ∀ s', ¬Step s s'

/-- Run the tasks with the given indices, one operation each. -/
def runIdx : List Nat → Sys L → Option (Sys L)
  | [], s => some s
  | i :: r, s => match s[i]? with
    | none => none
    | some t => if Enabled s t then runIdx r (s.set i t.exec) else none

theorem reach_of_runIdx {is : List Nat} {s₀ s s' : Sys L} (h₀ : Reach s₀ s)
    (h : runIdx is s = some s') : Reach s₀ s' := by
  induction is generalizing s with
  | nil => simp only [runIdx, Option.some.injEq] at h; exact h ▸ h₀
  | cons i r ih =>
    simp only [runIdx] at h
    split at h
    · simp at h
    · rename_i t ht
      split at h
      · rename_i en; exact ih (.step h₀ (.mk i t ht en)) h
      · simp at h

theorem no_step_of_none_enabled {s : Sys L} (h : ∀ t ∈ s, ¬Enabled s t) (s' : Sys L) :
    ¬Step s s' := by
  rintro ⟨i, t, hi, en⟩
  exact h t (List.mem_of_getElem? hi) en

/-! ## A strict lock order -/

/-- Every lock is taken only while all held locks have a lower rank, so never twice, and every
lock is released at the end. -/
def Disciplined (rank : L → Nat) : List (L × Mode) → List (Op L) → Prop
  | held, [] => held = []
  | held, .acquire l m :: r => (∀ h ∈ held, rank h.1 < rank l) ∧ Disciplined rank ((l, m) :: held) r
  | held, .release l :: r => Disciplined rank (held.filter (·.1 ≠ l)) r

instance decDisciplined (rank : L → Nat) :
    (held : List (L × Mode)) → (ops : List (Op L)) → Decidable (Disciplined rank held ops)
  | held, [] => inferInstanceAs (Decidable (held = []))
  | held, .acquire l m :: r =>
      have := decDisciplined rank ((l, m) :: held) r
      inferInstanceAs (Decidable (_ ∧ _))
  | held, .release l :: r => decDisciplined rank (held.filter (·.1 ≠ l)) r

theorem Disciplined.append {rank : L → Nat} {held : List (L × Mode)} {a b : List (Op L)}
    (ha : Disciplined rank held a) (hb : Disciplined rank [] b) :
    Disciplined rank held (a ++ b) := by
  induction a generalizing held with
  | nil => simp only [Disciplined] at ha; subst ha; exact hb
  | cons o r ih => cases o with
    | acquire l m => exact ⟨ha.1, ih ha.2⟩
    | release l => exact ih (held := held.filter (·.1 ≠ l)) ha

/-- Any sequence of disciplined rounds is disciplined. -/
theorem disciplined_flatten {rank : L → Nat} {rounds : List (List (Op L))}
    (h : ∀ r ∈ rounds, Disciplined rank [] r) : Disciplined rank [] rounds.flatten := by
  induction rounds with
  | nil => rfl
  | cons r rs ih =>
    exact (h r (by simp)).append (ih fun x hx => h x (by simp [hx]))

def Ordered (rank : L → Nat) (s : Sys L) : Prop := ∀ t ∈ s, Disciplined rank t.held t.todo

theorem disciplined_exec {rank : L → Nat} {t : Task L} (h : Disciplined rank t.held t.todo) :
    Disciplined rank t.exec.held t.exec.todo := by
  unfold Task.exec
  split
  · exact h
  · rename_i heq; rw [heq] at h; exact h.2
  · rename_i heq; rw [heq] at h; exact h

theorem ordered_step {rank : L → Nat} {s s' : Sys L} (h : Ordered rank s) (st : Step s s') :
    Ordered rank s' := by
  obtain ⟨i, t, hi, _⟩ := st
  intro x hx
  rcases List.mem_or_eq_of_mem_set hx with hx | rfl
  · exact h x hx
  · exact disciplined_exec (h t (List.mem_of_getElem? hi))

theorem ordered_reach {rank : L → Nat} {s s' : Sys L} (h : Ordered rank s) (r : Reach s s') :
    Ordered rank s' := by
  induction r with
  | refl => exact h
  | step _ st ih => exact ordered_step ih st

theorem exists_max {α : Type} (f : α → Nat) (l : List α) (h : l ≠ []) :
    ∃ x ∈ l, ∀ y ∈ l, f y ≤ f x := by
  induction l with
  | nil => exact absurd rfl h
  | cons a r ih =>
    by_cases hr : r = []
    · exact ⟨a, by simp, by simp [hr]⟩
    · obtain ⟨x, hx, hm⟩ := ih hr
      by_cases hax : f a ≤ f x
      · exact ⟨x, by simp [hx], by simpa [hax] using hm⟩
      · refine ⟨a, by simp, fun y hy => ?_⟩
        rcases List.mem_cons.1 hy with rfl | hy
        · exact Nat.le_refl _
        · have := hm y hy; omega

def Op.isRelease : Op L → Bool
  | .release _ => true
  | .acquire _ _ => false

/-- What a task waits for. -/
def Task.wants (t : Task L) (l : L) : Prop := ∃ m r, t.todo = .acquire l m :: r

def wantRank (rank : L → Nat) (t : Task L) : Nat :=
  match t.todo with
  | .acquire l _ :: _ => rank l
  | _ => 0

/-- With a strict order, unfinished work always has a way forward that no queueing policy can
refuse: a task about to release a lock, or a wanted lock that nobody holds. -/
theorem ordered_progress {rank : L → Nat} {s : Sys L} (h : Ordered rank s) (hu : ¬Finished s) :
    (∃ t ∈ s, ∃ l r, t.todo = .release l :: r) ∨ ∃ l, Free s l ∧ ∃ t ∈ s, t.wants l := by
  by_cases hrel : ∃ t ∈ s, ∃ l r, t.todo = .release l :: r
  · exact .inl hrel
  · refine .inr ?_
    have waits : ∀ t ∈ s, t.todo ≠ [] → ∃ l, t.wants l := by
      intro t ht hne
      match htd : t.todo with
      | [] => exact absurd htd hne
      | .acquire l m :: r => exact ⟨l, m, r, htd⟩
      | .release l :: r => exact absurd ⟨t, ht, l, r, htd⟩ hrel
    have hne : s.filter (fun t => !t.todo.isEmpty) ≠ [] := by
      intro he
      apply hu
      intro t ht
      have := List.filter_eq_nil_iff.1 he t ht
      simpa using this
    obtain ⟨t, ht, hmax⟩ := exists_max (wantRank rank) _ hne
    obtain ⟨hts, htne⟩ := List.mem_filter.1 ht
    obtain ⟨l, hl⟩ := waits t hts (by simpa using htne)
    refine ⟨l, ?_, t, hts, hl⟩
    intro x hx p hp hpl
    have hd := h x hx
    have hxne : x.todo ≠ [] := by
      intro he
      rw [he] at hd
      simp only [Disciplined] at hd
      rw [hd] at hp
      simp at hp
    obtain ⟨l', m', r', hw⟩ := waits x hx hxne
    rw [hw] at hd
    have h1 := hd.1 p hp
    have h2 := hmax x (List.mem_filter.2 ⟨hx, by simpa using hxne⟩)
    obtain ⟨m, r, htd⟩ := hl
    simp only [wantRank, hw, htd] at h2
    rw [hpl] at h1
    omega

/-! ## Schedulers

A scheduler decides from the whole history which tasks may run. The history lets it queue waiters
in arrival order. -/

abbrev Sched (L : Type) := List (Sys L) → Sys L → Nat → Prop

/-- The two things a scheduler must do: let a task release a lock, and give a lock that nobody
holds to one of the tasks waiting for it. Tokio's first-come queue does both. -/
structure WorkConserving (g : Sched L) : Prop where
  release : ∀ hist s i t l r, s[i]? = some t → t.todo = .release l :: r → g hist s i
  grant : ∀ hist s l, Free s l → (∃ t ∈ s, t.wants l) →
    ∃ i t, s[i]? = some t ∧ t.wants l ∧ g hist s i

omit [DecidableEq L] in
/-- There are such schedulers, for example one that lets every task run that can. -/
theorem greedy_workConserving :
    WorkConserving (fun _ s i => ∃ t, s[i]? = some t ∧ Enabled s t : Sched L) where
  release _ s i t l r hi htd := ⟨t, hi, by simp [Enabled, htd]⟩
  grant _ s l hf hw := by
    obtain ⟨t, ht, m, r, htd⟩ := hw
    obtain ⟨i, hi⟩ := List.mem_iff_getElem?.1 ht
    refine ⟨i, t, hi, ⟨m, r, htd⟩, t, hi, ?_⟩
    simp only [Enabled, htd]
    exact fun x hx p hp hpl => absurd hpl (hf x hx p hp)

/-- Runs under a scheduler, with their history. -/
inductive Run (g : Sched L) (s₀ : Sys L) : List (Sys L) → Sys L → Prop where
  | start : Run g s₀ [] s₀
  | next {hist : List (Sys L)} {s : Sys L} (i : Nat) (t : Task L) :
      Run g s₀ hist s → s[i]? = some t → Enabled s t → g hist s i →
      Run g s₀ (s :: hist) (s.set i t.exec)

theorem reach_of_run {g : Sched L} {s₀ s : Sys L} {hist : List (Sys L)} (r : Run g s₀ hist s) :
    Reach s₀ s := by
  induction r with
  | start => exact .refl
  | next i t _ hi en _ ih => exact .step ih (.mk i t hi en)

/-- **A strict lock order is deadlock-free**, for any number of tasks, under every
work-conserving scheduler: an unfinished run can always go on. -/
theorem ordered_never_deadlocks {rank : L → Nat} {g : Sched L} (wc : WorkConserving g)
    {s₀ s : Sys L} {hist : List (Sys L)} (h : Ordered rank s₀) (r : Run g s₀ hist s)
    (hu : ¬Finished s) :
    ∃ i t, s[i]? = some t ∧ Enabled s t ∧ g hist s i := by
  rcases ordered_progress (ordered_reach h (reach_of_run r)) hu with
    ⟨t, ht, l, r, htd⟩ | ⟨l, hf, hw⟩
  · obtain ⟨i, hi⟩ := List.mem_iff_getElem?.1 ht
    exact ⟨i, t, hi, by simp [Enabled, htd], wc.release hist s i t l r hi htd⟩
  · obtain ⟨i, t, hi, ⟨m, r, htd⟩, hg⟩ := wc.grant hist s l hf hw
    refine ⟨i, t, hi, ?_, hg⟩
    simp only [Enabled, htd]
    exact fun x hx p hp hpl => absurd hpl (hf x hx p hp)

/-- Operations left. -/
def work (s : Sys L) : Nat := (s.map (·.todo.length)).sum

theorem work_set {s : Sys L} {i : Nat} {t : Task L} (hi : s[i]? = some t) {s₁ : Sys L}
    (en : Enabled s₁ t) : work (s.set i t.exec) + 1 = work s := by
  induction s generalizing i with
  | nil => simp at hi
  | cons a r ih =>
    cases i with
    | zero =>
      simp only [List.getElem?_cons_zero, Option.some.injEq] at hi
      subst hi
      unfold Enabled at en
      split at en
      · exact en.elim
      · rename_i heq; simp [work, Task.exec, heq]; omega
      · rename_i heq; simp [work, Task.exec, heq]; omega
    | succ i =>
      simp only [List.getElem?_cons_succ] at hi
      have := ih hi
      simp only [work, List.set_cons_succ, List.map_cons, List.sum_cons] at *
      omega

/-- Every run takes exactly one step per operation, so it cannot go on for ever, and with
`ordered_never_deadlocks` it ends with all work done. -/
theorem run_length {g : Sched L} {s₀ s : Sys L} {hist : List (Sys L)} (r : Run g s₀ hist s) :
    hist.length + work s = work s₀ := by
  induction r with
  | start => simp
  | next i t _ hi en _ ih =>
    have := work_set hi en
    simp only [List.length_cons]
    omega

end Axectl.Locks

namespace Axectl.Rust.Locks

open Axectl.Locks

inductive Lock where
  | state
  | cache
  deriving DecidableEq

/-- Take and release one lock. -/
def brief (l : Lock) (m : Mode) : List (Op Lock) := [.acquire l m, .release l]

/-- Loading the cache at start, monitor_async.rs:206-236, before any other task exists. -/
def startup : List (Op Lock) :=
  [.acquire .cache .read, .acquire .state .write, .release .state, .release .cache]

/-- `poll_devices`, monitor_async.rs:499-569: `state`, then `cache`. -/
def poll : List (Op Lock) :=
  [.acquire .state .write, .acquire .cache .write, .release .cache, .release .state]

/-- `display_results`, monitor_async.rs:578; JSON with `--type-summary` also reads `cache` at
644. -/
def display (summary : Bool) : List (Op Lock) :=
  .acquire .state .read ::
    ((if summary then brief .cache .read else []) ++ [.release .state])

/-- What the main task can do in one turn of its loop. -/
inductive MainRound where
  /-- `update_and_display`, monitor_async.rs:417-479. -/
  | update (noStats summary : Bool)
  /-- `handle_monitor_message` storing new devices, monitor_async.rs:387. -/
  | newDevices

def MainRound.ops : MainRound → List (Op Lock)
  | .update noStats summary =>
      brief .state .read ++ ((if noStats then [] else poll) ++
        (brief .state .read ++ display summary))
  | .newDevices => brief .state .write

/-- One successful turn of `run_discovery_loop`, monitor_async.rs:320-369. Lines 338 and 339
take `cache`, then `state`: the opposite order of `poll`. -/
def discoveryRound : List (Op Lock) :=
  brief .state .write ++
    ([.acquire .cache .write, .acquire .state .read, .release .state, .release .cache] ++
      brief .state .write)

/-- The monitor with `--discover`: the main task at one update, the discovery task at one
round. -/
def monitor : Sys Lock :=
  [⟨[], (MainRound.update false false).ops⟩, ⟨[], discoveryRound⟩]

/-- The main task holds `state` and waits for `cache`; discovery holds `cache` and waits for
`state`. -/
def stuck : Sys Lock :=
  [⟨[(.state, .write)], (MainRound.update false false).ops.drop 3⟩,
   ⟨[(.cache, .write)], discoveryRound.drop 3⟩]

/-- **Deadlock in `5a4a1d5`.** One update and one discovery round are enough. Every lock on the
way was free when it was taken, so tokio's queue allows this run. After it no poll, and so no
temperature alert, ever happens again. -/
theorem monitor_deadlocks : Reach monitor stuck ∧ Deadlock stuck := by
  refine ⟨reach_of_runIdx (is := [1, 1, 0, 0, 0, 1]) .refl (by decide), ?_, ?_⟩
  · intro h
    exact absurd (h _ (List.mem_cons_self ..)) (by decide)
  · exact no_step_of_none_enabled (by decide)

/-- No lock order fits the code as it is: `poll` and discovery need opposite ones. -/
theorem no_order_fits (rank : Lock → Nat) :
    ¬(Disciplined rank [] poll ∧ Disciplined rank [] discoveryRound) := by
  rintro ⟨hp, hd⟩
  have h1 : rank .state < rank .cache := hp.2.1 (.state, .write) (by simp)
  have h2 : rank .cache < rank .state := by
    simp only [discoveryRound, brief, List.cons_append, List.nil_append, Disciplined] at hd
    exact hd.2.2.1 (.cache, .write) (List.mem_cons_self ..)
  omega

/-- Loading at start also takes `cache` before `state`. It is harmless today only because no
other task runs yet. -/
theorem startup_breaks_the_order (rank : Lock → Nat) :
    ¬(Disciplined rank [] poll ∧ Disciplined rank [] startup) := by
  rintro ⟨hp, hs⟩
  have h1 : rank .state < rank .cache := hp.2.1 (.state, .write) (by simp)
  have h2 : rank .cache < rank .state := hs.2.1 (.cache, .read) (by simp)
  omega

end Axectl.Rust.Locks

namespace Axectl.Spec.Locks

open Axectl.Locks Axectl.Rust.Locks

/-- The required order: `state` before `cache`, everywhere. -/
def rank : Lock → Nat
  | .state => 0
  | .cache => 1

theorem rank_strict {a b : Lock} (h : rank a = rank b) : a = b := by
  cases a <;> cases b <;> simp_all [rank]

def startup : List (Op Lock) :=
  [.acquire .state .write, .acquire .cache .read, .release .cache, .release .state]

/-- Discovery with lines 338 and 339 swapped. Everything else in the monitor stays as it is. -/
def discoveryRound : List (Op Lock) :=
  brief .state .write ++
    ([.acquire .state .read, .acquire .cache .write, .release .cache, .release .state] ++
      brief .state .write)

/-- The target monitor: start, any main rounds, and any number of discovery tasks. -/
def monitor (main : List MainRound) (discovery : List Nat) : Sys Lock :=
  ⟨[], startup ++ (main.map MainRound.ops).flatten⟩ ::
    discovery.map fun n => ⟨[], (List.replicate n discoveryRound).flatten⟩

theorem monitor_ordered (main : List MainRound) (discovery : List Nat) :
    Ordered rank (monitor main discovery) := by
  intro t ht
  rcases List.mem_cons.1 ht with rfl | ht
  · refine Disciplined.append (show Disciplined rank [] startup by decide)
      (disciplined_flatten ?_)
    intro r hr
    obtain ⟨m, _, rfl⟩ := List.mem_map.1 hr
    match m with
    | .update false false | .update false true | .update true false | .update true true
    | .newDevices => decide
  · obtain ⟨n, _, rfl⟩ := List.mem_map.1 ht
    refine disciplined_flatten fun r hr => ?_
    rw [(List.mem_replicate.1 hr).2]
    decide

/-- **The target monitor never deadlocks**, whatever the main task does, however many discovery
rounds and tasks there are, and in whatever fair or unfair order waiters are served. -/
theorem monitor_never_deadlocks {g : Sched Lock} (wc : WorkConserving g) (main : List MainRound)
    (discovery : List Nat) {hist : List (Sys Lock)} {s : Sys Lock}
    (r : Run g (monitor main discovery) hist s) (hu : ¬Finished s) :
    ∃ i t, s[i]? = some t ∧ Enabled s t ∧ g hist s i :=
  ordered_never_deadlocks wc (monitor_ordered main discovery) r hu

end Axectl.Spec.Locks
