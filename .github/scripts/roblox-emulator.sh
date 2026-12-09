set -euo pipefail
mkdir -p /tmp/roblox-debug
adb devices -l | tee /tmp/roblox-debug/adb-devices.txt
adb shell getprop sys.boot_completed | grep -q 1 || {
  echo "::error::Android emulator did not finish booting."
  exit 1
}
adb shell getprop ro.product.cpu.abilist | tee /tmp/roblox-debug/android-abis.txt
adb shell getprop ro.dalvik.vm.native.bridge | tee /tmp/roblox-debug/native-bridge-property.txt
adb shell 'find /system /vendor -name libndk_translation.so -o -name libhoudini.so 2>/dev/null' \
  | tee /tmp/roblox-debug/native-bridge-files.txt || true

gh release download "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --pattern "$APK_ASSET" --clobber
python3 - <<'PY'
import zipfile
with zipfile.ZipFile("Roblox.apk") as z:
    names = z.namelist()
print("APK contains ARM64 Roblox library:", "lib/arm64-v8a/libroblox.so" in names)
if "lib/arm64-v8a/libroblox.so" not in names:
    raise SystemExit("Release APK does not contain the expected ARM64 Roblox library")
PY
adb install -r -g Roblox.apk 2>&1 | tee /tmp/roblox-debug/install.txt

adb logcat -c || true
adb shell monkey -p "$PACKAGE" 1 2>&1 | tee /tmp/roblox-debug/launch.txt
sleep 30
adb shell pidof "$PACKAGE" | tee /tmp/roblox-debug/initial-pid.txt || true
adb logcat -b all -d -v threadtime > /tmp/roblox-debug/logcat-startup.txt 2>&1 || true
grep -Ein -B 8 -A 25 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SEGV_ACCERR|libroblox|libndk_translation|am_crash|am_anr|dlopen failed' \
  /tmp/roblox-debug/logcat-startup.txt | tail -n 180 > /tmp/roblox-debug/crash-context.txt || true

if ! adb shell pidof "$PACKAGE" >/dev/null 2>&1; then
  echo "::error::Roblox did not remain running after launch. See the debug artifact for native-bridge and crash diagnostics."
  exit 1
fi

# Optional OCR tap on a visible, non-sensitive UI label.
if [ -n "$TAP_TEXT" ]; then
  adb exec-out screencap -p > /tmp/roblox-debug/initial-screen.png
  tesseract /tmp/roblox-debug/initial-screen.png /tmp/roblox-debug/initial-ocr tsv 2>/dev/null
  TAP_TEXT="$TAP_TEXT" python3 - <<'PY'
import csv, os, subprocess
target = " ".join(os.environ["TAP_TEXT"].lower().split())
groups = {}
with open("/tmp/roblox-debug/initial-ocr.tsv", newline="", encoding="utf-8") as f:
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
    subprocess.run(["adb", "shell", "input", "tap", str(x), str(y)], check=True)
else:
    print("OCR did not find the requested label; no tap performed.")
PY
fi

duration=$(awk -v h="$HOURS" 'BEGIN { printf "%d", h * 3600 }')
end=$((SECONDS + duration))
echo "Roblox process started. Monitoring for up to $HOURS hour(s)."
while [ "$SECONDS" -lt "$end" ]; do
  if ! adb shell pidof "$PACKAGE" >/dev/null 2>&1; then
    adb logcat -b all -d -v threadtime > /tmp/roblox-debug/logcat-final.txt 2>&1 || true
    echo "::error::Roblox exited during the session."
    exit 1
  fi
  adb exec-out screencap -p > /tmp/roblox-debug/current-screen.png
  tesseract /tmp/roblox-debug/current-screen.png stdout 2>/dev/null \
    | head -c 1600 > /tmp/roblox-debug/ocr-latest.txt || true
  {
    echo "UTC: $(date -u +%FT%TZ)"
    echo "Roblox process: running"
    echo "Visible screen text:"
    cat /tmp/roblox-debug/ocr-latest.txt
  } > /tmp/roblox-debug/status.txt
  if [ -n "$OCR_WEBHOOK_URL" ]; then
    jq -n --rawfile content /tmp/roblox-debug/status.txt \
      '{content: $content}' > /tmp/roblox-debug/webhook.json
    curl --fail --silent --show-error --max-time 15 \
      -H 'Content-Type: application/json' \
      --data-binary @/tmp/roblox-debug/webhook.json \
      "$OCR_WEBHOOK_URL" >/dev/null || echo "::warning::Webhook delivery failed for this OCR update."
  fi
  sleep 60
done
adb logcat -b all -d -v threadtime > /tmp/roblox-debug/logcat-final.txt 2>&1 || true
echo "Session duration completed."
