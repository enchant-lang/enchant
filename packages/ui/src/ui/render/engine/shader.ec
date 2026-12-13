;; Enchant Portable UI — Pure-Enchant SPIR-V 1.3 GPU UI Quad Compositor (`ui.render.engine.shader`).
;;
;; Emits a valid SPIR-V 1.3 GLCompute binary directly from Enchant (zero GLSL,
;; zero shaderc, zero external crates!) and dispatches it on Vulkan (`ec.compute.gpu/*`).
;;
;; Descriptor Set 0 bindings:
;;   Binding 0: pixels u32[]  (output W*H ARGB8888 framebuffer)
;;   Binding 1: params u32[]  ([width, height, quad_count, clear_argb])
;;   Binding 2: quads  u32[]  (8 u32 words per quad:
;;                             [x, y, w, h, fill_argb, border_argb, border_w, radius])
;;
;; Each GPU thread renders 1 pixel `(px, py)` across all quads with exact
;; integer SDF rounded corners + border stroke!
(ns ^:native ui.render.engine.shader
  (:require [ec.compute.backend.spirv :as spirv]))

;; ── Minimal SSA Builder for Clean, Readable SPIR-V 1.3 ──────────────────────

(defn- op [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn emit-ui-quad-shader
  "Compile the pure-Enchant SPIR-V 1.3 UI rounded-quad compute shader.
   Returns `{:words [...] :bytes <bytes> :local-x 64 :validation {...}}`."
  ([] (emit-ui-quad-shader 64))
  ([local-x]
   (let [next-id (atom 1)
         alloc!  (fn [] (let [id @next-id] (swap! next-id inc) id))
         decs    (atom [])
         types   (atom [])
         body    (atom [])
         emit-d! (fn [opcode & args] (swap! decs into (op opcode args)))
         emit-t! (fn [opcode & args] (swap! types into (op opcode args)))
         emit-b! (fn [opcode & args] (swap! body into (op opcode args)))

         ;; Core types
         t-void    (alloc!)
         t-fn      (alloc!)
         t-bool    (alloc!)
         t-u32     (alloc!)
         t-v3u     (alloc!)
         t-pin-v3u (alloc!)
         t-pin-u32 (alloc!)
         t-arr-u32 (alloc!)
         t-ssbo-st (alloc!)
         t-psb-st  (alloc!)
         t-psb-u32 (alloc!)

         ;; Constants
         c0 (alloc!) c1 (alloc!) c2 (alloc!) c3 (alloc!)
         c4 (alloc!) c5 (alloc!) c6 (alloc!) c7 (alloc!) c8 (alloc!)

         ;; Global variables
         v-gid    (alloc!)
         v-pixels (alloc!)
         v-params (alloc!)
         v-quads  (alloc!)

         ;; Function & basic block labels
         f-main        (alloc!)
         lbl-entry     (alloc!)
         lbl-inbounds  (alloc!)
         lbl-loop-hdr  (alloc!)
         lbl-loop-body (alloc!)
         lbl-in-bbox   (alloc!)
         lbl-in-corner (alloc!)
         lbl-c-in      (alloc!)
         lbl-c-after   (alloc!)
         lbl-s-edge    (alloc!)
         lbl-quad-done (alloc!)
         lbl-loop-cont (alloc!)
         lbl-loop-exit (alloc!)
         lbl-ret       (alloc!)

         ;; SSA values
         p-gidx (alloc!) gidx (alloc!)
         p-w (alloc!) w (alloc!)
         p-h (alloc!) h (alloc!)
         p-qn (alloc!) qn (alloc!)
         p-clr (alloc!) clr (alloc!)
         total (alloc!) inb? (alloc!)
         py (alloc!) px (alloc!)

         ;; Loop phis
         phi-i (alloc!) phi-col (alloc!)
         i-lt-qn (alloc!)

         ;; Per-quad loads
         base (alloc!)
         i-qx (alloc!) p-qx (alloc!) qx (alloc!)
         i-qy (alloc!) p-qy (alloc!) qy (alloc!)
         i-qw (alloc!) p-qw (alloc!) qw (alloc!)
         i-qh (alloc!) p-qh (alloc!) qh (alloc!)
         i-fl (alloc!) p-fl (alloc!) fl (alloc!)
         i-bd (alloc!) p-bd (alloc!) bd (alloc!)
         i-bw (alloc!) p-bw (alloc!) bw (alloc!)
         i-rd (alloc!) p-rd (alloc!) rd (alloc!)

         ;; Bbox check
         qx2 (alloc!) qy2 (alloc!)
         c-x0 (alloc!) c-x1 (alloc!) c-y0 (alloc!) c-y1 (alloc!)
         c-x (alloc!) c-y (alloc!) in-box? (alloc!)

         ;; Edge distances
         lx (alloc!) qx2-1 (alloc!) rx (alloc!) lx-lt-rx (alloc!) mx (alloc!)
         ty (alloc!) qy2-1 (alloc!) by (alloc!) ty-lt-by (alloc!) my (alloc!)
         mx-lt-r (alloc!) my-lt-r (alloc!) corner? (alloc!)

         ;; Corner SDF check
         dx (alloc!) dy (alloc!) dx2 (alloc!) dy2 (alloc!) d2 (alloc!) r2 (alloc!)
         in-rad? (alloc!)
         bw-gt0-c (alloc!) r-le-bw (alloc!) r-m-bw (alloc!) rmb2 (alloc!)
         d2-ge-rmb2 (alloc!) c-bdr-hit (alloc!) c-bdr? (alloc!)
         c-has-bd (alloc!) c-use-bd (alloc!) c-has-fl (alloc!)
         c-pick-fl (alloc!) c-col (alloc!)
         phi-c-col (alloc!)

         ;; Straight edge check
         bw-gt0-s (alloc!) mx-lt-bw (alloc!) my-lt-bw (alloc!) s-edge-hit (alloc!)
         s-bdr? (alloc!) s-has-bd (alloc!) s-use-bd (alloc!)
         s-has-fl (alloc!) s-pick-fl (alloc!) s-col (alloc!)

         ;; Merges & loop step
         phi-quad-col (alloc!)
         phi-next-col (alloc!)
         i-next (alloc!)
         p-pix (alloc!)]

     ;; ── Decorations ───────────────────────────────────────────────────────
     (emit-d! 71 v-gid 11 28)          ;; BuiltIn GlobalInvocationId
     (emit-d! 71 t-arr-u32 6 4)        ;; ArrayStride 4
     (emit-d! 72 t-ssbo-st 0 35 0)     ;; MemberDecorate Offset 0
     (emit-d! 71 t-ssbo-st 2)          ;; Block
     (emit-d! 71 v-pixels 34 0) (emit-d! 71 v-pixels 33 0)
     (emit-d! 71 v-params 34 0) (emit-d! 71 v-params 33 1)
     (emit-d! 71 v-quads  34 0) (emit-d! 71 v-quads  33 2)

     ;; ── Types & Constants ─────────────────────────────────────────────────
     (emit-t! 19 t-void)
     (emit-t! 33 t-fn t-void)
     (emit-t! 20 t-bool)
     (emit-t! 21 t-u32 32 0)
     (emit-t! 23 t-v3u t-u32 3)
     (emit-t! 32 t-pin-v3u 1 t-v3u)
     (emit-t! 32 t-pin-u32 1 t-u32)
     (emit-t! 29 t-arr-u32 t-u32)
     (emit-t! 30 t-ssbo-st t-arr-u32)
     (emit-t! 32 t-psb-st 12 t-ssbo-st)
     (emit-t! 32 t-psb-u32 12 t-u32)
     (emit-t! 43 t-u32 c0 0) (emit-t! 43 t-u32 c1 1)
     (emit-t! 43 t-u32 c2 2) (emit-t! 43 t-u32 c3 3)
     (emit-t! 43 t-u32 c4 4) (emit-t! 43 t-u32 c5 5)
     (emit-t! 43 t-u32 c6 6) (emit-t! 43 t-u32 c7 7)
     (emit-t! 43 t-u32 c8 8)
     (emit-t! 59 t-pin-v3u v-gid 1)
     (emit-t! 59 t-psb-st v-pixels 12)
     (emit-t! 59 t-psb-st v-params 12)
     (emit-t! 59 t-psb-st v-quads 12)

     ;; ── Function Body ─────────────────────────────────────────────────────
     (emit-b! 54 t-void f-main 0 t-fn)
     (emit-b! 248 lbl-entry)

     ;; gidx = GlobalInvocationID.x
     (emit-b! 65 t-pin-u32 p-gidx v-gid c0)
     (emit-b! 61 t-u32 gidx p-gidx)

     ;; Load params: w, h, qn, clr
     (emit-b! 65 t-psb-u32 p-w v-params c0 c0)   (emit-b! 61 t-u32 w p-w)
     (emit-b! 65 t-psb-u32 p-h v-params c0 c1)   (emit-b! 61 t-u32 h p-h)
     (emit-b! 65 t-psb-u32 p-qn v-params c0 c2)  (emit-b! 61 t-u32 qn p-qn)
     (emit-b! 65 t-psb-u32 p-clr v-params c0 c3) (emit-b! 61 t-u32 clr p-clr)

     ;; if (gidx < w * h)
     (emit-b! 132 t-u32 total w h)        ;; OpIMul
     (emit-b! 176 t-bool inb? gidx total) ;; OpULessThan
     (emit-b! 247 lbl-ret 0)              ;; OpSelectionMerge
     (emit-b! 250 inb? lbl-inbounds lbl-ret)

     ;; lbl-inbounds: py = gidx / w; px = gidx % w
     (emit-b! 248 lbl-inbounds)
     (emit-b! 134 t-u32 py gidx w) ;; OpUDiv
     (emit-b! 137 t-u32 px gidx w) ;; OpUMod
     (emit-b! 249 lbl-loop-hdr)

     ;; Loop header: for (i = 0, col = clr; i < qn; i++)
     (emit-b! 248 lbl-loop-hdr)
     (emit-b! 245 t-u32 phi-i c0 lbl-inbounds i-next lbl-loop-cont)
     (emit-b! 245 t-u32 phi-col clr lbl-inbounds phi-next-col lbl-loop-cont)
     (emit-b! 176 t-bool i-lt-qn phi-i qn)
     (emit-b! 246 lbl-loop-exit lbl-loop-cont 0) ;; OpLoopMerge
     (emit-b! 250 i-lt-qn lbl-loop-body lbl-loop-exit)

     ;; Loop body: load quad i (8 u32s)
     (emit-b! 248 lbl-loop-body)
     (emit-b! 132 t-u32 base phi-i c8)
     (emit-b! 128 t-u32 i-qx base c0) (emit-b! 65 t-psb-u32 p-qx v-quads c0 i-qx) (emit-b! 61 t-u32 qx p-qx)
     (emit-b! 128 t-u32 i-qy base c1) (emit-b! 65 t-psb-u32 p-qy v-quads c0 i-qy) (emit-b! 61 t-u32 qy p-qy)
     (emit-b! 128 t-u32 i-qw base c2) (emit-b! 65 t-psb-u32 p-qw v-quads c0 i-qw) (emit-b! 61 t-u32 qw p-qw)
     (emit-b! 128 t-u32 i-qh base c3) (emit-b! 65 t-psb-u32 p-qh v-quads c0 i-qh) (emit-b! 61 t-u32 qh p-qh)
     (emit-b! 128 t-u32 i-fl base c4) (emit-b! 65 t-psb-u32 p-fl v-quads c0 i-fl) (emit-b! 61 t-u32 fl p-fl)
     (emit-b! 128 t-u32 i-bd base c5) (emit-b! 65 t-psb-u32 p-bd v-quads c0 i-bd) (emit-b! 61 t-u32 bd p-bd)
     (emit-b! 128 t-u32 i-bw base c6) (emit-b! 65 t-psb-u32 p-bw v-quads c0 i-bw) (emit-b! 61 t-u32 bw p-bw)
     (emit-b! 128 t-u32 i-rd base c7) (emit-b! 65 t-psb-u32 p-rd v-quads c0 i-rd) (emit-b! 61 t-u32 rd p-rd)

     ;; Bbox test: px >= qx && px < qx+qw && py >= qy && py < qy+qh
     (emit-b! 128 t-u32 qx2 qx qw)
     (emit-b! 128 t-u32 qy2 qy qh)
     (emit-b! 174 t-bool c-x0 px qx)  ;; OpUGreaterThanEqual
     (emit-b! 176 t-bool c-x1 px qx2) ;; OpULessThan
     (emit-b! 174 t-bool c-y0 py qy)
     (emit-b! 176 t-bool c-y1 py qy2)
     (emit-b! 167 t-bool c-x c-x0 c-x1) ;; OpLogicalAnd
     (emit-b! 167 t-bool c-y c-y0 c-y1)
     (emit-b! 167 t-bool in-box? c-x c-y)
     (emit-b! 247 lbl-loop-cont 0)
     (emit-b! 250 in-box? lbl-in-bbox lbl-loop-cont)

     ;; Inside bbox: compute distance to nearest horizontal & vertical edges
     (emit-b! 248 lbl-in-bbox)
     (emit-b! 130 t-u32 lx px qx)          ;; OpISub: px - qx
     (emit-b! 130 t-u32 qx2-1 qx2 c1)      ;; qx + qw - 1
     (emit-b! 130 t-u32 rx qx2-1 px)       ;; (qx + qw - 1) - px
     (emit-b! 176 t-bool lx-lt-rx lx rx)
     (emit-b! 169 t-u32 mx lx-lt-rx lx rx) ;; OpSelect: min(lx, rx)

     (emit-b! 130 t-u32 ty py qy)
     (emit-b! 130 t-u32 qy2-1 qy2 c1)
     (emit-b! 130 t-u32 by qy2-1 py)
     (emit-b! 176 t-bool ty-lt-by ty by)
     (emit-b! 169 t-u32 my ty-lt-by ty by) ;; min(ty, by)

     (emit-b! 176 t-bool mx-lt-r mx rd)
     (emit-b! 176 t-bool my-lt-r my rd)
     (emit-b! 167 t-bool corner? mx-lt-r my-lt-r)
     (emit-b! 247 lbl-quad-done 0)
     (emit-b! 250 corner? lbl-in-corner lbl-s-edge)

     ;; Corner region: dx = r - mx, dy = r - my, d2 = dx*dx + dy*dy
     (emit-b! 248 lbl-in-corner)
     (emit-b! 130 t-u32 dx rd mx)
     (emit-b! 130 t-u32 dy rd my)
     (emit-b! 132 t-u32 dx2 dx dx)
     (emit-b! 132 t-u32 dy2 dy dy)
     (emit-b! 128 t-u32 d2 dx2 dy2)
     (emit-b! 132 t-u32 r2 rd rd)
     (emit-b! 178 t-bool in-rad? d2 r2) ;; OpULessThanEqual
     (emit-b! 247 lbl-c-after 0)
     (emit-b! 250 in-rad? lbl-c-in lbl-c-after)

     ;; Inside rounded corner radius
     (emit-b! 248 lbl-c-in)
     (emit-b! 172 t-bool bw-gt0-c bw c0)  ;; OpUGreaterThan
     (emit-b! 178 t-bool r-le-bw rd bw)
     (emit-b! 130 t-u32 r-m-bw rd bw)
     (emit-b! 132 t-u32 rmb2 r-m-bw r-m-bw)
     (emit-b! 174 t-bool d2-ge-rmb2 d2 rmb2)
     (emit-b! 166 t-bool c-bdr-hit r-le-bw d2-ge-rmb2) ;; OpLogicalOr
     (emit-b! 167 t-bool c-bdr? bw-gt0-c c-bdr-hit)
     (emit-b! 171 t-bool c-has-bd bd c0)               ;; OpINotEqual
     (emit-b! 167 t-bool c-use-bd c-bdr? c-has-bd)
     (emit-b! 171 t-bool c-has-fl fl c0)
     (emit-b! 169 t-u32 c-pick-fl c-has-fl fl phi-col)
     (emit-b! 169 t-u32 c-col c-use-bd bd c-pick-fl)
     (emit-b! 249 lbl-c-after)

     ;; Corner merge
     (emit-b! 248 lbl-c-after)
     (emit-b! 245 t-u32 phi-c-col phi-col lbl-in-corner c-col lbl-c-in)
     (emit-b! 249 lbl-quad-done)

     ;; Straight-edge region (always inside rounded rect)
     (emit-b! 248 lbl-s-edge)
     (emit-b! 172 t-bool bw-gt0-s bw c0)
     (emit-b! 176 t-bool mx-lt-bw mx bw)
     (emit-b! 176 t-bool my-lt-bw my bw)
     (emit-b! 166 t-bool s-edge-hit mx-lt-bw my-lt-bw)
     (emit-b! 167 t-bool s-bdr? bw-gt0-s s-edge-hit)
     (emit-b! 171 t-bool s-has-bd bd c0)
     (emit-b! 167 t-bool s-use-bd s-bdr? s-has-bd)
     (emit-b! 171 t-bool s-has-fl fl c0)
     (emit-b! 169 t-u32 s-pick-fl s-has-fl fl phi-col)
     (emit-b! 169 t-u32 s-col s-use-bd bd s-pick-fl)
     (emit-b! 249 lbl-quad-done)

     ;; Quad color merge
     (emit-b! 248 lbl-quad-done)
     (emit-b! 245 t-u32 phi-quad-col phi-c-col lbl-c-after s-col lbl-s-edge)
     (emit-b! 249 lbl-loop-cont)

     ;; Loop continue
     (emit-b! 248 lbl-loop-cont)
     (emit-b! 245 t-u32 phi-next-col phi-col lbl-loop-body phi-quad-col lbl-quad-done)
     (emit-b! 128 t-u32 i-next phi-i c1)
     (emit-b! 249 lbl-loop-hdr)

     ;; Loop exit: pixels[gidx] = phi-col
     (emit-b! 248 lbl-loop-exit)
     (emit-b! 65 t-psb-u32 p-pix v-pixels c0 gidx)
     (emit-b! 62 p-pix phi-col)
     (emit-b! 249 lbl-ret)

     ;; Return
     (emit-b! 248 lbl-ret)
     (emit-b! 253)
     (emit-b! 56)

     (let [bound  @next-id
           header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 spirv/ENCHANT_GEN_ID bound 0]
           prolog (reduce into
                          []
                          [(op 17 [1])
                           (op 14 [0 1])
                           (op 15 [5 f-main 0x6E69616D 0 v-gid])
                           (op 16 [f-main 17 local-x 1 1])])
           words  (vec (concat header prolog @decs @types @body))
           bytes  (spirv/words->le-bytes words)]
       {:words      words
        :bytes      bytes
        :local-x    local-x
        :word-count (count words)
        :byte-len   (* 4 (count words))
        :bound      bound
        :validation (spirv/validate-words words)}))))

(defonce ^:private cached-shader (atom nil))

(defn get-shader []
  (or @cached-shader
      (let [sh (emit-ui-quad-shader 64)]
        (reset! cached-shader sh)
        sh)))

(defn create-gpu-ctx
  "Allocate persistent Vulkan SSBOs for a `w × h` GPU UI compositor."
  [w h]
  (let [info (try (ec.compute.gpu/info) (catch _ {:available false}))]
    (if-not (:available info)
      {:available false}
      (try
        (let [sh     (get-shader)
              npix   (* w h)
              b-pix  (ec.compute.gpu/alloc-u32-ssbo npix)
              b-par  (ec.compute.gpu/alloc-u32-ssbo [w h 0 0xff14171d])
              ;; Preallocate capacity for 1024 quads (8 u32s each = 8192 u32s)
              b-qd   (ec.compute.gpu/alloc-u32-ssbo 8192)]
          {:available true
           :gpus (:gpus info)
           :w w :h h :cap-quads 1024
           :shader sh
           :b-pix b-pix :b-par b-par :b-qd b-qd})
        (catch e
          {:available false :error (str e)})))))

(defn free-gpu-ctx! [ctx]
  (when (and ctx (:available ctx))
    (try (ec.compute.gpu/free-ssbo! (:b-pix ctx)) (catch _ nil))
    (try (ec.compute.gpu/free-ssbo! (:b-par ctx)) (catch _ nil))
    (try (ec.compute.gpu/free-ssbo! (:b-qd ctx))  (catch _ nil)))
  true)

(defn render-quads-to-fb!
  "Dispatch the pure-Enchant SPIR-V UI shader on Vulkan to rasterize `quad-words`
   (`8 * n` u32s) into `fb-id` with zero Value-boxing pixel readback.
   Returns `{:gpu? true :dispatch-us ... :readback-us ... :quads n}`."
  [ctx fb-id w h clear-argb quad-words]
  (let [n-quads (min (:cap-quads ctx) (quot (count quad-words) 8))
        trimmed (if (> (count quad-words) (* n-quads 8))
                  (subvec quad-words 0 (* n-quads 8))
                  quad-words)]
    (ec.compute.gpu/patch-u32-ssbo! (:b-par ctx) 0 [w h n-quads clear-argb])
    (when (pos? (count trimmed))
      (ec.compute.gpu/patch-u32-ssbo! (:b-qd ctx) 0 trimmed))
    (let [npix   (* w h)
          lx     (:local-x (:shader ctx))
          groups (quot (+ npix (dec lx)) lx)
          d-us   (ec.compute.gpu/dispatch! (:bytes (:shader ctx))
                                   [(:b-pix ctx) (:b-par ctx) (:b-qd ctx)]
                                   groups)
          r-us   (ec.gfx/load-gpu-ssbo! fb-id (:b-pix ctx))]
      {:gpu? true :dispatch-us d-us :readback-us r-us :quads n-quads})))
