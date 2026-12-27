/-
  Bounds, clear permission and ownership accounting for the pasteboard text API
  (pasteboard/pasteboard.odin; design in pasteboard/design.md).

  Models, over Nat (lengths are UInt64 values below 2^64, passed as Nat):
    * `capOk` is the single cap predicate (text.MAX_TEXT_BYTES = 2^24, inclusive). It is
      proved equivalent to `n ≤ 2^24`; every accepted length fits a signed 64-bit int, every
      copied offset is in range and advancing the last offset is safe.
    * `clearPermitted` is proved equivalent to the conjunction
      main thread ∧ bounded ∧ UTF-8 valid ∧ board ∧ type ∧ data ready. `writeChain` is the
      ordered write decision (thread, size, UTF-8, board, type, data); it permits a clear
      exactly when `clearPermitted` holds and never clears on an error.
    * `readChain` is the ordered read decision (metadata, advertised data, size, bytes,
      allocator, allocation result, post-copy validity). It counts owned blocks acquired,
      freed locally and transferred. Proved: acquired = freed + transferred, at most one
      transfer, a transfer exactly on valid nonempty success, no allocation for absence,
      empty or any failure before the allocation, and one local free for a rejected block.

  Not proved: AppKit behavior, UTF-8 decoding, Odin compilation and the allocators'
  own accounting. Those are covered by the native tests and the Odin comparison of the
  tables printed from these definitions (pasteboard/compare, pasteboard/check.py).
  Only core Lean is used. Nothing is admitted.
-/
namespace Gekko.Pasteboard

def cap : Nat := 16777216
def signedLimit : Nat := 9223372036854775808

def capOk (n : Nat) : Bool := decide (n ≤ cap)

def toSigned (n : Nat) : Option Int :=
  if n < signedLimit then some (Int.ofNat n) else none

theorem capOk_iff (n : Nat) : capOk n = true ↔ n ≤ cap := by
  simp [capOk]

theorem accepted_fits_signed (n : Nat) (h : capOk n = true) :
    toSigned n = some (Int.ofNat n) := by
  have h' : n ≤ cap := (capOk_iff n).mp h
  have hs : n < signedLimit := by
    simp only [cap, signedLimit] at h' ⊢
    omega
  simp [toSigned, hs]

theorem rejected_when_over_cap (n : Nat) (h : cap < n) : capOk n = false := by
  have : ¬ n ≤ cap := by omega
  simp [capOk, this]

/-- Each copied offset `i < n` of an accepted length is in range, and advancing past it
    stays within the cap and the signed range. -/
theorem offsets_in_range (n i : Nat) (h : capOk n = true) (hi : i < n) :
    i + 1 ≤ n ∧ i + 1 ≤ cap ∧ i + 1 < signedLimit := by
  have h' : n ≤ cap := (capOk_iff n).mp h
  simp only [cap, signedLimit] at h' ⊢
  omega

theorem cap_constants : cap = 2 ^ 24 ∧ signedLimit = 2 ^ 63 := by
  constructor <;> decide

/-- Zero bytes are always within the cap. The read theorems below case-split on `n = 0`,
    and `simp` then rewrites `n` to `0` everywhere, so `capOk 0` must be decidable by a
    simp lemma instead of through the `capOk n` hypothesis. -/
theorem capOk_zero : capOk 0 = true := by
  decide

/-! ## Clear permission and the ordered write decision -/

def clearPermitted (main bounded valid board ty data : Bool) : Bool :=
  main && bounded && valid && board && ty && data

theorem clear_iff (main bounded valid board ty data : Bool) :
    clearPermitted main bounded valid board ty data = true ↔
      (main = true ∧ bounded = true ∧ valid = true ∧ board = true ∧ ty = true ∧ data = true) := by
  simp [clearPermitted, Bool.and_eq_true, and_assoc]

/-- Error codes: 0 none, 1 wrong thread, 2 invalid UTF-8, 3 too large, 4 allocation, 5 native. -/
def writeChain (main : Bool) (n : Nat) (valid board ty data : Bool) : Nat × Bool :=
  if main = false then (1, false)
  else if capOk n = false then (3, false)
  else if valid = false then (2, false)
  else if board = false then (5, false)
  else if ty = false then (5, false)
  else if data = false then (5, false)
  else (0, true)

theorem write_clear_iff (main : Bool) (n : Nat) (valid board ty data : Bool) :
    (writeChain main n valid board ty data).2 = true ↔
      clearPermitted main (capOk n) valid board ty data = true := by
  cases hc : capOk n <;> cases main <;> cases valid <;> cases board <;> cases ty <;>
    cases data <;> simp [writeChain, clearPermitted, hc]

/-- Scope: the PREFLIGHT decision only. `writeChain` stops at data readiness; a publication
    that fails after the clear is `writeBoard` below. -/
theorem write_preflight_error_never_clears (main : Bool) (n : Nat) (valid board ty data : Bool)
    (h : (writeChain main n valid board ty data).1 ≠ 0) :
    (writeChain main n valid board ty data).2 = false := by
  cases hc : capOk n <;> cases main <;> cases valid <;> cases board <;> cases ty <;>
    cases data <;> simp_all [writeChain]

theorem write_success_iff (main : Bool) (n : Nat) (valid board ty data : Bool) :
    (writeChain main n valid board ty data).1 = 0 ↔
      clearPermitted main (capOk n) valid board ty data = true := by
  cases hc : capOk n <;> cases main <;> cases valid <;> cases board <;> cases ty <;>
    cases data <;> simp [writeChain, clearPermitted, hc]

/-! ## The whole write: preflight, clear, publication

`text` is the text on the board (0 none, else a tag of one value) and `other` says whether
another type is there too. The clear removes every type before the setter runs, and nothing
restores them when the setter fails. -/

structure Board where
  text : Nat
  other : Bool
  deriving DecidableEq

structure Written where
  err : Nat
  cleared : Bool
  published : Bool
  board : Board
  deriving DecidableEq

def writeBoard (main : Bool) (n : Nat) (valid board ty data publishOk : Bool) (value : Nat)
    (before : Board) : Written :=
  if (writeChain main n valid board ty data).2 = false then
    ⟨(writeChain main n valid board ty data).1, false, false, before⟩
  else if publishOk = true then ⟨0, true, true, ⟨value, false⟩⟩
  else ⟨5, true, false, ⟨0, false⟩⟩

/-- A preflight rejection keeps its own error (whatever the setter would have done), and
    changes nothing. -/
theorem write_preflight_rejection_preserves (main : Bool) (n : Nat)
    (valid board ty data publishOk : Bool) (value : Nat) (before : Board)
    (h : (writeChain main n valid board ty data).1 ≠ 0) :
    writeBoard main n valid board ty data publishOk value before =
      ⟨(writeChain main n valid board ty data).1, false, false, before⟩ := by
  have hc := write_preflight_error_never_clears main n valid board ty data h
  simp [writeBoard, hc]

theorem write_publish_failure_clears (main : Bool) (n : Nat) (valid board ty data : Bool)
    (value : Nat) (before : Board) (h : (writeChain main n valid board ty data).2 = true) :
    writeBoard main n valid board ty data false value before = ⟨5, true, false, ⟨0, false⟩⟩ := by
  simp [writeBoard, h]

theorem write_publish_success (main : Bool) (n : Nat) (valid board ty data : Bool)
    (value : Nat) (before : Board) (h : (writeChain main n valid board ty data).2 = true) :
    writeBoard main n valid board ty data true value before = ⟨0, true, true, ⟨value, false⟩⟩ := by
  simp [writeBoard, h]

/-! ## Read decision and ownership balance -/

inductive Meta | failed | absent | present
inductive Alloc | ok | err | nilBlock | short

/-- Step codes follow the Odin `Step` enum: 0 Go (success), 1 Absent, 2 Empty, 3 Native,
    4 Too_Large, 5 Allocation, 6 Invalid_UTF8. -/
structure Out where
  step : Nat
  acq : Nat
  freed : Nat
  trans : Nat
  deriving DecidableEq

def readChain (m : Meta) (dataNil : Bool) (n : Nat) (bytesNil hasProc : Bool) (a : Alloc)
    (valid : Bool) : Out :=
  match m with
  | .failed => ⟨3, 0, 0, 0⟩
  | .absent => ⟨1, 0, 0, 0⟩
  | .present =>
    if dataNil = true then ⟨3, 0, 0, 0⟩
    else if capOk n = false then ⟨4, 0, 0, 0⟩
    else if n = 0 then ⟨2, 0, 0, 0⟩
    else if bytesNil = true then ⟨3, 0, 0, 0⟩
    else if hasProc = false then ⟨5, 0, 0, 0⟩
    else
      match a with
      | .ok => if valid = true then ⟨0, 1, 0, 1⟩ else ⟨6, 1, 1, 0⟩
      | .err => ⟨5, 0, 0, 0⟩
      | .nilBlock => ⟨5, 0, 0, 0⟩
      | .short => ⟨5, 1, 1, 0⟩

theorem read_balance (m : Meta) (dataNil : Bool) (n : Nat) (bytesNil hasProc : Bool) (a : Alloc)
    (valid : Bool) :
    (readChain m dataNil n bytesNil hasProc a valid).acq =
      (readChain m dataNil n bytesNil hasProc a valid).freed +
        (readChain m dataNil n bytesNil hasProc a valid).trans := by
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases hasProc <;> cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

theorem read_transfer_iff (m : Meta) (dataNil : Bool) (n : Nat) (bytesNil hasProc : Bool)
    (a : Alloc) (valid : Bool) :
    (readChain m dataNil n bytesNil hasProc a valid).trans = 1 ↔
      (readChain m dataNil n bytesNil hasProc a valid).step = 0 := by
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases hasProc <;> cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

theorem read_transfer_le_one (m : Meta) (dataNil : Bool) (n : Nat) (bytesNil hasProc : Bool)
    (a : Alloc) (valid : Bool) :
    (readChain m dataNil n bytesNil hasProc a valid).trans ≤ 1 := by
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases hasProc <;> cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

/-- Absence, emptiness, native failure (metadata failure, advertised nil data, nil nonempty
    bytes) and oversize never allocate. -/
theorem read_no_allocation_before_alloc (m : Meta) (dataNil : Bool) (n : Nat)
    (bytesNil hasProc : Bool) (a : Alloc) (valid : Bool)
    (h : (readChain m dataNil n bytesNil hasProc a valid).step = 1 ∨
         (readChain m dataNil n bytesNil hasProc a valid).step = 2 ∨
         (readChain m dataNil n bytesNil hasProc a valid).step = 3 ∨
         (readChain m dataNil n bytesNil hasProc a valid).step = 4) :
    (readChain m dataNil n bytesNil hasProc a valid).acq = 0 := by
  revert h
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases hasProc <;> cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

/-- A missing allocator procedure never allocates. -/
theorem read_missing_allocator_no_allocation (m : Meta) (dataNil : Bool) (n : Nat)
    (bytesNil : Bool) (a : Alloc) (valid : Bool) :
    (readChain m dataNil n bytesNil false a valid).acq = 0 := by
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

/-- A rejected block (bad allocation result or post-copy invalid UTF-8) is freed once. -/
theorem read_rejected_block_freed (m : Meta) (dataNil : Bool) (n : Nat) (bytesNil hasProc : Bool)
    (a : Alloc) (valid : Bool)
    (h : (readChain m dataNil n bytesNil hasProc a valid).step = 5 ∨
         (readChain m dataNil n bytesNil hasProc a valid).step = 6) :
    (readChain m dataNil n bytesNil hasProc a valid).freed =
      (readChain m dataNil n bytesNil hasProc a valid).acq := by
  revert h
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases hasProc <;> cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

/-- Short storage from a working allocator: step 5, one acquisition, one local free,
    nothing transferred. -/
theorem read_short_block_freed_once (dataNil : Bool) (n : Nat) (bytesNil : Bool) (valid : Bool)
    (hc : capOk n = true) (hz : n ≠ 0) (hd : dataNil = false) (hb : bytesNil = false) :
    readChain .present dataNil n bytesNil true .short valid = ⟨5, 1, 1, 0⟩ := by
  subst hd hb
  simp [readChain, hc, hz]

/-- Post-copy invalid UTF-8 after a good allocation: step 6, one acquisition, one local
    free, nothing transferred. -/
theorem read_invalid_after_copy_freed_once (dataNil : Bool) (n : Nat) (bytesNil : Bool)
    (hc : capOk n = true) (hz : n ≠ 0) (hd : dataNil = false) (hb : bytesNil = false) :
    readChain .present dataNil n bytesNil true .ok false = ⟨6, 1, 1, 0⟩ := by
  subst hd hb
  simp [readChain, hc, hz]

/-- Reaching step 5 or 6 with an acquisition always means one acquisition and one free. -/
theorem read_acquired_rejection_is_one_free (m : Meta) (dataNil : Bool) (n : Nat)
    (bytesNil hasProc : Bool) (a : Alloc) (valid : Bool)
    (h : (readChain m dataNil n bytesNil hasProc a valid).step = 5 ∨
         (readChain m dataNil n bytesNil hasProc a valid).step = 6)
    (hacq : 0 < (readChain m dataNil n bytesNil hasProc a valid).acq) :
    (readChain m dataNil n bytesNil hasProc a valid).acq = 1 ∧
      (readChain m dataNil n bytesNil hasProc a valid).freed = 1 ∧
      (readChain m dataNil n bytesNil hasProc a valid).trans = 0 := by
  revert h hacq
  cases hc : capOk n <;> by_cases hz : n = 0 <;> cases m <;> cases dataNil <;> cases bytesNil <;>
    cases hasProc <;> cases a <;> cases valid <;> simp [readChain, hc, hz, capOk_zero]

end Gekko.Pasteboard
