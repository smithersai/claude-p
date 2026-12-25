// Reads a pasted shell line the way sh splits it, without running anything.
// Values only a shell can know ($VAR, globs, substitutions) stay as written and
// are marked, and syntax this file does not model throws instead of guessing.

export class ShellError extends Error {
  name = 'ShellError';
}

const SPACE = /[ \t\r]/;
const EXPANDS = /[A-Za-z0-9_{(@*#?$!-]/;

/**
 * Split `text` into simple commands. Each word has its value, its source span,
 * `gap` (where the whitespace before it starts), and what a shell might change.
 */
export function readShell(text) {
  const commands = [];
  let command = newCommand(false);
  let word = null;
  let i = 0;
  let lastEnd = 0;

  const open = () => (word ??= { value: '', start: i, gap: lastEnd, dynamic: false, splits: false, quoted: false, subs: [] });
  const close = () => {
    if (!word) return;
    word.end = lastEnd = i;
    command.words.push(word);
    word = null;
  };
  const finish = (piped) => {
    close();
    if (command.words.length > 0) commands.push(command);
    command = newCommand(piped);
  };

  while (i < text.length) {
    const c = text[i];
    if (c === '\\' && text[i + 1] === '\n') {
      i += 2;
    } else if (SPACE.test(c)) {
      close();
      i += 1;
    } else if (c === '\n') {
      finish(false);
      lastEnd = i += 1;
    } else if (c === '#' && !word) {
      while (i < text.length && text[i] !== '\n') i += 1;
    } else if (c === "'") {
      const end = text.indexOf("'", i + 1);
      if (end < 0) throw new ShellError("A single quote (') is never closed.");
      open().value += text.slice(i + 1, end);
      word.quoted = true;
      i = end + 1;
    } else if (c === '"') {
      open().quoted = true;
      i = readDouble(text, i + 1, word);
    } else if (c === '\\') {
      if (i + 1 >= text.length) throw new ShellError('The command ends in a backslash.');
      open().value += text[i + 1];
      word.quoted = true;
      i += 2;
    } else if (c === '$' || c === '`') {
      if (text[i + 1] === "'" && c === '$') throw new ShellError("$'…' quoting is not supported here.");
      const end = readExpansion(text, i, open());
      if (end > i + 1) word.splits = true;
      i = end;
    } else if (c === '<' || c === '>') {
      i = readRedirect(i);
    } else if (c === '|' || c === '&' || c === ';') {
      const double = text[i + 1] === c;
      const pipe = c === '|' && !double;
      finish(pipe);
      i += double || (pipe && text[i + 1] === '&') ? 2 : 1;
      lastEnd = i;
    } else if (c === '(' || c === ')') {
      throw new ShellError(
        word ? `Quote the word that starts with “${word.value}”: the shell treats a bare ${c} as syntax.` : 'Subshells are not supported here.',
      );
    } else {
      open().value += c;
      if (c === '*' || c === '?' || c === '[' || (c === '{' && /^[^\s}]*(,|\.\.)[^\s}]*\}/.test(text.slice(i + 1)))) word.splits = true;
      if (c === '~' && word.start === i) word.dynamic = true;
      i += 1;
    }
  }
  finish(false);
  return commands;

  function readRedirect(at) {
    const op = text[at];
    let fd = op === '<' ? '0' : '1';
    if (word && !word.quoted && /^\d+$/.test(word.value)) {
      fd = word.value;
      word = null;
    }
    close();
    if (text.startsWith('<<', at) && text[at + 2] !== '<') throw new ShellError('Here-documents (<<) are not supported here. Pipe the text or use --input-file.');
    if (text[at + 1] === '(') throw new ShellError('Process substitution is not supported here.');
    if (op === '<' && fd === '0') command.stdin = true;
    i = at + /^(<<<|<&|<>|<|>>|>&|>\||>)/.exec(text.slice(at))[0].length;
    while (SPACE.test(text[i] ?? '')) i += 1;
    // The target is an ordinary word: read it with the same rules, then drop it.
    const rest = text.slice(i);
    const length = targetLength(rest);
    if (length === 0) throw new ShellError(`Nothing follows the ${op} redirection.`);
    i += length;
    lastEnd = i;
    return i;
  }
}

function newCommand(piped) {
  return { words: [], stdin: piped };
}

function targetLength(rest) {
  const scratch = { value: '', subs: [] };
  let j = 0;
  while (j < rest.length && !/[\s;|&<>()]/.test(rest[j])) {
    if (rest[j] === "'") {
      const end = rest.indexOf("'", j + 1);
      if (end < 0) throw new ShellError("A single quote (') is never closed.");
      j = end + 1;
    } else if (rest[j] === '"') j = readDouble(rest, j + 1, scratch);
    else if (rest[j] === '$' || rest[j] === '`') j = readExpansion(rest, j, scratch);
    else j += rest[j] === '\\' ? 2 : 1;
  }
  return Math.min(j, rest.length);
}

function readDouble(text, i, word) {
  while (i < text.length) {
    const c = text[i];
    if (c === '"') return i + 1;
    if (c === '\\' && i + 1 < text.length) {
      const next = text[i + 1];
      if (next !== '\n') word.value += '$`"\\'.includes(next) ? next : c + next;
      i += 2;
    } else if (c === '$' || c === '`') {
      i = readExpansion(text, i, word);
    } else {
      word.value += c;
      i += 1;
    }
  }
  throw new ShellError('A double quote (") is never closed.');
}

/** Copy `$…` or `` `…` `` verbatim; a lone `$` is literal. */
function readExpansion(text, i, word) {
  if (text[i] === '$' && !EXPANDS.test(text[i + 1] ?? '')) {
    word.value += '$';
    return i + 1;
  }
  let end;
  if (text[i] === '`') {
    end = i + 1;
    while (end < text.length && text[end] !== '`') end += text[end] === '\\' ? 2 : 1;
    if (end >= text.length) throw new ShellError('A backtick is never closed.');
    word.subs.push({ text: text.slice(i + 1, end), offset: i + 1 });
    end += 1;
  } else if (text[i + 1] === '(' || text[i + 1] === '{') {
    end = matching(text, i + 1);
    if (text[i + 1] === '(' && text[i + 2] !== '(') word.subs.push({ text: text.slice(i + 2, end - 1), offset: i + 2 });
  } else {
    end = i + 1 + /^([A-Za-z_][A-Za-z0-9_]*|.)/s.exec(text.slice(i + 1))[0].length;
  }
  word.value += text.slice(i, end);
  word.dynamic = true;
  return end;
}

function matching(text, at) {
  const [up, down] = text[at] === '(' ? '()' : '{}';
  let depth = 0;
  const scratch = { value: '', subs: [] };
  for (let i = at; i < text.length; ) {
    const c = text[i];
    if (c === '\\') i += 2;
    else if (c === "'") {
      const end = text.indexOf("'", i + 1);
      if (end < 0) break;
      i = end + 1;
    } else if (c === '"') i = readDouble(text, i + 1, scratch);
    else {
      if (c === up) depth += 1;
      if (c === down && --depth === 0) return i + 1;
      i += 1;
    }
  }
  throw new ShellError(`A $${up} is never closed.`);
}

const PREFIX = new Set(['env', 'exec', 'command', 'time', 'nohup', 'npx', 'bunx', 'pnpm', 'dlx', 'npm', 'timeout', 'then', 'do', 'else', 'if', 'while', '!', '{', '--', '-y', '--yes']);

/** First `claude` or `claude-p` invocation in `text`, or null. */
export function findInvocation(text, offset = 0, inheritedStdin = false) {
  for (const command of readShell(text)) {
    const stdin = command.stdin || inheritedStdin;
    const at = command.words.findIndex((w) => programName(w.value));
    const plain = command.words.slice(0, at).every((w) => PREFIX.has(w.value) || /^[A-Za-z_]\w*=/.test(w.value) || /^\d+[smh]?$/.test(w.value));
    if (at >= 0 && plain) {
      const shift = (w) => ({ ...w, start: w.start + offset, end: w.end + offset, gap: w.gap + offset });
      return { program: shift(command.words[at]), name: programName(command.words[at].value), args: command.words.slice(at + 1).map(shift), stdin };
    }
    for (const word of command.words) {
      for (const sub of word.subs) {
        const found = findInvocation(sub.text, offset + sub.offset, stdin);
        if (found) return found;
      }
    }
  }
  return null;
}

function programName(value) {
  return /(?:^|\/)(claude-p|claude)(?:@[\w.-]+)?$/.exec(value)?.[1] ?? null;
}

/** Quote `value` as one shell word, leaving plain words bare. */
export function quote(value) {
  return /^[\w@%+=:,./-]+$/.test(value) ? value : `'${value.replaceAll("'", "'\\''")}'`;
}
