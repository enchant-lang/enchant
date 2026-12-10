// EnchantHost.kt — Kotlin side of the Enchant-Native Android host bridge.
//
// Pairs 1:1 with `enchant-native/src/android_jni.rs` (`libenchant_android.so`):
//   * Loads `libenchant_android.so` (zero ERTS, zero OTP, zero Zig, zero BlRuntime.zip!)
//   * Reads `assets/app.ecimg` straight into memory (~240–600 KB) and boots in ~10 ms
//   * Routes UTF-8 byte[] Compose tree/theme updates to `onRootJson` / `onThemeJson`
//   * Forwards Compose gestures/inputs/back/connectivity directly into `:android_ui`
//   * Provides native Android HTTPS (`HttpURLConnection`, system truststore + TLS 1.3)
package io.beamlisp.android

import android.content.Context
import android.util.Base64
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean

object EnchantHost {
    private val loaded = AtomicBoolean(false)
    private val started = AtomicBoolean(false)

    // Hooked by MainActivity / ComposeHost (`MobBridge.setRootJson` & `MobBridge.setTheme`).
    @Volatile var onRootJson: ((json: String, transition: String) -> Unit)? = null
    @Volatile var onThemeJson: ((json: String) -> Unit)? = null
    @Volatile var onUiCall: ((op: String, payloadJson: String) -> String)? = null

    fun ensureLoaded() {
        if (loaded.compareAndSet(false, true)) {
            System.loadLibrary("enchant_android")
            nativeRegisterUi()
        }
    }

    /** Boot `appNs` from `assets/app.ecimg` (idempotent per process). */
    fun startFromAsset(ctx: Context, appNs: String, assetName: String = "app.ecimg"): Boolean {
        ensureLoaded()
        if (!started.compareAndSet(false, true)) return true
        val ecimg = ctx.assets.open(assetName).use { it.readBytes() }
        return nativeStartImage(ctx.filesDir.absolutePath, ecimg, appNs)
    }

    // ── Called from Rust (`android_jni.rs`) via UTF-8 byte[] (emoji-safe) ───

    @JvmStatic fun setRootJsonBytes(jsonBytes: ByteArray, transitionBytes: ByteArray) {
        val json = String(jsonBytes, Charsets.UTF_8)
        val tr = String(transitionBytes, Charsets.UTF_8)
        onRootJson?.invoke(json, tr)
    }

    @JvmStatic fun setThemeBytes(jsonBytes: ByteArray) {
        val json = String(jsonBytes, Charsets.UTF_8)
        onThemeJson?.invoke(json)
    }

    @JvmStatic fun uiCallBytes(reqBytes: ByteArray): ByteArray {
        val raw = String(reqBytes, Charsets.UTF_8)
        val nl = raw.indexOf('\n')
        val op = if (nl >= 0) raw.substring(0, nl) else raw
        val payload = if (nl >= 0) raw.substring(nl + 1) else "{}"
        val ans = onUiCall?.invoke(op, payload) ?: """{"ok":true}"""
        return ans.toByteArray(Charsets.UTF_8)
    }

    /** Native Android HTTPS helper (called from `BlBridge` op `"http"`).
     *  Uses Android's system truststore & BoringSSL TLS 1.3 — 0 bytes of OpenSSL bundled. */
    @JvmStatic fun httpRequest(req: JSONObject): JSONObject {
        val method = req.optString("method", "GET")
        val url = URL(req.getString("url"))
        val timeout = req.optInt("timeout_ms", 30_000)
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = timeout
            readTimeout = timeout
            instanceFollowRedirects = true
        }
        req.optJSONObject("headers")?.let { hdrs ->
            val keys = hdrs.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                conn.setRequestProperty(k, hdrs.optString(k, ""))
            }
        }
        val bodyB64 = req.optString("body_b64", "")
        if (bodyB64.isNotEmpty()) {
            val body = Base64.decode(bodyB64, Base64.DEFAULT)
            conn.doOutput = true
            conn.outputStream.use { it.write(body) }
        }
        val status = conn.responseCode
        val stream = if (status in 200..399) conn.inputStream else conn.errorStream
        val respBytes = if (stream != null) {
            stream.use { s ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(8192)
                while (true) {
                    val n = s.read(buf)
                    if (n < 0) break
                    out.write(buf, 0, n)
                }
                out.toByteArray()
            }
        } else ByteArray(0)
        val respHdrs = JSONObject()
        conn.headerFields?.forEach { (k, vs) ->
            if (k != null && vs != null) respHdrs.put(k.lowercase(), vs.joinToString(", "))
        }
        conn.disconnect()
        return JSONObject()
            .put("status", status)
            .put("headers", respHdrs)
            .put("body_b64", Base64.encodeToString(respBytes, Base64.NO_WRAP))
    }

    // ── Native JNI entrypoints in `libenchant_android.so` ───────────────────

    @JvmStatic external fun nativeRegisterUi()
    @JvmStatic external fun nativeStartImage(filesDir: String, ecimg: ByteArray, appNs: String): Boolean

    @JvmStatic external fun nativeSendTap(handle: Int)
    @JvmStatic external fun nativeSendLongPress(handle: Int)
    @JvmStatic external fun nativeSendDoubleTap(handle: Int)
    @JvmStatic external fun nativeSendDismiss(handle: Int)
    @JvmStatic external fun nativeSendChangeStr(handle: Int, valueUtf8: ByteArray)
    @JvmStatic external fun nativeSendChangeBool(handle: Int, value: Boolean)
    @JvmStatic external fun nativeSendChangeFloat(handle: Int, value: Float)
    @JvmStatic external fun nativeSendFocus(handle: Int)
    @JvmStatic external fun nativeSendBlur(handle: Int)
    @JvmStatic external fun nativeSendSubmit(handle: Int)
    @JvmStatic external fun nativeHandleBack()
    @JvmStatic external fun nativeNotifyConnectivity(
        online: Boolean, transport: String, expensive: Boolean, validated: Boolean
    )
    @JvmStatic external fun nativeNotifyOrientation(orient: String)
    @JvmStatic external fun nativeDeliverDeviceEvent(kind: String, jsonUtf8: ByteArray)


    /** Rasterize a single line of text at exact native pixels with full Unicode, Arabic RTL,
     *  Color Emoji, and exact Typeface weight. Returns [w:4B BE][h:4B BE][RGBA8 premultiplied]. */
    @JvmStatic fun rasterizeTextRun(utf8: ByteArray, sizePx: Int, weight: Int, argb: Int): ByteArray {
        val text = String(utf8, Charsets.UTF_8)
        if (text.isEmpty()) return ByteArray(0)
        val tf = when (weight) {
            0 -> android.graphics.Typeface.create("sans-serif-light", android.graphics.Typeface.NORMAL)
            2 -> android.graphics.Typeface.create("sans-serif-medium", android.graphics.Typeface.NORMAL)
            3 -> android.graphics.Typeface.create("sans-serif", android.graphics.Typeface.BOLD)
            else -> android.graphics.Typeface.create("sans-serif", android.graphics.Typeface.NORMAL)
        }
        val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG or android.graphics.Paint.SUBPIXEL_TEXT_FLAG).apply {
            color = argb
            textSize = sizePx.coerceIn(8, 360).toFloat()
            typeface = tf
        }
        val fm = paint.fontMetrics
        val tw = kotlin.math.ceil(paint.measureText(text).toDouble()).toInt().coerceIn(2, 2048)
        val th = kotlin.math.ceil((fm.descent - fm.ascent).toDouble()).toInt().coerceIn(2, 512)
        val bmp = android.graphics.Bitmap.createBitmap(tw, th, android.graphics.Bitmap.Config.ARGB_8888)
        val canvas = android.graphics.Canvas(bmp)
        canvas.drawText(text, 0f, -fm.ascent, paint)
        val out = java.nio.ByteBuffer.allocate(8 + tw * th * 4).order(java.nio.ByteOrder.BIG_ENDIAN)
        out.putInt(tw).putInt(th)
        bmp.copyPixelsToBuffer(out)
        bmp.recycle()
        return out.array()
    }

    // ── Unified OpenGL ES 3.0 Renderer (`gl_ec.rs`) ────────────────────────
    @JvmStatic external fun nativeGlAttach(surface: android.view.Surface, width: Int, height: Int, density: Float): Boolean
    @JvmStatic external fun nativeGlResize(width: Int, height: Int, density: Float)
    @JvmStatic external fun nativeGlDetach()
    @JvmStatic external fun nativeGlUploadFont(pixels: ByteArray, width: Int, height: Int, cols: Int, rows: Int, advancesCsv: ByteArray)
    @JvmStatic external fun nativeGlTouch(action: Int, xDp: Float, yDp: Float)
}
