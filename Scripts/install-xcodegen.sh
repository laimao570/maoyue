#!/usr/bin/env bash
# Install XcodeGen from the official binary zip (pinned version + SHA-256),
# never Homebrew. Used by .github/workflows/ci.yml and release.yml so the
# version/checksum have one home and cannot drift between pipelines.
#
# Usage: Scripts/install-xcodegen.sh [prefix]
#   prefix defaults to $RUNNER_TEMP/xcodegen (CI) or a mktemp dir locally.
# Prints the directory containing the xcodegen binary on stdout (last line);
# in GitHub Actions it is also appended to $GITHUB_PATH.
set -euo pipefail

XCODEGEN_VERSION="2.49.1"
XCODEGEN_SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"
XCODEGEN_URL="https://github.com/yonaskolb/XcodeGen/releases/download/${XCODEGEN_VERSION}/xcodegen.zip"

PREFIX="${1:-${RUNNER_TEMP:-$(mktemp -d)}/xcodegen}"
mkdir -p "$PREFIX"
ZIP="$PREFIX/xcodegen.zip"

curl -fsSL -o "$ZIP" "$XCODEGEN_URL"
echo "${XCODEGEN_SHA256}  ${ZIP}" | shasum -a 256 -c - >&2
unzip -q -o "$ZIP" -d "$PREFIX/pkg"

# Zip layout is xcodegen/bin/xcodegen (+ share/xcodegen presets next to it);
# keep the tree intact so the binary finds its presets, just expose its bin dir.
BIN="$(find "$PREFIX/pkg" -type f -name xcodegen -perm -u+x | head -n 1)"
[ -n "$BIN" ] || { echo "xcodegen binary not found in $ZIP" >&2; exit 1; }
BIN_DIR="$(dirname "$BIN")"
"$BIN" --version >&2
if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$BIN_DIR" >> "$GITHUB_PATH"
fi
echo "$BIN_DIR"
