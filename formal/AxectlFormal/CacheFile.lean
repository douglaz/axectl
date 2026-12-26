import AxectlFormal.ListWatch

/-!
# The cache file `devices.json`: `src/cache.rs` and `perform_discovery` in `discovery.rs`

Several axectl processes, and two tasks inside `monitor --discover`, read and write one file with
no lock between them. `save` truncates the file and then writes it (`fs::write`, cache.rs:129), so
a reader can see it empty or cut off.
-/

namespace Axectl.CacheFile

abbrev Bytes := List UInt8

/-! ## A small file system

Names point to inodes, open files point to inodes, and renaming moves a name. -/

structure FS where
  data : Nat → Bytes
  next : Nat
  dir : String → Option Nat
  /-- The inode each writer has open. -/
  fd : Nat → Option Nat

inductive FileOp where
  /-- `File::create`: truncates a file that exists. -/
  | create (writer : Nat) (path : String)
  | write (writer : Nat) (bytes : Bytes)
  | rename (src dst : String)

def upd {α β : Type} [DecidableEq α] (f : α → β) (a : α) (b : β) : α → β :=
  fun x => if x = a then b else f x

def FS.exec (s : FS) : FileOp → FS
  | .create w p => match s.dir p with
      | some i => { s with data := upd s.data i [], fd := upd s.fd w (some i) }
      | none => { data := upd s.data s.next [], next := s.next + 1,
                  dir := upd s.dir p (some s.next), fd := upd s.fd w (some s.next) }
  | .write w b => match s.fd w with
      | some i => { s with data := upd s.data i (s.data i ++ b) }
      | none => s
  | .rename a b => match s.dir a with
      | some i => { s with dir := upd (upd s.dir b (some i)) a none }
      | none => s

def FS.read (s : FS) (p : String) : Option Bytes := (s.dir p).map s.data

end Axectl.CacheFile

namespace Axectl.Rust.CacheFile

open Axectl.CacheFile Axectl.Rust.Monitor Axectl.Rust.ListWatch

/-- `DeviceCache::load`, cache.rs:82, for a JSON parser `parse`. -/
def load (parse : Bytes → Option (List Dev)) : Option Bytes → Load
  | none => .ok []
  | some b => match parse b with
    | some ds => .ok ds
    | none => .failed

/-- `DeviceCache::save`, cache.rs:116. -/
def save (w : Nat) (path : String) (doc : Bytes) : List FileOp := [.create w path, .write w doc]

/-- **Gap (A4).** After the first step of a save over any existing file, a reader finds the file
empty. The JSON parser refuses empty input, so the load fails. -/
theorem save_exposes_empty_file {s : FS} {path : String} {i : Nat} (h : s.dir path = some i)
    (w : Nat) (parse : Bytes → Option (List Dev)) (hp : parse [] = none) :
    (s.exec (.create w path)).read path = some [] ∧
    load parse ((s.exec (.create w path)).read path) = .failed := by
  have : (s.exec (.create w path)).read path = some [] := by simp [FS.exec, FS.read, h, upd]
  exact ⟨this, by simp [this, load, hp]⟩

/-- After a part of the write, a reader finds that part. -/
theorem save_exposes_partial_file {s : FS} {path : String} {i : Nat} (h : s.dir path = some i)
    (w : Nat) (part : Bytes) :
    ((s.exec (.create w path)).exec (.write w part)).read path = some part := by
  simp [FS.exec, FS.read, h, upd]

/-! ## What `perform_discovery` does with a failed load -/

/-- `update_device` for each device found, cache.rs:152. -/
def merge (cache found : List Dev) : List Dev :=
  cache.filter (fun d => !found.any (·.ip == d.ip)) ++ found

/-- The device list `perform_discovery` saves, discovery.rs:38-57 and 166-174: after a failed
load it starts from an empty cache. The removal of devices not seen for 7 days is left out. -/
def discoverySaves (l : Load) (found : List Dev) : List Dev :=
  match l with
  | .ok cache => merge cache found
  | .failed => merge [] found

/-- **Gap (A4).** A discovery that meets a half-written file replaces the whole device list with
what it finds itself. Every other device is forgotten. -/
theorem torn_read_forgets_devices (found : List Dev) : discoverySaves .failed found = found := by
  simp [discoverySaves, merge]

/-- **Gap (A4), the full chain.** `list --watch --discover` meets a half-written file, finds
nothing itself, saves an empty list, loads it and exits with code 0. The miner that overheats
afterwards raises no alert. -/
theorem torn_read_ends_watch_with_success (c : Cfg) (r : Poll) (rest : List Round) :
    run c (⟨.ok (discoverySaves .failed []), r⟩ :: rest) = ([], .success) :=
  empty_selection_ends_watch c (by simp [torn_read_forgets_devices, selected]) r rest

/-! ## Lost updates -/

/-- One process loads the list, works, and saves its own copy later. -/
inductive Access where
  | load (p : Nat)
  /-- Save the copy loaded before, with the devices `add` merged in. -/
  | save (p : Nat) (add : List Dev)

def access (s : List Dev × (Nat → List Dev)) : Access → List Dev × (Nat → List Dev)
  | .load p => (s.1, upd s.2 p s.1)
  | .save p add => (merge (s.2 p) add, s.2)

/-- **Design constraint.** Even if every load and save is atomic, a device that one process adds
is lost when another saves the copy it loaded before. `list --watch` holds its copy for the whole
poll, up to 60 s. Renaming a temporary file does not cure this. -/
theorem atomic_saves_still_lose_devices (cache : List Dev) (new : Dev)
    (h : ∀ d ∈ cache, d.ip ≠ new.ip) (mem : Nat → List Dev) :
    let s := [.load 0, .load 1, .save 1 [new], .save 0 []].foldl access (cache, mem)
    ∀ d ∈ s.1, d.ip ≠ new.ip := by
  simpa [access, upd, merge] using h

end Axectl.Rust.CacheFile

namespace Axectl.Spec.CacheFile

open Axectl.CacheFile Axectl.Rust.Monitor Axectl.Rust.ListWatch Axectl.Rust.CacheFile

/-! ## Target: write a temporary file, then rename it

Each save writes a file of its own under a name nobody else uses, and renames it to
`devices.json` only when it is complete. `Valid` stands for "a complete JSON document". -/

structure Sys where
  data : Nat → Bytes
  next : Nat
  /-- The inode `devices.json` points to. -/
  target : Option Nat
  /-- The temporary file of each writer, and the bytes it still has to write. -/
  writer : Nat → Option (Nat × Bytes)

inductive Step (Valid : Bytes → Prop) : Sys → Sys → Prop where
  /-- Create a new temporary file for the document `doc`. -/
  | start (s : Sys) (w : Nat) (doc : Bytes) (hv : Valid doc) (hw : s.writer w = none) :
      Step Valid s { s with data := upd s.data s.next [], next := s.next + 1,
                            writer := upd s.writer w (some (s.next, doc)) }
  /-- One `write` call, of any length. -/
  | write (s : Sys) (w i : Nat) (rest : Bytes) (k : Nat) (hw : s.writer w = some (i, rest)) :
      Step Valid s { s with data := upd s.data i (s.data i ++ rest.take k),
                            writer := upd s.writer w (some (i, rest.drop k)) }
  | publish (s : Sys) (w i : Nat) (hw : s.writer w = some (i, [])) :
      Step Valid s { s with target := some i, writer := upd s.writer w none }
  /-- The writer is killed, or gives up, at any point. -/
  | crash (s : Sys) (w : Nat) : Step Valid s { s with writer := upd s.writer w none }

inductive Reach (Valid : Bytes → Prop) (s : Sys) : Sys → Prop where
  | refl : Reach Valid s s
  | step {a b : Sys} : Reach Valid s a → Step Valid a b → Reach Valid s b

structure Inv (Valid : Bytes → Prop) (s : Sys) : Prop where
  target : ∀ i, s.target = some i → i < s.next ∧ Valid (s.data i)
  temp : ∀ w i rest, s.writer w = some (i, rest) → i < s.next ∧ Valid (s.data i ++ rest)
  apart : ∀ w i rest, s.writer w = some (i, rest) → s.target ≠ some i
  own : ∀ w w' i rest rest', s.writer w = some (i, rest) → s.writer w' = some (i, rest') → w = w'

theorem upd_same {α β : Type} [DecidableEq α] (f : α → β) (a : α) (b : β) : upd f a b a = b := by
  simp [upd]

theorem upd_ne {α β : Type} [DecidableEq α] (f : α → β) {a x : α} (b : β) (h : x ≠ a) :
    upd f a b x = f x := by simp [upd, h]

theorem inv_step {Valid : Bytes → Prop} {s s' : Sys} (h : Inv Valid s) (st : Step Valid s s') :
    Inv Valid s' := by
  cases st with
  | start w doc hv hw =>
    have old : ∀ w' i rest, w' ≠ w → upd s.writer w (some (s.next, doc)) w' = some (i, rest) →
        s.writer w' = some (i, rest) := fun w' i rest hne h' => by rwa [upd_ne _ _ hne] at h'
    refine ⟨?_, ?_, ?_, ?_⟩
    · intro i hi
      obtain ⟨h1, h2⟩ := h.target i hi
      exact ⟨Nat.lt_succ_of_lt h1, by simpa [upd_ne _ _ (Nat.ne_of_lt h1)] using h2⟩
    · intro w' i rest h'
      by_cases hw' : w' = w
      · subst hw'
        simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at h'
        obtain ⟨rfl, rfl⟩ := h'
        exact ⟨Nat.lt_succ_self _, by simpa [upd_same] using hv⟩
      · obtain ⟨h1, h2⟩ := h.temp w' i rest (old w' i rest hw' h')
        exact ⟨Nat.lt_succ_of_lt h1, by simpa [upd_ne _ _ (Nat.ne_of_lt h1)] using h2⟩
    · intro w' i rest h' ht
      by_cases hw' : w' = w
      · subst hw'
        simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at h'
        have := (h.target i ht).1
        omega
      · exact h.apart w' i rest (old w' i rest hw' h') ht
    · intro w₁ w₂ i r₁ r₂ h₁ h₂
      by_cases e₁ : w₁ = w <;> by_cases e₂ : w₂ = w
      · rw [e₁, e₂]
      · subst e₁
        simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at h₁
        have := (h.temp w₂ i r₂ (old w₂ i r₂ e₂ h₂)).1
        omega
      · subst e₂
        simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at h₂
        have := (h.temp w₁ i r₁ (old w₁ i r₁ e₁ h₁)).1
        omega
      · exact h.own w₁ w₂ i r₁ r₂ (old w₁ i r₁ e₁ h₁) (old w₂ i r₂ e₂ h₂)
  | write w i rest k hw =>
    have key : ∀ w' j r, upd s.writer w (some (i, rest.drop k)) w' = some (j, r) →
        (w' = w ∧ j = i ∧ r = rest.drop k) ∨ (w' ≠ w ∧ j ≠ i ∧ s.writer w' = some (j, r)) := by
      intro w' j r h'
      by_cases hw' : w' = w
      · subst hw'
        simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at h'
        exact .inl ⟨rfl, h'.1.symm, h'.2.symm⟩
      · rw [upd_ne _ _ hw'] at h'
        refine .inr ⟨hw', ?_, h'⟩
        rintro rfl
        exact hw' (h.own w' w _ _ _ h' hw)
    refine ⟨?_, ?_, ?_, ?_⟩
    · intro j hj
      have hne : j ≠ i := by rintro rfl; exact h.apart w _ rest hw hj
      simpa [upd_ne _ _ hne] using h.target j hj
    · intro w' j r h'
      rcases key w' j r h' with ⟨_, rfl, rfl⟩ | ⟨_, hne, h''⟩
      · obtain ⟨h1, h2⟩ := h.temp w _ rest hw
        exact ⟨h1, by simpa [upd_same, List.append_assoc, List.take_append_drop] using h2⟩
      · simpa [upd_ne _ _ hne] using h.temp w' j r h''
    · intro w' j r h'
      rcases key w' j r h' with ⟨_, rfl, _⟩ | ⟨_, _, h''⟩
      · exact h.apart w _ rest hw
      · exact h.apart w' j r h''
    · intro w₁ w₂ j r₁ r₂ h₁ h₂
      rcases key w₁ j r₁ h₁ with ⟨e₁, e, _⟩ | ⟨_, n₁, h₁'⟩ <;>
        rcases key w₂ j r₂ h₂ with ⟨e₂, e', _⟩ | ⟨_, n₂, h₂'⟩
      · rw [e₁, e₂]
      · exact absurd e n₂
      · exact absurd e' n₁
      · exact h.own w₁ w₂ j r₁ r₂ h₁' h₂'
  | publish w i hw =>
    have old : ∀ w' j r, upd s.writer w none w' = some (j, r) →
        w' ≠ w ∧ s.writer w' = some (j, r) := by
      intro w' j r h'
      by_cases hw' : w' = w
      · subst hw'; simp [upd_same] at h'
      · exact ⟨hw', by rwa [upd_ne _ _ hw'] at h'⟩
    refine ⟨?_, ?_, ?_, ?_⟩
    · intro j hj
      simp only [Option.some.injEq] at hj
      subst hj
      simpa using h.temp w _ [] hw
    · intro w' j r h'; exact h.temp w' j r (old w' j r h').2
    · intro w' j r h' he
      simp only [Option.some.injEq] at he
      subst he
      obtain ⟨hne, h''⟩ := old w' _ r h'
      exact hne (h.own w' w _ _ _ h'' hw)
    · intro w₁ w₂ j r₁ r₂ h₁ h₂
      exact h.own w₁ w₂ j r₁ r₂ (old w₁ j r₁ h₁).2 (old w₂ j r₂ h₂).2
  | crash w =>
    have old : ∀ w' j r, upd s.writer w none w' = some (j, r) → s.writer w' = some (j, r) := by
      intro w' j r h'
      by_cases hw' : w' = w
      · subst hw'; simp [upd_same] at h'
      · rwa [upd_ne _ _ hw'] at h'
    exact ⟨h.target, fun w' j r h' => h.temp w' j r (old w' j r h'),
      fun w' j r h' => h.apart w' j r (old w' j r h'),
      fun w₁ w₂ j r₁ r₂ h₁ h₂ => h.own w₁ w₂ j r₁ r₂ (old w₁ j r₁ h₁) (old w₂ j r₂ h₂)⟩

/-- Where a run begins: a complete `devices.json`, or none, and no save going on. -/
theorem inv_initial {Valid : Bytes → Prop} (doc : Option Bytes) (h : ∀ d ∈ doc, Valid d) :
    Inv Valid ⟨fun _ => doc.getD [], 1, doc.map fun _ => 0, fun _ => none⟩ := by
  refine ⟨?_, by simp, by simp, by simp⟩
  cases doc with
  | none => simp
  | some d => intro i hi; simp only [Option.map_some, Option.some.injEq] at hi; subst hi
              exact ⟨Nat.zero_lt_one, h d rfl⟩

theorem inv_reach {Valid : Bytes → Prop} {s s' : Sys} (h : Inv Valid s) (r : Reach Valid s s') :
    Inv Valid s' := by
  induction r with
  | refl => exact h
  | step _ st ih => exact inv_step ih st

/-- **A4 target.** Whatever writers do, and wherever they are killed, `devices.json` is a complete
document at every moment. -/
theorem target_always_complete {Valid : Bytes → Prop} {s s' : Sys} (h : Inv Valid s)
    (r : Reach Valid s s') {i : Nat} (ht : s'.target = some i) : Valid (s'.data i) :=
  ((inv_reach h r).target i ht).2

/-- Once there is a file there always is one. -/
theorem target_never_disappears {Valid : Bytes → Prop} {s s' : Sys} (r : Reach Valid s s')
    (h : s.target ≠ none) : s'.target ≠ none := by
  induction r with
  | refl => exact h
  | step _ st ih => cases st <;> first | exact ih | simp

/-- **A reader is never disturbed.** A reader that opened the file keeps an inode whose content
never changes, so it may read in as many pieces as it likes while others save. -/
theorem open_file_never_changes {Valid : Bytes → Prop} {s s' : Sys} (h : Inv Valid s)
    (r : Reach Valid s s') {i : Nat} (ht : s.target = some i) : s'.data i = s.data i := by
  have hi := (h.target i ht).1
  have free : ∀ w rest, s.writer w ≠ some (i, rest) := fun w rest hw => h.apart w i rest hw ht
  have : i < s'.next ∧ (∀ w rest, s'.writer w ≠ some (i, rest)) ∧ s'.data i = s.data i := by
    induction r with
    | refl => exact ⟨hi, free, rfl⟩
    | step _ st ih =>
      obtain ⟨h1, h2, h3⟩ := ih
      cases st with
      | start w doc _ _ =>
        refine ⟨Nat.lt_succ_of_lt h1, fun w' rest hw' => ?_, ?_⟩
        · by_cases e : w' = w
          · subst e
            simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at hw'
            omega
          · simp only [upd_ne _ _ e] at hw'; exact h2 w' rest hw'
        · simpa [upd_ne _ _ (Nat.ne_of_lt h1)] using h3
      | write w j rest k hw =>
        have hne : i ≠ j := by rintro rfl; exact h2 w rest hw
        refine ⟨h1, fun w' r' hw' => ?_, by simpa [upd_ne _ _ hne] using h3⟩
        by_cases e : w' = w
        · subst e
          simp only [upd_same, Option.some.injEq, Prod.mk.injEq] at hw'
          exact hne hw'.1.symm
        · simp only [upd_ne _ _ e] at hw'; exact h2 w' r' hw'
      | publish w j hw =>
        refine ⟨h1, fun w' r' hw' => ?_, h3⟩
        by_cases e : w' = w
        · subst e; simp [upd_same] at hw'
        · simp only [upd_ne _ _ e] at hw'; exact h2 w' r' hw'
      | crash w =>
        refine ⟨h1, fun w' r' hw' => ?_, h3⟩
        by_cases e : w' = w
        · subst e; simp [upd_same] at hw'
        · simp only [upd_ne _ _ e] at hw'; exact h2 w' r' hw'
  exact this.2.2

/-- So a load never fails on a half-written file. -/
theorem load_never_torn {parse : Bytes → Option (List Dev)} {s s' : Sys}
    (h : Inv (fun b => (parse b).isSome) s) (r : Reach (fun b => (parse b).isSome) s s') :
    ∃ cache, load parse (s'.target.map s'.data) = .ok cache := by
  cases ht : s'.target with
  | none => exact ⟨[], rfl⟩
  | some i =>
    obtain ⟨ds, hd⟩ := Option.isSome_iff_exists.1 (target_always_complete h r ht)
    exact ⟨ds, by simp [load, hd]⟩

/-- **Design constraint.** The temporary name must differ for each save. If two saves share one,
the second truncates the first one's file just before it is renamed, and `devices.json` is empty
again. -/
theorem shared_temp_name_publishes_empty_file (doc : Bytes) :
    let s₀ : FS := ⟨fun _ => [], 0, fun _ => none, fun _ => none⟩
    (([.create 0 "tmp", .write 0 doc, .create 1 "tmp",
        .rename "tmp" "devices.json"] : List FileOp).foldl FS.exec s₀).read "devices.json" =
      some [] := by
  simp [FS.exec, FS.read, upd]

/-! ## Target: failed loads and concurrent updates -/

/-- Try to load up to `n` times. -/
def loadRetry (attempt : Nat → Load) : Nat → Load
  | 0 => .failed
  | n + 1 => match loadRetry attempt n with
    | .ok ds => .ok ds
    | .failed => attempt n

/-- One readable attempt is enough, for example while an older axectl still writes in place. -/
theorem retry_succeeds {attempt : Nat → Load} {n k : Nat} (hk : k < n) {ds : List Dev}
    (h : attempt k = .ok ds) : ∃ ds', loadRetry attempt n = .ok ds' := by
  induction n with
  | zero => omega
  | succ n ih =>
    simp only [loadRetry]
    split
    · exact ⟨_, rfl⟩
    · rename_i hf
      by_cases e : k = n
      · exact ⟨ds, e ▸ h⟩
      · obtain ⟨_, h'⟩ := ih (by omega)
        rw [h'] at hf
        simp at hf

/-- If every attempt fails, the result is a failure, not an empty list. -/
theorem retry_failure_is_not_empty {attempt : Nat → Load} (h : ∀ k, attempt k = .failed)
    (n : Nat) : loadRetry attempt n = .failed := by
  induction n with
  | zero => rfl
  | succ n ih => simp [loadRetry, ih, h]

/-- The list discovery saves; `none` means it does not save, because the load failed. -/
def discoverySaves (l : Load) (found : List Dev) : Option (List Dev) :=
  match l with
  | .ok cache => some (merge cache found)
  | .failed => none

theorem merge_keeps {cache found : List Dev} {ip : String} (h : ∃ d ∈ cache, d.ip = ip) :
    ∃ d ∈ merge cache found, d.ip = ip := by
  obtain ⟨d, hd, hip⟩ := h
  by_cases hf : ∃ x ∈ found, x.ip = ip
  · obtain ⟨x, hx, hxip⟩ := hf
    exact ⟨x, List.mem_append.2 (.inr hx), hxip⟩
  · refine ⟨d, List.mem_append.2 (.inl (List.mem_filter.2 ⟨hd, ?_⟩)), hip⟩
    simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
    exact fun x hx e => hf ⟨x, hx, e.trans hip⟩

/-- **A4 target.** Discovery never forgets a device, whatever it finds and however the load
went. -/
theorem discovery_never_forgets {cache found : List Dev} {l : Load}
    (hl : l = .ok cache ∨ l = .failed) {ip : String} (h : ∃ d ∈ cache, d.ip = ip) :
    ∃ d ∈ (discoverySaves l found).getD cache, d.ip = ip := by
  rcases hl with rfl | rfl
  · exact merge_keeps h
  · exact h

/-- **A4 target.** If each process loads, merges and saves as one step under a lock on the file,
no device is lost, for any number of processes in any order. -/
theorem locked_updates_keep_devices {cache : List Dev} {ip : String} (h : ∃ d ∈ cache, d.ip = ip)
    (updates : List (List Dev)) : ∃ d ∈ updates.foldl merge cache, d.ip = ip := by
  induction updates generalizing cache with
  | nil => exact h
  | cons u us ih => exact ih (merge_keeps h)

end Axectl.Spec.CacheFile
