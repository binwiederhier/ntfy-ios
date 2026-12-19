#!/bin/bash
# Builds an ntfy server from source at a git ref.
# Usage: build-server.sh <ref> <output binary> [payload json]
# With a payload path, it also writes the iOS device push that ref builds, and a truncated one next to it
# (<payload>-truncated.json), for DeviceDeliveryIntegrationTests.
set -euo pipefail

abs() { echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }
ref=$1
out=$(abs "$2")
payload=${3:+$(abs "$3")}
here=$(cd "$(dirname "$0")" && pwd)
src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT

git -C "$src" init -q
git -C "$src" fetch -q --depth 1 https://github.com/binwiederhier/ntfy.git "$ref"
git -C "$src" checkout -q FETCH_HEAD

# The web app and docs are built separately (npm, mkdocs) and embedded; the API doesn't need them
mkdir -p "$src/server/site" "$src/server/docs"
[ -e "$src/server/site/app.html" ] || echo "<html></html>" > "$src/server/site/app.html"
[ -e "$src/server/docs/index.html" ] || echo "<html></html>" > "$src/server/docs/index.html"

(cd "$src" && go build -o "$out" .)

if [ -n "$payload" ]; then
  cp "$here/dump_ios_push_test.go" "$src/firebase/zz_dump_ios_push_test.go"
  (cd "$src" && IOS_PUSH_OUT="$payload" go test -count=1 -run TestDumpIOSPush ./firebase >/dev/null)
fi
