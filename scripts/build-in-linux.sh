#!/bin/sh
# Build all 4 prebuilt claude-p targets inside a Linux container and emit
# gzipped assets and SHA256SUMS to release-assets/. Zig's bundled macOS
# libSystem stub lets the darwin targets cross-compile without an SDK.
# Supply SOURCE_REVISION with the full commit ID of the mounted source.
# Afterwards, on the host, write checksums.json from these assets with:
#   node scripts/publish.mjs --from-assets --local-only --skip-git
set -e
: "${SOURCE_REVISION:?Set SOURCE_REVISION to the full source commit ID}"

ZIG_VERSION=0.17.1
# Official SHA-256 digests from https://ziglang.org/download/index.json
# ("0.17.1" -> "<arch>-linux" -> "shasum").
case "$(uname -m)" in
  aarch64|arm64) ZARCH=aarch64; ZIG_SHA256=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
  x86_64|amd64)  ZARCH=x86_64;  ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
  *) echo "unsupported container arch $(uname -m)"; exit 1 ;;
esac

echo "=== installing toolchain (apk) ==="
apk add --no-cache build-base curl tar xz git >/dev/null

echo "=== fetching zig ${ZIG_VERSION} (${ZARCH}-linux) ==="
mkdir -p /opt/zig
curl -fL --proto '=https' --tlsv1.2 "https://ziglang.org/download/${ZIG_VERSION}/zig-${ZARCH}-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz
echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - || { echo "zig tarball SHA-256 mismatch"; rm -f /tmp/zig.tar.xz; exit 1; }
tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1
export PATH="/opt/zig:$PATH"
zig version

cd /src
revision=$SOURCE_REVISION
version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",$/\1/p' build.zig.zon)
printf '%s\n' "$revision" | grep -Eq '^([a-f0-9]{40}|[a-f0-9]{64})$'
printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'
rm -rf release-assets && mkdir -p release-assets

build() { # asset-name  zig-target
  name="$1"; tgt="$2"
  echo "=== building ${name} (${tgt}) ==="
  rm -rf "/tmp/stage-${name}"
  zig build -Doptimize=ReleaseSafe -Dtarget="${tgt}" \
    --cache-dir /tmp/zc --global-cache-dir /tmp/zgc \
    -p "/tmp/stage-${name}"
  test -f "/tmp/stage-${name}/bin/claude-p"
  gzip -9 -c "/tmp/stage-${name}/bin/claude-p" > "release-assets/claude-p-${name}.gz"
  ls -la "release-assets/claude-p-${name}.gz"
}

build darwin-arm64  aarch64-macos
build darwin-x64    x86_64-macos
build linux-x64     x86_64-linux-musl
build linux-arm64   aarch64-linux-musl

(cd release-assets && sha256sum claude-p-*.gz > SHA256SUMS)
sums=$(sha256sum release-assets/SHA256SUMS)
printf '{"version":"%s","revision":"%s","sumsSha256":"%s"}\n' \
  "$version" "$revision" "${sums%% *}" > release-assets/build.json
chmod 0644 release-assets/*.gz release-assets/SHA256SUMS release-assets/build.json

echo "=== done ==="
ls -la release-assets/
