// Loads claude-p.wasm, which is the CLI's own parsing code. It has no imports,
// so it cannot read files, start processes, or use the network.

export async function loadEngine(bytes) {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  const { memory, reserve, outputPtr, command, frames, result } = instance.exports;
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();

  const call = (text, run) => {
    const input = encoder.encode(text);
    const at = reserve(input.length) >>> 0;
    if (at === 0) throw new Error('The input is too large to check in this browser.');
    new Uint8Array(memory.buffer, at, input.length).set(input);
    const status = run();
    const length = status < 0 ? -1 - status : status;
    const out = decoder.decode(new Uint8Array(memory.buffer, outputPtr() >>> 0, length));
    if (status < 0) throw Object.assign(new Error(out), { code: out });
    return out;
  };

  return {
    /** What claude-p does with these arguments. `terminal`: stdin is a TTY. */
    command(args, terminal = true) {
      if (args.some((a) => a.includes('\0'))) throw new Error('An argument cannot contain NUL.');
      return JSON.parse(call(args.map((a) => a + '\0').join(''), () => command(terminal)));
    },
    /** What `claude-p daemon` does with each line of `text`. */
    frames: (text) => JSON.parse(call(text, frames)),
    /** Stdout for a turn with transcript `text`. */
    result: (text, format = 'json') => call(text, () => result(['text', 'json', 'stream-json'].indexOf(format))),
  };
}
