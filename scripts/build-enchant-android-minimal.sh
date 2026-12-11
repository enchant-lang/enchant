#!/usr/bin/env bash
# scripts/build-enchant-android-minimal.sh [arm64-v8a|x86_64] [portable app namespace]
#
# Standalone ~3.5 MB Zero-Compose, Zero-AndroidX, Zero-Gradle Enchant Android APK Builder!
# Pipeline:
#   1. `enchant-native image` -> `assets/app.ecimg` (~315 KB)
#   2. `kotlinc` (~400 LOC pure-Android host against `android.jar`) -> `classes.jar`
#   3. `d8` -> `classes.dex`
#   4. `aapt2 compile` + `aapt2 link` -> base resource APK
#   5. Bundle `classes.dex`, `assets/app.ecimg`, and stripped `libenchant_android.so`
#   6. `zipalign -p 4` + `apksigner sign` -> ready-to-install ~3.5 MB APK!
set -euo pipefail

ABI="${1:-arm64-v8a}"
PORTABLE_APP="${2:-}"
if [[ -n "$PORTABLE_APP" && ! "$PORTABLE_APP" =~ ^[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)*$ ]]; then
  echo "Expected a portable Enchant namespace with an app-spec function" >&2
  exit 2
fi
ENCHANT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENCHANT_BIN="$ENCHANT_ROOT/enchant-native/target/release/enchant-native"

BUILD_TOOLS="/nix/store/cg20lf9iyqrvb3m8w0mrs7qssk81lsf1-android-sdk-build-tools-35.0.0/libexec/android-sdk/build-tools/35.0.0"
ANDROID_JAR="/nix/store/4d2z6137wkdncjf37zxni9cvff5db7cv-android-sdk-platforms-35/libexec/android-sdk/platforms/android-35/android.jar"
KOTLIN_HOME="/nix/store/dhbsv3bhkx2l5xsq0q36vzihbgr797wm-kotlin-2.4.20"
JDK_HOME="/nix/store/2cv1b5y6h029cvg07c944pq89fszwbya-openjdk-21.0.12.1+1"
NDK_BIN="/nix/store/09fv8qh8c4hr2wl7azlqhr6cp6dmic00-android-sdk-ndk-27.2.12479018/libexec/android-sdk/ndk/27.2.12479018/toolchains/llvm/prebuilt/linux-x86_64/bin"

export JAVA_HOME="$JDK_HOME"
export PATH="$JDK_HOME/bin:$KOTLIN_HOME/bin:$BUILD_TOOLS:$PATH"

case "$ABI" in
  x86_64)    RUST_TARGET="x86_64-linux-android" ;;
  arm64-v8a) RUST_TARGET="aarch64-linux-android" ;;
  *) echo "unsupported ABI: $ABI (expected arm64-v8a or x86_64)" >&2; exit 2 ;;
esac

SO_SRC="$ENCHANT_ROOT/enchant-native/target/$RUST_TARGET/release/libenchant_android.so"
RELEASE_DIR="$ENCHANT_ROOT/research/enchant-phone/release"
KEYSTORE="${EC_ANDROID_KEYSTORE:-$HOME/.android/enchant-debug.jks}"

[ -f "$SO_SRC" ] || { echo "missing $SO_SRC" >&2; exit 1; }
[ -x "$ENCHANT_BIN" ] || { echo "missing $ENCHANT_BIN" >&2; exit 1; }

WORK=$(mktemp -d /tmp/enchant-apk-min-XXXXXX)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/cfg/ec/phone" "$WORK/src/io/beamlisp/android" "$WORK/src/org/enchant/launcher" \
         "$WORK/res/values" "$WORK/res/xml" "$WORK/compiled-res" "$WORK/dex" "$WORK/stage/assets" \
         "$WORK/stage/lib/$ABI"

# 1. Generate runtime Tailnet relay config (zero secrets in APK) & compile app.ecimg
python3 - "$WORK/cfg/ec/phone/config.ec" <<'PY'
import json, os, sys
out = sys.argv[1]
url = os.environ.get("EC_LAUNCHER_HARNESS_URL", "http://100.124.205.18:8788")
with open(out, "w") as f:
    f.write("(ns ec.phone.config)\n")
    f.write('(defn deepseek-api-key [] "tailnet-relay")\n')
    f.write(f"(defn deepseek-base-url [] {json.dumps(url)})\n")
    f.write('(defn harness-model [] "deepseek-chat")\n')
PY

cat > "$WORK/cfg/entry.ec" <<'EOF'
(ns ec.phone.entry
  (:require [ec.android.host]
            [android.app]
            [android.ui]
            [ec.phone.config]
            [ec.phone.app]))
EOF

if [[ -n "$PORTABLE_APP" ]]; then
  REPL_OPTION=""
  if [[ -n "${EC_ANDROID_REPL_PORT:-}" ]]; then
    [[ "$EC_ANDROID_REPL_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( EC_ANDROID_REPL_PORT <= 65535 )) || {
      echo "EC_ANDROID_REPL_PORT must be a TCP port from 1 through 65535" >&2
      exit 2
    }
    REPL_OPTION=":repl-port $EC_ANDROID_REPL_PORT"
  fi
  # The runtime looks up on-start in this namespace after restoring the image.
  cat > "$WORK/cfg/ec/phone/app.ec" <<EOF
(ns ec.phone.app (:require [$PORTABLE_APP :as app] [ec.ui.portable :as portable] [ec.ui.gui]))
(defn on-start [] (portable/run! (app/app-spec) {:target :android $REPL_OPTION}))
EOF
fi

echo "==> 1. Compiling Enchant (.ec.org) -> app.ecimg..."
(cd "$ENCHANT_ROOT" && "$ENCHANT_BIN" image "$WORK/cfg/entry.ec" \
  -I priv/std \
  -I priv/lib \
  -I priv/compat \
  -I "$WORK/cfg" \
  -I examples \
  -I research/enchant-phone/src \
  -o "$WORK/stage/assets/app.ecimg" \
  --keep-repl --no-bytecode)

# 2. Copy pure-Enchant Kotlin host (~400 LOC, ZERO AndroidX, ZERO Compose)
cp "$ENCHANT_ROOT/priv/android/kotlin/EnchantHost.kt"   "$WORK/src/io/beamlisp/android/EnchantHost.kt"
cp "$ENCHANT_ROOT/priv/android/kotlin/EnchantGlView.kt" "$WORK/src/io/beamlisp/android/EnchantGlView.kt"
cp "$ENCHANT_ROOT/priv/android/kotlin/BlBridge.kt"      "$WORK/src/io/beamlisp/android/BlBridge.kt"
cp "$ENCHANT_ROOT/priv/android/kotlin/BlServices.kt"    "$WORK/src/io/beamlisp/android/BlServices.kt"

# Inject all-4-tier launcher ops into BlBridge.kt
python3 - "$WORK/src/io/beamlisp/android/BlBridge.kt" <<'PY'
import sys
p = sys.argv[1]
bb = open(p).read()
anchor = '            "http" -> EnchantHost.httpRequest(req)'
launcher_ops = '''            "http" -> EnchantHost.httpRequest(req)
            "installed_apps" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val pm = ctx.packageManager
                val intent = android.content.Intent(android.content.Intent.ACTION_MAIN, null)
                intent.addCategory(android.content.Intent.CATEGORY_LAUNCHER)
                val list = pm.queryIntentActivities(intent, 0)
                val arr = org.json.JSONArray()
                val seen = HashSet<String>()
                for (ri in list) {
                    val pkg = ri.activityInfo.packageName ?: continue
                    if (pkg == ctx.packageName || !seen.add(pkg)) continue
                    val label = ri.loadLabel(pm)?.toString() ?: pkg
                    val o = org.json.JSONObject()
                    o.put("pkg", pkg)
                    o.put("label", label)
                    arr.put(o)
                }
                arr
            }
            "launch_app" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val pkg = req.getString("pkg")
                val li = ctx.packageManager.getLaunchIntentForPackage(pkg)
                if (li != null) {
                    li.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                    ctx.startActivity(li)
                    true
                } else false
            }
            "system_status" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val bm = ctx.getSystemService(android.content.Context.BATTERY_SERVICE) as android.os.BatteryManager
                val pct = bm.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY)
                val cal = java.util.Calendar.getInstance()
                val hh = String.format(java.util.Locale.US, "%02d", cal.get(java.util.Calendar.HOUR_OF_DAY))
                val mm = String.format(java.util.Locale.US, "%02d", cal.get(java.util.Calendar.MINUTE))
                val dateFmt = java.text.SimpleDateFormat("EEE, d MMM", java.util.Locale.US)
                val o = org.json.JSONObject()
                o.put("time", "$hh:$mm")
                o.put("date", dateFmt.format(cal.time))
                o.put("battery", pct)
                o.put("device", android.os.Build.MODEL)
                o
            }
            "permissions_status" -> {
                val ctx = context ?: throw IllegalStateException("no context")
                val o = org.json.JSONObject()
                o.put("notifications", BlNotificationListener.instance != null)
                o.put("accessibility", BlReader.instance != null)
                o.put("overlay", android.provider.Settings.canDrawOverlays(ctx))
                o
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
assert anchor in bb, "BlBridge anchor not found"
open(p, "w").write(bb.replace(anchor, launcher_ops, 1))
PY

# Plain android.app.Activity MainActivity (ZERO AndroidX, ZERO Compose!)
cat > "$WORK/src/org/enchant/launcher/MainActivity.kt" <<'KT'
package org.enchant.launcher

import android.app.Activity
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.beamlisp.android.BlBridge
import io.beamlisp.android.EnchantGlView
import io.beamlisp.android.EnchantHost
import org.json.JSONObject

class MainActivity : Activity() {
    private lateinit var glView: EnchantGlView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS)
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false)
        }
        EnchantHost.ensureLoaded()
        BlBridge.attach(this)
        glView = EnchantGlView(this)
        glView.bindHost()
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

# 3. Manifest & minimal XML resources
cat > "$WORK/AndroidManifest.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="org.enchant.launcher"
    android:versionCode="2"
    android:versionName="0.2.0-gl-minimal">
    <uses-sdk android:minSdkVersion="28" android:targetSdkVersion="35" />
    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.QUERY_ALL_PACKAGES" />
    <uses-permission android:name="android.permission.SYSTEM_ALERT_WINDOW" />
    <uses-feature android:glEsVersion="0x00030000" android:required="true" />

    <application
        android:label="Enchant"
        android:theme="@style/EnchantTheme"
        android:usesCleartextTraffic="true"
        android:networkSecurityConfig="@xml/network_security_config"
        android:extractNativeLibs="false">
        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTask"
            android:windowSoftInputMode="adjustResize">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.HOME" />
                <category android:name="android.intent.category.DEFAULT" />
            </intent-filter>
        </activity>

        <service
            android:name="io.beamlisp.android.BlNotificationListener"
            android:label="Enchant Notifications"
            android:permission="android.permission.BIND_NOTIFICATION_LISTENER_SERVICE"
            android:exported="true">
            <intent-filter>
                <action android:name="android.service.notification.NotificationListenerService" />
            </intent-filter>
        </service>

        <service
            android:name="io.beamlisp.android.BlReader"
            android:label="Enchant Screen Reader"
            android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE"
            android:exported="true">
            <intent-filter>
                <action android:name="android.accessibilityservice.AccessibilityService" />
            </intent-filter>
            <meta-data
                android:name="android.accessibilityservice"
                android:resource="@xml/bl_accessibility_service" />
        </service>
    </application>
</manifest>
XML
if [[ -n "$PORTABLE_APP" ]]; then
  python3 - "$WORK/AndroidManifest.xml" "$PORTABLE_APP" <<'PYXML'
import sys
import xml.etree.ElementTree as ET
path, app = sys.argv[1:]
namespace = "http://schemas.android.com/apk/res/android"
ET.register_namespace("android", namespace)
attr = "{%s}" % namespace
tree = ET.parse(path)
root = tree.getroot()
activity_class = root.get("package") + ".MainActivity"
root.set("package", "org.enchant.portable." + app.replace("-", "_"))
application = root.find("application")
application.set(attr + "label", app.rsplit(".", 1)[-1].replace("-", " ").title())
activity = application.find("activity")
activity.set(attr + "name", activity_class)
intent = activity.find("intent-filter")
for category in intent.findall("category"):
    if category.get(attr + "name") == "android.intent.category.HOME":
        intent.remove(category)
for service in application.findall("service"):
    application.remove(service)
for permission in root.findall("uses-permission"):
    if permission.get(attr + "name") != "android.permission.INTERNET":
        root.remove(permission)
tree.write(path, encoding="utf-8", xml_declaration=True)
PYXML
fi


cat > "$WORK/res/values/styles.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <style name="EnchantTheme" parent="android:Theme.DeviceDefault.NoActionBar">
        <item name="android:windowBackground">#03060E</item>
        <item name="android:statusBarColor">#00000000</item>
        <item name="android:navigationBarColor">#00000000</item>
    </style>
</resources>
XML

cat > "$WORK/res/xml/network_security_config.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
    <base-config cleartextTrafficPermitted="true">
        <trust-anchors><certificates src="system" /></trust-anchors>
    </base-config>
</network-security-config>
XML

cat > "$WORK/res/xml/bl_accessibility_service.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<accessibility-service xmlns:android="http://schemas.android.com/apk/res/android"
    android:accessibilityEventTypes="typeAllMask"
    android:accessibilityFeedbackType="feedbackGeneric"
    android:accessibilityFlags="flagDefault|flagReportViewIds|flagRetrieveInteractiveWindows"
    android:canRetrieveWindowContent="true"
    android:canPerformGestures="true"
    android:notificationTimeout="100" />
XML

echo "==> 2. Compiling ~400 LOC Kotlin host with kotlinc (ZERO Compose, ZERO AndroidX)..."
kotlinc -jvm-target 11 -no-reflect -classpath "$ANDROID_JAR" \
  "$WORK/src/io/beamlisp/android/EnchantHost.kt" \
  "$WORK/src/io/beamlisp/android/EnchantGlView.kt" \
  "$WORK/src/io/beamlisp/android/BlBridge.kt" \
  "$WORK/src/io/beamlisp/android/BlServices.kt" \
  "$WORK/src/org/enchant/launcher/MainActivity.kt" \
  -d "$WORK/classes.jar"

echo "==> 3. Dexing with d8 (min-api 28)..."
d8 --min-api 28 --lib "$ANDROID_JAR" --output "$WORK/dex" \
  "$WORK/classes.jar" "$KOTLIN_HOME/lib/kotlin-stdlib.jar" >"$WORK/d8.log" 2>&1 || { tail -n 40 "$WORK/d8.log" >&2; exit 1; }

echo "==> 4. Linking resources with aapt2..."
aapt2 compile --dir "$WORK/res" -o "$WORK/compiled-res/res.zip"
aapt2 link -I "$ANDROID_JAR" --manifest "$WORK/AndroidManifest.xml" \
  -o "$WORK/unaligned.apk" "$WORK/compiled-res/res.zip"

echo "==> 5. Stripping libenchant_android.so ($ABI) & assembling APK..."
cp "$SO_SRC" "$WORK/stage/lib/$ABI/libenchant_android.so"
"$NDK_BIN/llvm-strip" --strip-unneeded "$WORK/stage/lib/$ABI/libenchant_android.so"

# Pack classes.dex, assets/app.ecimg, and uncompressed libenchant_android.so into unaligned.apk
python3 - "$WORK/unaligned.apk" "$WORK/dex/classes.dex" "$WORK/stage/assets/app.ecimg" "$WORK/stage/lib/$ABI/libenchant_android.so" "$ABI" <<'PY'
import sys, zipfile
apk, dex, ecimg, so, abi = sys.argv[1:6]
with zipfile.ZipFile(apk, "a") as zf:
    zf.write(dex, "classes.dex", compress_type=zipfile.ZIP_DEFLATED)
    zf.write(ecimg, "assets/app.ecimg", compress_type=zipfile.ZIP_DEFLATED)
    # Uncompressed .so for extractNativeLibs="false" + zipalign -P 16 / -p 4
    zf.write(so, f"lib/{abi}/libenchant_android.so", compress_type=zipfile.ZIP_STORED)
PY

echo "==> 6. Zipaligning (16KB page-aligned .so) & signing APK..."
zipalign -f -p -P 16 4 "$WORK/unaligned.apk" "$WORK/aligned.apk" 2>/dev/null || zipalign -f -p 4 "$WORK/unaligned.apk" "$WORK/aligned.apk"

if [ ! -f "$KEYSTORE" ]; then
  mkdir -p "$(dirname "$KEYSTORE")"
  keytool -genkeypair -v -keystore "$KEYSTORE" -storepass android -keypass android \
    -alias enchant -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Enchant, OU=Loom, O=EnchantOS, C=MA" >/dev/null 2>&1
fi

mkdir -p "$RELEASE_DIR"
OUT_APK="$RELEASE_DIR/${PORTABLE_APP:-ec-launcher}-$ABI-minimal.apk"
apksigner sign --ks "$KEYSTORE" --ks-pass pass:android --key-pass pass:android \
  --ks-key-alias enchant --out "$OUT_APK" "$WORK/aligned.apk"

echo "==> BUILT ZERO-COMPOSE APK: $OUT_APK"
ls -lh "$OUT_APK"
python3 -m zipfile -l "$OUT_APK"
