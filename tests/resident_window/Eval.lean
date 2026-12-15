/-
  Thin oracle driver for the audited definitions in tests/resident_window/Contract.lean.
  check.py runs it with `LEAN_PATH=<olean> lean --run tests/resident_window/Eval.lean TRACES`
  after `.raven/raven lean olean` published the audited module. It only decodes the trace
  file, calls the proved `rowStep` and prints one keyed line per row, in the format of the
  Odin replay: `<trace> <row> <op> <arg> v1 ... v37`. Only this file performs IO. Malformed
  input aborts with a nonzero exit.

  Trace file lines: `T <name> <fixture>` starts a trace (fixture 0 zero state, 1 the serial
  boundary); `R <op> <arg>` is one row of the current trace. Blank lines and `#` comments are
  ignored. Rows are numbered from 1 in each trace.
-/
import tests.resident_window.Contract
open Gekko.Resident

def fail (msg : String) : IO α := throw (IO.userError msg)

def cols (s : S) (fx : Nat) : List Nat :=
  [s.ph, s.ehi, s.elo, s.quit, s.xf, s.starts, s.retires, s.begun, s.initE, s.up,
   s.acq, s.rel, s.stopped, s.reason, s.err, s.ncl, s.det, s.out, s.depth, s.timed,
   s.hc, s.nc, s.ended, s.upd, s.endR, s.endE, fx]

def prevCols (s : S) : List Nat :=
  [s.ph, s.quit, s.reason, s.err, s.starts, s.retires, s.ended, s.upd, s.ehi, s.elo]

def joinWith (sep : String) : List String → String
  | [] => ""
  | [x] => x
  | x :: rest => x ++ sep ++ joinWith sep rest

def line (tr : String) (row : Nat) (op : String) (arg : Nat) (p s : S) (fx : Nat) : String :=
  joinWith " " ([tr, toString row, op, toString arg] ++ ((cols s fx ++ prevCols p).map toString))

def known (op : String) : Bool := (rowPrims op 0).isSome

partial def go (ls : List String) (tr : String) (st : Option S) (row : Nat) : IO Unit := do
  match ls with
  | [] => pure ()
  | l :: rest =>
      let t := l.trimAscii.toString
      if t.isEmpty || t.startsWith "#" then
        go rest tr st row
      else
        match t.splitOn " " |>.filter (· ≠ "") with
        | ["T", name, fx] =>
            match fx.toNat? with
            | some 0 => go rest name (some zero) 0
            | some 1 => go rest name (some boundary) 0
            | _ => fail s!"bad fixture in: {t}"
        | ["R", op, a] =>
            match st, a.toNat? with
            | some s, some n =>
                if !known op then fail s!"unknown op in: {t}"
                else
                  let r := rowStep s op n
                  IO.println (line tr (row + 1) op n s r.1 r.2)
                  go rest tr (some r.1) (row + 1)
            | _, _ => fail s!"row outside a trace or bad argument: {t}"
        | _ => fail s!"malformed line: {t}"

def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
      let text ← IO.FS.readFile path
      go (text.splitOn "\n") "" none 0
      pure 0
  | _ => fail "usage: Eval TRACES"
