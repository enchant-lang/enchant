;; tests/ec/ui/portable_org_editor_test.ec
;;
;; End-to-end verification of Enchant's portable Hiccup + Loom Parts/Motifs
;; GUI / TUI / Web UI engine & minimal Org-Mode Editor with live REPL feedback:
;;   1. Org-mode parser + bidirectional preview -> source mutations
;;   2. Shared Flexbox layout & hit-testing in TUI (:cell) and GPU (:px) modes
;;   3. Interactive TUI cell-grid rendering, input parser, Command Palette & Undo/Redo
;;   4. Pure-Enchant SPIR-V 1.3 Vulkan GPU shader compilation & framebuffer rendering
;;   5. Web SSR + Loom CSS + data-ev-* event wiring
;;   6. 100% REPL-driven immediate updates (eval -> instant UI change across all 3!)
(ns portable-org-editor-test
  (:require [clojure.string       :as str]
            [ui.style            :as look]
            [ui.components           :as parts]
            [ui.render.engine.surface.targets   :as targets]
            [ui.input.text         :as ed]
            [ui.render.desktop.gpu        :as gpu-gui]
            [ui.render.engine.shader     :as gpu-sh]
            [ui.render.desktop            :as gui]
            [ui.render.input         :as km]
            [ui.render.engine.layout         :as layout]
            [ui.render.session           :as live]
            [ui.render.portable       :as portable]
            [ui.style.theme          :as theme]
            [ui.render.terminal            :as tui]
            [ui.render.desktop.wayland :as wl]))

(reset! ed/SYNC-OS-CLIPBOARD false)

(def ^:private pass-count (atom 0))
(def ^:private fail-count (atom 0))

(defn- assert! [label cond]
  (if cond
    (do (swap! pass-count inc)
        (println (str "  PASS: " label)))
    (do (swap! fail-count inc)
        (println (str "  FAIL: " label)))))

;; Load org-studio as a library (without blocking in CLI main)
(ec.sys/set-env! "ORG_STUDIO_LIBRARY" "1")
(ec.sys/load-file "examples/org_studio.ec")

(println "=== 1. Org-Mode Parser & Bidirectional Preview Mutations ===")
(let [parsed (org-studio/parse-org org-studio/sample-welcome)
      stats  (:stats parsed)]
  (assert! "parses #+title metadata" (= "Enchant Org Studio" (get-in parsed [:meta :title])))
  (assert! "finds headings (3)" (= 3 (:headings stats)))
  (assert! "counts TODO and DONE headings" (and (= 1 (:todos stats)) (= 1 (:dones stats))))
  (assert! "counts checkboxes (2 done / 3 total)" (and (= 2 (:checks-done stats)) (= 3 (:checks-total stats))))
  (assert! "parses #+begin_src enchant block"
           (some (fn [b] (and (= (:type b) :src) (= (:lang b) "enchant"))) (:blocks parsed)))
  (let [todo-h (first (filter (fn [h] (= (:todo h) "TODO")) (:headings parsed)))
        toggled (org-studio/toggle-todo-line org-studio/sample-welcome (:line todo-h))
        p2      (org-studio/parse-org toggled)]
    (assert! "clicking TODO in preview flips it to DONE in Org source"
             (and (= 0 (get-in p2 [:stats :todos]))
                  (= 2 (get-in p2 [:stats :dones])))))
  (let [open-c (first (filter (fn [b] (and (= (:type b) :check) (not (:checked? b)))) (:blocks parsed)))
        toggled (org-studio/toggle-check-line org-studio/sample-welcome (:line open-c))
        p3      (org-studio/parse-org toggled)]
    (assert! "clicking [ ] checkbox in preview flips it to [X] in Org source"
             (= 3 (get-in p3 [:stats :checks-done])))))

(println "=== 2. Shared Flexbox Layout & Hit-Testing (TUI Cells + GPU Pixels) ===")
(let [sess  (live/create-session (org-studio/app-spec))
      tree  (live/render-hiccup sess)
      tnodes (layout/layout-tree tree 100 32 layout/tui-metrics {})
      gnodes (layout/layout-tree tree 1024 680 layout/gui-metrics {})
      find-k (fn [ns k] (some (fn [n] (when (= (:key n) k) n)) ns))
      t-ed   (find-k tnodes :editor-panel)
      t-pr   (find-k tnodes :preview-panel)
      g-ed   (find-k gnodes :editor-panel)
      g-pr   (find-k gnodes :preview-panel)
      g-cmd  (find-k gnodes :btn-cmd)]
  (assert! "TUI split panes laid out side-by-side"
           (and t-ed t-pr (< (nth (:rect t-ed) 0) (nth (:rect t-pr) 0))))
  (assert! "GPU split panes laid out side-by-side"
           (and g-ed g-pr (< (nth (:rect g-ed) 0) (nth (:rect g-pr) 0))))
  (assert! "GPU hit-test locates Cmds button inside its rect"
           (let [[x y w h] (:rect g-cmd)
                 hit (layout/hit-test gnodes (+ x (quot w 2)) (+ y (quot h 2)))]
             (= (:key hit) :btn-cmd)))
  (let [e1 (layout/edit-text "hello" 5 {:key :char :ch "!" :ctrl? false} true)
        e2 (layout/edit-text (:text e1) (:cursor e1) {:key :backspace} true)
        e3 (layout/edit-text "ab\ncd" 4 {:key :up} true)
        e4 (layout/edit-text "line1" 5 {:key :enter} true)
        e5 (layout/edit-text (:text e4) (:cursor e4) {:key :enter} true)
        lc4 (layout/cursor->line-col (:text e4) (:cursor e4))
        lc5 (layout/cursor->line-col (:text e5) (:cursor e5))
        e6 (layout/edit-text (:text e5) (:cursor e5) {:key :char :ch "X" :ctrl? false} true)]
    (assert! "shared text editor inserts, backspaces, and moves cursor vertically"
             (and (= "hello!" (:text e1))
                  (= "hello" (:text e2))
                  (= 1 (:cursor e3))))
    (assert! "split-lines preserves trailing empty lines & Enter advances cursor onto new line"
             (and (= ["line1" ""] (layout/split-lines (:text e4)))
                  (= ["line1" "" ""] (layout/split-lines (:text e5)))
                  (= {:line 1 :col 0} lc4)
                  (= {:line 2 :col 0} lc5)
                  (= "line1\n\nX" (:text e6)))))
  (let [cls (gpu-gui/classify-org-lines
              ["#+title: Demo" "* Heading" "Body text" "#+begin_src enchant" "(+ 1 2)" "#+end_src" "| a | b |"])]
    (assert! "org-modern line classifier separates variable-pitch prose/headings from mono code/meta/tables"
             (= [:meta :heading :body :src-delim :src :src-delim :table]
                (mapv :role cls)))))

(println "=== 2b. GPUI-Inspired Editing Primitives (ShapedLine, DocLayout, Selection, Motions) ===")
(let [sh    (ed/shape-line "iiiii WWWWW" "sans" 28)
      x5    (ed/x-for-index sh 5)
      x8    (ed/x-for-index sh 8)
      c5    (ed/closest-index-for-x sh x5)
      c8    (ed/closest-index-for-x sh x8)
      ;; Soft-wrap + Enter caret coordinate mapping
      doc1  "One Hiccup tree rendered across GPU, interactive TUI, and Web.\nShort"
      dlay  (ed/build-doc-layout doc1 {:text-w 260 :scale 1.0 :syntax :org :wrap? true})
      r-ent (ed/apply-edit doc1 (count doc1) {:key :enter} true dlay 10)
      dlay2 (ed/build-doc-layout (:text r-ent) {:text-w 260 :scale 1.0 :syntax :org :wrap? true})
      pt2   (ed/point-for-offset dlay2 (:cursor r-ent))
      ;; Indented Enter preserves leading spaces
      r-ind (ed/apply-edit "  (defn f []" 12 {:key :enter} true)
      ;; Shift-select + replace-range + clipboard Ctrl-C / Ctrl-V
      s1    (ed/apply-edit "hello world" 0 {:key :right :ctrl? true :shift? true} true)
      _     (ed/apply-edit "hello world" (:sel s1) {:key :char :ch "c" :ctrl? true} true)
      s2    (ed/apply-edit "hello world" (:sel s1) {:key :char :ch "X"} true)
      s3    (ed/apply-edit (:text s2) (:sel s2) {:key :char :ch "v" :ctrl? true} true)
      ;; Word delete (Ctrl-Backspace) & duplicate line (Ctrl-D) & move line (Alt-Up)
      wb    (ed/apply-edit "foo bar baz" 11 {:key :backspace :ctrl? true} true)
      dup   (ed/apply-edit "alpha\nbeta" 2 {:key :char :ch "d" :ctrl? true} true)
      mv    (ed/apply-edit "first\nsecond" 8 {:key :up :alt? true} true)
      ;; Visual-row Up/Down preserves goal-x across blank line
      gdoc  "long line here\n\nlong line below"
      glay  (ed/build-doc-layout gdoc {:text-w 400 :scale 1.0 :syntax :org :wrap? true})
      gdown1 (ed/apply-edit gdoc 9 {:key :down} true glay 10)
      gdown2 (ed/apply-edit gdoc (:sel gdown1) {:key :down} true glay 10)
      ;; Mouse double-click word select, triple-click line select, and drag select
      md2   (ed/mouse-down "alpha beta gamma" 0 (ed/build-doc-layout "alpha beta gamma" {:text-w 400 :scale 1.0})
                           (ed/x-for-index (ed/shape-line "alpha beta gamma" "mono" 13) 7) 5 false 2)
      md3   (ed/mouse-down "line one\nline two" 0 (ed/build-doc-layout "line one\nline two" {:text-w 400 :scale 1.0})
                           10 5 false 3)
      srects (ed/selection-rects dlay {:anchor 0 :head 25 :goal-x nil :selecting? false})]
  (assert! "ShapedLine x-for-index <-> closest-index-for-x round-trips on proportional FreeType text"
           (and (> x8 x5) (= c5 5) (= c8 8)))
  (assert! "DocLayout soft-wraps long Org prose and places Enter caret at exact new row x=0"
           (and (> (count (:vrows dlay)) 2)
                (= 2 (:line pt2))
                (= 0 (:col pt2))
                (= 0 (:x pt2))))
  (assert! "Enter preserves leading indentation on indented code lines"
           (= "  (defn f []\n  " (:text r-ind)))
  (assert! "Shift+Ctrl+Right selects word, typing replaces selection, Ctrl-C/V pastes cleanly"
           (and (= "hello" (ed/selected-text "hello world" (:sel s1)))
                (= "X world" (:text s2))
                (= "Xhello world" (:text s3))))
  (assert! "Ctrl-Backspace deletes word, Ctrl-D duplicates line, Alt-Up swaps lines"
           (and (= "foo bar " (:text wb))
                (= "alpha\nalpha\nbeta" (:text dup))
                (= "second\nfirst" (:text mv))))
  (assert! "Up/Down across blank line preserves horizontal goal-x via DocLayout"
           (and (= 15 (:cursor gdown1))
                (>= (:cursor gdown2) 24)))
  (assert! "Double-click selects word, triple-click selects line, selection-rects spans wrapped rows"
           (and (= "beta" (ed/selected-text "alpha beta gamma" md2))
                (= "line one\n" (ed/selected-text "line one\nline two" md3))
                (>= (count srects) 1)))
  ;; Smart Org-mode Enter, auto-close pairs, matching brackets, multi-line indent/outdent, Ctrl-L/Shift-K/Slash, TX Undo
  (let [org-lay (ed/build-doc-layout "- [ ] Buy milk" {:text-w 400 :scale 1.0 :syntax :org})
        oe1     (ed/apply-edit "- [ ] Buy milk" 14 {:key :enter} true org-lay 10)
        org-l2  (ed/build-doc-layout (:text oe1) {:text-w 400 :scale 1.0 :syntax :org})
        oe2     (ed/apply-edit (:text oe1) (:sel oe1) {:key :enter} true org-l2 10)
        ;; Auto-close `(` -> `()` + skip-over `)` + pair-backspace
        ac1     (ed/apply-edit "" 0 {:key :char :ch "("} true)
        ac2     (ed/apply-edit (:text ac1) (:sel ac1) {:key :char :ch ")"} true)
        ac3     (ed/apply-edit (:text ac1) (:sel ac1) {:key :backspace} true)
        ;; Matching bracket finder
        mb1     (ed/matching-bracket-offsets "(defn f [x] (+ x 1))" 0)
        mb2     (ed/matching-bracket-offsets "(defn f [x] (+ x 1))" 10)
        ;; Multi-line Tab / Shift-Tab
        ml-in   (ed/apply-edit "a\nb" {:anchor 0 :head 3} {:key :tab} true)
        ml-out  (ed/apply-edit (:text ml-in) (:sel ml-in) {:key :shift-tab} true)
        ;; Ctrl-L select line, Ctrl-Shift-K delete line, Ctrl-/ toggle comment
        cl1     (ed/apply-edit "one\ntwo\nthree" 1 {:key :char :ch "l" :ctrl? true} true)
        cl2     (ed/apply-edit "one\ntwo\nthree" (:sel cl1) {:key :char :ch "l" :ctrl? true} true)
        dk1     (ed/apply-edit "one\ntwo\nthree" 5 {:key :char :ch "k" :ctrl? true :shift? true} true)
        cm1     (ed/apply-edit "hello" 2 {:key :char :ch "/" :ctrl? true} true org-lay 10)
        cm2     (ed/apply-edit (:text cm1) (:sel cm1) {:key :char :ch "/" :ctrl? true} true org-lay 10)
        ;; Coalesced Undo / Redo transactions preserving exact selection
        _       (ed/clear-tx! :test-ed)
        _       (ed/record-tx! :test-ed "abc" (ed/collapse-sel 3) "abcd" (ed/collapse-sel 4) :edit)
        u1      (ed/undo-tx! :test-ed "abcd" (ed/collapse-sel 4))
        r1      (ed/redo-tx! :test-ed (:text u1) (:sel u1))
        ;; GPUI layered keymap resolution + live REPL rebinding
        ka1     (km/resolve-action [:editor :global] {:type :key :key :char :ch "k" :ctrl? true :shift? true})
        ka2     (km/resolve-action [:editor :global] {:type :key :key :char :ch "k" :ctrl? true})
        ka3     (km/resolve-action [:editor :global] {:type :key :key :shift-tab})
        ka4     (km/resolve-action [:global]         {:type :key :key :shift-tab})
        _       (km/bind! :editor "ctrl-j" :custom/jump)
        ka5     (km/resolve-action [:editor :global] {:type :key :key :char :ch "j" :ctrl? true})
        _       (km/unbind! :editor "ctrl-j")]
    (assert! "Smart Org Enter continues `- [ ] ` checklist and clears empty prefix on second Enter"
             (and (= "- [ ] Buy milk\n- [ ] " (:text oe1))
                  (= "- [ ] Buy milk\n" (:text oe2))))
    (assert! "Auto-closing pairs insert `()`, skip over `)`, and pair-backspace deletes both"
             (and (= "()" (:text ac1)) (= 1 (:cursor ac1))
                  (= 2 (:cursor ac2))
                  (= "" (:text ac3))))
    (assert! "Matching bracket finder locates outer parens and inner brackets"
             (and (= [0 19] mb1) (= [8 10] mb2)))
    (assert! "Multi-line Tab indents and Shift-Tab outdents all selected lines"
             (and (= "  a\n  b" (:text ml-in))
                  (= "a\nb" (:text ml-out))))
    (assert! "Ctrl-L selects/extends lines, Ctrl-Shift-K deletes line, Ctrl-/ toggles comments"
             (and (= "one\n" (ed/selected-text "one\ntwo\nthree" (:sel cl1)))
                  (= "one\ntwo\n" (ed/selected-text "one\ntwo\nthree" (:sel cl2)))
                  (= "one\nthree" (:text dk1))
                  (= "# hello" (:text cm1))
                  (= "hello" (:text cm2))))
    (assert! "Coalesced editor transaction Undo/Redo restores exact text & cursor"
             (and (= "abc" (:text u1)) (= 3 (:cursor u1))
                  (= "abcd" (:text r1)) (= 4 (:cursor r1))))
    (assert! "GPUI layered Keymap distinguishes Ctrl-Shift-K/Ctrl-K, Shift-Tab contexts, and live bind!"
             (and (= :editor/delete-line ka1)
                  (= :palette/toggle ka2)
                  (= :editor/outdent ka3)
                  (= :focus/prev ka4)
                  (= :custom/jump ka5)))))

(println "=== 3. Interactive TUI Renderer, Input Parser, Palette & Undo/Redo ===")
(let [sess (live/create-session (org-studio/app-spec))
      r0   (tui/render-headless sess 110 34)]
  (assert! "TUI renders Org Studio title, headings, and REPL bar"
           (and (str/includes? (:text r0) "Enchant Org Studio")
                (str/includes? (:text r0) "PREVIEW")
                (str/includes? (:text r0) "REPL")))
  (assert! "TUI frame diff emits truecolor ANSI escapes"
           (str/includes? (:ansi r0) "\u001b["))
  ;; Input parser: SGR mouse click + Ctrl-K + arrows
  (let [evs (tui/parse-input-bytes "\u001b[<0;12;5M\u001b[A\u000b")]
    (assert! "parses SGR mouse click, Up arrow, and Ctrl-K"
             (and (= 3 (count evs))
                  (= :mouse (:type (nth evs 0)))
                  (= 11 (:x (nth evs 0)))
                  (= :up (:key (nth evs 1)))
                  (= "k" (:ch (nth evs 2)))
                  (:ctrl? (nth evs 2)))))
  ;; Open Loom Command Palette with Ctrl-K
  (tui/handle-input-event! sess (:nodes r0) {:type :key :key :char :ch "k" :ctrl? true})
  (let [r1 (tui/render-headless sess 110 34)]
    (assert! "Ctrl-K opens Loom Command Palette motif in TUI"
             (str/includes? (:text r1) "Command Palette")))
  ;; Close palette, mutate state, and verify Ctrl-Z undo / Ctrl-Y redo
  (live/dispatch! sess [:palette/close])
  (let [before-src (:src @(:state sess))]
    (live/dispatch! sess [:editor/append "\n* Extra Section\n"])
    (assert! "event appends Org section"
             (str/includes? (:src @(:state sess)) "Extra Section"))
    (live/dispatch! sess [:history/undo])
    (assert! "Undo restores previous Org source"
             (= before-src (:src @(:state sess))))
    (live/dispatch! sess [:history/redo])
    (assert! "Redo reapplies appended Org section"
             (str/includes? (:src @(:state sess)) "Extra Section"))))

(println "=== 4. Pure-Enchant SPIR-V 1.3 Vulkan GPU + Modern (shadcn) + Retro Styles ===")
(let [sh   (gpu-sh/emit-ui-quad-shader 64)
      comp (compute.gpu/compile-spirv (:bytes sh))
      ft   (ec.gfx/font-info)
      sess (live/create-session (org-studio/app-spec))
      _    (swap! (:ui sess) assoc :target :gui)
      ;; Modern GPUI style (FreeType TrueType + SDF icons + PNG screenshot)
      _    (gui/style! :modern)
      out-m (gui/screenshot "/tmp/enchant_org_modern.png" {:width 1080 :height 720})
      ;; Retro 8x8 Pixel style (Vulkan SPIR-V compute shader + 8x8 bitmap)
      _    (gui/style! :retro)
      out  (gpu-gui/render-headless sess {:width 1080 :height 720
                                          :screenshot "/tmp/enchant_org_studio_gpu.ppm"})
      p0   (ec.gfx/read-pixel (:fb out) 4 4)
      p1   (ec.gfx/read-pixel (:fb out) 30 22)
      p2   (ec.gfx/read-pixel (:fb out) 120 260)
      ;; Verify REPL control commands (gui/click!, gui/theme!, gui/nodes)
      _    (gui/style! :modern)
      out-hi2 (gpu-gui/render-headless sess {:width 1080 :height 720 :scale 2.0
                                              :screenshot "/tmp/enchant_org_hidpi_2x.png"})
      out-hi15 (gpu-gui/render-headless sess {:width 1080 :height 720 :scale 1.5
                                              :screenshot "/tmp/enchant_org_hidpi_15x.png"})
      cmd-2x  (some (fn [nd] (when (= (:key nd) :btn-cmd) nd)) (:nodes out-hi2))
      cmd-15x (some (fn [nd] (when (= (:key nd) :btn-cmd) nd)) (:nodes out-hi15))
      hit-2x  (when cmd-2x
                (let [[rx ry rw rh] (:rect cmd-2x)]
                  (layout/hit-test (:nodes out-hi2) (+ rx (quot rw 2)) (+ ry (quot rh 2)))))
      _    (gui/style! :retro)
      out-r2 (gpu-gui/render-headless sess {:width 1080 :height 720 :scale 2.0})
      _    (gui/style! :modern)
      c-cmd (gui/click! :btn-cmd)
      open? (:palette/open? (gui/state))
      _    (gui/key! :esc)
      ;; Verify pressing Enter + typing directly inside focused :org-editor adds a new line
      _    (gui/focus! :org-editor)
      src0 (:src (gui/state))
      n0   (count (layout/split-lines src0))
      _    (gui/key! :enter)
      src1 (:src (gui/state))
      n1   (count (layout/split-lines src1))
      _    (gui/type! "Added via Enter")
      src2 (:src (gui/state))
      _    (gui/swap-state! assoc :src src0)
      ;; Verify hover on :textarea (:surface :field) does NOT change background, while clickable button does
      th0  (theme/get-theme :loom)
      ta-c (theme/resolve-node-colors th0 {:surface :field :border :subtle} false true)
      bt-c (theme/resolve-node-colors th0 {:surface :surface :clickable? true :border :subtle} false true)
      ;; Verify right-click opens shadcn ContextMenu and clicking Select All works + dismisses menu
      cm-nodes (layout/layout-tree (live/render-hiccup sess) 1080 720 layout/gui-modern-metrics {})
      ed-nd (some (fn [nd] (when (= (:key nd) :org-editor) nd)) cm-nodes)
      [ex ey _ _] (:rect ed-nd)
      _     (gpu-gui/handle-gui-event! sess cm-nodes {:type :mouse :action :right-down :x (+ ex 80) :y (+ ey 80)})
      cm0   (:context-menu @(:ui sess))
      cm-lay (gpu-gui/context-menu-layout cm0 1080 720 1.0)
      sa-row (some (fn [r] (when (= :sel-all (:id (:item r))) r)) (:rows cm-lay))
      [srx sry srw srh] (:rect sa-row)
      _     (gpu-gui/handle-gui-event! sess cm-nodes {:type :mouse :action :down :x (+ srx (quot srw 2)) :y (+ sry (quot srh 2))})
      cm1   (:context-menu @(:ui sess))
      sel-after (get-in @(:ui sess) [:selections :org-editor])]
  (assert! "FreeType 2 TrueType font engine loads system fonts cleanly"
           (:freetype? ft))
  (assert! "pure-Enchant SPIR-V UI shader passes structural validation"
           (get-in sh [:validation :ok]))
  (assert! "SPIR-V UI shader compiles on Vulkan (if GPU available)"
           (or (not (:available comp)) (:shader-ok comp)))
  (assert! "Modern (shadcn) style renders & exports valid native PNG via gui/screenshot"
           (and (:ok out-m) (= :png (:format out-m)) (ec.io.files/exists? "/tmp/enchant_org_modern.png")))
  (assert! "HiDPI 2.0x Modern style renders native 2160x1440 physical PNG with scaled hit-testing"
           (and (= [2160 1440] [(:w out-hi2) (:h out-hi2)])
                (= [1080 720] [(:logical-w out-hi2) (:logical-h out-hi2)])
                (ec.io.files/exists? "/tmp/enchant_org_hidpi_2x.png")
                (some? cmd-2x)
                (some? cmd-15x)
                (> (first (:rect cmd-2x)) 1080)
                (> (first (:rect cmd-2x)) (first (:rect cmd-15x)))
                (= :btn-cmd (:key hit-2x))))
  (assert! "HiDPI 1.5x fractional Modern style renders native 1620x1080 physical PNG"
           (and (= [1620 1080] [(:w out-hi15) (:h out-hi15)])
                (ec.io.files/exists? "/tmp/enchant_org_hidpi_15x.png")))
  (assert! "HiDPI 2.0x Retro GPU scales bitmap text & quads to native 2160x1440"
           (and (= [2160 1440] [(:w out-r2) (:h out-r2)])
                (some (fn [t] (>= (:scale t 1) 2)) (:texts (:scene out-r2)))))
  (assert! "Retro style renders Org Studio scene with positive quad count"
           (> (count (:cpu-quads (:scene out))) 10))
  (assert! "Retro style Vulkan SPIR-V compute dispatch executed when Vulkan available"
           (or (not (:available comp)) (:gpu? (:gpu out))))
  (assert! "GPU framebuffer contains distinct painted UI surfaces"
           (and (some? p0) (some? p1) (some? p2) (or (not= p0 p1) (not= p0 p2))))
  (assert! "gui/click! :btn-cmd opens floating Command Palette modal via REPL API"
           (and (:ok c-cmd) (= :btn-cmd (:hit c-cmd)) open?))
  (assert! "pressing Enter in focused :org-editor inserts real trailing newline & types on new line"
           (and (= n1 (inc n0))
                (str/ends-with? src1 "\n")
                (str/ends-with? src2 "\nAdded via Enter")))
  (assert! "hovering :textarea (:surface :field) keeps steady background while clickable button gets hover tint"
           (and (= (:bg ta-c) (get-in th0 [:surfaces :field]))
                (= (:bg bt-c) (get-in th0 [:surfaces :hover]))))
  (assert! "right-click opens shadcn ContextMenu & clicking Select All selects full doc and dismisses menu"
           (and (some? cm0)
                (nil? cm1)
                (= 0 (:anchor sel-after))
                (= (count (:src (gui/state))) (:head sel-after))))
  (assert! "headless PPM screenshot exported cleanly"
           (ec.io.files/exists? "/tmp/enchant_org_studio_gpu.ppm")))

(println "=== 5. Web Backend (SSR + Loom CSS + Portable Event Attrs) ===")
(let [sess (live/create-session (org-studio/app-spec))
      _    (swap! (:ui sess) assoc :target :web)
      doc  (portable/render-web-document sess)]
  (assert! "Web SSR renders complete HTML document with Loom CSS & title"
           (and (str/includes? doc "<!doctype html>")
                (str/includes? doc "Enchant Org Studio")
                (str/includes? doc "--s-base:")))
  (assert! "Web SSR wires portable data-ev-click and data-ev-input handlers"
           (and (str/includes? doc "data-ev-click=")
                (str/includes? doc "data-ev-input=")
                (str/includes? doc "/__ec/portable-ws")))
  (let [srv (portable/start-web! sess {:port 0 :non-blocking true})]
    (assert! "Web live HTTP server binds & stops cleanly"
             (and (pos? (:port srv)) (str/starts-with? (:url srv) "http://127.0.0.1:")))
    (portable/stop-web! srv)))

(println "=== 5b. Wayland 1.x Client <-> Server Wire Handshake, HiDPI Fractional Scale & SHM Commit ===")
(let [sock "/tmp/ec-wl-portable-test.sock"
      lfd  (ec.wl/listen sock)
      c    (wl/connect! {:path sock :title "Org Studio" :width 640 :height 480})
      _    (ec.pty/poll [] [lfd] 100)
      sfd  (ec.wl/accept lfd)
      m1   (ec.wl/recv sfd)
      _    (ec.wl/send sfd 2 0 (vec (concat [1] (ec.wl/pack-str "wl_compositor") [6])) [])
      _    (ec.wl/send sfd 2 0 (vec (concat [2] (ec.wl/pack-str "wl_shm") [1])) [])
      _    (ec.wl/send sfd 2 0 (vec (concat [3] (ec.wl/pack-str "xdg_wm_base") [2])) [])
      _    (ec.wl/send sfd 2 0 (vec (concat [4] (ec.wl/pack-str "wl_seat") [5])) [])
      _    (ec.wl/send sfd 2 0 (vec (concat [5] (ec.wl/pack-str "wp_viewporter") [1])) [])
      _    (ec.wl/send sfd 2 0 (vec (concat [6] (ec.wl/pack-str "wp_fractional_scale_manager_v1") [1])) [])
      _    (ec.wl/send sfd 2 0 (vec (concat [7] (ec.wl/pack-str "wp_cursor_shape_manager_v1") [1])) [])
      _    (ec.pty/poll [] [(:fd @c)] 100)
      _    (wl/poll-events! c)
      _    (ec.pty/poll [] [sfd] 100)
      m2   (ec.wl/recv sfd)
      ;; Server sends xdg configure (900x600 logical) + fractional preferred_scale = 180/120 = 1.5x
      ;; + wl_seat capabilities (pointer=1 | keyboard=2 = 3)
      _    (ec.wl/send sfd (:xdg-toplevel @c) 0 [900 600 0] [])
      _    (ec.wl/send sfd (:xdg-surface @c) 0 [7] [])
      _    (ec.wl/send sfd (:wp-frac-scale @c) 0 [180] [])
      _    (ec.wl/send sfd (:wl-seat @c) 0 [3] [])
      _    (ec.pty/poll [] [(:fd @c)] 100)
      evs  (wl/poll-events! c)
      [pw ph] (wl/phys-dims 900 600 (:scale @c) (some? (:wp-viewport @c)))
      fb   (ec.gfx/create pw ph)
      _    (wl/present-fb! c fb pw ph 900 600 (:scale @c))
      _    (ec.pty/poll [] [sfd] 100)
      m3a  (ec.wl/recv sfd)
      m3b  (ec.wl/recv sfd)
      m3c  (ec.wl/recv sfd)
      all-m3 (vec (concat (:msgs m3a) (:msgs m3b) (:msgs m3c)))
      vp-set-dest (some (fn [m]
                          (when (and (= (:obj m) (:wp-viewport @c)) (= (:op m) 2)) m))
                        all-m3)
      dmg-buf (some (fn [m]
                      (when (and (= (:obj m) (:wl-surface @c)) (= (:op m) 9)) m))
                    all-m3)
      ;; Verify logical fixed24.8 pointer motion (100,200) -> (150,300) + BTN_RIGHT (273) context menu trigger
      _    (ec.wl/send sfd (:wl-pointer @c) 0 [42 (:wl-surface @c) (* 10 256) (* 10 256)] [])
      _    (ec.wl/send sfd (:wl-pointer @c) 2 [1 (* 100 256) (* 200 256)] [])
      _    (ec.wl/send sfd (:wl-pointer @c) 3 [50 1001 273 1] []) ;; BTN_RIGHT pressed
      ;; Verify OS wl_keyboard.repeat_info (op 5): rate=50 keys/sec (20ms), delay=100ms + held key press
      _    (ec.wl/send sfd (:wl-keyboard @c) 5 [50 100] [])
      _    (ec.wl/send sfd (:wl-keyboard @c) 3 [99 1000 30 1] []) ;; KEY_A (30) pressed
      _    (ec.pty/poll [] [(:fd @c)] 100)
      pevs (wl/poll-events! c)
      pmov (first pevs)
      prgt (some (fn [e] (when (= :right-down (:action e)) e)) pevs)
      _    (wl/set-cursor-shape! c :text)
      _    (ec.pty/poll [] [sfd] 100)
      m4   (ec.wl/recv sfd)
      cset (some (fn [m] (when (and (= (:obj m) (:wp-cursor-dev @c)) (= (:op m) 1)) m)) (:msgs m4))
      ;; Advance monotonic time past 100ms delay -> fires OS-cadence repeat events!
      t-rep (:next-at (:held-key @c))
      r-early (wl/poll-repeat-events! c (dec t-rep))
      r-due   (wl/poll-repeat-events! c (+ t-rep 25))
      ;; Release key -> stops repeating cleanly!
      _    (ec.wl/send sfd (:wl-keyboard @c) 3 [100 1150 30 0] [])
      _    (ec.pty/poll [] [(:fd @c)] 100)
      _    (wl/poll-events! c)
      r-after (wl/poll-repeat-events! c (+ t-rep 200))]
  (assert! "Wayland client sends get_registry and binds globals + viewporter + fractional_scale + cursor_shape + xdg_toplevel"
           (and (>= (count (:msgs m1)) 1)
                (>= (count (:msgs m2)) 11)
                (some? (:xdg-toplevel @c))
                (some? (:wp-viewport @c))
                (some? (:wp-frac-scale @c))
                (some? (:wp-cursor-dev @c))))
  (assert! "Wayland client handles xdg configure & fractional preferred_scale (180/120 = 1.5x)"
           (and (:configured? @c)
                (= [900 600] [(:width @c) (:height @c)])
                (= [1350 900] [pw ph])
                (some (fn [e] (= :resize (:type e))) evs)
                (some (fn [e] (and (= :scale (:type e)) (= 1.5 (:scale e)))) evs)))
  (assert! "Wayland client passes 1.5x physical SHM buffer with wp_viewport.set_destination(900,600) & damage_buffer"
           (and (= 1 (count (:fds m3a)))
                (some? vp-set-dest)
                (= [900 600] (:words vp-set-dest))
                (some? dmg-buf)
                (= [0 0 1350 900] (:words dmg-buf))))
  (assert! "Wayland pointer logical fixed24.8 (100,200) scales cleanly to physical (150,300) at 1.5x & BTN_RIGHT triggers :right-down"
           (and (= :mouse (:type pmov))
                (= :move (:action pmov))
                (= [150 300] [(:x pmov) (:y pmov)])
                (some? prgt)
                (= [150 300] [(:x prgt) (:y prgt)])))
  (assert! "Wayland wp_cursor_shape_device_v1 sends native I-Beam (:text = 9) cursor shape with enter serial"
           (and (some? cset) (= [42 9] (:words cset))))
  (assert! "Wayland wl_keyboard.repeat_info drives OS-cadence key repeat on hold and stops cleanly on release"
           (and (= 50 (:repeat-rate @c))
                (= 100 (:repeat-delay @c))
                (empty? r-early)
                (= 2 (count r-due))
                (= "a" (:ch (first r-due)))
                (:repeat? (first r-due))
                (nil? (:held-key @c))
                (empty? r-after)))
  (wl/disconnect! c)
  (ec.wl/close-client sfd)
  (ec.wl/close-client lfd))

(println "=== 6. 100% REPL-Driven Immediate Feedback (Zero Reload, Instant Update!) ===")
(let [sess    (live/create-session (org-studio/app-spec))
      notifs  (atom 0)
      _       (live/subscribe! sess :test-watcher (fn [_rev] (swap! notifs inc)))
      rev0    @(:rev sess)
      ;; 6a. Eval state/theme mutation directly via REPL eval-code!
      r-theme (live/eval-code! sess "(swap! STATE assoc :theme :reactor)")
      ;; 6b. Redefine a live view function directly in the REPL — ZERO restart!
      r-redef (live/eval-code! sess "(defn brand-title [] \"REPL LIVE MAGIC\")")
      tui-now (tui/render-headless sess 110 34)
      web-now (portable/render-web-frame sess)
      gui-now (gpu-gui/render-headless sess {:width 1024 :height 680})
      ;; 6c. Eval an executable #+begin_src enchant block directly from the Org doc!
      _       (live/dispatch! sess [:org/eval-block 99 "(+ 40 2)"])
      ;; 6d. Live (gui/reload!) reloads modules in-place preserving session state & keymap!
      _       (km/bind! :editor "ctrl-j" :keep/me)
      rel-res (gui/reload! "packages/ui/src/render/engine/layout.ec" "examples/org_studio.ec")
      kept-k  (km/resolve-action [:editor :global] {:type :key :key :char :ch "j" :ctrl? true})
      _       (km/unbind! :editor "ctrl-j")
      ;; Restore original title for cleanliness
      _       (live/eval-code! sess "(defn brand-title [] \"Org Studio\")")]
  (assert! "REPL eval succeeds and mutates live theme to :reactor"
           (and (:ok r-theme) (= :reactor @(:theme sess))))
  (assert! "REPL eval fires live watcher notifications immediately"
           (and (> @(:rev sess) rev0) (>= @notifs 2)))
  (assert! "Redefining view helper in REPL immediately updates TUI"
           (and (:ok r-redef) (str/includes? (:text tui-now) "REPL LIVE MAGIC")))
  (assert! "Redefining view helper in REPL immediately updates Web HTML"
           (str/includes? (:html web-now) "REPL LIVE MAGIC"))
  (assert! "Redefining view helper in REPL immediately updates GPU scene"
           (some (fn [t] (str/includes? (:text t) "REPL LIVE MAGIC")) (:texts (:scene gui-now))))
  (assert! "In-document #+begin_src enchant eval stores live result"
           (= "42" (get-in @(:state sess) [:block-results 99 :text])))
  (assert! "gui/reload! hot-reloads UI & app files live while preserving state, session, and keymap"
           (and (:ok rel-res)
                (= 2 (count (:reloaded rel-res)))
                (= :reactor @(:theme sess))
                (= :keep/me kept-k))))

(println "=== 7. TUI Byte-Input Tier-Up, Ctrl-D & Simultaneous Multi-Surface Session ===")
(let [;; Exercise parse-input-bytes 12 times on #bytes<N> (past Tier-0 VM hot-call threshold!)
      b-inputs (mapv (fn [code] (ec.data.bytes/copy (ec.data.bytes/from-iolist [code])))
                     [97 98 99 100 101 102 103 104 105 106 107 108])
      parsed   (mapv (fn [b] (:ch (first (tui/parse-input-bytes b)))) b-inputs)
      ;; Bracketed paste + CSI Shift+Left + UTF-8
      paste-ev (tui/parse-input-bytes "\u001b[200~Hi\u001b[201~\u001b[1;2D")
      ;; Ctrl-D exits TUI, duplicates line in GUI editor
      sess     (live/create-session (org-studio/app-spec))
      tui-r    (tui/render-headless sess 100 28)
      tui-q    (tui/handle-input-event! sess (:nodes tui-r) {:type :key :key :char :ch "d" :ctrl? true :source :tui})
      ;; Multi-target CLI parsing (`--target all`, `--target gui,tui,web`, repeatable)
      p-all    (portable/parse-cli-args ["--target" "all" "--repl-port" "7888"])
      p-csv    (portable/parse-cli-args ["--target" "gui,web" "--port" "4040"])
      p-rep    (portable/parse-cli-args ["--target" "tui" "--target" "web"])
      ;; Simultaneous multi-surface registration + per-surface target badges
      gui-rp   (atom 0)
      tui-rp   (atom 0)
      _        (live/register-surface! sess :gui {:w-atom (atom 1080) :h-atom (atom 720) :scale-atom (atom 1.0)
                                                  :repaint! (fn [_] (swap! gui-rp inc))})
      _        (live/register-surface! sess :tui {:w-atom (atom 120) :h-atom (atom 32)
                                                  :repaint! (fn [_] (swap! tui-rp inc))})
      web-res  (gui/web-start! 0)
      sfs      (gui/surfaces)
      ;; One REPL eval repaints ALL attached surfaces simultaneously
      _        (live/eval-code! sess "(swap! STATE assoc :theme :ledger)")
      w-doc    (portable/render-web-document sess)
      t-txt    (:text (tui/render-headless sess 100 28))
      _        (gui/web-stop!)]
  (assert! "parse-input-bytes decodes #bytes<N> cleanly even after Tier-0 VM compilation"
           (= parsed ["a" "b" "c" "d" "e" "f" "g" "h" "i" "j" "k" "l"]))
  (assert! "parse-input-bytes handles bracketed paste and Shift+Left CSI modifiers"
           (and (= (count paste-ev) 3)
                (= "H" (:ch (nth paste-ev 0)))
                (= "i" (:ch (nth paste-ev 1)))
                (= :left (:key (nth paste-ev 2)))
                (:shift? (nth paste-ev 2))))
  (assert! "Ctrl-D returns :quit cleanly in TUI"
           (= :quit tui-q))
  (assert! "CLI parses --target all, comma-separated, and repeatable --target flags"
           (and (= [:gui :tui :web] (:targets p-all))
                (= 7888 (:repl-port p-all))
                (= [:gui :web] (:targets p-csv))
                (= [:tui :web] (:targets p-rep))))
  (assert! "Simultaneous GUI + TUI + Web surfaces attach on one session & repaint together on REPL eval"
           (and (:ok web-res)
                (contains? sfs :gui)
                (contains? sfs :tui)
                (contains? sfs :web)
                (pos? @gui-rp)
                (pos? @tui-rp)
                (str/includes? w-doc "WEB")
                (str/includes? t-txt "TUI"))))

(println "=== 8. Loom declarations across live surfaces ===")
(look/deflook :test-notice :tag :span {:surface :base :ink :text})
(let [view (fn [_] (parts/element :test-notice {:key :notice :on-click [:open]} "Ready"))
      sess (live/create-session {:id :look-test :view view :color-mode :dark})
      frame (portable/render-web-frame sess)
      before (tui/render-headless sess 12 2)
      ;; Re-declare only the look, keeping the view, component and adapters live.
      _ (look/register! :test-notice {:tag :span} {:surface :selected :ink :text-3})
      after (tui/render-headless sess 12 2)
      web (portable/render-web-frame sess)
      nodes (layout/layout-tree (view {}) 100 24 layout/gui-retro-metrics)
      scene (gpu-gui/build-scene nodes (theme/get-theme :loom) {})]
  (assert! "a Loom look edit repaints terminal cells and the GPU quad"
           (and (not= (get-in before [:grid 0 0 2]) (get-in after [:grid 0 0 2]))
                (= (theme/rgb->argb (get-in after [:grid 0 0 2]))
                   (get-in scene [:cpu-quads 0 :fill]))))
  (assert! "the same edit replaces the stylesheet and preserves SSR event markup"
           (and (not= (:css frame) (:css web)) (= (:html frame) (:html web))
                (str/includes? (:html web) "data-ev-click=")))
  (assert! "an ordinary Loom tree also renders through the original CLI target"
           (= "Ready" (targets/render-tui (view {}) {:color? false}))))
(let [th (theme/get-theme :loom)
      css (theme/theme->web-css :loom)]
  (assert! "editor marks have native colors and their browser equivalents"
           (and (every? (fn [[_ color]] (and (vector? color) (= 3 (count color)))) (:editor th))
                (= (get-in th [:editor :caret]) (get-in th (:caret parts/editor-roles)))
                (str/includes? css "caret-color:var(--i-accent)")
                (str/includes? css "::selection{background:var(--s-selected)"))))
(doseq [metrics [layout/tui-metrics layout/gui-modern-metrics]]
  (let [nodes (layout/layout-tree (parts/meter {:value 1 :max 4 :caption "1/4"}) 160 50 metrics)
        width (fn [id] (some (fn [n] (when (= id (:data-part (:attrs n))) (nth (:rect n) 2))) nodes))]
    (assert! "the declared meter fills a quarter of its track in cells and pixels"
             (and (pos? (width "meter-track")) (= (width "meter-fill") (quot (width "meter-track") 4))))))

(println "=== 9. Inspect and change a running view in its own session ===")
(let [view (fn [text] (fn [_] (parts/element :test-notice {:key :notice} text)))
      a (live/create-session {:id :left :target :gui :view (view "first")})
      b (live/create-session {:id :right :target :gui :view (view "second")})
      fb (ec.gfx/create 100 32)
      paint (fn [session] (:text (first (:nodes (gpu-gui/render-frame! session fb 100 32 nil)))))
      first-a (paint a)
      first-b (paint b)
      _ (live/set-view! b (view "replacement"))
      second-b (paint b)
      _ (live/eval-code! a "(gui/focus! :notice)")
      info (:value (live/eval-code! a "(gui/explain :notice)"))]
  (assert! "desktop cache follows the session and the live view without a state change"
           (= ["first" "second" "replacement"] [first-a first-b second-b]))
  (assert! "UI REPL controls address their receiving session and restore the default"
           (and (= :notice (:focus @(:ui a))) (nil? (:focus @(:ui b)))
                (= :right (:id (live/current-session)))))
  (assert! "a keyed node exposes Loom rule provenance and declared aspects at the REPL"
           (and (= :test-notice (:part info)) (contains? (:facts info) :focus)
                (= :selected (:surface (:aspects info))) (= 4 (count (:rect info)))
                (some (fn [step] (= :test-notice (:kind step))) (:rules info)))))
(let [session (fn [text]
                (live/create-session {:id :same-window-name :state {:text text} :initial-focus :field
                  :view (fn [s] (parts/element :text-entry {:key :field :value (:text s) :on-input [:set]}))
                  :on-event (fn [s [_ value]] (assoc s :text value))}))
      a (session "first") b (session "second")
      key! (fn [s ch ctrl?]
             (tui/handle-input-event! s (:nodes (tui/render-headless s 30 3))
                                      {:type :key :key :char :ch ch :ctrl? ctrl?}))]
  (key! a "a" false)
  (key! b "b" false)
  (key! b "z" true)
  (key! a "z" true)
  (assert! "editors with the same key and session name have separate undo histories"
           (= ["first" "second"] [(:text @(:state a)) (:text @(:state b))]))
  (let [targets (mapv #(gui/explain :field %) [:gui :tui :web])]
    (assert! "the REPL explains one part in pixels, cells and server-rendered HTML"
             (and (= [:text-entry :text-entry :text-entry] (mapv :part targets))
                  (not= (:rect (first targets)) (:rect (second targets)))
                  (nil? (:rect (last targets)))))))
(let [[a pending] (live/read-requests {} (ec.data.bytes/from-iolist ["(str \"caf" 195]))
      [b pending] (live/read-requests pending (ec.data.bytes/from-iolist [169 "\" ; (\n \"!\")\n42\n(+ "]))
      [c _] (live/read-requests pending "2 3)\n")]
  (assert! "UI REPL framing preserves split UTF-8, pipelined forms and a trailing partial request"
           (= [[] ["(str \"café\" ; (\n \"!\")\n" "42\n"] ["(+ 2 3)\n"]] [a b c])))
(assert! "all prompts ask the reader about quoted, discarded and invalid forms"
         (= [:incomplete :complete :empty :invalid]
            (mapv ec.edn/form-status ["'" "\\(" "#_ (skipped)" "(]"])))

(println "=== 10. Checked source projections and owned editor regions ===")
(let [src "* TODO  Plan 🪶  :work:\r\n  - [ ] literal - [ ] text\r\n#+begin_src ec\r\n* TODO example\r\n#+end_src\r\n"
      state {:src src} basis (ui.input.org/basis src)
      event [:org/replace-words 0 basis {:value "Revised"}]
      changed (org-studio/on-event state event)
      moved (str "New line\n" src)]
  (assert! "in-place title replaces only the captured codepoints"
           (= (:src changed) (str/replace src "Plan 🪶" "Revised")))
  (assert! "an old projection cannot update a shifted source range"
           (= moved (:src (org-studio/on-event {:src moved} event))))
  (assert! "completing tasks preserves CRLF and literal markers in code and labels"
           (= (str/replace (str/replace src "TODO  Plan" "DONE  Plan") "  - [ ] literal" "  - [X] literal")
              (org-studio/mark-all-todos-done src))))

(let [id "org-words-0" src "* TODO Original :tag:"
      session (live/create-session (assoc (org-studio/app-spec) :state-atom (atom (assoc @org-studio/STATE :src src :mode :preview))))
      nodes (fn [] (:nodes (tui/render-headless session 100 30)))
      press (fn [key text]
              (tui/handle-input-event! session (nodes) {:type :key :key key :ch text}))]
  (live/focus! session id)
  (press :char "!")
  (assert! "preview typing is a local draft until the part commits"
           (and (= src (:src @(:state session))) (= "Original!" (get-in @(:ui session) [:drafts id :value]))))
  (press :esc nil)
  (assert! "Escape discards the draft" (nil? (get-in @(:ui session) [:drafts id])))
  (press :char "!")
  (press :enter nil)
  (assert! "the terminal commits the same region term as the registered browser driver"
           (= "* TODO Original! :tag:" (:src @(:state session)))))

(let [node {:key :source :inner [0 0 10 2] :value "a\nb\n1234567890"}
      ui {:focus :source :selections {:source {:anchor 6 :head 14}}}
      view (ed/cell-viewport node ui 1 1) row (last (:rows view))]
  (assert! "horizontally scrolled pointer coordinates and paint share a source offset"
           (= (:start row) (ed/cell-offset node ui 1 1 (:gutter view) 1))))

(let [old [:div [:i {:data-key "a"}] [:b] [:i {:data-key "z"}]]
      new [:div [:b] [:i {:data-key "z"}] [:em "new"] [:i {:data-key "a"}]]
      ops (ui.render.engine.diff/diff old new)]
  (assert! "mixed keyed and anonymous children move without replacing their parent"
           (and (some #(= :move (first %)) ops) (some #(= :insert (first %)) ops)
                (not-any? #(= [:replace []] (subvec % 0 2)) ops))))

(let [layer (gui/gl-frame 390 844)]
  (assert! "the live REPL projects the current view to native GL commands with hit targets"
           (and (seq (:hits layer)) (some #(= :rrect (:op %)) (:ops layer)))))
(let [node {:kind :input :key :name :inner [0 0 5 1] :value "123456789"}
      ui {:focus :name :selections {:name {:anchor 4 :head 9}}}
      row (first (:rows (ed/cell-viewport node ui 1 1)))]
  (assert! "a scrolled single-line field shares selection, caret and pointer offsets across cell renderers"
           (and (= "789" (:text row)) (= [0 3] (:selection row)) (= 3 (:caret row))
                (= 6 (ed/cell-offset node ui 1 1 0 0)))))

(let [state (atom {:src "* Original"})
      basis (ui.input.org/basis (:src @state))
      intervened (atom false)
      session (live/create-session
                (assoc (org-studio/app-spec) :id :concurrent-edit :state-atom state
                       :on-event (fn [old ev]
                                   (when-not @intervened
                                     (reset! intervened true)
                                     (swap! state assoc :src "* Changed in REPL"))
                                   (org-studio/on-event old ev))))]
  (live/dispatch! session [:org/replace-words 0 basis {:value "Obsolete"}])
  (assert! "a REPL edit interleaved between basis validation and commit survives the retry"
           (and (= "* Changed in REPL" (:src @state)) (:save-msg @state))))

(let [session (live/create-session (assoc (org-studio/app-spec) :id :phone-test
                                          :state-atom (atom (assoc @org-studio/STATE :src "* Short" :theme :ledger))))
      socket (elem (ui.render.android/mount {:id :phone-test} {} {}) 1)]
  (ui.render.android/handle_info (tuple :change [:editor/set] "* Long") socket)
  (ui.render.android/handle_info (tuple :tap [:org/replace-words 0 (ui.input.org/basis "* Long") {:value "Saved"}]) socket)
  (assert! "the Android screen dispatches text and owned commits into the same live document"
           (and (= "* Saved" (:src @(:state session)))
                (= :ledger (:loom/theme (meta (ui.render.android/render (:assigns socket)))))
                (contains? (live/active-surfaces session) :android)))
  (require 'ui.platform.android.host)
  (let [entry {:ns "ui.render.android" :socket socket}
        before (:root-count (ec.android/capture-state))
        mounted (ui.platform.android.host/render-and-push! entry "push")
        _ (swap! (:state session) assoc :src "* Changed after mount")
        painted (ui.platform.android.host/render-and-push! mounted "none")
        after-paint (:root-count (ec.android/capture-state))
        _ (ui.platform.android.host/render-and-push! painted "pop")
        capture (ec.android/capture-state)]
    (assert! "Android repaints an edited document in its mounted surface and delivers navigation transitions"
             (and (not= (:last-tree mounted) (:last-tree painted))
                  (= (inc before) after-paint)
                  (= (inc after-paint) (:root-count capture))
                  (= "pop" (:last-transition capture))))))

(doseq [module ["render/shaders" "wayland" "layout" "protocol" "shell/sidebar" "shell" "render/gl"]]
  (ec.sys/load-file (str "apps/enchantos/ecwm/src/ecwm/" module ".ec")))
(let [snapshot {:protocol ecwm.protocol/version :ok true :rev "30"
                :rows [{:k "item" :title "Preview" :action "show"}]}
      decode (fn [m] (ecwm.protocol/decode (ec.data.json/encode m) nil))
      fb (ec.gfx/create 900 700)
      hits (ecwm.shell.sidebar/render! fb {:theme :night :width 900 :height 700
                                           :sidebar {:width 320 :model (decode snapshot)}})]
  (assert! "a provider can render a row with its own action"
           (some #(= [:sidebar "show"] (:action %)) hits))
  (assert! "reject incompatible desktop snapshots and malformed rows"
           (and (nil? (decode (assoc snapshot :protocol "unknown")))
                (nil? (decode (assoc snapshot :rows [{:k "item"}])))))
  (assert! "clicks carry the displayed revision"
           (= "30" (:rev (ecwm.protocol/action "30" "show")))))
(let [st {:width 1440 :height 900 :theme :night :workspace :all :control? true :copilot? true
          :focused 7 :order [7] :windows {7 {:id 7 :title "Notes"}}}
      gl (ecwm.render.gl/render-bar-gl! st (:width st) (:height st))
      flat (ecwm.render.gl/render-bar-gl! (assoc-in st [:shader-cfg :glass?] false) (:width st) (:height st))
      fb (ec.gfx/create (:width st) (:height st))
      native-hits (ecwm.shell/render-native! fb st)
      hits (ecwm.shell/render! fb st)]
  (assert! "native glass islands expose window focus and shader controls"
           (and (some #(= [:focus 7] (:action %)) native-hits)
                (some #(= [:toggle-shader :glass?] (:action %)) native-hits)))
  (assert! "both compositor renderers expose the same positioned window and panel actions"
           (and (= hits (:hits gl) (:hits flat)) (some #(= [:focus 7] (:action %)) hits)
                (some #(= [:toggle-shader :glass?] (:action %)) hits)))
  (let [frame (ecwm.shell/web-frame st)
        terms (mapv :action hits)
        frozen (assoc-in st [:windows 7 :frozen?] true)
        overlay (first (:layers (ecwm.shell/web-frame frozen)))]
    (assert! "browser shell controls carry the current framebuffer and GL actions"
             (and (= ["bar" "control" "copilot"] (mapv :id (:layers frame)))
                  (every? (fn [term]
                            (and (= term (ecwm.shell/web-action st (pr-str term)))
                                 (some #(str/includes? (:html %) (ec.html/render (pr-str term))) (:layers frame)))) terms)))
    (assert! "the browser rejects hidden or unknown shell actions"
             (and (nil? (ecwm.shell/web-action (assoc st :control? false) "[:mode :tile]"))
                  (nil? (ecwm.shell/web-action st "[:unknown]"))))
    (assert! "all compositor outputs share the frozen window's Thaw control"
             (and (= "frozen-7" (:id overlay)) (str/includes? (:html overlay) "Thaw")
                  (some #(= [:freeze 7] (:action %)) (:hits (first (ecwm.shell/scenes frozen)))))))
  (assert! "the Glass control switches the shared scene's optical material"
           (and (some :glass (:ops gl)) (not-any? :glass (:ops flat)))))

(let [original (km/list-bindings)
      src "one\ntwo" session (live/create-session (assoc (org-studio/app-spec) :id :rebound
                                                  :state-atom (atom (assoc @org-studio/STATE :src src :mode :edit))))
      nodes (:nodes (tui/render-headless session 100 32))
      selection (fn [] (get-in @(:ui session) [:selections :org-editor]))
      send-key (fn [ch] (tui/handle-input-event! session nodes {:type :key :key :char :ctrl? true :ch ch :source :gui}))]
  (try
    (live/focus! session :org-editor)
    (km/bind! :editor "ctrl-j" :editor/select-all)
    (km/unbind! :editor "ctrl-a")
    (send-key "a")
    (assert! "unbinding a chord removes its editor behavior" (not= [0 (count src)] (ed/sel-range (selection))))
    (send-key "j")
    (assert! "a rebound editor command acts on the live selection" (= [0 (count src)] (ed/sel-range (selection))))
    (let [item (first (filter #(= :sel-all (:id %)) (gpu-gui/build-context-menu-items :textarea)))]
      (km/bind! :editor "ctrl-j" :editor/delete-line)
      (swap! (:ui session) assoc-in [:selections :org-editor] (ed/collapse-sel 1))
      (tui/handle-input-event! session nodes {:type :command :action (:action item)})
      (assert! "menu displays the bound chord and still selects all after that chord is reassigned"
               (and (= "Ctrl-J" (:keys item)) (= [0 (count src)] (ed/sel-range (selection)))
                    (= src (:src @(:state session))))))
    (finally (reset! km/KEYMAP original))))

(let [ledger (theme/get-theme :ledger) reactor (theme/get-theme :reactor)
      edge (first (get-in ledger [:shadows 3]))]
  (assert! "framebuffer roles retain Loom's light scrim, offset shadow, and Reactor dashed focus outline"
           (and (= (theme/rgb->argb [40 44 60] 82) (theme/rgba->argb (:scrim ledger)))
                (= [7 7 0] (mapv int ((juxt :x :y :blur) edge)))
                (get-in reactor [:ring :dashed?]) (== 3 (get-in reactor [:ring :offset])))))

(let [empty-node {:kind :input :inner [0 0 0 0] :value "" :lines []}]
  (assert! "an empty editor with pending cell metrics has a caret at offset zero"
           (= 0 (ed/cell-offset empty-node {} 0 0 5 8)
                (ed/cell-offset empty-node {} -1 -1 5 8))))

(let [leaf (ui.render.engine.diff/wire-ops [[:replace [0] "<literal>"]] ec.html/render)]
  (assert! "serialized subtree patches escape plain document text"
           (= [[:replace [0] "&lt;literal&gt;"]] leaf)))

(let [field [:textarea {:key :field :value "text"}]
      explicit [:textarea {:data-part "text-entry" :key :field :value "text"}]
      part-of (fn [node] (get-in (layout/portable-node node) [1 :data-part]))]
  (assert! "bare and explicit fields keep the same Loom part on web and native"
           (and (= "source-field" (part-of field))
                (= "text-entry" (part-of explicit))
                (str/includes? (ec.html/render (:tree (ui.render.web/compile-tree field))) "data-part=\"source-field\""))))

(let [session (live/create-session (org-studio/app-spec)) before @(:rev session)
      result (live/eval-code! session "(println \"captured\") (+ 40 2)")]
  (assert! "a state-independent project REPL evaluation captures output and advances the surface revision"
           (and (:ok result) (= "captured\n42" (:text result)) (> @(:rev session) before))))

(let [kind :test-interactive-look
      _ (ui.style/register! kind {:is :button :tag :button}
          {:ink :text-2 :surface :base :line :none
           [:on :focus :hover] {:ink :accent :surface :selected :line :strong :pad 6 :ring true}})
      tree (ui.components/element :inline {} (ui.components/element kind {:key :live-control} "Inspect"))
      ui {:hover :live-control :focus :live-control :inspect? true}
      rest-frame (ui.render.engine.scene/project tree [0 0 400 140] :loom {:inspect? true})
      frame (ui.render.engine.scene/project tree [0 0 400 140] :loom ui)
      node (last (:nodes frame)) rest-node (last (:nodes rest-frame))
      theme (theme/get-theme :loom)
      c (theme/resolve-node-colors theme (:ir node) true true)
      ring (ui.render.engine.scene/ring-quads node (:radius c) (:ring theme) 1)]
  (assert! "the measured focus and hover rule changes padding, ink, surface, line and radius roles from Loom"
           (and (= (:bg c) (get-in theme [:surfaces :selected]))
                (= (:fg c) (get-in theme [:inks :accent])) (= (:border c) (get-in theme [:lines :strong]))
                (= 0 (:bw rest-node)) (= 1 (:bw node)) (not= (:rect rest-node) (:rect node))))
  (assert! "the framebuffer and GL scene retain the declared focus ring outside the control clip"
           (and (seq ring) (some #(= (first ring) %) (:cpu-quads frame))
                (not= (:clip (first ring)) (:clip node))
                (some #(and (= :rrect (:op %)) (= (:bw (first ring)) (:border-w %)))
                      (:ops (ui.render.engine.scene/gl-display-list frame))))))

(let [tree (ui.components/heading-text 1 (ui.components/editable {:id "rename" :as :line :value "Heading" :on-save [:rename]}))
      view (ui.render.engine.region/project tree {})
      node (last (layout/layout-tree view 400 80 (assoc layout/gui-modern-metrics :interaction {:focus "rename"})))]
  (assert! "the in-place field inherits the heading's typography and renders its own Loom focus rule"
           (and (= "edit-runs" (get-in node [:attrs :data-part]))
                (= (:type (:ir (first (layout/layout-tree view 400 80 layout/gui-modern-metrics))))
                   (:type (:ir node)))
                (= :field (:surface (:ir node))) (:focus-ring? (:ir node)))))

(assert! "the document and its editable projection preserve CRLF, Unicode and trailing blank lines"
         (let [source "* TODO Old :tag:\r\nRésumé 🌿\r\n\r\n"]
           (and (= ["* TODO Old :tag:\r" "Résumé 🌿\r" "\r" ""] (ui.edit.model/lines source))
                (= "* TODO Old :tag:\r\nRenamed 🌿\r\n\r\n" (ui.input.org/replace-words source 1 "Renamed 🌿")))))

(let [calls (atom [])]
  (with-redefs [ui.patterns.forms.edit/editable (fn [opts] (swap! calls conj (:as opts)) [:span (:value opts)])]
    (pr-str (org-studio/view (assoc @org-studio/STATE :src "* Heading\nWords" :mode :preview))))
  (assert! "redefining the canonical Loom constructor reaches both live Org Studio projections"
           (= [:line :prose] @calls)))

(assert! "pasted paragraphs use the selected row's newline convention in a mixed-ending document"
         (let [src "* One\r\nLeft\nRight\r\nEnd"]
           (and (= "* One\r\nA\nB\nRight\r\nEnd" (ui.input.org/replace-words src 1 "A\r\nB"))
                (= "* One\r\nLeft\nA\r\nB\r\nEnd" (ui.input.org/replace-words src 2 "A\r\nB")))))

(let [words "First words, then a reallylongunbrokenword and the last words."
      tree (ui.render.engine.region/project (ui.components/heading-text 1
             (ui.components/editable {:id "wrapped" :as :line :value words :on-save [:rename]})) {})
      flow-at (fn [width metrics] (last (layout/layout-tree tree width 200 metrics)))
      cell (flow-at 12 layout/tui-metrics) px (flow-at 120 layout/gui-modern-metrics)
      rows (fn [node] (get-in node [:field-layout :vrows]))
      fits? (fn [node] (and (> (count (rows node)) 1) (= words (apply str (map :text (rows node))))
                             (<= (get-in node [:field-layout :total-h]) (last (:inner node)))))
      row2 (second (rows cell))]
  (assert! "the complete in-place heading wraps at terminal and framebuffer widths"
           (and (fits? cell) (fits? px)))
  (assert! "a pointer on the second terminal row reaches the source character painted there"
           (= (:doc-start row2) (ed/cell-offset cell {} 1 1 (first (:inner cell))
                                               (+ (second (:inner cell)) (:y row2))))))

(let [view (ui.render.engine.region/project (ui.components/element :stack {}
             (ui.components/editable {:id "line" :as :line :value "A long title" :on-save [:rename]})
             (ui.components/editable {:id "body" :as :prose :value "Long prose" :on-save [:edit]})) {})
      hits (:hits (ui.render.engine.scene/gl-frame view 120 180 :loom {}))
      field (fn [id] (first (filter #(= id (:key %)) hits)))]
  (assert! "the phone keyboard commits a wrapped heading and keeps multiline entry for prose"
           (and (false? (:multiline? (field "line"))) (true? (:multiline? (field "body"))))))

(let [metrics layout/gui-retro-metrics th (theme/get-theme :loom)
      _ (ui.style/register! :test-cover {:tag :div} {:surface :selected :line :none})
      label (layout/layout-tree (parts/element :prose "X") 32 18 metrics)
      cover (layout/layout-tree (parts/element :test-cover) 32 18 metrics)
      scene (ui.render.engine.scene/build-scene (into label cover) th {})
      ordered (filterv #(contains? #{:text :rrect} (:op %)) (:ops (ui.render.engine.scene/gl-display-list scene)))
      fb (ec.gfx/create 32 18)
      color (theme/rgb->argb (get-in th [:surfaces :selected]))]
  (gpu-gui/paint-scene-to-fb! fb 32 18 nil scene)
  (assert! "a later opaque surface covers earlier text in framebuffer paint and OpenGL command order"
           (and (= [:text :rrect] (mapv :op ordered))
                (every? #(= color (ec.gfx/read-pixel fb % 6)) (range 8))))
  (let [node (assoc (last cover) :ir {:depth 2 :scrim true})
        layers (ui.render.engine.scene/surface-quads node {:radius 2} th {} 1 [0 0 64 48])]
    (assert! "native surfaces use the Loom viewport scrim and the skin's declared outer shadow layers"
             (and (= [0 0 64 48] (:rect (first layers)))
                  (= (theme/rgba->argb (:scrim th)) (:fill (first layers)))
                  (some #(pos? (or (:blur %) 0)) layers)))))

(println (str "\n=== Summary: " @pass-count " passed, " @fail-count " failed ==="))
(when (pos? @fail-count)
  (throw (str "portable-org-editor-test failed with " @fail-count " failures")))
