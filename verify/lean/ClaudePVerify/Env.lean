import ClaudePFormal

/-!
# Child environment (`src/driver/spawn.zig`)

`ClaudePFormal` proves the nested-session markers are stripped. This module
proves the filter is targeted: provider credentials and routing variables
that share the `CLAUDE_CODE_` prefix survive, and the child environment is
never more than two entries larger than the parent's.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Env

open ClaudePFormal

set_option maxRecDepth 8192 in
/-- OAuth, Bedrock, Vertex, Foundry and API-key variables are not stripped. -/
theorem auth_env_preserved :
    shouldStripChildEnv "CLAUDE_CODE_OAUTH_TOKEN" = false ∧
    shouldStripChildEnv "CLAUDE_CODE_USE_BEDROCK" = false ∧
    shouldStripChildEnv "CLAUDE_CODE_USE_VERTEX" = false ∧
    shouldStripChildEnv "CLAUDE_CODE_USE_FOUNDRY" = false ∧
    shouldStripChildEnv "ANTHROPIC_API_KEY" = false ∧
    shouldStripChildEnv "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE" = false := by
  decide

set_option maxRecDepth 8192 in
/-- Near-miss names of the exact markers are kept. -/
theorem marker_lookalikes_preserved :
    shouldStripChildEnv "CLAUDECODE_X" = false ∧
    shouldStripChildEnv "AI_AGENT_NAME" = false ∧
    shouldStripChildEnv "CLAUDE_CODE_SESSION" = false ∧
    shouldStripChildEnv "CLAUDE_CODE_SESSION_" = true ∧
    shouldStripChildEnv "claude_code_session_id" = false := by
  decide

/-- The child environment adds at most `TERM` and the persistence variable. -/
theorem buildChildEnv_length_le (env : List (String × String)) :
    (buildChildEnv env).length ≤ env.length + 2 := by
  have h := List.length_filter_le (fun kv : String × String => !isDroppedEnvKey kv.1) env
  simp only [buildChildEnv]
  split <;> simp only [List.length_append, List.length_cons, List.length_nil] <;> omega

end ClaudePVerify.Env
