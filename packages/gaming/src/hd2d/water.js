// Refractive water for painted HD2D scenes. Warm shore pixels stay still.
// Ripple coordinates are UV pairs, with age in seconds and strength in [0,1].
export function water(canvas,image) {
  const gl=canvas.getContext('webgl2',{alpha:false,antialias:false})
  if(!gl) return ()=>{}
  const program=gl.createProgram()
  function shader(type,source) {
    const s=gl.createShader(type)
    gl.shaderSource(s,'#version 300 es\n'+source)
    gl.compileShader(s)
    if(!gl.getShaderParameter(s,gl.COMPILE_STATUS)) throw Error(gl.getShaderInfoLog(s))
    gl.attachShader(program,s)
  }
  shader(gl.VERTEX_SHADER,`
    out vec2 uv;
    void main(){
      vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2);
      uv=vec2(p.x,1.-p.y);
      gl_Position=vec4(p*2.-1.,0,1);
    }`)
  shader(gl.FRAGMENT_SHADER,`
    precision highp float;
    in vec2 uv;
    uniform sampler2D art;
    uniform float t,aspect;
    uniform vec4 rings[8];
    out vec4 color;
    void main(){
      vec2 sampleUV=uv;
      float imageAspect=float(textureSize(art,0).x)/float(textureSize(art,0).y);
      if(aspect<1.25) sampleUV.x=.5+(uv.x-.5)*aspect/imageAspect;
      vec3 base=texture(art,sampleUV).rgb;
      float wet=smoothstep(.05,.23,min(base.g,base.b)-base.r);
      vec2 p=uv*vec2(aspect,1.);
      vec2 n=vec2(sin(p.y*154.+sin(p.x*27.+t)*2.+t),cos(p.x*89.+p.y*47.-t));
      float glint=0.;
      for(int i=0;i<8;i++){
        vec4 r=rings[i];
        vec2 d=p-r.xy*vec2(aspect,1.);
        float u=length(d)-r.z*.13;
        float crest=exp(-abs(u)*125.)*max(0.,1.-r.z)*r.w;
        n+=d/max(.001,length(d))*crest*3.;
        glint+=crest;
      }
      vec3 c=texture(art,sampleUV+n*.0018*wet).rgb;
      c+=wet*(.16*glint+.045*pow(clamp(n.x*n.y,0.,1.),8.))*vec3(.3,.95,1.);
      color=vec4(c,1.);
    }`)
  gl.linkProgram(program)
  if(!gl.getProgramParameter(program,gl.LINK_STATUS)) throw Error(gl.getProgramInfoLog(program))
  gl.useProgram(program)
  gl.bindTexture(gl.TEXTURE_2D,gl.createTexture())
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,image)
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR)
  const loc=name=>gl.getUniformLocation(program,name)
  const time=loc('t'),aspect=loc('aspect'),waves=loc('rings[0]')
  const data=new Float32Array(32)
  return (t,rings)=>{
    data.fill(0)
    rings.slice(-8).forEach((r,i)=>data.set(r,i*4))
    gl.viewport(0,0,canvas.width,canvas.height)
    gl.uniform1f(time,t)
    gl.uniform1f(aspect,canvas.width/canvas.height)
    gl.uniform4fv(waves,data)
    gl.drawArrays(gl.TRIANGLES,0,3)
  }
}
