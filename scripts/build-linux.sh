#!/bin/bash
# Builds build/proxmacs-<version>-linux-<arch>.tar.gz, on Linux: the binary (with Swift's runtime linked in), the
# web UI, the API reference, a systemd user unit for the web UI and install.sh. VERSION=<x.y.z> sets the version it
# reports (default 0.1). SKIP_WEB=1 uses the web/dist already built, for a host without Node.js.
set -euo pipefail
cd "$(dirname "$0")/.."
# Proxmacs runs on Apple Silicon: Linux on an Apple Silicon Mac is arm64.
[ "$(uname -m)" = aarch64 ] || { echo "Proxmacs builds for arm64 (Apple Silicon) only" >&2; exit 1; }

if [ "${SKIP_WEB:-}" != 1 ]; then
  npm --prefix web ci --no-audit --no-fund
  npm --prefix web run build
fi
[ -f web/dist/index.html ] || { echo "web/dist is missing: run npm --prefix web run build" >&2; exit 1; }

# Swift's runtime linked in, so the binary needs only the system's libraries (glibc, libcurl, zlib). That takes a
# swift.org toolchain (swiftly, or the swift:6.2 container); distributions' Swift packages may have no static
# runtime: STATIC=0 then builds a binary that needs the Swift runtime installed where it runs.
FLAGS=(-c release)
[ "${STATIC:-1}" = 1 ] && FLAGS+=(--static-swift-stdlib)
if ! swift build "${FLAGS[@]}" --product Proxmacs; then
  [ "${STATIC:-1}" = 1 ] && echo "If this toolchain has no static Swift runtime, use a swift.org one (or the swift:6.2 container), or STATIC=0" >&2
  exit 1
fi
BIN_DIR="$(swift build "${FLAGS[@]}" --show-bin-path)"

VERSION="${VERSION:-0.1}"
NAME="proxmacs-$VERSION-linux-arm64"
STAGE="build/$NAME"
rm -rf "$STAGE" "build/$NAME.tar.gz"
mkdir -p "$STAGE/bin" "$STAGE/share/proxmacs"
install -m 755 "$BIN_DIR/Proxmacs" "$STAGE/bin/proxmacs"
strip "$STAGE/bin/proxmacs" 2>/dev/null || true
# Paths.resources: <prefix>/share/proxmacs beside <prefix>/bin.
cp -R web/dist "$STAGE/share/proxmacs/WebAssets"
cp docs/API.md "$STAGE/share/proxmacs/API.md"   # served in /llms.txt
echo "$VERSION" > "$STAGE/share/proxmacs/VERSION"
cp scripts/linux/proxmacs.service "$STAGE/share/proxmacs/proxmacs.service"
install -m 755 scripts/linux/install.sh "$STAGE/install.sh"
tar -C build -czf "build/$NAME.tar.gz" "$NAME"
echo "Built build/$NAME.tar.gz"
