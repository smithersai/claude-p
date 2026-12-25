#!/bin/sh
# Build web/claude-p.wasm from this checkout's src/. Needs Zig 0.17.1 only:
# the PTY dependency (zmux) is never reached, so an empty module stands in.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
src=${CLAUDE_P_SRC:-$here/../../src}
"${ZIG_BIN:-zig}" build-exe -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic \
  --cache-dir "${ZIG_LOCAL_CACHE_DIR:-$here/.zig-cache}" \
  --dep claude_p -Mroot="$here/engine/wasm.zig" \
  --dep zmux --dep repeat --dep platform -Mclaude_p="$src/root.zig" \
  -Mzmux="$here/engine/no_pty.zig" -Mrepeat="$src/repeat.zig" -Mplatform="$src/platform.zig" \
  -femit-bin="$here/web/claude-p.wasm"
