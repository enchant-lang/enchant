(ns gaming.render.shaders
  "GLSL ES 3.00 Shader Suite for Eidolon's Stylized 3D Diorama Renderer.

   3-Pass Real-Time WebGL2 Pipeline:
   1. 2048x2048 Directional Sun Depth Shadow Map (with matching foliage wind sway)
   2. Atmospheric Sky Dome + Stylized PBR Diorama (3x3 PCF soft shadows, hemisphere GI,
      procedural sandstone micro-grain, subsurface foliage scattering, animated turquoise
      water caustics, cascading waterfall foam, Golden Echo Fresnel holograms, 12 dynamic
      point lights, height/distance atmospheric fog)
   3. Dual-Pass Separable HDR Bloom + ACES Filmic Tone Mapping + Warm Vignette")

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
    wp.x += sin(uTime * 1.9 + wp.x * 1.3 + wp.z * 0.9) * 0.06 * h;
    wp.z += cos(uTime * 1.5 + wp.z * 1.4 - wp.x * 0.7) * 0.05 * h;
  }
  gl_Position = uLightVP * wp;
}")

(def shadow-fs
  "#version 300 es
precision highp float;
void main() {}")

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
uniform vec3 uSkyZenith;
uniform vec3 uSkyMid;
uniform vec3 uSkyHorizon;
uniform vec3 uSunDir;
uniform vec3 uSunColor;
uniform float uTime;

float hash21(vec2 p) {
  p = fract(p * vec2(123.34, 456.21));
  p += dot(p, p + 45.32);
  return fract(p.x * p.y);
}

float vnoise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  f = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
             mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x), f.y);
}

void main() {
  vec4 ndc = vec4(vUv * 2.0 - 1.0, 1.0, 1.0);
  vec4 worldH = uInvVP * ndc;
  vec3 dir = normalize(worldH.xyz / worldH.w - uCamPos);
  float y = dir.y;

  // Painterly deep atmospheric sky dome + rich twilight abyss sea below horizon
  vec3 col;
  if (y >= 0.0) {
    float t1 = smoothstep(0.0, 0.22, y);
    float t2 = smoothstep(0.16, 0.68, y);
    col = mix(uSkyHorizon, uSkyMid, t1);
    col = mix(col, uSkyZenith, t2);
  } else {
    // Rich deep aerial horizon: warm sunset glow near horizon -> velvety royal twilight below!
    float hGlow = exp(-(-y) * 5.2);
    float deep = smoothstep(0.06, 0.62, -y);
    vec3 abyss = mix(uSkyMid * 0.92, uSkyZenith * 0.62, deep);
    abyss = mix(abyss, uSkyHorizon * 0.92, hGlow * 0.82);
    // Soft sunlit atmospheric cloud-sea bands far below the floating island
    vec2 cp = dir.xz / max(0.16, -y + 0.08) * 0.34 + vec2(uTime * 0.012, uTime * 0.006);
    float c1 = vnoise(cp * 2.2) * 0.65 + vnoise(cp * 4.8) * 0.35;
    float cloudBand = smoothstep(0.46, 0.82, c1) * smoothstep(0.04, 0.28, -y) * (1.0 - smoothstep(0.48, 0.92, -y));
    vec3 cloudCol = mix(uSkyMid * 1.15, uSkyHorizon * 0.95, 0.55);
    col = mix(abyss, cloudCol, cloudBand * 0.34);
  }

  // Glowing sun disc + warm Mie atmospheric scattering halo
  vec3 sdir = normalize(uSunDir);
  float sdot = max(0.0, dot(dir, sdir));
  col += uSunColor * pow(sdot, 5.0) * 0.28;
  col += uSunColor * pow(sdot, 42.0) * 0.65;
  col += uSunColor * smoothstep(0.9965, 0.9994, sdot) * 2.4;

  // Subtle wispy upper clouds in sky
  if (y > 0.02) {
    vec2 sp = dir.xz / (y + 0.22) * 0.6 + vec2(uTime * 0.009, 0.0);
    float wisp = vnoise(sp * 2.5) * 0.6 + vnoise(sp * 5.6) * 0.4;
    float wMask = smoothstep(0.54, 0.84, wisp) * smoothstep(0.02, 0.18, y) * (1.0 - smoothstep(0.35, 0.75, y));
    col = mix(col, uSkyHorizon * 1.15 + uSunColor * 0.18, wMask * 0.32);
  }

  fragColor = vec4(col, 1.0);
}")

(def main-vs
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
out vec3 vLocalPos;

void main() {
  vec3 p = aPos;
  vec4 wp = uModel * vec4(p, 1.0);
  if (uMatMode == 1) {
    float h = max(0.0, aPos.y);
    wp.x += sin(uTime * 1.9 + wp.x * 1.3 + wp.z * 0.9) * 0.06 * h;
    wp.z += cos(uTime * 1.5 + wp.z * 1.4 - wp.x * 0.7) * 0.05 * h;
  } else if (uMatMode == 2) {
    wp.y += sin(uTime * 2.4 + wp.x * 2.1 + wp.z * 1.7) * 0.018;
  }
  vWorldPos = wp.xyz;
  vLocalPos = aPos;
  vNorm = normalize(mat3(uModel) * aNorm);
  vCol = aCol;
  vLightPos = uLightVP * wp;
  gl_Position = uVP * wp;
}")

(def main-fs
  "#version 300 es
precision highp float;
precision highp int;
in vec3 vWorldPos;
in vec3 vNorm;
in vec3 vCol;
in vec4 vLightPos;
in vec3 vLocalPos;

out vec4 fragColor;

uniform vec3 uCamPos;
uniform vec3 uSunDir;
uniform vec3 uSunColor;
uniform vec3 uAmbSky;
uniform vec3 uAmbGround;
uniform vec3 uSkyHorizon;
uniform vec3 uFogColor;
uniform float uFogDensity;
uniform float uTime;
uniform int uMatMode;
uniform vec4 uTint;
uniform vec3 uEmissive;
uniform float uRoughness;

uniform sampler2D uShadowMap;
uniform int uNumLights;
uniform vec4 uLightPosR[12];
uniform vec4 uLightColI[12];

float hash31(vec3 p) {
  p = fract(p * 0.1031);
  p += dot(p, p.yzx + 33.33);
  return fract((p.x + p.y) * p.z);
}

float pcfShadow(vec4 lp, vec3 n, vec3 ldir) {
  vec3 proj = lp.xyz / lp.w;
  proj = proj * 0.5 + 0.5;
  if (proj.x < 0.0 || proj.x > 1.0 || proj.y < 0.0 || proj.y > 1.0 || proj.z > 1.0) return 1.0;
  float ndl = max(0.0, dot(n, ldir));
  float bias = max(0.0018 * (1.0 - ndl), 0.0007);
  vec2 texel = 1.0 / vec2(textureSize(uShadowMap, 0));
  float lit = 0.0;
  for (int x = -1; x <= 1; x++) {
    for (int y = -1; y <= 1; y++) {
      float d = texture(uShadowMap, proj.xy + vec2(float(x), float(y)) * texel * 1.45).r;
      lit += (proj.z - bias <= d) ? 1.0 : 0.0;
    }
  }
  return lit / 9.0;
}

void main() {
  vec3 N = normalize(vNorm);
  vec3 V = normalize(uCamPos - vWorldPos);
  vec3 L = normalize(uSunDir);
  vec3 baseCol = vCol * uTint.rgb;
  float alpha = uTint.a;

  // Unlit HDR Emissive (Sun-Core, Laser Beams, Lantern Hearts, Particles)
  if (uMatMode == 5) {
    vec3 e = baseCol + uEmissive;
    fragColor = vec4(e, alpha);
    return;
  }

  // Luminous Golden Echo / Energy Bridge Hologram (Fresnel + Shimmer)
  if (uMatMode == 4) {
    float fres = pow(1.0 - max(0.0, dot(N, V)), 2.2);
    float scan = 0.86 + 0.14 * sin(vWorldPos.y * 14.0 - uTime * 5.2);
    float ndl = max(0.25, dot(N, L) * 0.5 + 0.5);
    vec3 col = baseCol * ndl * scan + uEmissive * (0.65 + 1.35 * fres);
    fragColor = vec4(col, clamp(alpha + fres * 0.32, 0.0, 1.0));
    return;
  }

  // Cascading 3D Waterfall Curtain
  if (uMatMode == 3) {
    float scroll = vWorldPos.y * 1.65 + uTime * 4.2;
    float streak1 = sin(vWorldPos.x * 16.0 + vWorldPos.z * 16.0 + sin(scroll) * 1.2) * 0.5 + 0.5;
    float streak2 = sin((vWorldPos.x - vWorldPos.z) * 23.0 + scroll * 1.9) * 0.5 + 0.5;
    float foam = smoothstep(0.55, 0.92, streak1 * 0.6 + streak2 * 0.4);
    float topFoam = smoothstep(-0.65, -0.05, vWorldPos.y);
    float botFade = smoothstep(-5.8, -1.4, vWorldPos.y);
    vec3 col = mix(baseCol * 0.95, vec3(0.92, 0.98, 1.05), clamp(foam * 0.55 + topFoam * 0.65, 0.0, 1.0));
    col *= (0.72 + 0.38 * max(0.0, dot(N, L)));
    fragColor = vec4(col, alpha * botFade);
    return;
  }

  // Animated Turquoise Water Canal with Caustic Shimmer & Sun Specular
  if (uMatMode == 2) {
    vec2 wp = vWorldPos.xz;
    float w1 = sin(wp.x * 5.2 + uTime * 1.9 + sin(wp.y * 3.8 - uTime * 1.3));
    float w2 = cos(wp.y * 6.4 - uTime * 2.3 + cos(wp.x * 4.6 + uTime * 1.5));
    float caustic = smoothstep(0.35, 0.95, (w1 + w2) * 0.25 + 0.5);
    vec3 wN = normalize(vec3(w1 * 0.08, 1.0, w2 * 0.08));
    vec3 H = normalize(L + V);
    float spec = pow(max(0.0, dot(wN, H)), 96.0) * 1.65;
    float fres = pow(1.0 - max(0.0, dot(wN, V)), 3.0);
    float sh = pcfShadow(vLightPos, wN, L);
    vec3 deep = baseCol * 0.55;
    vec3 shallow = baseCol * 1.22 + vec3(0.18, 0.28, 0.26) * caustic;
    vec3 col = mix(deep, shallow, 0.55 + 0.35 * sh) * (0.55 + 0.55 * sh);
    col = mix(col, uSkyHorizon * 0.95, fres * 0.45);
    col += uSunColor * spec * sh;
    float dist = length(uCamPos - vWorldPos);
    float fog = 1.0 - exp(-pow(dist * uFogDensity, 2.0));
    col = mix(col, uFogColor, clamp(fog, 0.0, 0.85));
    fragColor = vec4(col, alpha);
    return;
  }

  // Standard Stylized PBR + Stone Micro-Grain + Foliage Subsurface Scattering
  // Deepen sRGB vertex albedo toward linear space for rich painterly saturation!
  baseCol = pow(max(vec3(0.01), baseCol), vec3(1.42));
  if (uMatMode == 0) {
    float grain = (hash31(floor(vWorldPos * 16.0)) - 0.5) * 0.038;
    float upBias = smoothstep(0.6, 1.0, N.y) * 0.035;
    baseCol = max(vec3(0.015), baseCol + grain + upBias);
  }

  float sh = pcfShadow(vLightPos, N, L);
  // Crisp painterly shadow contrast: warm golden key vs deep cool twilight shadows!
  float wrapDiff = max(0.0, (dot(N, L) + 0.10) / 1.10);

  // Hemisphere sky/ground ambient GI
  float hemi = N.y * 0.5 + 0.5;
  vec3 amb = mix(uAmbGround, uAmbSky, hemi);
  // Grounded height AO under cliffs and overhangs
  float ao = mix(0.55, 1.0, smoothstep(-2.6, 0.25, vWorldPos.y));

  vec3 H = normalize(L + V);
  float shininess = mix(96.0, 14.0, clamp(uRoughness, 0.0, 1.0));
  float spec = pow(max(0.0, dot(N, H)), shininess) * mix(0.42, 0.05, clamp(uRoughness, 0.0, 1.0));

  vec3 lit = baseCol * (amb * ao + uSunColor * wrapDiff * (0.06 + 0.94 * sh))
           + uSunColor * spec * sh;

  // Backlit subsurface scattering for lush glowing foliage!
  if (uMatMode == 1) {
    float sss = pow(clamp(dot(V, -L + N * 0.4), 0.0, 1.0), 3.0) * 0.42;
    lit += baseCol * uSunColor * sss * (0.3 + 0.7 * sh);
  }

  // Up to 12 Dynamic Point Lights (Lanterns, Sun-Core, Switches, Sentinels, Golden Echoes!)
  for (int i = 0; i < 12; i++) {
    if (i >= uNumLights) break;
    vec3 lp = uLightPosR[i].xyz;
    float rad = uLightPosR[i].w;
    vec3 toL = lp - vWorldPos;
    float d2 = dot(toL, toL);
    float r2 = rad * rad;
    if (d2 < r2) {
      float d = sqrt(d2);
      float att = pow(clamp(1.0 - d / rad, 0.0, 1.0), 2.2) * uLightColI[i].w;
      vec3 ld = toL / max(0.001, d);
      float pndl = max(0.15, dot(N, ld) * 0.7 + 0.3);
      lit += baseCol * uLightColI[i].rgb * pndl * att * 0.72;
    }
  }

  lit += uEmissive;

  // Subtle golden rim accent for crisp architectural & character silhouettes
  float rim = pow(1.0 - max(0.0, dot(N, V)), 3.5) * 0.10 * max(0.15, N.y + 0.4);
  lit += uSunColor * rim;

  // Distance fog starts well behind the hero diorama so the island stays RAZOR-CRISP!
  float dist = length(uCamPos - vWorldPos);
  float distFog = 1.0 - exp(-pow(max(0.0, dist - 24.0) * uFogDensity, 1.65));
  float heightFog = smoothstep(-3.0, -10.0, vWorldPos.y) * 0.65;
  float fog = clamp(max(distFog, heightFog), 0.0, 0.82);
  lit = mix(lit, uFogColor, fog);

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
  float soft = smoothstep(1.30, 2.20, lum);
  fragColor = vec4(c * soft, 1.0);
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
uniform float uExposure;
uniform float uRewindFlash;

vec3 aces(vec3 x) {
  const float a = 2.51, b = 0.03, c = 2.43, d = 0.59, e = 0.14;
  return clamp((x * (a * x + b)) / (x * (c * x + d) + e), 0.0, 1.0);
}

void main() {
  vec3 hdr = texture(uScene, vUv).rgb + texture(uBloom, vUv).rgb * 0.34;
  // Subtle golden edge-only time-rewind pulse (never blinds the diorama!)
  if (uRewindFlash > 0.001) {
    float r = length(vUv - 0.5);
    hdr += vec3(0.95, 0.70, 0.26) * uRewindFlash * smoothstep(0.28, 0.76, r) * 0.42;
  }
  vec3 col = aces(hdr * uExposure);
  // Warm painterly vignette
  vec2 d = vUv - 0.5;
  float vig = 1.0 - dot(d, d) * 0.42;
  col *= clamp(vig, 0.70, 1.0);
  // Gamma encode
  col = pow(col, vec3(1.0 / 2.2));
  fragColor = vec4(col, 1.0);
}")
