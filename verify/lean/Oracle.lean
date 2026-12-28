import ClaudePFormal
import ClaudePVerify.Paste
import ClaudePVerify.Terminal
import ClaudePVerify.Dialog
import ClaudePVerify.Hook
import ClaudePVerify.Path
import ClaudePVerify.Queue
import ClaudePVerify.Transcript
import ClaudePVerify.StreamJson
import ClaudePVerify.StopScan

/-!
Executable models for `verify/differential.py`, which compares each line
against the production Zig code built from `verify/oracle.zig` across the
differential modes covering every executable formal model.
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

def decodeAsciiHex (hex : String) : String :=
  String.ofList ((decodeHex hex.toList).map Char.ofNat)

def parseNatSimple (s : String) : Nat :=
  s.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0

def splitOn (sep : Char) (s : String) : List String :=
  let rec go (cur : List Char) : List Char → List String
    | [] => [String.ofList cur.reverse]
    | c :: rest =>
      if c == sep then String.ofList cur.reverse :: go [] rest
      else go (c :: cur) rest
  go [] s.toList

def kindOfNat : Nat → Dialog.DialogKind
  | 1 => .trust
  | 2 => .bypassPermissions
  | 3 => .devChannels
  | _ => .none

def selOfNat : Nat → Dialog.DialogSelection
  | 0 => .affirmative
  | 1 => .negative
  | _ => .unknown

def lastOfNat : Nat → Dialog.DialogAction
  | 1 => .confirm
  | 2 => .moveUp
  | 3 => .moveDown
  | 4 => .digit 50
  | 5 => .settled
  | _ => .none

def formatDialogAction : Dialog.DialogAction → String
  | .none => "none"
  | .confirm => "confirm"
  | .moveUp => "move_up"
  | .moveDown => "move_down"
  | .digit d => s!"digit:{d}"
  | .settled => "settled"

def formatHookEvent : Hook.HookEvent → String
  | .sessionStart => "session_start"
  | .userPromptSubmit => "user_prompt_submit"
  | .stop => "stop"
  | .stopFailure => "stop_failure"
  | .permissionRequest => "permission_request"
  | .unknown => "unknown"

def answerDec (input : String) : Option String :=
  match splitOn ':' input with
  | [r, c, hex] =>
    let st : Terminal.State := { rows := parseNatSimple r, cols := parseNatSimple c }
    let result := Terminal.feed st (decodeHex hex.toList)
    some (encodeHex result.2 ++ ":" ++ encodeHex result.1.carry)
  | _ => none

def answerDialogAction (input : String) : Option String :=
  match splitOn ':' input with
  | [k, s, d, b, l] =>
    let dn := parseNatSimple d
    let analysis : Dialog.DialogAnalysis := {
      selection := selOfNat (parseNatSimple s)
      affirmativeDigit := if dn == 0 then none else some dn
      affirmativeBelow := parseNatSimple b != 0
    }
    some (formatDialogAction (Dialog.chooseDialogAction (kindOfNat (parseNatSimple k)) analysis (lastOfNat (parseNatSimple l))))
  | _ => none

def answerDialogConfirm (input : String) : Option String :=
  match splitOn ':' input with
  | [k, sk, modeHex, argsHex] =>
    let mode := if modeHex == "-" then none else some (decodeAsciiHex modeHex)
    let extra :=
      if argsHex == "-" then []
      else (splitOn ',' argsHex).map decodeAsciiHex
    let opts : Dialog.ConfirmOpts := {
      permissionMode := mode
      skipPermissions := sk == "1"
      extraArgs := extra
    }
    some (if Dialog.dialogConfirmAllowed opts (kindOfNat (parseNatSimple k)) then "1" else "0")
  | _ => none

def answerHookNonce (input : String) : Option String :=
  match splitOn ':' input with
  | [nonceHex, lineHex] =>
    match Hook.parseLineWithNonce (decodeHex lineHex.toList) (decodeHex nonceHex.toList) with
    | none => some "none"
    | some (ev, payload) => some s!"{formatHookEvent ev}:{encodeHex payload}"
  | _ => none

def answerQueue (input : String) : Option String :=
  let ops := if input == "-" then [] else splitOn ',' input
  let (q, revRes) := ops.foldl
    (fun (st : Queue.Queue × List String) (op : String) =>
      let (cur, acc) := st
      match op.toList with
      | '+' :: digits =>
        let sz := parseNatSimple (String.ofList digits)
        let (nxt, ok) := Queue.push cur sz
        (nxt, (if ok then "1" else "0") :: acc)
      | '-' :: _ =>
        let (nxt, got) := Queue.pop cur
        let label := match got with | none => "none" | some n => toString n
        (nxt, label :: acc)
      | _ => (cur, acc))
    (Queue.empty, [])
  let joined := String.intercalate "," revRes.reverse
  some s!"{joined}:{q.items.length}:{q.bytes}"

def answerUsage (input : String) : Option String :=
  match splitOn ':' input with
  | [lhs, rhs] =>
    match splitOn ',' lhs, splitOn ',' rhs with
    | [a0, a1, a2, a3], [b0, b1, b2, b3] =>
      let u1 : Transcript.Usage := {
        input := parseNatSimple a0, output := parseNatSimple a1,
        cacheRead := parseNatSimple a2, cacheCreation := parseNatSimple a3
      }
      let u2 : Transcript.Usage := {
        input := parseNatSimple b0, output := parseNatSimple b1,
        cacheRead := parseNatSimple b2, cacheCreation := parseNatSimple b3
      }
      let r := u1.add u2
      some s!"{r.input},{r.output},{r.cacheRead},{r.cacheCreation}"
    | _, _ => none
  | _ => none

def formatDialogKind : Dialog.DialogKind → String
  | .none => "none"
  | .trust => "trust"
  | .bypassPermissions => "bypass_permissions"
  | .devChannels => "dev_channels"

def answerStopMatch (input : String) : Option String :=
  match splitOn ':' input with
  | [finalHex, stopHex] =>
    let finalBytes := decodeHex finalHex.toList
    let stopOpt := if stopHex == "-" then none else some (decodeHex stopHex.toList)
    some (if StopScan.finalTextMatchesStop finalBytes stopOpt then "1" else "0")
  | _ => none

def answerStreamTypeMatch (input : String) : Option String :=
  let pieces :=
    if input == "-" then []
    else (splitOn ',' input).map (fun h => decodeHex h.toList)
  let target := Dialog.asciiBytes "result"
  some (if StreamJson.consumeStringMatches pieces target then "1" else "0")

/-- One byte describes a JSONL record generated by the differential runner.
The high two bits are a UUID slot, then the kind, then an amount code. -/
def accountingRecord (byte : Nat) : Transcript.Record :=
  let uuid := if byte / 64 = 0 then none else some (toString (byte / 64))
  let amount := match byte % 16 with
    | 13 => none
    | 14 => some (Transcript.u64Max - 1)
    | 15 => some Transcript.u64Max
    | n => some n
  let kind : Transcript.Change := match (byte / 16) % 4 with
    | 0 => .named true amount
    | 1 => .named false amount
    | 2 => .anonymous amount
    | _ => .result amount
  (uuid, kind)

def answerAccounting (input : String) : String :=
  let rows := (decodeHex input.toList).map accountingRecord
  let initial : Transcript.Accounting := ([], {})
  let data := (rows.foldl Transcript.ingest initial).2
  s!"{Transcript.reported data},{Transcript.turns data}"

def answer (mode input : String) : Option String :=
  if mode = "flag" then some (if ClaudePFormal.isRejectedFlag input then "1" else "0")
  else if mode = "env" then some (if ClaudePFormal.shouldStripChildEnv input then "1" else "0")
  else if mode = "paste" then some (encodeHex (Paste.emit 0 (decodeHex input.toList)))
  else if mode = "dec" then answerDec input
  else if mode = "strip_csi" then some (encodeHex (Dialog.stripCsi (decodeHex input.toList)))
  else if mode = "dialog_classify" then some (formatDialogKind (Dialog.classifyDialog (decodeHex input.toList)))
  else if mode = "dialog_action" then answerDialogAction input
  else if mode = "dialog_confirm" then answerDialogConfirm input
  else if mode = "hook_nonce" then answerHookNonce input
  else if mode = "json_depth" then some (toString (Hook.jsonNestingDepth (decodeHex input.toList)))
  else if mode = "transcript_path" then some (if Path.validateTranscriptPath (decodeHex input.toList) then "1" else "0")
  else if mode = "queue" then answerQueue input
  else if mode = "stop_length" then
    some (toString (Transcript.stopLength (input.toList.map (· == '1'))))
  else if mode = "accounting" then some (answerAccounting input)
  else if mode = "usage" then answerUsage input
  else if mode = "stop_match" then answerStopMatch input
  else if mode = "stream_type_match" then answerStreamTypeMatch input
  else none

def main (args : List String) : IO UInt32 := do
  match args with
  | mode :: inputs =>
    for input in inputs do
      match answer mode input with
      | some line => IO.println line
      | none =>
        IO.eprintln s!"invalid input or unknown mode {mode}"
        return 2
    return 0
  | [] =>
    IO.eprintln "usage: oracle <mode> <input>..."
    return 2
