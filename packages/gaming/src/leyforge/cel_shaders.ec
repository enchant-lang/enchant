(ns gaming.leyforge.cel-shaders
  "GLSL ES 3.00 Cel-Shaded Fantasy Toon Shader Suite for LEYFORGE.

   Inspired by The Legend of Zelda: The Wind Waker, Tunic, Sable & Studio Ghibli:
   - Pass 1: 2048x2048 Directional Sun Depth Shadow Map
   - Pass 2a: Stylized Painted Sky Dome (band-blended Ghibli clouds + warm sun orb)
   - Pass 2b: Inverted-Hull Ink Outlines (gl.FRONT extruded along normals in warm dark-ink!)
   - Pass 2c: 3-Band Quantized Cel-Shaded Toon PBR (Sunlit Highlight / Saturated Midtone /
              Cool Seasonal Shadow Tint + Hard-Edged Toon Specular Glints + Rim Light +
              Toon Water Foam & Scrolling Belt Runes)
   - Pass 3: Subtle HDR Bloom + Crisp Painterly Color Grade")

(def shadow-vs
  "#version 300 es
precision highp float;
precision highp int;
layout(location=0) in vec3 aPos;
layout(location=1) in vec3 aNorm;
uniform mat4 uLightVP;
uniform mat4 uModel;
uniform float uTime;
uniform int uMatMode;
void main() {
  vec4 wp = uModel * vec4(aPos, 1.0);
  if (uMatMode == 1) {
    float h = max(0.0, aPos.y);
    wp.x += sin(uTime * 1.8 + wp.x * 1.2 + wp.z * 0.8) * 0.055 * h;
  }
  gl_Position = uLightVP * wp;
}")

(def shadow-fs
  "#version 300 es
precision highp float;
void main() {}")

(def outline-vs
  "#version 300 es
precision highp float;
precision highp int;
layout(location=0) in vec3 aPos;
layout(location=1) in vec3 aNorm;
uniform mat4 uVP;
uniform mat4 uModel;
uniform float uOutlineWidth;
uniform float uTime;
uniform int uMatMode;
void main() {
  vec4 wp = uModel * vec4(aPos, 1.0);
  if (uMatMode == 1) {
    float h = max(0.0, aPos.y);
    wp.x += sin(uTime * 1.8 + wp.x * 1.2 + wp.z * 0.8) * 0.055 * h;
  }
  vec3 wn = normalize(mat3(uModel) * aNorm);
  wp.xyz += wn * uOutlineWidth;
  gl_Position = uVP * wp;
}")

(def outline-fs
  "#version 300 es
precision highp float;
out vec4 fragColor;
uniform vec3 uInkColor;
void main() {
  fragColor = vec4(uInkColor, 1.0);
}")

(def sky-vs
  "#version 300 es
precision highp float;
out vec2 vUv;
void main() {
  vec2 p = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
  vUv = p * 0.5 + 0.5;
  gl_Position = vec4(p, 0.9999, 1.0);
}")

(def sky-fs
  "#version 300 es
precision highp float;
in vec2 vUv;
out vec4 fragColor;
uniform mat4 uInvVP;
uniform vec3 uCamPos;
uniform vec3 uSkyTop;
uniform vec3 uSkyHorizon;
uniform vec3 uSunCol;
uniform float uTime;

float h21(vec2 p) { p = fract(p * vec2(127.1, 311.7)); p += dot(p, p + 34.5); return fract(p.x * p.y); }
float vn(vec2 p) {
  vec2 i=floor(p), f=fract(p); f=f*f*(3.0-2.0*f);
  return mix(mix(h21(i),h21(i+vec2(1,0)),f.x), mix(h21(i+vec2(0,1)),h21(i+vec2(1,1)),f.x), f.y);
}

void main() {
  vec4 ndc = vec4(vUv * 2.0 - 1.0, 1.0, 1.0);
  vec4 wh = uInvVP * ndc;
  vec3 dir = normalize(wh.xyz / wh.w - uCamPos);
  float y = dir.y;

  // Painterly Ghibli / Wind Waker cel-banded sky gradient
  vec3 col;
  if (y >= 0.0) {
    col = mix(uSkyHorizon, uSkyTop, smoothstep(0.0, 0.55, y));
  } else {
    float g = exp(-(-y) * 4.5);
    col = mix(uSkyTop * 0.65, uSkyHorizon * 0.94, g * 0.85);
    // Crisp cel-painted stylized cloud bands drifting in the sky-sea below!
    vec2 cp = dir.xz / max(0.18, -y + 0.08) * 0.28 + vec2(uTime * 0.014, uTime * 0.005);
    float c = vn(cp * 2.4) * 0.65 + vn(cp * 5.1) * 0.35;
    // Quantized cel-cloud puffs (hard crisp painterly edge!)
    float cloud = smoothstep(0.54, 0.59, c) * smoothstep(0.05, 0.24, -y) * (1.0 - smoothstep(0.50, 0.92, -y));
    vec3 cCol = mix(uSkyHorizon * 1.12, vec3(1.0, 0.98, 0.94), 0.55);
    col = mix(col, cCol, cloud * 0.45);
  }
  fragColor = vec4(col, 1.0);
}")

(def toon-vs
  "#version 300 es
precision highp float;
precision highp int;
layout(location=0) in vec3 aPos;
layout(location=1) in vec3 aNorm;
layout(location=2) in vec3 aCol;

uniform mat4 uVP;
uniform mat4 uModel;
uniform mat4 uLightVP;
uniform float uTime;
uniform int uMatMode;

out vec3 vWorldPos;
out vec3 vNorm;
out vec3 vCol;
out vec4 vLightPos;

void main() {
  vec4 wp = uModel * vec4(aPos, 1.0);
  if (uMatMode == 1) {
    float h = max(0.0, aPos.y);
    wp.x += sin(uTime * 1.8 + wp.x * 1.2 + wp.z * 0.8) * 0.055 * h;
  } else if (uMatMode == 2) {
    wp.y += sin(uTime * 2.5 + wp.x * 2.2 + wp.z * 1.8) * 0.015;
  }
  vWorldPos = wp.xyz;
  vNorm = normalize(mat3(uModel) * aNorm);
  vCol = aCol;
  vLightPos = uLightVP * wp;
  gl_Position = uVP * wp;
}")

(def toon-fs
  "#version 300 es
precision highp float;
precision highp int;
in vec3 vWorldPos;
in vec3 vNorm;
in vec3 vCol;
in vec4 vLightPos;

out vec4 fragColor;

uniform vec3 uCamPos;
uniform vec3 uSunDir;
uniform vec3 uSunCol;
uniform vec3 uShadowTint;
uniform vec3 uFogCol;
uniform float uTime;
uniform int uMatMode;
uniform vec4 uTint;
uniform vec3 uEmissive;

uniform sampler2D uShadowMap;

float pcfShadow(vec4 lp, vec3 n, vec3 ldir) {
  vec3 proj = lp.xyz / lp.w;
  proj = proj * 0.5 + 0.5;
  if (proj.x < 0.0 || proj.x > 1.0 || proj.y < 0.0 || proj.y > 1.0 || proj.z > 1.0) return 1.0;
  float ndl = max(0.0, dot(n, ldir));
  float bias = max(0.0020 * (1.0 - ndl), 0.0008);
  vec2 texel = 1.0 / vec2(textureSize(uShadowMap, 0));
  float lit = 0.0;
  for (int x = -1; x <= 1; x++)
    for (int y = -1; y <= 1; y++)
      lit += (proj.z - bias <= texture(uShadowMap, proj.xy + vec2(float(x), float(y)) * texel * 1.35).r) ? 1.0 : 0.0;
  return lit / 9.0;
}

void main() {
  vec3 N = normalize(vNorm);
  vec3 V = normalize(uCamPos - vWorldPos);
  vec3 L = normalize(uSunDir);
  vec3 base = vCol * uTint.rgb;
  float alpha = uTint.a;

  // Unlit HDR Emissive (Arcane items, Sky-Catapult trails, Rune glows, Resonance rings!)
  if (uMatMode == 5) {
    fragColor = vec4(base + uEmissive, alpha);
    return;
  }

  // Wind-Waker Cel-Shaded Turquoise River & Foam Ripples!
  if (uMatMode == 2) {
    vec2 wp = vWorldPos.xz;
    float r1 = sin(wp.x * 5.0 + wp.y * 4.0 + uTime * 2.6);
    float r2 = cos(wp.x * 3.8 - wp.y * 6.2 - uTime * 2.1);
    float foam = smoothstep(0.72, 0.78, (r1 + r2) * 0.25 + 0.5);
    float band = smoothstep(0.15, 0.25, (r1 * 0.5 + 0.5));
    vec3 wCol = mix(base * 0.78, base * 1.15, band);
    wCol = mix(wCol, vec3(0.95, 1.02, 1.08), foam * 0.85);
    fragColor = vec4(wCol, alpha);
    return;
  }

  // Cel-Shaded Cascading Waterfall
  if (uMatMode == 3) {
    float sc = vWorldPos.y * 1.8 + uTime * 4.5;
    float st = sin(vWorldPos.x * 16.0 + vWorldPos.z * 16.0 + sin(sc)) * 0.5 + 0.5;
    float foam = smoothstep(0.58, 0.66, st);
    float topF = smoothstep(-0.55, -0.05, vWorldPos.y);
    float botA = smoothstep(-4.8, -1.2, vWorldPos.y);
    vec3 col = mix(base, vec3(0.95, 1.02, 1.08), clamp(foam * 0.6 + topF * 0.7, 0.0, 1.0));
    fragColor = vec4(col, alpha * botA);
    return;
  }

  // ── TRUE 3-BAND QUANTIZED CEL-SHADING (Wind Waker / Tunic / Ghibli!) ──
  float sh = pcfShadow(vLightPos, N, L);
  float rawNdl = dot(N, L);
  float lightVal = max(0.0, rawNdl) * (0.22 + 0.78 * sh);

  // Crisp 3-band toon ramps (narrow anti-aliased transitions!)
  float midBand  = smoothstep(0.16, 0.22, lightVal);
  float hiBand   = smoothstep(0.56, 0.62, lightVal);

  // Shadow band is tinted richly with cool seasonal indigo/cobalt (never muddy grey!)
  vec3 colShadow = base * (uShadowTint * 1.15 + vec3(0.24));
  vec3 colMid    = base * mix(vec3(0.95), uSunCol, 0.35);
  vec3 colHi     = base * (uSunCol * 1.10);

  vec3 lit = mix(colShadow, colMid, midBand);
  lit = mix(lit, colHi, hiBand);

  // Hard-edged anime/cel specular crescent glint on glossy props & foliage!
  vec3 H = normalize(L + V);
  float spec = smoothstep(0.88, 0.92, pow(max(0.0, dot(N, H)), 28.0)) * sh * (uMatMode == 1 ? 0.14 : 0.38);
  lit += uSunCol * spec;

  // Stylized warm cel rim highlight on sunlit edges + crisp comic ink contour on silhouettes!
  float ndv = abs(dot(N, V));
  float rim = smoothstep(0.66, 0.72, 1.0 - ndv) * max(0.0, rawNdl + 0.3) * 0.24;
  lit += uSunCol * rim;
  if (uMatMode != 9) {
    float inkMask = smoothstep(0.24, 0.13, ndv) * step(0.15, vWorldPos.y);
    lit = mix(lit, vec3(0.12, 0.08, 0.16), inkMask * 0.85);
  }

  lit += uEmissive;

  // Gentle distance fog far beyond the floating valley
  float dist = length(uCamPos - vWorldPos);
  float fog = 1.0 - exp(-pow(max(0.0, dist - 34.0) * 0.012, 1.6));
  lit = mix(lit, uFogCol, clamp(fog, 0.0, 0.72));

  fragColor = vec4(lit, alpha);
}")

(def post-vs
  "#version 300 es
precision highp float;
out vec2 vUv;
void main() {
  vec2 p = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
  vUv = p * 0.5 + 0.5;
  gl_Position = vec4(p, 0.0, 1.0);
}")

(def bloom-extract-fs
  "#version 300 es
precision highp float;
in vec2 vUv;
out vec4 fragColor;
uniform sampler2D uScene;
void main() {
  vec3 c = texture(uScene, vUv).rgb;
  float lum = dot(c, vec3(0.2126, 0.7152, 0.0722));
  fragColor = vec4(c * smoothstep(1.15, 1.85, lum), 1.0);
}")

(def bloom-blur-fs
  "#version 300 es
precision highp float;
in vec2 vUv;
out vec4 fragColor;
uniform sampler2D uTex;
uniform vec2 uDir;
void main() {
  vec2 texel = uDir / vec2(textureSize(uTex, 0));
  vec3 sum = texture(uTex, vUv).rgb * 0.227027;
  sum += texture(uTex, vUv + texel * 1.384615).rgb * 0.316216;
  sum += texture(uTex, vUv - texel * 1.384615).rgb * 0.316216;
  sum += texture(uTex, vUv + texel * 3.230769).rgb * 0.070270;
  sum += texture(uTex, vUv - texel * 3.230769).rgb * 0.070270;
  fragColor = vec4(sum, 1.0);
}")

(def composite-fs
  "#version 300 es
precision highp float;
in vec2 vUv;
out vec4 fragColor;
uniform sampler2D uScene;
uniform sampler2D uBloom;
void main() {
  vec3 hdr = texture(uScene, vUv).rgb + texture(uBloom, vUv).rgb * 0.30;
  // Crisp filmic tone curve preserving punchy cel-shaded saturation!
  vec3 col = (hdr * (2.51 * hdr + 0.03)) / (hdr * (2.43 * hdr + 0.59) + 0.14);
  col = clamp(col, 0.0, 1.0);
  // Subtle storybook vignette
  vec2 d = vUv - 0.5;
  col *= clamp(1.0 - dot(d, d) * 0.28, 0.78, 1.0);
  col = pow(col, vec3(1.0 / 2.2));
  fragColor = vec4(col, 1.0);
}")
