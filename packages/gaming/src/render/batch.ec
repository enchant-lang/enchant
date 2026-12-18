(ns gaming.render.batch
  "On-demand WebGL2 rendering for a single static textured triangle list.
   The caller owns the canvas, scheduling and shaders. No game loop or HUD.")

(defn- named? [s] (and (string? s) (pos? (count s))))

(defn layout
  "Compile ordered [attribute-name float-count] pairs to byte offsets.
   Reject duplicate names and strides outside the portable WebGL range."
  [attributes]
  (assert (and (vector? attributes) (seq attributes)
               (every? #(and (vector? %) (= 2 (count %)) (named? (first %))
                             (integer? (second %)) (<= 1 (second %) 4)) attributes)
               (= (count attributes) (count (set (map first attributes)))))
          "Expected unique float attributes with 1 to 4 components")
  (let [sizes (mapv #(* 4 (second %)) attributes)
        stride (reduce + sizes)]
    (assert (<= stride 255) "Vertex stride exceeds 255 bytes")
    {"stride" stride
     "attributes" (mapv (fn [[name n] offset] [name n offset])
                        attributes (reductions + 0 sizes))}))

(defn- vertex-count [size width]
  (if (= width 0) 0 (quot size width)))

(defn triangles
  "Prepare a JSON-ready batch. Pass GLSL ES 3 sources, an atlas URL,
   interleaved floats and ordered [name width] pairs. Uniform names in
   order are mat4 transform, vec2 viewport and vec4 frame parameters.
   A single sampler2D reads texture unit zero."
  [attributes uniforms vertices vertex fragment atlas]
  (let [spec (layout attributes)
        width (quot (get spec "stride") 4)
        n (vertex-count (count vertices) width)]
    (assert (and (vector? uniforms) (= 3 (count uniforms)) (every? named? uniforms)
                 (= 3 (count (set uniforms)))) "Expected three distinct uniform names")
    (assert (every? named? [vertex fragment atlas]) "Missing shader source or texture")
    (assert (and (vector? vertices) (seq vertices)
                 (= (count vertices) (* width n))
                 (zero? (mod n 3))
                 (every? #(and (number? %) (<= -3.40282346e38 % 3.40282346e38)) vertices))
            "Expected complete triangles with finite float32 components")
    (assoc spec "uniforms" uniforms "vertices" vertices "count" n
           "vertex" vertex "fragment" fragment "atlas" atlas)))

;; WebGL2 host adapter for a dedicated canvas. Upload once, draw only on demand.
(def webgl2 "
function uploadBatch(gl,batch,image){
 const program=gl.createProgram();
 function attach(stage,code){
   const shader=gl.createShader(stage);
   gl.shaderSource(shader,code);gl.compileShader(shader);
   gl.attachShader(program,shader);gl.deleteShader(shader);
 }
 attach(gl.VERTEX_SHADER,batch.vertex);attach(gl.FRAGMENT_SHADER,batch.fragment);
 gl.linkProgram(program);
 if(!gl.getProgramParameter(program,gl.LINK_STATUS))throw Error(gl.getProgramInfoLog(program));
 gl.useProgram(program);
 gl.bindBuffer(gl.ARRAY_BUFFER,gl.createBuffer());
 gl.bufferData(gl.ARRAY_BUFFER,new Float32Array(batch.vertices),gl.STATIC_DRAW);
 for(const [name,n,offset] of batch.attributes){
   const slot=gl.getAttribLocation(program,name);
   if(slot<0)throw Error('Missing attribute '+name);
   gl.enableVertexAttribArray(slot);gl.vertexAttribPointer(slot,n,gl.FLOAT,false,batch.stride,offset);
 }
 gl.bindTexture(gl.TEXTURE_2D,gl.createTexture());
 gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,image);
 gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
 gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
 gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
 gl.enable(gl.DEPTH_TEST);gl.depthFunc(gl.LEQUAL);gl.enable(gl.CULL_FACE);
 gl.enable(gl.BLEND);gl.blendFuncSeparate(gl.SRC_ALPHA,gl.ONE_MINUS_SRC_ALPHA,gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
 if(gl.getError()!==gl.NO_ERROR)throw Error('WebGL setup failed');
 const [matrix,viewport,params]=batch.uniforms.map(name=>gl.getUniformLocation(program,name));
 const count=batch.count,canvas=gl.canvas;
 return (transform,w,h,frame,dpr=1)=>{
   const width=Math.round(w*dpr),height=Math.round(h*dpr);
   if(canvas.width!==width||canvas.height!==height){
     canvas.width=width;canvas.height=height;
   }
   gl.viewport(0,0,width,height);
   gl.uniform2f(viewport,w,h);gl.uniform4fv(params,frame);
   gl.uniformMatrix4fv(matrix,false,transform);
   gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);
   gl.drawArrays(gl.TRIANGLES,0,count)
 }
}")
