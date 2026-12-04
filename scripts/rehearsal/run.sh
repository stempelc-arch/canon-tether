#!/bin/bash
# Camera rehearsal: drives the app's real GPhotoSession against a stand-in Canon EOS R5
# (fake-gphoto2) with Wi-Fi discovery, JPEG-only transfer, RAW-only/JPEG-only warnings,
# a mid-session transfer toggle and a typed camera address. No camera needed.
#
# Isolated from the real app: own preferences domain (canontether-rehearsal), project folder,
# staging folder and log, all under a temporary directory.
#
# Needs real networking (multicast + listening on 1900/15740). The first run of a freshly built
# harness triggers the macOS firewall's "accept incoming connections?" prompt — click Allow, or
# step 1 times out exactly the way the real app would.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK="${TMPDIR:-/tmp}/canontether-rehearsal"
# --no-build reuses the last harness binary: rebuilding gives it a new signature, which makes the
# firewall prompt again and step 1 wait for that answer.
BUILD=1; if [ "${1:-}" = "--no-build" ]; then BUILD=0; shift; fi
IP="${1:-$(ipconfig getifaddr en1 || ipconfig getifaddr en0)}"
if [ $BUILD = 1 ]; then rm -rf "$WORK"; fi
rm -rf "$WORK"/{state,project,staging,app.log}; mkdir -p "$WORK"/{state,project,staging,mod}
cp "$HERE"/fake-gphoto2 "$HERE"/announce.py "$HERE"/ptpip-listener.py "$WORK/"; chmod +x "$WORK/fake-gphoto2"
defaults delete canontether-rehearsal >/dev/null 2>&1 || true
if [ $BUILD = 1 ]; then
echo "==> building (Wi-Fi address $IP)"
swiftc -O -emit-library -emit-module -module-name CanonTetherCore -parse-as-library \
  "$REPO"/Sources/CanonTetherCore/*.swift -o "$WORK/libCanonTetherCore.dylib" -emit-module-path "$WORK/mod/CanonTetherCore.swiftmodule"
swiftc -I "$WORK/mod" -L "$WORK" -lCanonTetherCore "$REPO"/Sources/CanonTetherLib/*.swift "$HERE/main.swift" \
  -o "$WORK/canontether-rehearsal" -Xlinker -rpath -Xlinker "$WORK"
fi
echo "==> running"
REHEARSAL_ROOT="$WORK" REHEARSAL_IP="$IP" FAKE_STATE="$WORK/state" CANONTETHER_GPHOTO2="$WORK/fake-gphoto2" \
  CANONTETHER_STAGING="$WORK/staging" CANONTETHER_LOG="$WORK/app.log" "$WORK/canontether-rehearsal"
