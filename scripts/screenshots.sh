#!/usr/bin/env bash
# Builds Dewy for the iOS Simulator and captures the README / App Store screenshots.
# Usage: bash scripts/screenshots.sh   (macOS with Xcode 16+)
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=docs/screenshots
RAW=docs/raw
BUNDLE=com.dewyapp.Dewy
mkdir -p "$OUT" "$RAW"
# Start from a clean folder so renamed shots never linger.
rm -f "$OUT"/*.png

echo "▸ $(xcodebuild -version | head -1)"

# Newest available iPhone "Pro" simulator (not Max) — falls back to any iPhone.
UDID=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
data = json.load(sys.stdin)["devices"]
best = None
for runtime, devices in data.items():
    if "iOS" not in runtime:
        continue
    version = tuple(int(x) for x in runtime.split("iOS-")[-1].split("-") if x.isdigit())
    for device in devices:
        name = device["name"]
        if not name.startswith("iPhone"):
            continue
        score = (2 if ("Pro" in name and "Max" not in name) else 1, version, name)
        if best is None or score > best[0]:
            best = (score, device["udid"], name, runtime)
print(best[1])
print(best[2] + " / " + best[3], file=sys.stderr)
')
echo "▸ Simulator: $UDID"

# Always shut the simulator down, so the runner doesn't spend minutes reaping it.
cleanup() { xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Start booting now: a cold boot takes minutes on CI and can overlap with the build.
xcrun simctl boot "$UDID" 2>/dev/null || true

echo "▸ Building…"
SECONDS=0
xcodebuild -project Dewy.xcodeproj -scheme Dewy -configuration Debug \
  -sdk iphonesimulator -destination "id=$UDID" -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -Xfrontend -warn-long-expression-type-checking=150 -Xfrontend -warn-long-function-bodies=400' \
  -quiet build
echo "▸ Built in ${SECONDS}s"

APP=build/Build/Products/Debug-iphonesimulator/Dewy.app
test -d "$APP"

SECONDS=0
xcrun simctl bootstatus "$UDID" -b >/dev/null
echo "▸ Simulator ready after another ${SECONDS}s"
xcrun simctl ui "$UDID" appearance light || true
xcrun simctl status_bar "$UDID" override --time "9:41" --dataNetwork wifi --wifiMode active \
  --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100 || true
xcrun simctl install "$UDID" "$APP"

DATA=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data)
READY="$DATA/tmp/dewy-ready"

# Launches the app with demo arguments and waits until it reports its animations have settled.
launch() {
  local name=$1; shift
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  rm -f "$READY"
  sleep 1
  xcrun simctl launch "$UDID" "$BUNDLE" "$@" >/dev/null
  for _ in $(seq 1 90); do
    [ -f "$READY" ] && return 0
    sleep 1
  done
  echo "  ✗ $name never signalled ready within 90 seconds" >&2
  return 1
}

# Compare image data rather than PNG metadata, which may vary between captures.
# A stable image can still contain a visual defect; the screenshots need review.
image_signature() {
  python3 - "$1" <<'PY'
import hashlib, struct, sys, zlib

digest = hashlib.sha256()
compressed = bytearray()
with open(sys.argv[1], "rb") as image:
    if image.read(8) != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Screenshot is not a PNG")
    while True:
        header = image.read(8)
        if len(header) != 8:
            raise ValueError("Screenshot PNG is truncated")
        length, kind = struct.unpack(">I4s", header)
        data = image.read(length)
        crc = image.read(4)
        if len(data) != length or len(crc) != 4:
            raise ValueError("Screenshot PNG chunk is truncated")
        if kind in (b"IHDR", b"PLTE", b"tRNS"):
            digest.update(kind + data)
        elif kind == b"IDAT":
            compressed.extend(data)
        elif kind == b"IEND":
            break
digest.update(zlib.decompress(compressed))
print(digest.hexdigest())
PY
}

shoot() {
  local name=$1; shift
  launch "$name" "$@"
  local deadline=$((SECONDS + 60))
  local previous="" stable=0 size signature
  # Static demo mode freezes ambient motion. Wait for three matching nonblank
  # frames so a slow CPU-rendered simulator can finish its entrance transitions.
  while [ "$SECONDS" -lt "$deadline" ]; do
    xcrun simctl io "$UDID" screenshot "$OUT/$name.png" >/dev/null 2>&1
    size=$(stat -f%z "$OUT/$name.png")
    if [ "$size" -gt 400000 ]; then
      signature=$(image_signature "$OUT/$name.png")
      if [ "$signature" = "$previous" ]; then
        stable=$((stable + 1))
      else
        stable=1
      fi
      previous=$signature
      if [ "$stable" -ge 3 ]; then
        echo "  📸 $name (three stable frames)"
        return 0
      fi
    else
      previous=""
      stable=0
      echo "  … $name still launching ($size bytes)"
    fi
    sleep 2
  done
  # Keep the last frame in OUT so upload-artifact can help diagnose the failure.
  echo "  ✗ $name did not produce three stable nonblank frames within 60 seconds" >&2
  return 1
}

# Warm-up launch so the first real shot isn't caught mid-launch.
launch warm-up -screenshot today

SECONDS=0
shoot 01-today       -screenshot today -phase day
shoot 02-add-drink   -screenshot add
shoot 03-journey     -screenshot journey
shoot 04-friends     -screenshot friends
shoot 05-wardrobe    -screenshot wardrobe
shoot 06-insights    -screenshot insights
shoot 07-paywall     -screenshot paywall
shoot 08-me          -screenshot me
shoot 09-welcome     -screenshot onboarding -step 0
shoot 10-goal        -screenshot onboarding -step 5
shoot 11-share       -screenshot share
shoot 12-dusk        -screenshot today -theme peach -phase dusk -premium YES
shoot 13-night       -screenshot today -theme midnight -phase night -premium YES
shoot 14-challenges  -screenshot challenges
shoot 15-widgets     -screenshot widgets -premium YES
shoot 16-worlds      -screenshot places -theme lavender -premium YES
echo "▸ Screenshots took ${SECONDS}s"

# A short screen recording of Dewy reaching the daily goal (converted to a GIF later).
xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
xcrun simctl io "$UDID" recordVideo --codec=h264 --force "$RAW/celebrate.mp4" >/dev/null 2>&1 &
REC=$!
sleep 2
xcrun simctl launch "$UDID" "$BUNDLE" -screenshot celebrate -phase day >/dev/null
sleep 34
kill -INT "$REC"
wait "$REC" || true
echo "  🎬 celebrate.mp4"
ls -la "$OUT" "$RAW"
