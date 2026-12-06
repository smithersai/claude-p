import ClaudePFormal
import ClaudePVerify.Paste

/-!
Executable models for `verify/differential.py`, which compares each line
against the production Zig code built from `verify/oracle.zig`.
-/

open ClaudePVerify

def hexValue (c : Char) : Nat :=
  if c.isDigit then c.toNat - 48 else c.toNat - 87

def decodeHex : List Char → List Nat
  | a :: b :: rest => (hexValue a * 16 + hexValue b) :: decodeHex rest
  | _ => []

def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat (n + 48) else Char.ofNat (n + 87)

def encodeHex (bytes : List Nat) : String :=
  bytes.foldl (fun s b => (s.push (hexDigit (b / 16))).push (hexDigit (b % 16))) ""

def answer (mode input : String) : Option String :=
  if mode = "flag" then some (if ClaudePFormal.isRejectedFlag input then "1" else "0")
  else if mode = "env" then some (if ClaudePFormal.shouldStripChildEnv input then "1" else "0")
  else if mode = "paste" then some (encodeHex (Paste.emit 0 (decodeHex input.toList)))
  else none

def main (args : List String) : IO UInt32 := do
  match args with
  | mode :: inputs =>
    for input in inputs do
      match answer mode input with
      | some line => IO.println line
      | none =>
        IO.eprintln s!"unknown mode {mode}"
        return 2
    return 0
  | [] =>
    IO.eprintln "usage: oracle <flag|env|paste> <input>..."
    return 2
