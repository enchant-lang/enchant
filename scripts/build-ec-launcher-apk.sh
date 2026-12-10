#!/usr/bin/env bash
# scripts/build-ec-launcher-apk.sh [arm64-v8a|x86_64]
#
# Builds the 100% Pure Enchant-Native Minimalist Launcher + Live Harness APK:
#   - ZERO MobBridge / ZERO BEAM / ZERO ERTS / ZERO OTP / ZERO Zig / ZERO Python
#   - Ships `libenchant_android.so` + `assets/app.ecimg` (compiled from `.ec.org`)
#   - Uses first-party `EnchantHost.kt` + `EnchantUi.kt` (~280 lines) + `BlBridge.kt` + `BlServices.kt`
set -euo pipefail

ABI="${1:-arm64-v8a}"
ENCHANT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PH_ROOT="/home/othman/projects/tiny-tools/mobile-app"
NDK_BIN="/nix/store/09fv8qh8c4hr2wl7azlqhr6cp6dmic00-android-sdk-ndk-27.2.12479018/libexec/android-sdk/ndk/27.2.12479018/toolchains/llvm/prebuilt/linux-x86_64/bin"
ENCHANT_BIN="$ENCHANT_ROOT/enchant-native/target/release/enchant-native"

case "$ABI" in
  x86_64)    RUST_TARGET="x86_64-linux-android" ;;
  arm64-v8a) RUST_TARGET="aarch64-linux-android" ;;
  *) echo "unsupported ABI: $ABI (expected arm64-v8a or x86_64)" >&2; exit 2 ;;
esac

SO_SRC="$ENCHANT_ROOT/enchant-native/target/$RUST_TARGET/release/libenchant_android.so"
BASE_PROJ="$PH_ROOT/_build/android/x86_64/android"
OUT_PROJ="/tmp/ec-launcher-build/$ABI/android"
RELEASE_DIR="$ENCHANT_ROOT/research/enchant-phone/release"

[ -f "$SO_SRC" ] || { echo "missing $SO_SRC" >&2; exit 1; }
[ -d "$BASE_PROJ" ] || { echo "missing base Gradle scaffold at $BASE_PROJ" >&2; exit 1; }

TMP_DIR=$(mktemp -d /tmp/ec-launcher-cfg-XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/ec/phone"

python3 - "$TMP_DIR/ec/phone/config.ec" <<'PY'
import json, os, sys
out = sys.argv[1]
url = os.environ.get("EC_LAUNCHER_HARNESS_URL", "http://100.124.205.18:8788")
with open(out, "w") as f:
    f.write("(ns ec.phone.config)\n")
    f.write('(defn deepseek-api-key [] "tailnet-relay")\n')
    f.write(f"(defn deepseek-base-url [] {json.dumps(url)})\n")
    f.write('(defn harness-model [] "deepseek-chat")\n')
PY

cat > "$TMP_DIR/entry.ec" <<'EOF'
(ns ec.phone.entry
  (:require [ec.android.host]
            [android.app]
            [android.ui]
            [ec.phone.config]
            [ec.phone.app]))
EOF

echo "==> 1. Compiling Enchant Launcher (.ec.org) into ECIMG003..."
rm -rf "$OUT_PROJ"
mkdir -p "$(dirname "$OUT_PROJ")"
cp -a "$BASE_PROJ" "$OUT_PROJ"

# NUKE ALL MobBridge, Pocket Harness, BEAM, OTP, CMake, and Zig artifacts!
rm -rf "$OUT_PROJ/app/src/main/jni" \
       "$OUT_PROJ/app/src/main/jniLibs" \
       "$OUT_PROJ/app/src/main/assets/bl-runtime.zip" \
       "$OUT_PROJ/app/src/main/assets/bl-runtime.sha256" \
       "$OUT_PROJ/app/src/main/java/org" \
       "$OUT_PROJ/app/src/main/java/io/beamlisp/android/BlRuntime.kt" \
       "$OUT_PROJ/app/build" "$OUT_PROJ/.gradle" "$OUT_PROJ/local.properties"

mkdir -p "$OUT_PROJ/app/src/main/assets" \
         "$OUT_PROJ/app/src/main/jniLibs/$ABI" \
         "$OUT_PROJ/app/src/main/java/org/enchant/launcher"

(cd "$ENCHANT_ROOT" && "$ENCHANT_BIN" image "$TMP_DIR/entry.ec" \
  -I priv/std \
  -I priv/lib \
  -I priv/compat \
  -I "$TMP_DIR" \
  -I research/enchant-phone/src \
  -o "$OUT_PROJ/app/src/main/assets/app.ecimg" \
  --keep-repl --no-bytecode)

echo "==> 2. Installing stripped libenchant_android.so ($ABI) & pure Enchant Kotlin host (0 MobBridge)..."
cp "$SO_SRC" "$OUT_PROJ/app/src/main/jniLibs/$ABI/libenchant_android.so"
"$NDK_BIN/llvm-strip" --strip-unneeded "$OUT_PROJ/app/src/main/jniLibs/$ABI/libenchant_android.so"
cp "$ENCHANT_ROOT/priv/android/kotlin/EnchantHost.kt" "$OUT_PROJ/app/src/main/java/io/beamlisp/android/EnchantHost.kt"
cp "$ENCHANT_ROOT/priv/android/kotlin/EnchantGlView.kt" "$OUT_PROJ/app/src/main/java/io/beamlisp/android/EnchantGlView.kt"
cp "$ENCHANT_ROOT/priv/android/kotlin/BlBridge.kt"    "$OUT_PROJ/app/src/main/java/io/beamlisp/android/BlBridge.kt"
cp "$ENCHANT_ROOT/priv/android/kotlin/BlServices.kt"  "$OUT_PROJ/app/src/main/java/io/beamlisp/android/BlServices.kt"

cat > "$OUT_PROJ/app/src/main/java/org/enchant/launcher/MainActivity.kt" <<'KT'
package org.enchant.launcher

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.enableEdgeToEdge
import io.beamlisp.android.BlBridge
import io.beamlisp.android.EnchantGlView
import io.beamlisp.android.EnchantHost
import org.json.JSONObject

class MainActivity : ComponentActivity() {
    private lateinit var glView: EnchantGlView

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        EnchantHost.ensureLoaded()
        BlBridge.attach(this)
        glView = EnchantGlView(this)
        EnchantHost.onRootJson = { _, _ -> /* rendered directly by gl_ec.rs via ec.gl/submit! */ }
        EnchantHost.onThemeJson = { _ -> }
        EnchantHost.onUiCall = { op, payload ->
            when (op) {
                "show_keyboard" -> {
                    val j = try { JSONObject(payload) } catch (_: Throwable) { JSONObject() }
                    glView.showKeyboard(j.optInt("change_handle", 0), j.optInt("submit_handle", 0), j.optString("text", ""))
                    """{"ok":true}"""
                }
                "hide_keyboard" -> { glView.hideKeyboard(); """{"ok":true}""" }
                else -> """{"ok":true}"""
            }
        }
        setContentView(glView)
        EnchantHost.startFromAsset(this, "ec.phone.app", "app.ecimg")
    }

    override fun onResume() {
        super.onResume()
        BlBridge.attach(this)
    }

    @Deprecated("Back handled by Enchant")
    override fun onBackPressed() {
        EnchantHost.nativeHandleBack()
    }
}
KT

echo "==> 3. Configuring Gradle, Manifest, network_security_config, and BlBridge ops..."
python3 - "$OUT_PROJ" "$ABI" <<'PY'
import os, re, sys

proj, abi = sys.argv[1], sys.argv[2]

# 3a. app/build.gradle
bg_path = os.path.join(proj, "app", "build.gradle")
bg = open(bg_path).read()
bg = re.sub(r"def mobOtpRelease[\s\S]*?def ertsVsn =[\s\S]*?'erts-17\.0'\n", "", bg)
bg = re.sub(r"        externalNativeBuild \{\n            cmake \{[\s\S]*?\n            \}\n        \}\n", "", bg)
bg = re.sub(r"    externalNativeBuild \{\n        cmake \{[\s\S]*?\n        \}\n    \}\n", "", bg)
bg = re.sub(r"ndk \{ abiFilters '[^']+' \}", f"ndk {{ abiFilters '{abi}' }}", bg)
bg = re.sub(r'applicationId "[^"]+"', 'applicationId "org.enchant.launcher"', bg)
bg = re.sub(r"versionCode \d+", "versionCode 3", bg)
bg = re.sub(r'versionName "[^"]+"', 'versionName "0.3.0 · loom-gl-gles3"', bg)
open(bg_path, "w").write(bg)

# 3b. AndroidManifest.xml -> org.enchant.launcher.MainActivity + HOME Launcher + QUERY_ALL_PACKAGES
mf_path = os.path.join(proj, "app", "src", "main", "AndroidManifest.xml")
mf = open(mf_path).read()
if "QUERY_ALL_PACKAGES" not in mf:
    mf = mf.replace("<application", '    <uses-permission android:name="android.permission.QUERY_ALL_PACKAGES" />\n\n    <application', 1)
if "allowNativeHeapPointerTagging" not in mf:
    mf = mf.replace(
        'android:extractNativeLibs="true"',
        'android:extractNativeLibs="true"\n        android:allowNativeHeapPointerTagging="false"\n        android:usesCleartextTraffic="true"',
        1,
    )
mf = re.sub(r'android:label="[^"]+"', 'android:label="Enchant"', mf)
mf = mf.replace('android:name=".MainActivity"', 'android:name="org.enchant.launcher.MainActivity"')
mf = mf.replace('android:name="org.beamlisp.pocket.harness.MainActivity"', 'android:name="org.enchant.launcher.MainActivity"')
if "android.intent.category.HOME" not in mf:
    mf = mf.replace(
        '<category android:name="android.intent.category.LAUNCHER" />',
        '<category android:name="android.intent.category.LAUNCHER" />\n                <category android:name="android.intent.category.HOME" />\n                <category android:name="android.intent.category.DEFAULT" />',
        1,
    )
open(mf_path, "w").write(mf)

# 3c. network_security_config.xml: allow Tailnet DeepSeek relay
nsc_path = os.path.join(proj, "app", "src", "main", "res", "xml", "network_security_config.xml")
if os.path.exists(nsc_path):
    nsc = open(nsc_path).read()
    if "100.124.205.18" not in nsc:
        nsc = nsc.replace('<domain includeSubdomains="false">localhost</domain>',
                          '<domain includeSubdomains="false">localhost</domain>\n        <domain includeSubdomains="false">100.124.205.18</domain>')
        open(nsc_path, "w").write(nsc)

# 3d. BlBridge.kt: add fast-path phone/service/persistence ops
bb_path = os.path.join(proj, "app", "src", "main", "java", "io", "beamlisp", "android", "BlBridge.kt")
bb = open(bb_path).read()
anchor_bb = '            "http" -> EnchantHost.httpRequest(req)'
launcher_ops = '''            "http" -> EnchantHost.httpRequest(req)
            "launcher_apps" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val pm = ctx.packageManager
                val intent = android.content.Intent(android.content.Intent.ACTION_MAIN, null).apply {
                    addCategory(android.content.Intent.CATEGORY_LAUNCHER)
                }
                val list = pm.queryIntentActivities(intent, 0)
                val arr = org.json.JSONArray()
                val seen = HashSet<String>()
                for (ri in list) {
                    val pkg = ri.activityInfo?.packageName ?: continue
                    if (pkg == ctx.packageName || !seen.add(pkg)) continue
                    val label = try { ri.loadLabel(pm).toString() } catch (_: Throwable) { pkg }
                    arr.put(org.json.JSONObject().put("pkg", pkg).put("label", label))
                }
                arr
            }
            "launch_app" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val intent = ctx.packageManager.getLaunchIntentForPackage(req.getString("pkg"))
                if (intent != null) {
                    intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                    ctx.startActivity(intent)
                    true
                } else false
            }
            "battery_info" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val bm = ctx.getSystemService(android.content.Context.BATTERY_SERVICE) as android.os.BatteryManager
                val pct = bm.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY)
                val status = bm.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_STATUS)
                val charging = status == android.os.BatteryManager.BATTERY_STATUS_CHARGING ||
                    status == android.os.BatteryManager.BATTERY_STATUS_FULL
                org.json.JSONObject().put("pct", if (pct in 0..100) pct else 84).put("charging", charging)
            }
            "perm_status" -> {
                val n = try { BlNotificationListener.connected() } catch (_: Throwable) { false }
                val a = try { BlReader.connected() } catch (_: Throwable) { false }
                val o = try { BlOverlay.permitted() } catch (_: Throwable) { false }
                org.json.JSONObject().put("notifications", n).put("accessibility", a).put("overlay", o)
            }
            "open_settings" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val which = req.optString("which", "accessibility")
                val intent = when (which) {
                    "notifications" -> android.content.Intent(android.provider.Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                    "overlay" -> android.content.Intent(android.provider.Settings.ACTION_MANAGE_OVERLAY_PERMISSION, android.net.Uri.parse("package:" + ctx.packageName))
                    else -> android.content.Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)
                }
                intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                ctx.startActivity(intent)
                true
            }
            "open_url" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val intent = android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse(req.getString("url")))
                intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                ctx.startActivity(intent)
                true
            }
            "notifs_active" -> {
                val inst = BlNotificationListener.instance
                if (inst != null) org.json.JSONArray(inst.active()) else org.json.JSONArray()
            }
            "notif_dismiss" -> {
                val inst = BlNotificationListener.instance
                if (inst != null) { inst.dismiss(req.getString("key")); true } else false
            }
            "notif_reply" -> {
                val inst = BlNotificationListener.instance
                if (inst != null) inst.act(req.getString("key"), req.optInt("index", 0), req.getString("text")) else false
            }
            "screen_texts" -> {
                val inst = BlReader.instance
                if (inst != null) {
                    val raw = org.json.JSONArray(inst.texts())
                    val out = org.json.JSONArray()
                    for (i in 0 until raw.length()) {
                        val t = raw.optJSONObject(i)?.optString("text", "") ?: ""
                        if (t.isNotEmpty()) out.put(t)
                    }
                    val pkg = inst.rootInActiveWindow?.packageName?.toString() ?: ""
                    org.json.JSONObject().put("pkg", pkg).put("texts", out)
                } else org.json.JSONObject().put("pkg", "").put("texts", org.json.JSONArray())
            }
            "screen_click" -> {
                val inst = BlReader.instance
                if (inst != null) inst.clickText(req.getString("label")) else false
            }
            "screen_type" -> {
                val inst = BlReader.instance
                val root = inst?.rootInActiveWindow
                val focused = root?.findFocus(android.view.accessibility.AccessibilityNodeInfo.FOCUS_INPUT)
                if (focused != null) {
                    val b = android.os.Bundle()
                    b.putCharSequence(android.view.accessibility.AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, req.getString("text"))
                    focused.performAction(android.view.accessibility.AccessibilityNodeInfo.ACTION_SET_TEXT, b)
                } else false
            }
            "screen_global" -> {
                val inst = BlReader.instance
                if (inst != null) inst.global(req.optString("action", "home")) else false
            }
            "overlay_show" -> BlOverlay.show(req.getString("spec"))
            "overlay_hide" -> BlOverlay.hide(req.optString("id", "ec-hud"))
            "state_save" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                java.io.File(ctx.filesDir, "ec-launcher-state.edn").writeText(req.getString("edn"))
                true
            }
            "state_load" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val f = java.io.File(ctx.filesDir, "ec-launcher-state.edn")
                if (f.exists()) f.readText() else ""
            }'''
assert anchor_bb in bb, "BlBridge http anchor not found"
bb = bb.replace(anchor_bb, launcher_ops, 1)
open(bb_path, "w").write(bb)
print("Assembled 100% Pure Enchant-Native Android project (ZERO MobBridge, ZERO Pocket Harness).")
PY

echo "==> 4. Building APK offline with Nix + Gradle..."
cd "$PH_ROOT"
SRC=$(BL_ANDROID_PROJECT="$OUT_PROJ" nix eval --impure --raw --file scripts/android-project-source.nix \
  --apply 'f: f { project = builtins.getEnv "BL_ANDROID_PROJECT"; }')
APK_OUT=$(nix build --max-jobs 0 --impure --no-link --print-out-paths --expr \
  "(builtins.getFlake \"git+file://$PH_ROOT\").lib.apk { project = builtins.storePath \"$SRC\"; release = false; }")

mkdir -p "$RELEASE_DIR"
cp -f "$APK_OUT/app-debug.apk" "$RELEASE_DIR/ec-launcher-$ABI-debug.apk"
chmod u+w "$RELEASE_DIR/ec-launcher-$ABI-debug.apk"
echo "==> BUILT: $RELEASE_DIR/ec-launcher-$ABI-debug.apk"
ls -lh "$RELEASE_DIR/ec-launcher-$ABI-debug.apk"
