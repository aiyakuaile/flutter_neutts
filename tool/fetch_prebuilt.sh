#!/bin/sh
# fetch_prebuilt.sh <platform> <dest-dir>
# Downloads flutter_neutts-<version>-<platform>.tar.gz from this repo's
# GitHub Release, verifies it against the release SHA256SUMS and extracts
# it into <dest-dir>. Exits non-zero with a clear message on any failure.
set -eu

PLATFORM="${1:?usage: fetch_prebuilt.sh <platform> <dest-dir>}"
DEST="${2:?usage: fetch_prebuilt.sh <platform> <dest-dir>}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/../prebuilt_version.txt")"
BASE="https://github.com/aiyakuaile/flutter_neutts/releases/download/v${VERSION}"
ASSET="flutter_neutts-${VERSION}-${PLATFORM}.tar.gz"

mkdir -p "$DEST"
# Skip only when the marker AND the extracted payload are both present;
# a stale marker with a deleted/partial payload must re-download.
if [ -f "$DEST/.fetched-${ASSET}" ] && [ -n "$(find "$DEST" -maxdepth 2 \( -name '*.xcframework' -o -name 'libneutts.*' -o -name 'neutts.dll' \) -print -quit 2>/dev/null)" ]; then
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "flutter_neutts: downloading $ASSET" >&2
if ! curl -fL --retry 3 -o "$TMP/$ASSET" "$BASE/$ASSET"; then
  echo "error: flutter_neutts: failed to download $BASE/$ASSET" >&2
  echo "Check network access and that release v$VERSION exists." >&2
  exit 1
fi
if ! curl -fL --retry 3 -o "$TMP/SHA256SUMS" "$BASE/SHA256SUMS"; then
  echo "error: flutter_neutts: failed to download $BASE/SHA256SUMS" >&2
  exit 1
fi

EXPECTED="$(awk -v a="$ASSET" '{f=$2; sub(/^\*/,"",f); if (f==a) print $1}' "$TMP/SHA256SUMS")"
if [ -z "$EXPECTED" ]; then
  echo "error: flutter_neutts: $ASSET not listed in release SHA256SUMS" >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "$TMP/$ASSET" | awk '{print $1}')"
else
  ACTUAL="$(shasum -a 256 "$TMP/$ASSET" | awk '{print $1}')"
fi
if [ "$ACTUAL" != "$EXPECTED" ]; then
  echo "error: flutter_neutts: SHA256 mismatch for $ASSET" >&2
  echo "  expected $EXPECTED" >&2
  echo "  actual   $ACTUAL" >&2
  exit 1
fi

tar -xzf "$TMP/$ASSET" -C "$DEST"
touch "$DEST/.fetched-${ASSET}"
echo "flutter_neutts: prebuilt $PLATFORM library ready in $DEST" >&2
