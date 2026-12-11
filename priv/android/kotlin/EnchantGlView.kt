// EnchantGlView.kt — Pure Android SurfaceView + Native Typeface Atlas + Touch/IME Bridge.
//
// ZERO Jetpack Compose, ZERO Material 3, ZERO MobBridge (~145 lines).
// Hands the raw `ANativeWindow` straight to `libenchant_android.so` (`gl_ec.rs`),
// which renders the entire UI at 60/120 FPS in OpenGL ES 3.0 (Backdrop Shader ->
// Dual-Kawase Frosted Glass Blur -> SDF Rounded Rects -> High-DPI Glyph Atlas).
package io.beamlisp.android

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.text.Editable
import android.text.TextWatcher
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout

class EnchantGlView(context: Context) : FrameLayout(context) {
    private val density = context.resources.displayMetrics.density
    private val surfaceView = SurfaceView(context)
    private val hiddenInput = EditText(context)
    @Volatile private var activeChangeHandle: Int = 0
    @Volatile private var activeSubmitHandle: Int = 0
    private var suppressWatch = false
    private var atlasUploaded = false

    init {
        isFocusableInTouchMode = true
        requestFocus()
        setBackgroundColor(Color.rgb(3, 6, 14))
        addView(surfaceView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))

        // Tiny offscreen EditText for native Android soft keyboard (IME)
        hiddenInput.apply {
            setBackgroundColor(Color.TRANSPARENT)
            setTextColor(Color.TRANSPARENT)
            isCursorVisible = false
            setSingleLine(true)
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, st: Int, c: Int, a: Int) {}
                override fun onTextChanged(s: CharSequence?, st: Int, b: Int, c: Int) {}
                override fun afterTextChanged(s: Editable?) {
                    if (suppressWatch) return
                    val h = activeChangeHandle
                    if (h > 0) EnchantHost.nativeSendChangeStr(h, (s?.toString() ?: "").toByteArray(Charsets.UTF_8))
                }
            })
            setOnEditorActionListener { _, actionId, event ->
                val isSend = actionId == EditorInfo.IME_ACTION_SEND ||
                    actionId == EditorInfo.IME_ACTION_DONE ||
                    (event != null && event.keyCode == KeyEvent.KEYCODE_ENTER && event.action == KeyEvent.ACTION_DOWN &&
                        (maxLines == 1 || event.isCtrlPressed))
                if (isSend) {
                    val h = activeSubmitHandle
                    if (h > 0) EnchantHost.nativeSendSubmit(h)
                    hideKeyboard()
                    true
                } else false
            }
        }
        addView(hiddenInput, LayoutParams(1, 1, Gravity.BOTTOM))

        surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                if (!atlasUploaded) {
                    uploadSystemFontAtlas()
                    atlasUploaded = true
                }
                val r = holder.surfaceFrame
                val w = if (r.width() > 0) r.width() else width.coerceAtLeast(1)
                val h = if (r.height() > 0) r.height() else height.coerceAtLeast(1)
                EnchantHost.nativeGlAttach(holder.surface, w, h, density)
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) {
                EnchantHost.nativeGlResize(w, h, density)
            }

            override fun surfaceDestroyed(holder: SurfaceHolder) {
                EnchantHost.nativeGlDetach()
            }
        })

        surfaceView.setOnTouchListener { _, ev ->
            val xDp = ev.x / density
            val yDp = ev.y / density
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> EnchantHost.nativeGlTouch(0, xDp, yDp)
                MotionEvent.ACTION_MOVE -> EnchantHost.nativeGlTouch(1, xDp, yDp)
                MotionEvent.ACTION_UP -> EnchantHost.nativeGlTouch(2, xDp, yDp)
                MotionEvent.ACTION_CANCEL -> EnchantHost.nativeGlTouch(4, xDp, yDp)
            }
            true
        }
    }

    /** Connect native window geometry and IME requests to the active Enchant surface. */
    fun bindHost() {
        var useInsets = false
        setOnApplyWindowInsetsListener { _, insets ->
            @Suppress("DEPRECATION")
            if (useInsets) setPadding(insets.systemWindowInsetLeft, insets.systemWindowInsetTop,
                insets.systemWindowInsetRight, insets.systemWindowInsetBottom)
            else setPadding(0, 0, 0, 0)
            insets
        }
        EnchantHost.onRootJson = { json, _ ->
            val requested = org.json.JSONObject(json).optJSONObject("props")?.optBoolean("system_insets") == true
            post {
                if (useInsets != requested) {
                    useInsets = requested
                    requestApplyInsets()
                }
            }
        }
        EnchantHost.onThemeJson = { _ -> }
        EnchantHost.onUiCall = { op, payload ->
            when (op) {
                "show_keyboard" -> {
                    val args = org.json.JSONObject(payload)
                    showKeyboard(args.optInt("change_handle"), args.optInt("submit_handle"),
                        args.optString("text"), args.optBoolean("multiline"))
                }
                "hide_keyboard" -> hideKeyboard()
            }
            """{"ok":true}"""
        }
    }

    fun showKeyboard(changeHandle: Int, submitHandle: Int, currentText: String, multiline: Boolean = false) {
        post {
            activeChangeHandle = changeHandle
            activeSubmitHandle = submitHandle
            suppressWatch = true
            hiddenInput.setSingleLine(!multiline)
            hiddenInput.imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            hiddenInput.setText(currentText)
            hiddenInput.setSelection(currentText.length)
            suppressWatch = false
            hiddenInput.requestFocus()
            val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.showSoftInput(hiddenInput, InputMethodManager.SHOW_IMPLICIT)
        }
    }

    fun hideKeyboard() {
        post {
            val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.hideSoftInputFromWindow(hiddenInput.windowToken, 0)
            hiddenInput.clearFocus()
        }
    }

    /** Rasterize Android's native crisp Sans-Serif Typeface into a 1024x384 alpha atlas
     *  (16x6 grid of 64x64 cells for ASCII 32..127) and upload once to `gl_ec.rs`. */
    private fun uploadSystemFontAtlas() {
        val cols = 16; val rows = 6
        val cw = 64; val ch = 64
        val w = cols * cw; val h = rows * ch
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ALPHA_8)
        val canvas = Canvas(bmp)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 46f
            typeface = Typeface.create("sans-serif", Typeface.NORMAL)
        }
        val fm = paint.fontMetrics
        val baselineOff = (ch - (fm.descent - fm.ascent)) * 0.5f - fm.ascent
        val advs = StringBuilder()
        for (i in 0 until 96) {
            val s = (32 + i).toChar().toString()
            val gx = i % cols
            val gy = i / cols
            val advPx = paint.measureText(s)
            if (i > 0) advs.append(',')
            advs.append(String.format(java.util.Locale.US, "%.4f", (advPx / 46f).coerceIn(0.22f, 1.15f)))
            canvas.drawText(s, gx * cw + 3f, gy * ch + baselineOff, paint)
        }
        val buf = java.nio.ByteBuffer.allocate(w * h)
        bmp.copyPixelsToBuffer(buf)
        bmp.recycle()
        EnchantHost.nativeGlUploadFont(buf.array(), w, h, cols, rows, advs.toString().toByteArray(Charsets.UTF_8))
    }
}
