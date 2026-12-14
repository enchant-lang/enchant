// EnchantUi.kt — Pure Enchant-Native Jetpack Compose + OpenGL ES 3.0 Renderer.
//
// ZERO MobBridge, ZERO Elixir/BEAM cruft, ZERO legacy workarounds (~270 lines).
// Renders JSON UI trees pushed by `EnchantHost.setRootJsonBytes` directly onto
// edge-to-edge Compose + 60 FPS OpenGL ES 3.0 fragment shaders (`gpu_view`).
package io.beamlisp.android

import android.content.Context
import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.os.SystemClock
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10

data class EcNode(
    val type: String,
    val props: Map<String, Any?>,
    val children: List<EcNode>,
)

object EnchantUi {
    val rootState = mutableStateOf<EcNode?>(null)

    fun setRootJson(json: String) {
        val node = try { parseNode(JSONObject(json)) } catch (_: Throwable) { null }
        if (node != null) rootState.value = node
    }

    private fun parseNode(obj: JSONObject): EcNode {
        val type = obj.optString("type", "column")
        val propsObj = obj.optJSONObject("props")
        val props = HashMap<String, Any?>()
        if (propsObj != null) {
            val ks = propsObj.keys()
            while (ks.hasNext()) {
                val k = ks.next()
                val v = propsObj.opt(k)
                props[k] = if (v === JSONObject.NULL) null else v
            }
        }
        val arr = obj.optJSONArray("children")
        val kids = ArrayList<EcNode>()
        if (arr != null) {
            for (i in 0 until arr.length()) {
                val c = arr.optJSONObject(i)
                if (c != null) kids.add(parseNode(c))
            }
        }
        return EcNode(type, props, kids)
    }

    @Composable
    fun Root() {
        val node = rootState.value
        Box(modifier = Modifier.fillMaxSize().background(Color(0xFF03060E))) {
            if (node != null) RenderNode(node, Modifier)
        }
    }
}

// ── Prop Helpers ────────────────────────────────────────────────────────────

private fun fProp(p: Map<String, Any?>, k: String): Float? = when (val v = p[k]) {
    is Number -> v.toFloat()
    is String -> v.toFloatOrNull()
    else -> null
}

private fun iProp(p: Map<String, Any?>, k: String): Int? = when (val v = p[k]) {
    is Number -> v.toInt()
    is String -> v.toIntOrNull()
    else -> null
}

private fun bProp(p: Map<String, Any?>, k: String): Boolean? = p[k] as? Boolean

private fun colorProp(p: Map<String, Any?>, k: String): Color {
    val v = p[k] ?: return Color.Unspecified
    return when (v) {
        is Number -> Color(v.toInt())
        is String -> try {
            val h = v.removePrefix("#")
            when (h.length) {
                6 -> Color((0xFF000000L or h.toLong(16)).toInt())
                8 -> Color(h.toLong(16).toInt())
                else -> Color.Unspecified
            }
        } catch (_: Throwable) { Color.Unspecified }
        else -> Color.Unspecified
    }
}

@OptIn(ExperimentalFoundationApi::class)
private fun enchantModifier(p: Map<String, Any?>, base: Modifier): Modifier {
    var m = base
    if (bProp(p, "fill_width") == true) m = m.fillMaxWidth()
    if (bProp(p, "fill_height") == true) m = m.fillMaxHeight()
    fProp(p, "width")?.takeIf { it > 0f }?.let { m = m.width(it.dp) }
    fProp(p, "height")?.takeIf { it > 0f }?.let { m = m.height(it.dp) }

    val cr = fProp(p, "corner_radius") ?: 0f
    val shape = if (cr > 0f) RoundedCornerShape(cr.dp) else null

    // Clip FIRST -> background -> border -> clickable -> padding (never chops inner content!)
    if (shape != null) m = m.clip(shape)

    val bg = colorProp(p, "background")
    if (bg != Color.Unspecified) {
        m = if (shape != null) m.background(bg, shape) else m.background(bg)
    }

    val bc = colorProp(p, "border_color")
    val bw = fProp(p, "border_width") ?: 0f
    if (bc != Color.Unspecified && bw > 0f) {
        m = if (shape != null) m.border(bw.dp, bc, shape) else m.border(bw.dp, bc)
    }

    val tap = iProp(p, "on_tap")
    val lp = iProp(p, "on_long_press")
    if (tap != null || lp != null) {
        m = m.combinedClickable(
            interactionSource = MutableInteractionSource(),
            indication = null,
            onClick = { tap?.let { EnchantHost.nativeSendTap(it) } },
            onLongClick = lp?.let { h -> { EnchantHost.nativeSendLongPress(h) } },
        )
    }

    val u = fProp(p, "padding")
    val pt = fProp(p, "padding_top") ?: u ?: 0f
    val pr = fProp(p, "padding_right") ?: u ?: 0f
    val pb = fProp(p, "padding_bottom") ?: u ?: 0f
    val pl = fProp(p, "padding_left") ?: u ?: 0f
    if (pt > 0f || pr > 0f || pb > 0f || pl > 0f) {
        m = m.padding(start = pl.dp, top = pt.dp, end = pr.dp, bottom = pb.dp)
    }
    return m
}

// ── Node Dispatch ───────────────────────────────────────────────────────────

@Composable
private fun RenderNode(node: EcNode, parentMod: Modifier) {
    val p = node.props
    val m = enchantModifier(p, parentMod)
    when (node.type) {
        "box" -> {
            val align = when (p["align"] as? String) {
                "center" -> Alignment.Center
                "bottom" -> Alignment.BottomCenter
                "end" -> Alignment.CenterEnd
                else -> Alignment.TopStart
            }
            val boxMod = if (bProp(p, "fill_width") == false || fProp(p, "width") != null) m else m.fillMaxWidth()
            Box(modifier = boxMod, contentAlignment = align) {
                node.children.forEach { RenderNode(it, Modifier) }
            }
        }
        "column" -> {
            val gap = (fProp(p, "gap") ?: fProp(p, "spacing") ?: 0f).dp
            Column(modifier = m, verticalArrangement = Arrangement.spacedBy(gap)) {
                node.children.forEach { child ->
                    val w = fProp(child.props, "weight")
                    RenderNode(child, if (w != null && w > 0f) Modifier.weight(w) else Modifier)
                }
            }
        }
        "row" -> {
            val gap = (fProp(p, "gap") ?: fProp(p, "spacing") ?: 0f).dp
            val vAlign = when (p["align"] as? String) {
                "center" -> Alignment.CenterVertically
                "bottom" -> Alignment.Bottom
                else -> Alignment.Top
            }
            Row(modifier = m, horizontalArrangement = Arrangement.spacedBy(gap), verticalAlignment = vAlign) {
                node.children.forEach { child ->
                    val w = fProp(child.props, "weight")
                    RenderNode(child, if (w != null && w > 0f) Modifier.weight(w) else Modifier)
                }
            }
        }
        "scroll" -> {
            val scrollState = rememberScrollState()
            Column(modifier = m.verticalScroll(scrollState).imePadding()) {
                node.children.forEach { RenderNode(it, Modifier) }
            }
        }
        "text" -> EcText(node, m)
        "text_field" -> EcTextField(node, m)
        "spacer" -> {
            val sz = fProp(p, "size")
            Spacer(modifier = if (sz != null) m.size(sz.dp) else m)
        }
        "divider" -> {
            val col = colorProp(p, "color").takeIf { it != Color.Unspecified } ?: Color(0x33FFFFFF)
            HorizontalDivider(modifier = m, color = col)
        }
        "gpu_view" -> EcGpuView(node, m)
        else -> Box(modifier = m) { node.children.forEach { RenderNode(it, Modifier) } }
    }
}

@Composable
private fun EcText(node: EcNode, modifier: Modifier) {
    val p = node.props
    val text = (p["text"] as? String) ?: ""
    val size = fProp(p, "text_size") ?: 15f
    val col = colorProp(p, "text_color").takeIf { it != Color.Unspecified } ?: Color.White
    val fw = when (p["font_weight"] as? String) {
        "thin" -> FontWeight.Thin
        "light" -> FontWeight.Light
        "medium" -> FontWeight.Medium
        "semibold" -> FontWeight.SemiBold
        "bold" -> FontWeight.Bold
        else -> FontWeight.Normal
    }
    val fam = when (p["font"] as? String) {
        "mono", "monospace" -> FontFamily.Monospace
        "serif" -> FontFamily.Serif
        else -> FontFamily.SansSerif
    }
    val ls = fProp(p, "letter_spacing")
    val lh = fProp(p, "line_height")
    val maxLines = iProp(p, "max_lines")?.takeIf { it > 0 } ?: Int.MAX_VALUE
    val align = when (p["text_align"] as? String) {
        "center" -> TextAlign.Center
        "end", "right" -> TextAlign.End
        else -> TextAlign.Start
    }
    Text(
        text = text,
        modifier = modifier,
        color = col,
        fontSize = size.sp,
        fontWeight = fw,
        fontFamily = fam,
        letterSpacing = if (ls != null) ls.sp else androidx.compose.ui.unit.TextUnit.Unspecified,
        lineHeight = if (lh != null) (size * lh).sp else androidx.compose.ui.unit.TextUnit.Unspecified,
        maxLines = maxLines,
        overflow = TextOverflow.Ellipsis,
        textAlign = align,
    )
}

@Composable
private fun EcTextField(node: EcNode, modifier: Modifier) {
    val p = node.props
    val incoming = (p["value"] as? String) ?: ""
    val seq = iProp(p, "value_seq") ?: 0
    val placeholder = (p["placeholder"] as? String) ?: ""
    val changeH = iProp(p, "on_change")
    val submitH = iProp(p, "on_submit")
    val col = colorProp(p, "text_color").takeIf { it != Color.Unspecified } ?: Color.White
    val kb = LocalSoftwareKeyboardController.current

    var local by remember { mutableStateOf(incoming) }
    var lastSeq by remember { mutableIntStateOf(seq) }
    if (seq != lastSeq) {
        local = incoming
        lastSeq = seq
    }

    TextField(
        value = local,
        onValueChange = { nv ->
            local = nv
            changeH?.let { EnchantHost.nativeSendChangeStr(it, nv.toByteArray(Charsets.UTF_8)) }
        },
        placeholder = { Text(placeholder, color = col.copy(alpha = 0.52f)) },
        modifier = modifier.fillMaxWidth(),
        singleLine = true,
        colors = TextFieldDefaults.colors(
            focusedContainerColor = Color.Transparent,
            unfocusedContainerColor = Color.Transparent,
            disabledContainerColor = Color.Transparent,
            focusedIndicatorColor = Color.Transparent,
            unfocusedIndicatorColor = Color.Transparent,
            focusedTextColor = col,
            unfocusedTextColor = col,
            cursorColor = col,
        ),
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
        keyboardActions = KeyboardActions(onAny = {
            submitH?.let { EnchantHost.nativeSendSubmit(it) }
            kb?.hide()
        }),
    )
}

// ── OpenGL ES 3.0 Living Shader Surface (`gpu_view`) ────────────────────────

@Composable
private fun EcGpuView(node: EcNode, modifier: Modifier) {
    val shaderSrc = (node.props["shader"] as? String) ?: ""
    val uniformBytes = packUniforms(node.props["uniforms"])
    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            EcGlSurface(ctx).apply {
                setShader(shaderSrc)
                setUniforms(uniformBytes)
            }
        },
        update = { view ->
            view.setShader(shaderSrc)
            view.setUniforms(uniformBytes)
        },
    )
}

private fun packUniforms(raw: Any?): ByteArray {
    val arr = raw as? JSONArray ?: return ByteArray(0)
    val sink = ByteArrayOutputStream()
    fun align(n: Int) { val pad = (n - sink.size() % n) % n; repeat(pad) { sink.write(0) } }
    fun f32(f: Float) {
        val bb = ByteBuffer.allocate(4).order(ByteOrder.nativeOrder()).putFloat(f)
        sink.write(bb.array())
    }
    for (i in 0 until arr.length()) {
        val item = arr.opt(i)
        if (item is JSONArray) {
            when (item.length()) {
                2 -> { align(8); f32(item.optDouble(0).toFloat()); f32(item.optDouble(1).toFloat()) }
                4 -> { align(16); for (j in 0..3) f32(item.optDouble(j).toFloat()) }
            }
        } else if (item is Number) {
            align(4); f32(item.toFloat())
        }
    }
    align(16)
    return sink.toByteArray()
}

private class EcGlSurface(ctx: Context) : GLSurfaceView(ctx) {
    private val r = EcGlRenderer()
    init {
        setEGLContextClientVersion(3)
        setRenderer(r)
        renderMode = RENDERMODE_CONTINUOUSLY
    }
    fun setShader(src: String) { queueEvent { r.setShader(src) }; requestRender() }
    fun setUniforms(b: ByteArray) { queueEvent { r.uniforms = b }; requestRender() }
}

private class EcGlRenderer : GLSurfaceView.Renderer {
    @Volatile var uniforms: ByteArray = ByteArray(0)
    private var prog = 0; private var ubo = 0; private var vbo = 0; private var vao = 0
    private var pending: String? = null; private var curHash = 0

    private val vsSrc = """
        #version 300 es
        in vec2 a_pos;
        out vec2 v_uv;
        void main() { gl_Position = vec4(a_pos, 0.0, 1.0); v_uv = a_pos * 0.5 + 0.5; }
    """.trimIndent()

    fun setShader(src: String) {
        val h = src.hashCode()
        if (h == curHash && prog != 0) return
        curHash = h; pending = src
    }

    override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
        val verts = floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
        val fb = ByteBuffer.allocateDirect(verts.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply { put(verts); position(0) }
        val ids = IntArray(1)
        GLES30.glGenBuffers(1, ids, 0); vbo = ids[0]
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, vbo)
        GLES30.glBufferData(GLES30.GL_ARRAY_BUFFER, verts.size * 4, fb, GLES30.GL_STATIC_DRAW)
        GLES30.glGenVertexArrays(1, ids, 0); vao = ids[0]
        GLES30.glBindVertexArray(vao)
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, vbo)
        GLES30.glEnableVertexAttribArray(0)
        GLES30.glVertexAttribPointer(0, 2, GLES30.GL_FLOAT, false, 0, 0)
        GLES30.glGenBuffers(1, ids, 0); ubo = ids[0]
    }

    override fun onSurfaceChanged(gl: GL10?, w: Int, h: Int) { GLES30.glViewport(0, 0, w, h) }

    override fun onDrawFrame(gl: GL10?) {
        pending?.let { compile(it); pending = null }
        GLES30.glClearColor(0.01f, 0.02f, 0.05f, 1f)
        GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT)
        if (prog == 0) return
        GLES30.glUseProgram(prog)
        val tLoc = GLES30.glGetUniformLocation(prog, "u_time")
        if (tLoc >= 0) GLES30.glUniform1f(tLoc, (SystemClock.elapsedRealtime() % 1_000_000L) / 1000f)
        if (uniforms.isNotEmpty()) {
            GLES30.glBindBuffer(GLES30.GL_UNIFORM_BUFFER, ubo)
            GLES30.glBufferData(GLES30.GL_UNIFORM_BUFFER, uniforms.size, ByteBuffer.wrap(uniforms), GLES30.GL_DYNAMIC_DRAW)
            GLES30.glBindBufferBase(GLES30.GL_UNIFORM_BUFFER, 0, ubo)
        }
        GLES30.glBindVertexArray(vao)
        GLES30.glDrawArrays(GLES30.GL_TRIANGLE_STRIP, 0, 4)
    }

    private fun compile(fsSrc: String) {
        fun sh(t: Int, s: String): Int {
            val id = GLES30.glCreateShader(t)
            GLES30.glShaderSource(id, s); GLES30.glCompileShader(id)
            val ok = IntArray(1); GLES30.glGetShaderiv(id, GLES30.GL_COMPILE_STATUS, ok, 0)
            return if (ok[0] != 0) id else { GLES30.glDeleteShader(id); 0 }
        }
        val vs = sh(GLES30.GL_VERTEX_SHADER, vsSrc); if (vs == 0) return
        val fs = sh(GLES30.GL_FRAGMENT_SHADER, fsSrc); if (fs == 0) { GLES30.glDeleteShader(vs); return }
        val p = GLES30.glCreateProgram()
        GLES30.glAttachShader(p, vs); GLES30.glAttachShader(p, fs)
        GLES30.glBindAttribLocation(p, 0, "a_pos")
        GLES30.glLinkProgram(p)
        val ok = IntArray(1); GLES30.glGetProgramiv(p, GLES30.GL_LINK_STATUS, ok, 0)
        GLES30.glDeleteShader(vs); GLES30.glDeleteShader(fs)
        if (ok[0] == 0) { GLES30.glDeleteProgram(p); return }
        val bi = GLES30.glGetUniformBlockIndex(p, "Uniforms")
        if (bi != GLES30.GL_INVALID_INDEX) GLES30.glUniformBlockBinding(p, bi, 0)
        if (prog != 0) GLES30.glDeleteProgram(prog)
        prog = p
    }
}
