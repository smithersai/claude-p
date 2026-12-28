// The best a page could do without the product's code: the rules published in
// docs/src/content/docs/reference/cli.mdx at e7c3b55, hand-written in JavaScript.
// Where the page is silent, this takes the reading most favorable to it.

const REFUSED = ['-p', '--print', '--settings', '--bare', '--safe-mode', '--no-session-persistence', '--input-format', '--json-schema', '--max-budget-usd', '--max-turns', '--fallback-model', '--include-partial-messages', '--forward-subagent-text', '--replay-user-messages', '--verbose-thinking'];
const VALUE = ['--output-format', '--model', '--permission-mode', '--system-prompt', '--append-system-prompt', '--setting-sources', '--extra-hook', '--setting-json', '--resume', '-r', '--session-id', '-n', '--name', '--cwd', '--input-file', '--timeout', '--idle-timeout', '--transcript-idle-timeout'];
const VARIADIC = ['--allowedTools', '--allowed-tools', '--disallowedTools', '--disallowed-tools', '--add-dir', '--mcp-config'];
const FLAG = ['--dangerously-skip-permissions', '--continue', '-c', '--verbose', '--debug'];
const BOOLEAN = ['--allow-dangerously-skip-permissions', '--ax-screen-reader', '--background', '--bg', '--brief', '--chrome', '--no-chrome', '--dangerously-skip-permissions', '--desktop', '--disable-slash-commands', '--exclude-dynamic-system-prompt-sections', '--fork-session', '--ide', '--include-hook-events', '--mcp-debug', '--restricted', '--strict-mcp-config', '--tmux'];

const refused = { outcome: 'refused', prompt: null };

export function byTheDocs(argv, terminal) {
  const daemon = argv[0] === 'daemon';
  const args = daemon ? argv.slice(1) : argv;
  let prompt = null;
  let ended = false;
  const seen = {};
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    const eq = arg.indexOf('=');
    const name = eq > 0 ? arg.slice(0, eq) : arg;
    if (!ended && arg === '--') ended = true;
    else if (ended || !arg.startsWith('-') || arg === '-') {
      if (prompt !== null) return refused;
      prompt = arg;
    } else if (REFUSED.includes(name)) return refused;
    else if (arg === '-h' || arg === '--help') seen.info ??= 'help';
    else if (arg === '-v' || arg === '--version') seen.info ??= 'version';
    else if (VALUE.includes(name)) {
      const value = eq > 0 ? arg.slice(eq + 1) : args[(i += 1)];
      if (value === undefined || !valid(name, value)) return refused;
      seen[name] = value;
    } else if (VARIADIC.includes(name)) {
      if (eq > 0) continue;
      if (args[i + 1] === undefined || args[i + 1].startsWith('-')) return refused;
      while (args[i + 1] !== undefined && !args[i + 1].startsWith('-')) i += 1;
    } else if (FLAG.includes(arg)) seen[arg] = true;
    else if (arg.startsWith('--') && eq < 0 && !BOOLEAN.includes(arg) && args[i + 1] !== undefined && !args[i + 1].startsWith('-')) i += 1;
  }
  const format = seen['--output-format'];
  if (daemon && (prompt !== null || seen['--input-file'] !== undefined || format === 'text' || format === 'json')) return refused;
  if (seen.info) return { outcome: seen.info, prompt: null };
  if (daemon) return { outcome: 'runs', prompt: null };
  if (format === 'stream-json' && !seen['--verbose']) return refused;
  if (prompt !== null && seen['--input-file'] !== undefined) return refused;
  if (prompt === null && seen['--input-file'] === undefined && terminal) return refused;
  if (prompt === '' && terminal) return refused;
  return { outcome: 'runs', prompt };
}

function valid(name, value) {
  if (name === '--output-format') return ['text', 'json', 'stream-json'].includes(value);
  if (/timeout$/.test(name)) return /^\d+$/.test(value);
  if (name === '--extra-hook') return /^[^=]+=./s.test(value);
  if (name !== '--setting-json') return true;
  try {
    const parsed = JSON.parse(value);
    return typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed) && parsed.disableAllHooks !== true;
  } catch {
    return false;
  }
}
