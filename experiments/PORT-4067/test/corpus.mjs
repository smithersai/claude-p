// Shared inputs. `use` is what a reader would paste; `want` is what they need to
// learn, written from SPEC.md and docs/ before any engine ran on it.
// prompt: what reaches claude. null: none. refused: exit 2 before claude starts.

export const PASTED = [
  { use: `claude -p "Summarize the README"`, want: { refused: true, fixed: 'Summarize the README' } },
  { use: `claude-p "Summarize the README"`, want: { prompt: 'Summarize the README' } },
  { use: `claude-p --allowedTools Read "Fix the bug"`, want: { prompt: null, fixed: 'Fix the bug' } },
  { use: `claude-p "Fix the bug" --allowedTools Read Bash`, want: { prompt: 'Fix the bug' } },
  { use: `claude-p --allowedTools=Read "Fix the bug"`, want: { prompt: 'Fix the bug' } },
  { use: `claude-p --allowedTools Read -- "Fix the bug"`, want: { prompt: 'Fix the bug' } },
  { use: `claude-p --add-dir ../lib "Compare both"`, want: { prompt: null, fixed: 'Compare both' } },
  { use: `claude-p --mcp-config a.json b.json "Use both"`, want: { prompt: null, fixed: 'Use both' } },
  { use: `claude-p --effort high "Fix the bug"`, want: { prompt: 'Fix the bug' } },
  { use: `claude-p --future-switch "Fix the bug"`, want: { prompt: null, fixed: 'Fix the bug' } },
  { use: `claude-p --strict-mcp-config "Fix the bug"`, want: { prompt: 'Fix the bug' } },
  { use: `claude-p --fork-session --resume abc "Go on"`, want: { prompt: 'Go on' } },
  { use: `claude-p --resume abc --fork-session "Go on"`, want: { prompt: 'Go on' } },
  { use: `claude-p -c "Go on"`, want: { prompt: 'Go on' } },
  { use: `claude -pc "Go on"`, want: { refused: true, fixed: 'Go on' } },
  { use: `claude -cp "Go on"`, want: { refused: true, fixed: 'Go on' } },
  { use: `claude -p fix the bug`, want: { refused: true, fixed: 'fix the bug' } },
  { use: `claude -p --output-format json "List TODOs"`, want: { refused: true, fixed: 'List TODOs' } },
  { use: `claude-p --output-format stream-json "List TODOs"`, want: { refused: true, fixed: 'List TODOs' } },
  { use: `claude-p --output-format yaml "List TODOs"`, want: { refused: true } },
  { use: `claude -p --max-turns 3 "List TODOs"`, want: { refused: true, fixed: 'List TODOs', cost: true } },
  { use: `claude -p --max-budget-usd=2 "List TODOs"`, want: { refused: true, fixed: 'List TODOs', cost: true } },
  { use: `claude -p --json-schema '{"type":"object"}' "List TODOs"`, want: { refused: true, fixed: 'List TODOs', cost: true } },
  { use: `claude -p --fallback-model haiku --model opus "List TODOs"`, want: { refused: true, fixed: 'List TODOs', cost: true } },
  { use: `claude -p --settings ./s.json "List TODOs"`, want: { refused: true, fixed: 'List TODOs', cost: true } },
  { use: `claude-p --timeout 10m "List TODOs"`, want: { refused: true } },
  { use: `claude-p --extra-hook Stop "List TODOs"`, want: { refused: true } },
  { use: `claude-p --extra-hook 'Stop=say done' "List TODOs"`, want: { prompt: 'List TODOs' } },
  { use: `claude-p --setting-json '{"disableAllHooks":true}' "List TODOs"`, want: { refused: true } },
  { use: `claude-p --setting-json '{"model":' "List TODOs"`, want: { refused: true } },
  { use: `claude-p --setting-json '{"model":"opus"}' "List TODOs"`, want: { prompt: 'List TODOs' } },
  { use: `claude-p -n nightly "List TODOs"`, want: { prompt: 'List TODOs' } },
  { use: `claude-p --system-prompt -- "List TODOs"`, want: { prompt: 'List TODOs' } },
  { use: `claude-p --allowedTools -- "List TODOs"`, want: { refused: true } },
  { use: `claude-p -- --help`, want: { prompt: '--help' } },
  { use: `claude-p "one" "two"`, want: { refused: true, fixed: 'one two' } },
  { use: `claude-p --model`, want: { refused: true } },
  { use: `claude-p --model= "List TODOs"`, want: { prompt: 'List TODOs' } },
  { use: `claude-p daemon --output-format json`, want: { refused: true } },
  { use: `claude-p daemon "List TODOs"`, want: { refused: true } },
  { use: `claude-p daemon --verbose`, want: { prompt: null, daemon: true } },
];

const WORDS = [
  'daemon', '--', '-', '', 'Fix the bug', 'Read', 'a=b', 'opus', '10', '-5', 'json', 'text', 'stream-json', '{"a":1}', '[]', 'Stop=true',
  'é✓', "it's", '--model', '--model=opus', '--output-format', '--output-format=json', '--output-format=stream-json', '--verbose', '-c',
  '-r', '--resume', '--allowedTools', '--allowed-tools=Read', '--disallowedTools', '--add-dir', '--add-dir=x', '--mcp-config', '-n', '--name=x',
  '--timeout', '--timeout=0', '--idle-timeout', '--extra-hook', '--setting-json', '--session-id', '--system-prompt', '--append-system-prompt=',
  '--permission-mode', '--setting-sources', '-p', '--print', '-pc', '-dp', '-x', '--settings={}', '--max-turns', '--json-schema', '--bare',
  '--ide', '--fork-session', '--unknown', '--unknown=1', '--effort', '--debug', '--dangerously-skip-permissions', '-h', '--version',
];

/** Small seeded generator, so every reported mismatch can be replayed. */
export function random(seed) {
  let s = seed >>> 0;
  return (n) => {
    s = (s + 0x6d2b79f5) >>> 0;
    let t = Math.imul(s ^ (s >>> 15), s | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
}

export function randomArgs(pick) {
  return Array.from({ length: 1 + pick(7) }, () => WORDS[pick(WORDS.length)]);
}
