import ClaudePFormal

/-!
# CLI flag tables (`src/args/flags.zig`)

`ClaudePFormal` proves `isRejectedFlag` sound and complete. This module
checks how the rejection table interacts with the other flag tables `parse`
consults, so a wrapper-owned flag can never be shadowed by a rejection.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Args

open ClaudePFormal

/-- `value_flag_table` spellings. -/
def valueFlags : List String :=
  [ "--output-format", "--model", "--permission-mode", "--system-prompt"
  , "--append-system-prompt", "--setting-sources", "--resume", "-r", "--session-id"
  , "--cwd", "--input-file", "--timeout", "--idle-timeout", "--transcript-idle-timeout"
  , "--extra-hook", "--setting-json", "--backend" ]

/-- `known_boolean_long_flags`. -/
def knownBooleans : List String :=
  [ "--allow-dangerously-skip-permissions", "--ax-screen-reader", "--background", "--bare"
  , "--bg", "--brief", "--chrome", "--no-chrome", "--dangerously-skip-permissions"
  , "--desktop", "--disable-slash-commands", "--exclude-dynamic-system-prompt-sections"
  , "--fork-session", "--ide", "--include-hook-events", "--mcp-debug", "--restricted"
  , "--safe-mode", "--strict-mcp-config", "--tmux" ]

set_option maxRecDepth 8192 in
/-- No wrapper-owned value flag is rejected, bare or with an inline value. -/
theorem value_flags_not_rejected :
    valueFlags.all (fun f => !isRejectedFlag f && !isRejectedFlag (f ++ "=x")) = true := by
  decide

set_option maxRecDepth 8192 in
/-- `--bare` and `--safe-mode` are the only boolean passthrough flags `parse` refuses. -/
theorem rejected_booleans_exact :
    knownBooleans.filter isRejectedFlag = ["--bare", "--safe-mode"] := by
  decide

set_option maxRecDepth 8192 in
/-- The short resume and continue flags pass. Bundling `p` into them is rejected. -/
theorem short_flags :
    isRejectedFlag "-r" = false ∧ isRejectedFlag "-c" = false ∧
    isRejectedFlag "-rp" = true ∧ isRejectedFlag "-cp=x" = true ∧
    isRejectedFlag "--p" = false ∧ isRejectedFlag "p" = false ∧ isRejectedFlag "" = false := by
  decide

end ClaudePVerify.Args
