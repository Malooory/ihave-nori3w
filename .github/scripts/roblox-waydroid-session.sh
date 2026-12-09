set -euo pipefail

mkdir -p /tmp/roblox-debug

# This is a native ARM64 Android container. Fail early if the image unexpectedly
# falls back to an x86 ABI or installs an ARM translation bridge.
waydroid session start > /tmp/roblox-debug/waydroid-session.log 2>&1 &
SESSION_PID=$!
READY=0
for i in $(seq 1 180); do
  if waydroid status 2>&1 | tee /tmp/roblox-debug/waydroid-status.txt | grep -qiE 'Session:.*RUNNING'; then
    READY=1
    break
  fi
  if ! kill -0 "$SESSION_PID" 2>/dev/null; then
    if waydroid status 2>&1 | grep -qiE 'Session:.*RUNNING'; then
      READY=1
      break
    fi
  fi
  sleep 2
done

if [ "$READY" -ne 1 ]; then
  echo "::error::Waydroid session did not become ready."
  waydroid status 2>&1 | tee /tmp/roblox-debug/waydroid-status.txt || true
  cat /tmp/roblox-debug/waydroid-session.log 2>/dev/null || true
  sudo journalctl -u waydroid-container --no-pager -n 200 || true
  exit 1
fi

waydroid shell getprop ro.product.cpu.abilist | tee /tmp/roblox-debug/android-abis.txt
waydroid shell getprop ro.dalvik.vm.native.bridge | tee /tmp/roblox-debug/android-native-bridge.txt
grep -q 'arm64-v8a' /tmp/roblox-debug/android-abis.txt || {
  echo "::error::Waydroid Android image does not expose arm64-v8a."
  exit 1
}
if grep -qiE 'libndk_translation|houdini' /tmp/roblox-debug/android-native-bridge.txt; then
  echo "::error::Unexpected ARM translation bridge detected; refusing to test under translation."
  exit 1
fi

gh release download "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --pattern "$APK_ASSET" --clobber
stat -c 'APK size: %s bytes' Roblox.apk | tee /tmp/apk-info.txt
python3 - <<'PY'
import zipfile
with zipfile.ZipFile("Roblox.apk") as z:
    names = z.namelist()
if "lib/arm64-v8a/libroblox.so" not in names:
    raise SystemExit("Release APK is missing lib/arm64-v8a/libroblox.so")
print("Verified Roblox ARM64 native library in APK.")
PY

waydroid app install "$GITHUB_WORKSPACE/Roblox.apk" 2>&1 | tee /tmp/apk-install.log
waydroid app launch "$PACKAGE" 2>&1 | tee /tmp/roblox-launch.log
sleep 45

if waydroid shell pidof "$PACKAGE" 2>&1 | tee /tmp/roblox-pid.txt | grep -Eq '[0-9]'; then
  echo "Roblox process is alive."
else
  echo "::error::Roblox did not remain running after launch. See diagnostics artifact."
  waydroid shell logcat -d -b all > /tmp/android-logcat.txt 2>&1 || true
  grep -Ein -B 8 -A 30 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SEGV_ACCERR|libroblox|am_crash|am_anr|linker' \
    /tmp/android-logcat.txt | tail -n 220 > /tmp/roblox-crash-context.txt || true
  exit 1
fi

waydroid shell getprop ro.product.cpu.abi | tee /tmp/roblox-android-abi.txt
waydroid shell logcat -d -b all > /tmp/android-logcat.txt 2>&1 || true
grep -Ein -B 8 -A 30 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SEGV_ACCERR|libroblox|am_crash|am_anr|linker' \
  /tmp/android-logcat.txt | tail -n 220 > /tmp/roblox-crash-context.txt || true

# Optional OCR tap. Only a visible text label supplied by the workflow input is used.
if [ -n "$TAP_TEXT" ]; then
  waydroid shell screencap -p > /tmp/roblox-debug/initial-screen.png
  tesseract /tmp/roblox-debug/initial-screen.png /tmp/roblox-debug/initial-ocr tsv 2>/dev/null || true
  TAP_TEXT="$TAP_TEXT" python3 - <<'PY'
import csv, os, subprocess
target = " ".join(os.environ["TAP_TEXT"].lower().split())
groups = {}
try:
    f = open("/tmp/roblox-debug/initial-ocr.tsv", newline="", encoding="utf-8")
except FileNotFoundError:
    f = None
if f:
    with f:
        for row in csv.DictReader(f, delimiter="\t"):
            if row.get("text", "").strip() and int(row.get("conf", "-1")) >= 25:
                key = (row["block_num"], row["par_num"], row["line_num"])
                groups.setdefault(key, []).append(row)
match = next((words for words in groups.values()
              if target in " ".join(w["text"] for w in words).lower()), None)
if match:
    x1 = min(int(w["left"]) for w in match)
    y1 = min(int(w["top"]) for w in match)
    x2 = max(int(w["left"]) + int(w["width"]) for w in match)
    y2 = max(int(w["top"]) + int(w["height"]) for w in match)
    x, y = (x1+x2)//2, (y1+y2)//2
    print(f"OCR found requested label; tapping ({x}, {y}).")
    subprocess.run(["waydroid", "shell", "input", "tap", str(x), str(y)], check=True)
else:
    print("OCR did not find the requested label; no tap performed.")
PY
fi

duration=$(awk -v h="$HOURS" 'BEGIN { printf "%d", h * 3600 }')
end=$((SECONDS + duration))
echo "Native ARM64 Roblox process started. Monitoring for up to $HOURS hour(s)."
while [ "$SECONDS" -lt "$end" ]; do
  if ! waydroid shell pidof "$PACKAGE" >/dev/null 2>&1; then
    waydroid shell logcat -d -b all > /tmp/android-logcat.txt 2>&1 || true
    echo "::error::Roblox exited during the session."
    exit 1
  fi

  waydroid shell screencap -p > /tmp/roblox-debug/current-screen.png
  tesseract /tmp/roblox-debug/current-screen.png stdout 2>/dev/null \
    | head -c 1600 > /tmp/ocr-latest.txt || true
  {
    echo "UTC: $(date -u +%FT%TZ)"
    echo "Android ABI: $(waydroid shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r')"
    echo "Roblox process: running"
    echo "Visible screen text:"
    cat /tmp/ocr-latest.txt
  } > /tmp/session-status.txt

  if [ -n "$OCR_WEBHOOK_URL" ]; then
    jq -n --rawfile content /tmp/session-status.txt '{content: $content}' > /tmp/webhook.json
    curl --fail --silent --show-error --max-time 15 \
      -H 'Content-Type: application/json' \
      --data-binary @/tmp/webhook.json \
      "$OCR_WEBHOOK_URL" >/dev/null || echo "::warning::Webhook delivery failed for this OCR update."
  fi
  sleep 60
done

waydroid shell logcat -d -b all > /tmp/android-logcat.txt 2>&1 || true
echo "Session duration completed."
