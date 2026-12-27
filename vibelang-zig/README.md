# VibeLang Zig pilot for claude-p

The [manifest](../vibelang-zig.json) describes 2 regions on [the baseline](https://github.com/smithersai/claude-p/tree/27a24e0fc6f60b9652a9ed20fe6409ac9cadb985). Each declaration expands into the existing Zig at the specified lines. This is an opt-in experiment. The ordinary build still uses the tracked Zig directly.

## Reproduce

Use Python 3.9+ and a checkout of [VibeLang Zig at 41eb0f7f](https://github.com/smithersai/vibelang-zig/tree/41eb0f7f1dfc2427eae6dc1be5583203c5cd0396). Access to the toolkit is required. Set `KIT` to that checkout and run these commands at the root of this project.

```sh
export PYTHONPATH="$KIT"
python3 -m vibelang_zig check vibelang-zig.json
python3 -m vibelang_zig recover vibelang-zig.json
python3 -m vibelang_zig render vibelang-zig.json src/args/flags.zig | cmp - src/args/flags.zig
(cd "$KIT" && npm ci --ignore-scripts)
python3 -m vibelang_zig measure vibelang-zig.json | node "$KIT/count.cjs"
```

## Evidence

- `src/args/flags.zig` passed Zig 0.17.1 `ast-check`.

Both forward and reverse passes reproduced the sampled code byte for byte. A repeat pass gave the same declarations. The checks cover syntax and generation. Run the normal project tests before switching a build to generated code.

| o200k_base tokens | Raw | Without source comments |
| --- | ---: | ---: |
| Original regions | 335 | 335 |
| Unique declaration files | 206 | 206 |
| Project manifest | 230 | 230 |

The authored input including the manifest uses **101 more tokens**. Counts use js-tiktoken 1.0.21. They exclude these notes, tooling, prompts and generated output. Checking both representations into this branch increases repository size.

## Checks and next test

- Forms with uniqueness checks — option, spelling.
- Reference checks — spelling.option→option.

Test canonical and alias spellings with positive, missing-value and unsupported flag cases. Keep help text consistent with the accepted flag set.

To roll back the experiment, remove `vibelang-zig.json` and this pilot directory. No project build changes are needed.
