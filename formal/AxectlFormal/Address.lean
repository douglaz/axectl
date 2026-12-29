/-!
# Model of `src/api/address.rs`: the payout address check

`payoutOk` is computed, not assumed: bech32 and bech32m checksums (BIP 173, BIP 350) and
Base58Check with double SHA-256 are written out, and the vectors of the Rust unit test are
evaluated by the kernel.
-/

namespace Axectl.Rust

/-- `char::is_whitespace`: the Unicode `White_Space` characters. -/
def isWs (c : Char) : Bool :=
  let n := c.toNat
  (9 ≤ n && n ≤ 13) || n == 0x20 || n == 0x85 || n == 0xa0 || n == 0x1680
    || (0x2000 ≤ n && n ≤ 0x200a) || n == 0x2028 || n == 0x2029 || n == 0x202f
    || n == 0x205f || n == 0x3000

/-- `str::find(char)` in an ASCII table. -/
def indexIn (c : Char) : List Char → Option Nat
  | [] => none
  | x :: t => if x = c then some 0 else (indexIn c t).map (· + 1)

/-- Every character's index in `table`, or `none` when one is missing from it. -/
def digits (table : List Char) : List Char → Option (List Nat)
  | [] => some []
  | c :: t => match indexIn c table, digits table t with
    | some i, some is => some (i :: is)
    | _, _ => none

/-! ## Bech32 and bech32m: `is_segwit` -/

def bech32Chars : List Char := "qpzry9x8gf2tvdw0s3jn54khce6mua7l".toList

def generators : List Nat := [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]

/-- One step of the checksum fold. -/
def polyStep (sum value : Nat) : Nat :=
  generators.zipIdx.foldl
    (fun acc g => if (sum >>> (25 + g.2)) &&& 1 = 1 then acc ^^^ g.1 else acc)
    (((sum &&& 0x1ffffff) <<< 5) ^^^ value)

def expandPrefix (p : List Char) : List Nat :=
  p.map (·.toNat >>> 5) ++ 0 :: p.map (·.toNat &&& 31)

def polymod (vs : List Nat) : Nat := vs.foldl polyStep 1

/-- `rsplit_once('1')`: what is before and after the last `1`. -/
def splitLastOne (s : List Char) : Option (List Char × List Char) :=
  match s.reverse.dropWhile (· != '1') with
  | [] => none
  | _ :: before => some (before.reverse, (s.reverse.takeWhile (· != '1')).reverse)

def prefixes : List (List Char) := ["bc".toList, "tb".toList, "bcrt".toList]

/-- Version and length against the checksum: 39 characters are a 20-byte program, 59 a
32-byte one. -/
def programOk (values : List Nat) (checksum : Nat) : Bool :=
  match values.head? with
  | some 0 => (values.length == 39 || values.length == 59) && checksum == 1
  | some 1 => values.length == 59 && checksum == 0x2bc830a3
  | _ => false

def segwitOk (address : List Char) : Bool :=
  let lower := address.map Char.toLower
  (address == lower || address == address.map Char.toUpper) &&
  match splitLastOne lower with
  | none => false
  | some (p, data) => prefixes.contains p && (match digits bech32Chars data with
    | none => false
    | some values => programOk values (polymod (expandPrefix p ++ values)))

/-! ## SHA-256 of a message shorter than 56 bytes (one block) -/

def add32 (a b : Nat) : Nat := (a + b) % 4294967296

def rotr (x n : Nat) : Nat := (x >>> n) ||| ((x <<< (32 - n)) % 4294967296)

def shaK : List Nat := [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

def shaInit : List Nat := [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]

/-- One round on the state `[a, …, h]` and the window of the next 16 schedule words. -/
def shaRound (s : List Nat × List Nat) (k : Nat) : List Nat × List Nat :=
  match s with
  | ([a, b, c, d, e, f, g, h], w0 :: w) =>
    let s1 := rotr e 6 ^^^ rotr e 11 ^^^ rotr e 25
    let ch := (e &&& f) ^^^ ((e ^^^ 0xffffffff) &&& g)
    let t1 := (h + s1 + ch + k + w0) % 4294967296
    let s0 := rotr a 2 ^^^ rotr a 13 ^^^ rotr a 22
    let maj := (a &&& b) ^^^ (a &&& c) ^^^ (b &&& c)
    let w1 := w.getD 0 0
    let w14 := w.getD 13 0
    let next := (w0 + (rotr w1 7 ^^^ rotr w1 18 ^^^ (w1 >>> 3)) + w.getD 8 0
      + (rotr w14 17 ^^^ rotr w14 19 ^^^ (w14 >>> 10))) % 4294967296
    ([(t1 + s0 + maj) % 4294967296, a, b, c, add32 d t1, e, f, g], w ++ [next])
  | s => s

/-- The padded block as a number: message, `0x80`, zeros, 64-bit length in bits. -/
def shaBlock (message : List Nat) : Nat :=
  let n := message.foldl (fun acc b => acc * 256 + b) 0
  ((n * 256 + 0x80) <<< (8 * (63 - message.length))) + 8 * message.length

/-- Big-endian split of a number into `count` digits of `bits` bits. -/
def splitBits (bits count n : Nat) : List Nat :=
  (List.range count).map fun i => (n >>> (bits * (count - 1 - i))) % 2 ^ bits

def sha256 (message : List Nat) : List Nat :=
  let final := (shaK.foldl shaRound (shaInit, splitBits 32 16 (shaBlock message))).1
  (List.zipWith add32 shaInit final).flatMap (splitBits 8 4)

/-! ## Base58Check: `is_base58` -/

def base58Chars : List Char :=
  "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".toList

/-- The Rust loop keeps 25 big-endian bytes and stops on a carry out of the first one. The
prefix values only grow, so that happens exactly when the whole number needs more than 25 bytes. -/
def base58Ok (address : List Char) : Bool :=
  match digits base58Chars address with
  | none => false
  | some ds =>
    let n := ds.foldl (fun acc d => acc * 58 + d) 0
    let bytes := splitBits 8 25 n
    let payload := bytes.take 21
    decide (n < 2 ^ 200)
      && (address.takeWhile (· == '1')).length == (bytes.takeWhile (· == 0)).length
      && [0x00, 0x05, 0x6f, 0xc4].contains (payload.getD 0 0)
      && (sha256 (sha256 payload)).take 4 == bytes.drop 21

/-- `ensure_payout_address`, address.rs:7. -/
def payoutOk (address : String) : Bool :=
  segwitOk address.toList || base58Ok address.toList

/-! ## Checks against known values -/

/-- FIPS 180 example: SHA-256 of `abc`. -/
theorem sha256_abc : sha256 [0x61, 0x62, 0x63] =
    [0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
     0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad] := by
  decide +kernel

/-- The addresses the Rust unit test accepts, address.rs:93. -/
theorem valid_addresses_accepted : ∀ a ∈ [
    "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4",
    "BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4",
    "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0",
    "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7",
    "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2",
    "3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy"], payoutOk a = true := by decide +kernel

/-- The addresses it refuses, address.rs:103: blank, truncated, mistyped, mixed case, wrong
checksum constant, lost leading `1`, worker name or space at the end. -/
theorem invalid_addresses_refused : ∀ a ∈ [
    "", " ", "bc1", "bc1qnew",
    "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t5",
    "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3",
    "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3T4",
    "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kemeawh",
    "BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2",
    "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4.miner",
    "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4 "], payoutOk a = false := by decide +kernel

/-- **Remaining edges.** Testnet addresses pass, as the Rust test intends (see
`valid_addresses_accepted`), and the padding bits BIP 173 wants to be zero are not checked: this
address has a valid checksum and a last data character that no 32-byte program encodes to. -/
theorem nonzero_padding_accepted :
    payoutOk "bc1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpkp59k4" = true := by
  decide +kernel

/-! ## What an accepted address guarantees -/

theorem indexIn_mem {c : Char} {table : List Char} {i : Nat} (h : indexIn c table = some i) :
    c ∈ table := by
  induction table generalizing i with
  | nil => simp [indexIn] at h
  | cons x t ih =>
    unfold indexIn at h
    split at h
    · rename_i e; exact e ▸ List.mem_cons_self
    · obtain ⟨j, hj, _⟩ := Option.map_eq_some_iff.1 h
      exact List.mem_cons_of_mem _ (ih hj)

theorem digits_mem {table s : List Char} {ds : List Nat} (h : digits table s = some ds) :
    ∀ c ∈ s, c ∈ table := by
  induction s generalizing ds with
  | nil => simp
  | cons x t ih =>
    unfold digits at h
    split at h
    · rename_i i is h1 h2
      intro c hc
      rcases List.mem_cons.1 hc with rfl | hc
      · exact indexIn_mem h1
      · exact ih h2 c hc
    · simp at h

theorem splitLastOne_eq {s p d : List Char} (h : splitLastOne s = some (p, d)) :
    s = p ++ '1' :: d := by
  unfold splitLastOne at h
  split at h
  · simp at h
  · rename_i x before hx
    simp only [Option.some.injEq, Prod.mk.injEq] at h
    have hsplit := List.takeWhile_append_dropWhile (p := (· != '1')) (l := s.reverse)
    have hx1 : x = '1' := by
      have := List.head?_dropWhile_not (· != '1') s.reverse
      rw [hx] at this
      simpa using this
    rw [hx, hx1] at hsplit
    have := congrArg List.reverse hsplit
    simp only [List.reverse_append, List.reverse_cons, List.reverse_reverse] at this
    rw [← this, ← h.1, ← h.2]
    simp

/-- The checksum is really required: an accepted address is a known prefix with a bech32 or
bech32m checksum over prefix and data, or 25 bytes whose last four are the double SHA-256 of
the rest. -/
theorem payoutOk_checksum {address : String} (h : payoutOk address = true) :
    (∃ p data values, address.toList.map Char.toLower = p ++ '1' :: data ∧ p ∈ prefixes ∧
      digits bech32Chars data = some values ∧
      (polymod (expandPrefix p ++ values) = 1 ∨
        polymod (expandPrefix p ++ values) = 0x2bc830a3)) ∨
    (∃ ds, digits base58Chars address.toList = some ds ∧
      let bytes := splitBits 8 25 (ds.foldl (fun acc d => acc * 58 + d) 0)
      (sha256 (sha256 (bytes.take 21))).take 4 = bytes.drop 21) := by
  rcases Bool.or_eq_true _ _ ▸ h with h | h
  · left
    simp only [segwitOk, Bool.and_eq_true] at h
    obtain ⟨_, h⟩ := h
    split at h
    · simp at h
    · rename_i p data hs
      simp only [Bool.and_eq_true] at h
      obtain ⟨hp, h⟩ := h
      split at h
      · simp at h
      · rename_i values hd
        refine ⟨p, data, values, splitLastOne_eq hs, by simpa using hp, hd, ?_⟩
        unfold programOk at h
        split at h
        · simp only [Bool.and_eq_true, beq_iff_eq] at h; exact .inl h.2
        · simp only [Bool.and_eq_true, beq_iff_eq] at h; exact .inr h.2
        · simp at h
  · right
    unfold base58Ok at h
    split at h
    · simp at h
    · rename_i ds hd
      simp only [Bool.and_eq_true, beq_iff_eq] at h
      exact ⟨ds, hd, h.2⟩

/-- Neither whitespace nor the dot that separates the worker name. -/
def plainChar (c : Char) : Bool := !isWs c && c != '.'

theorem plain_of_toLower {c : Char} (h : plainChar c.toLower = true) : plainChar c = true := by
  by_cases hu : c.isUpper = true
  · have hn : 65 ≤ c.toNat ∧ c.toNat ≤ 90 := by
      simp only [Char.isUpper, ge_iff_le, decide_eq_true_eq] at hu
      exact ⟨by simpa using UInt32.le_iff_toNat_le.1 hu.1,
        by simpa using UInt32.le_iff_toNat_le.1 hu.2⟩
    have hdot : c ≠ '.' := by rintro rfl; simp at hn
    have hws : isWs c = false := by
      simp only [isWs, Bool.or_eq_false_iff, Bool.and_eq_false_iff, decide_eq_false_iff_not,
        beq_eq_false_iff_ne]
      omega
    simp [plainChar, hdot, hws]
  · have : c.toLower = c := by
      unfold Char.toLower
      split
      · rename_i hc; exact absurd (by simpa [Char.isUpper] using hc) hu
      · rfl
    rwa [this] at h

theorem payoutOk_plain {address : String} (h : payoutOk address = true) :
    address.toList ≠ [] ∧ ∀ c ∈ address.toList, plainChar c = true := by
  rcases payoutOk_checksum h with ⟨p, data, values, he, hp, hd, _⟩ | ⟨ds, hd, hc⟩
  · constructor
    · intro hn; simp [hn] at he
    · intro c hc
      apply plain_of_toLower
      have hm : c.toLower ∈ p ++ '1' :: data := he ▸ List.mem_map_of_mem hc
      have h1 : ∀ p ∈ prefixes, ∀ c ∈ p, plainChar c = true := by decide
      have h2 : ∀ c ∈ bech32Chars, plainChar c = true := by decide
      rcases List.mem_append.1 hm with hm | hm
      · exact h1 p hp _ hm
      · rcases List.mem_cons.1 hm with hm | hm
        · rw [hm]; decide
        · exact h2 _ (digits_mem hd _ hm)
  · constructor
    · intro hn
      have : address = "" := String.toList_eq_nil_iff.1 hn
      subst this
      exact absurd h (by decide +kernel)
    · have h2 : ∀ c ∈ base58Chars, plainChar c = true := by decide
      exact fun c hc => h2 c (digits_mem hd c hc)

end Axectl.Rust
