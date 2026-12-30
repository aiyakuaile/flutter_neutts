#!/usr/bin/env bash
# Builds the WebAssembly engine (both variants) into $2.
#   tool/build_web.sh <neutts-upstream-clone> <out-dir>
# Requires: emsdk activated (emcc on PATH), CMake, Ninja, Node (emsdk's).
set -euo pipefail

SRC="${1:?upstream clone path}"
OUT="${2:?output dir}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$OUT"

# ICU's packing tool runs in Node during the build; emsdk's Node is new
# enough where the system one may not be.
NODE="$(command -v node || true)"
if [ -n "${EMSDK:-}" ]; then
  EMSDK_NODE="$(ls "$EMSDK"/node/*/bin/node 2>/dev/null | head -1 || true)"
  [ -n "$EMSDK_NODE" ] && NODE="$EMSDK_NODE"
fi

for variant in mt single; do
  build="$HERE/build-web-$variant"
  single=OFF
  [ "$variant" = single ] && single=ON
  emcmake cmake -G Ninja -S "$HERE/web/native" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DNEUTTS_SRC="$SRC" \
    -DNEUTTS_WEB_SINGLE=$single \
    -DCMAKE_CROSSCOMPILING_EMULATOR="$NODE" \
    -DEMSCRIPTEN_SYSTEM_PROCESSOR=wasm32
  cmake --build "$build"
  cp "$build"/neutts-web*.mjs "$build"/neutts-web*.wasm "$OUT/"
done
ls -la "$OUT"
