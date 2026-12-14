#!/usr/bin/env bash
# scripts/build-pocket-harness-native-apk.sh [x86_64|arm64-v8a]
#
# Builds a 100% Enchant-Native Pocket Harness Android APK:
#   - ZERO BEAM / ERTS / OTP / Zig / Elixir Mob / lazy_memo / bl-runtime.zip
#   - Ships only `libenchant_android.so` (~1.8 MB stripped) + `assets/app.ecimg` (~570 KB)
#   - Uses Pocket Harness's pinned offline Gradle / Maven cache on Build (`nix build --max-jobs 0`)
set -euo pipefail

ABI="${1:-x86_64}"
PROJECT_ONLY="${2:-}"
ENCHANT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PH_ROOT="/home/othman/projects/tiny-tools/mobile-app"
NDK_BIN="/nix/store/09fv8qh8c4hr2wl7azlqhr6cp6dmic00-android-sdk-ndk-27.2.12479018/libexec/android-sdk/ndk/27.2.12479018/toolchains/llvm/prebuilt/linux-x86_64/bin"
ENCHANT_BIN="$ENCHANT_ROOT/enchant-native/target/release/enchant-native"

case "$ABI" in
  x86_64)    RUST_TARGET="x86_64-linux-android" ;;
  arm64-v8a) RUST_TARGET="aarch64-linux-android" ;;
  *) echo "unsupported ABI: $ABI (expected x86_64 or arm64-v8a)" >&2; exit 2 ;;
esac

SO_SRC="$ENCHANT_ROOT/enchant-native/target/$RUST_TARGET/release/libenchant_android.so"
BASE_PROJ="$PH_ROOT/_build/android/x86_64/android"
OUT_PROJ="$PH_ROOT/_build/enchant-native/$ABI/android"

if [ ! -f "$SO_SRC" ]; then
  echo "missing $SO_SRC — build libenchant_android.so first" >&2
  exit 1
fi
if [ ! -d "$BASE_PROJ" ]; then
  echo "missing base Android scaffold at $BASE_PROJ" >&2
  exit 1
fi

echo "==> 1. Building Pocket Harness ECIMG003 binary image..."
TMP_ENTRY=$(mktemp /tmp/ph-native-entry-XXXXXX.ec)
trap 'rm -f "$TMP_ENTRY"' EXIT
cat > "$TMP_ENTRY" <<'EOF'
(ns ph.native-entry
  (:require [ec.ssh]
            [ec.android.host]
            [android.app]
            [android.events]
            [android.jvm]
            [android.notify]
            [android.foreground]
            [ph.app]))
EOF

rm -rf "$OUT_PROJ"
mkdir -p "$(dirname "$OUT_PROJ")"
cp -a "$BASE_PROJ" "$OUT_PROJ"

# Remove ALL BEAM / OTP / CMake / Zig / Rustler artifacts!
rm -rf "$OUT_PROJ/app/src/main/jni" \
       "$OUT_PROJ/app/src/main/jniLibs" \
       "$OUT_PROJ/app/src/main/assets/bl-runtime.zip" \
       "$OUT_PROJ/app/src/main/assets/bl-runtime.sha256" \
       "$OUT_PROJ/app/src/main/java/io/beamlisp/android/BlRuntime.kt" \
       "$OUT_PROJ/app/build" "$OUT_PROJ/.gradle" "$OUT_PROJ/local.properties"

mkdir -p "$OUT_PROJ/app/src/main/assets" "$OUT_PROJ/app/src/main/jniLibs/$ABI"

(cd "$ENCHANT_ROOT" && "$ENCHANT_BIN" image "$TMP_ENTRY" \
  -I runtime/library \
  -I runtime/support \
  -I "$PH_ROOT/src" \
  -o "$OUT_PROJ/app/src/main/assets/app.ecimg" \
  --keep-repl --no-bytecode)

echo "==> 2. Installing stripped libenchant_android.so ($ABI) & Kotlin EnchantHost..."
cp "$SO_SRC" "$OUT_PROJ/app/src/main/jniLibs/$ABI/libenchant_android.so"
"$NDK_BIN/llvm-strip" --strip-unneeded "$OUT_PROJ/app/src/main/jniLibs/$ABI/libenchant_android.so"
cp "$ENCHANT_ROOT/packages/ui/android/kotlin/EnchantHost.kt" "$OUT_PROJ/app/src/main/java/io/beamlisp/android/EnchantHost.kt"
cp "$ENCHANT_ROOT/packages/ui/android/kotlin/BlBridge.kt" "$OUT_PROJ/app/src/main/java/io/beamlisp/android/BlBridge.kt"

echo "==> 3. Rewiring build.gradle, MainActivity.kt, and MobBridge.kt to 100% EnchantHost..."
python3 - "$OUT_PROJ" "$ABI" <<'PY'
import os, re, sys

proj, abi = sys.argv[1], sys.argv[2]

# 3a. app/build.gradle: drop OTP properties + CMake externalNativeBuild; pin ABI
bg_path = os.path.join(proj, "app", "build.gradle")
bg = open(bg_path).read()
bg = re.sub(r"def mobOtpRelease[\s\S]*?def ertsVsn =[\s\S]*?'erts-17\.0'\n", "", bg)
bg = re.sub(r"        externalNativeBuild \{\n            cmake \{[\s\S]*?\n            \}\n        \}\n", "", bg)
bg = re.sub(r"    externalNativeBuild \{\n        cmake \{[\s\S]*?\n        \}\n    \}\n", "", bg)
bg = re.sub(r"ndk \{ abiFilters '[^']+' \}", f"ndk {{ abiFilters '{abi}' }}", bg)
bg = re.sub(r"versionCode \d+", "versionCode 223", bg)
bg = re.sub(r'versionName "[^"]+"', 'versionName "0.223 · enchant-native"', bg)
open(bg_path, "w").write(bg)

# 3a2. AndroidManifest.xml: disable Scudo heap pointer tagging (standard for NaN-boxing VMs on Android 11-16)
mf_path = os.path.join(proj, "app", "src", "main", "AndroidManifest.xml")
mf = open(mf_path).read()
if "allowNativeHeapPointerTagging" not in mf:
    mf = mf.replace('android:extractNativeLibs="true"', 'android:extractNativeLibs="true"\n        android:allowNativeHeapPointerTagging="false"', 1)
    open(mf_path, "w").write(mf)

# 3b. MainActivity.kt: load libenchant_android.so via EnchantHost & boot assets/app.ecimg
ma_path = os.path.join(proj, "app", "src", "main", "java", "org", "beamlisp", "pocket", "harness", "MainActivity.kt")
ma = open(ma_path).read()
ma = ma.replace('init { System.loadLibrary("pocket_harness") }',
                'init { io.beamlisp.android.EnchantHost.ensureLoaded() }')
ma = ma.replace('    external fun nativeSetActivity(activity: Activity)',
                '    fun nativeSetActivity(activity: Activity) { /* handled by MobBridge.init + EnchantHost */ }')
ma = ma.replace('    external fun nativeStartBeam()',
                '    fun nativeStartBeam() { /* replaced by EnchantHost.startFromAsset */ }')
ma = ma.replace('    external fun nativeNotifyOrientation(orient: String)',
                '    fun nativeNotifyOrientation(orient: String) { io.beamlisp.android.EnchantHost.nativeNotifyOrientation(orient) }')
ma = re.sub(
    r'    external fun nativeNotifyConnectivity\([\s\S]*?\n    \)',
    '''    fun nativeNotifyConnectivity(
        online: Boolean,
        transport: String,
        expensive: Boolean,
        validated: Boolean,
    ) {
        io.beamlisp.android.EnchantHost.nativeNotifyConnectivity(online, transport, expensive, validated)
    }''',
    ma,
    count=1,
)
old_boot = '''        if (beamStarted.compareAndSet(false, true)) {
            Log.i(TAG, "onCreate — handing off to BEAM")
            Thread({
                try {
                    val digest = assets.open("bl-runtime.sha256").bufferedReader().use { it.readText().trim() }
                    io.beamlisp.android.BlRuntime.install(filesDir, digest) { assets.open("bl-runtime.zip") }
                    nativeStartBeam()
                } catch (e: Throwable) {
                    android.util.Log.e("Beam Lisp", "Runtime startup failed", e)
                    runOnUiThread { android.app.AlertDialog.Builder(this)
                        .setTitle("Could not start app").setMessage(e.message ?: "Runtime installation failed")
                        .setPositiveButton("Close") { _, _ -> finish() }.show() }
                }
            }, "beam-main").start()
        } else {
            Log.i(TAG, "onCreate — BEAM already running, re-attaching")
        }'''
new_boot = '''        io.beamlisp.android.EnchantHost.onRootJson = { json, tr -> MobBridge.setRootJson(json, tr) }
        io.beamlisp.android.EnchantHost.onThemeJson = { json -> MobBridge.setTheme(json) }
        io.beamlisp.android.EnchantHost.onUiCall = { op, payload -> MobBridge.handleEnchantUiCall(op, payload) }
        if (beamStarted.compareAndSet(false, true)) {
            Log.i(TAG, "onCreate — booting 100% Enchant-Native from assets/app.ecimg")
            try {
                io.beamlisp.android.EnchantHost.startFromAsset(this, "ph.app", "app.ecimg")
            } catch (e: Throwable) {
                Log.e(TAG, "Enchant-Native startup failed", e)
                runOnUiThread {
                    android.app.AlertDialog.Builder(this)
                        .setTitle("Could not start app").setMessage(e.message ?: "Enchant-Native startup failed")
                        .setPositiveButton("Close") { _, _ -> finish() }.show()
                }
            }
        } else {
            Log.i(TAG, "onCreate — Enchant-Native already running, re-attaching")
        }'''
assert old_boot in ma, "MainActivity old_boot anchor not found"
ma = ma.replace(old_boot, new_boot, 1)
open(ma_path, "w").write(ma)

# 3c. MobBridge.kt: replace all `external fun native*` with Kotlin delegation to EnchantHost!
mb_path = os.path.join(proj, "app", "src", "main", "java", "org", "beamlisp", "pocket", "harness", "MobBridge.kt")
mb = open(mb_path).read()

mb = mb.replace(
    '    @JvmStatic external fun nativeNotifyColorScheme(scheme: String)',
    '    @JvmStatic fun nativeNotifyColorScheme(scheme: String) { /* handled natively */ }'
)

# Replace the main native* block (lines ~1570..1704)
start_marker = '    /** Called from Compose onClick — routes tap back to BEAM via C. */'
end_marker = '    // ── Pending callback PIDs ──────────────────────────────────────────────'
i0 = mb.index(start_marker)
i1 = mb.index(end_marker)

replacement_block = '''    // ── Enchant-Native UI & Device Delegation (zero BEAM / zero C JNI) ──────
    @JvmStatic fun handleEnchantUiCall(op: String, payloadJson: String): String {
        val obj = try { JSONObject(payloadJson) } catch (_: Throwable) { JSONObject() }
        return when (op) {
            "request_permission" -> { request_permission(0L, obj.optString("cap", "")); """{"ok":true}""" }
            "audio_start_recording" -> { audio_start_recording(0L, payloadJson); """{"ok":true}""" }
            "audio_stop_recording" -> { audio_stop_recording(); """{"ok":true}""" }
            "clipboard_put" -> { clipboardPut(obj.optString("text", "")); """{"ok":true}""" }
            "clipboard_get" -> {
                val txt = clipboardGet()
                if (txt != null) JSONObject().put("text", txt).toString() else """{}"""
            }
            else -> """{"ok":true}"""
        }
    }

    @JvmStatic fun nativeSendTap(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendTap(handle)
    @JvmStatic fun nativeSendDismiss(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendDismiss(handle)
    @JvmStatic fun nativeSendLongPress(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendLongPress(handle)
    @JvmStatic fun nativeSendDoubleTap(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendDoubleTap(handle)
    @JvmStatic fun nativeSendSwipe(handle: Int, direction: String) {}
    @JvmStatic fun nativeSendSwipeLeft(handle: Int) {}
    @JvmStatic fun nativeSendSwipeRight(handle: Int) {}
    @JvmStatic fun nativeSendSwipeUp(handle: Int) {}
    @JvmStatic fun nativeSendSwipeDown(handle: Int) {}
    @JvmStatic fun nativeSendScroll(handle: Int, x: Double, y: Double, dx: Double, dy: Double, vx: Double, vy: Double, phase: String) {}
    @JvmStatic fun nativeSendScrollBegan(handle: Int) {}
    @JvmStatic fun nativeSendScrollEnded(handle: Int) {}
    @JvmStatic fun nativeSendScrollSettled(handle: Int) {}
    @JvmStatic fun nativeSendTopReached(handle: Int) {}
    @JvmStatic fun nativeSendScrolledPast(handle: Int) {}
    @JvmStatic fun nativeSetThrottleConfig(handle: Int, throttleMs: Int, debounceMs: Int, deltaThreshold: Double, leading: Int, trailing: Int) {}
    @JvmStatic fun nativeSendDrag(handle: Int, x: Double, y: Double, dx: Double, dy: Double, phase: String) {}
    @JvmStatic fun nativeSendChangeStr(handle: Int, value: String) =
        io.beamlisp.android.EnchantHost.nativeSendChangeStr(handle, value.toByteArray(Charsets.UTF_8))
    @JvmStatic fun nativeSendChangeBool(handle: Int, value: Boolean) =
        io.beamlisp.android.EnchantHost.nativeSendChangeBool(handle, value)
    @JvmStatic fun nativeSendChangeFloat(handle: Int, value: Float) =
        io.beamlisp.android.EnchantHost.nativeSendChangeFloat(handle, value)
    @JvmStatic fun nativeSendFocus(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendFocus(handle)
    @JvmStatic fun nativeSendBlur(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendBlur(handle)
    @JvmStatic fun nativeSendSubmit(handle: Int) = io.beamlisp.android.EnchantHost.nativeSendSubmit(handle)
    @JvmStatic fun nativeHandleBack() = io.beamlisp.android.EnchantHost.nativeHandleBack()

    @JvmStatic fun nativeDeliverAtom2(pid: Long, a1: String, a2: String) {
        val j = JSONObject().put("a1", a1).put("a2", a2).toString().toByteArray(Charsets.UTF_8)
        io.beamlisp.android.EnchantHost.nativeDeliverDeviceEvent("atom2", j)
    }
    @JvmStatic fun nativeDeliverAtom3(pid: Long, a1: String, a2: String, a3: String) {
        val j = JSONObject().put("a1", a1).put("a2", a2).put("a3", a3).toString().toByteArray(Charsets.UTF_8)
        io.beamlisp.android.EnchantHost.nativeDeliverDeviceEvent("atom3", j)
    }
    @JvmStatic fun nativeDeliverMotion(pid: Long, ax: Double, ay: Double, az: Double, gx: Double, gy: Double, gz: Double, ts: Long) {}
    @JvmStatic fun nativeDeliverMotionMag(pid: Long, ax: Double, ay: Double, az: Double, gx: Double, gy: Double, gz: Double, mx: Double, my: Double, mz: Double, heading: Double, ts: Long) {}
    @JvmStatic fun nativeDeliverFileResult(pid: Long, event: String, sub: String, json: String?) {
        val j = JSONObject().put("event", event).put("sub", sub).put("json", json ?: "").toString().toByteArray(Charsets.UTF_8)
        io.beamlisp.android.EnchantHost.nativeDeliverDeviceEvent("file_result", j)
    }
    @JvmStatic fun nativeDeliverPushToken(pid: Long, token: String) {}
    @JvmStatic fun nativeDeliverNotification(pid: Long, json: String) {}
    @JvmStatic fun nativeSetLaunchNotification(json: String?) {}
    @JvmStatic fun nativeDeliverWebViewMessage(pid: Long, json: String) {}
    @JvmStatic fun nativeDeliverWebViewBlocked(pid: Long, url: String) {}
    @JvmStatic fun nativeDeliverAlertAction(action: String) {}

'''
mb = mb[:i0] + replacement_block + mb[i1:]

# Replace the USB / component external fun declarations near line 3240
usb_start = '    // Native callbacks — implemented in beam_jni.c → mob_deliver_vendor_usb_*.'
usb_end = '\n}\n\n// ── Composables'
u0 = mb.index(usb_start)
u1 = mb.index(usb_end, u0)
usb_replacement = '''    @JvmStatic fun nativeDeliverVendorUsbDevices(pid: Long, json: String) {}
    @JvmStatic fun nativeDeliverVendorUsbPermission(pid: Long, granted: Boolean, deviceJson: String) {}
    @JvmStatic fun nativeDeliverVendorUsbOpened(pid: Long, sessionId: Int, deviceJson: String) {}
    @JvmStatic fun nativeDeliverVendorUsbData(pid: Long, sessionId: Int, bytes: ByteArray, len: Int) {}
    @JvmStatic fun nativeDeliverVendorUsbWriteComplete(pid: Long, sessionId: Int, bytesWritten: Int) {}
    @JvmStatic fun nativeDeliverVendorUsbEvent(pid: Long, sessionId: Int, tag: String, reason: String) {}
    @JvmStatic fun nativeDeliverComponentEvent(handle: Int, event: String, payloadJson: String) {}'''
mb = mb[:u0] + usb_replacement + mb[u1:]

assert "external fun " not in mb, "Stray external fun left in MobBridge.kt!"
assert "external fun " not in ma, "Stray external fun left in MainActivity.kt!"
open(mb_path, "w").write(mb)
print("Rewired build.gradle, MainActivity.kt, and MobBridge.kt (0 BEAM externals remaining).")
PY

if [ "$PROJECT_ONLY" = "--project-only" ]; then echo "==> Project assembled at $OUT_PROJ"; exit 0; fi
echo "==> 4. Building APK offline with Gradle (Build station / cached Maven deps)..."
cd "$PH_ROOT"
SRC=$(BL_ANDROID_PROJECT="$OUT_PROJ" nix eval --impure --raw --file scripts/android-project-source.nix \
  --apply 'f: f { project = builtins.getEnv "BL_ANDROID_PROJECT"; }')
APK_OUT=$(nix build --max-jobs 0 --impure --no-link --print-out-paths --expr \
  "(builtins.getFlake \"git+file://$PH_ROOT\").lib.apk { project = builtins.storePath \"$SRC\"; release = false; }")

mkdir -p "$PH_ROOT/release"
cp -f "$APK_OUT/app-debug.apk" "$PH_ROOT/release/pocket-harness-native-$ABI-debug.apk"
chmod u+w "$PH_ROOT/release/pocket-harness-native-$ABI-debug.apk"
echo "==> DONE!"
ls -lh "$PH_ROOT/release/pocket-harness-native-$ABI-debug.apk" "$PH_ROOT/release/pocket-harness-x86_64-debug.apk" 2>/dev/null || ls -lh "$PH_ROOT/release/pocket-harness-native-$ABI-debug.apk"
