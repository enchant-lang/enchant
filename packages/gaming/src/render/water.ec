(ns gaming.render.water
  "Horizontal planar reflections and directional shadows for gaming.render.batch.
   Generate a shared shader interface and render the same batch into cached GPU targets.")

(defn options
  "Bound target sizes in pixels. Reflection resolution also tracks the canvas."
  [{:keys [shadow-size reflection-limit reflection-scale]
    :or {shadow-size 2048 reflection-limit 1024 reflection-scale 0.65}}]
  (assert (and (integer? shadow-size) (<= 64 shadow-size 4096)
               (integer? reflection-limit) (<= 64 reflection-limit 4096)
               (number? reflection-scale)
               (< 0 reflection-scale) (<= reflection-scale 1)) "Invalid water target budget")
  {"depth" shadow-size "limit" reflection-limit "scale" reflection-scale})

(defn mirror-y "Reflect an ordinate in a horizontal plane." [level y]
  (- (* 2 level) y))

(defn law-involution [level y]
  (= y (mirror-y level (mirror-y level y))))

(def stage "
uniform int waterPass;
#define casting (waterPass==1)
#define reflecting (waterPass==2)
")
(def vertex
  (str stage "
vec3 waterMirror(vec3 p,float level){
  if(reflecting)p.y=2.*level-p.y;
  return p;
}
vec3 lightSpace(vec3 p,vec3 sun,vec3 right,vec3 extent){
  return vec3(dot(p,right),dot(p,cross(right,sun)),-dot(p,sun))/extent;
}
"))
(def fragment
  (str stage "
uniform highp sampler2DShadow waterDepth;
uniform highp sampler2D waterMirrorMap;
uniform vec2 waterScreen;
float waterShade(vec3 solar,float elevation,float bias){
 if(elevation<=0.)return 0.;
 vec3 q=solar*.5+.5;
 float edge=max(max(abs(solar.x),abs(solar.y)),abs(solar.z));
 if(edge>=1.)return 0.;
 vec2 stepUV=.65/vec2(textureSize(waterDepth,0));
 q.z-=bias;
 float visible=0.;
 for(int i=-1;i<=1;i+=2)
   for(int j=-1;j<=1;j+=2)
     visible+=texture(waterDepth,q+vec3(vec2(i,j)*stepUV,0.));
 return (1.-.25*visible)*smoothstep(0.,.07,elevation)*(1.-smoothstep(.88,1.,edge));
}
// Target stores premultiplied scene colour over transparent sky.
vec3 waterSurface(vec3 base,vec3 sky,vec2 plane,float incidence,float ripple,float strength){
 vec2 uv=gl_FragCoord.xy/waterScreen;
 float wave=sin(plane.y*.37+sin(plane.x*.06))+.45*sin(plane.y*.19+plane.x*.08);
 uv+=ripple*vec2(.24*cos(plane.x*.23+wave),wave);
 vec4 mirror=texture(waterMirrorMap,uv);
 float fresnel=pow(1.-clamp(abs(incidence),0.,1.),5.);
 return mix(base,mirror.rgb+(1.-mirror.a)*sky,clamp(strength+(1.-strength)*fresnel,0.,1.));
}
"))

;; The batch owns texture units 0..7. WebGL2 guarantees 16 fragment units.
;; Each pass reuses the batch VAO. No geometry copies or pixel readbacks.
(def webgl2 "
function waterRenderer(gl,draw,budget){
 const D=gl.TEXTURE_2D,F=gl.FRAMEBUFFER,R=gl.RENDERBUFFER;
 const fb=gl.createFramebuffer(),depth=gl.createTexture(),color=gl.createTexture(),z=gl.createRenderbuffer();
 let width=0,height=0,stamp,valid=false,disposed=false,program,pass,screen;
 function bind(n,t){
   gl.activeTexture(gl.TEXTURE0+n);gl.bindTexture(D,t);
 }
 function setup(unit,tex){
   bind(unit,tex);
   for(const k of [gl.TEXTURE_MIN_FILTER,gl.TEXTURE_MAG_FILTER])gl.texParameteri(D,k,gl.LINEAR);
   for(const k of [gl.TEXTURE_WRAP_S,gl.TEXTURE_WRAP_T])gl.texParameteri(D,k,gl.CLAMP_TO_EDGE);
 }
 setup(8,depth);
 gl.texStorage2D(D,1,gl.DEPTH_COMPONENT16,budget.depth,budget.depth);
 gl.texParameteri(D,gl.TEXTURE_COMPARE_MODE,gl.COMPARE_REF_TO_TEXTURE);
 setup(9,color);
 function check(){
   if(gl.checkFramebufferStatus(F)!==gl.FRAMEBUFFER_COMPLETE)throw Error('Incomplete water framebuffer');
 }
 function render(values,w,h,dpr,key,enabled=true){
   if(disposed||gl.isContextLost()||!(w>0&&h>0&&dpr>0))return false;
   gl.useProgram(draw.program());
   if(program!==draw.program()){
     program=draw.program();valid=false;
     const loc=n=>gl.getUniformLocation(program,n);
     pass=loc('waterPass');screen=loc('waterScreen');
     gl.uniform1i(loc('waterDepth'),8);gl.uniform1i(loc('waterMirrorMap'),9);
   }
   gl.uniform2f(screen,Math.round(w*dpr),Math.round(h*dpr));
   const scale=Math.min(dpr*budget.scale,budget.limit/Math.max(w,h));
   const rw=Math.max(1,Math.round(w*scale)),rh=Math.max(1,Math.round(h*scale));
   const previous=gl.getParameter(gl.FRAMEBUFFER_BINDING);
   gl.bindFramebuffer(F,fb);
   try{
     if(enabled&&(!valid||stamp!==key)){
       bind(8,null);
       gl.framebufferTexture2D(F,gl.COLOR_ATTACHMENT0,D,null,0);
       gl.framebufferTexture2D(F,gl.DEPTH_ATTACHMENT,D,depth,0);
       gl.drawBuffers([gl.NONE]);gl.readBuffer(gl.NONE);check();
       gl.uniform1i(pass,1);
       draw(values,budget.depth,budget.depth,1,{offscreen:true,cull:'none',depth:'lequal',blend:'none',clear:[0,0,0,0]});
       stamp=key;valid=true;
     }
     bind(8,depth);
     if(width!==rw||height!==rh){
       bind(9,color);
       gl.texImage2D(D,0,gl.RGBA8,rw,rh,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
       gl.bindRenderbuffer(R,z);
       gl.renderbufferStorage(R,gl.DEPTH_COMPONENT16,rw,rh);
       gl.bindRenderbuffer(R,null);
       width=rw;height=rh;
     }
     bind(9,null);
     gl.framebufferRenderbuffer(F,gl.DEPTH_ATTACHMENT,R,z);
     gl.framebufferTexture2D(F,gl.COLOR_ATTACHMENT0,D,color,0);
     gl.drawBuffers([gl.COLOR_ATTACHMENT0]);gl.readBuffer(gl.COLOR_ATTACHMENT0);check();
     gl.uniform1i(pass,2);
     draw(values,rw,rh,1,{offscreen:true,cull:'front',depth:'lequal',blend:'alpha',clear:[0,0,0,0]});
   }finally{
     gl.bindFramebuffer(F,previous);gl.uniform1i(pass,0);
   }
   bind(9,color);
   return draw(values,w,h,dpr);
 }
 render.invalidate=()=>{valid=false};
 render.dispose=()=>{
   if(disposed)return;
   disposed=true;
   gl.deleteFramebuffer(fb);gl.deleteTexture(depth);gl.deleteTexture(color);gl.deleteRenderbuffer(z);
 };
 return render;
}")
