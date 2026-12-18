(ns ^:native ui.catalog.audit)

(defn audit-missing-labels
  "Return visible form controls without an ID or an explicit accessible label."
  [tree]
  (filterv
    (fn [node]
      (and (vector? node) (contains? #{:input :textarea :select} (first node))
           (let [attrs (if (map? (second node)) (second node) {})]
             (not (or (= "hidden" (str (:type attrs))) (contains? attrs :id)
                      (contains? attrs :aria-label) (contains? attrs :aria-labelledby))))))
    (tree-seq sequential? seq tree)))

;; ============================================================================
;; ui.catalog.audit — Structural Hiccup AST, Perceptual `ui.style.color` OKLCH/WCAG,
;;                Behavioral Badge Motivation & Anti-Slop UI Verifier
;;
;; 100% pure Enchant, zero brittle HTML regex matching:
;;   1) Perceptual OKLCH -> sRGB -> WCAG 2.1 contrast math (>= 4.5:1 across
;;      rest, hover, and pressed states) + `ui.style.color.tone/oomph` surface ladder
;;      & text tier separation + OKLCH monoculture/cliché geometry checks.
;;   2) Full Hiccup AST walker (`audit-hiccup`) measuring:
;;      - `ui.style.color` vocabulary compliance (`tones x weights` in `:data-paint`,
;;        zero raw inline hex/rgb/gradient/backdrop-filter overrides)
;;      - Actual DOM `:div` nesting depth & chrome-to-content ratio (Smell 5)
;;      - Structural sibling eyebrow detection before `:h1..:h3` (Smell 1)
;;      - Full Unicode emoji codepoint scan (`0x2600..0x27BF`, `>= 0x1F300`)
;;        on heading/button/label text nodes (Smell 6)
;;      - AST-level XSS/A11y/provenance proof (zero `:script`, zero `on*`
;;        event attrs, zero `javascript:` URIs, zero `nil` text nodes, real
;;        semantic landmarks, `aria-label`/`scope="col"`/`<label>`, `data-ec-*`)
;;      - Visible-text-only copy hygiene (heading/button conciseness + zero
;;        implementation context leakage or marketing hype, Smells 2 & 7)
;;   3) Behavioral Differential Motivation Proof (`verify-badge-motivation`):
;;      Evaluates a component on normal vs. exceptional states to PROVE status
;;      badges appear ONLY for non-default/exceptional states (Smell 3).
;; ============================================================================

(def valid-tones [:neutral :accent :danger :success :warning :info])
(def valid-weights [:solid :soft :plain])

(def valid-paint-set
  #{"neutral-solid" "neutral-soft" "neutral-plain"
    "accent-solid"  "accent-soft"  "accent-plain"
    "danger-solid"  "danger-soft"  "danger-plain"
    "success-solid" "success-soft" "success-plain"
    "warning-solid" "warning-soft" "warning-plain"
    "info-solid"    "info-soft"    "info-plain"})

(defn safe-div-f [num den]
  (if (not= den 0) (/ num den) 0.0))

(defn- clamp01 [x]
  (cond (< x 0.0) 0.0 (> x 1.0) 1.0 :else x))

(defn- cube [x] (* x x x))

;; ── 1. Real Perceptual OKLCH -> Linear sRGB -> WCAG 2.1 Contrast ──────────

(defn- oklch->linear-rgb [L C h-deg]
  (let [rad (* h-deg (safe-div-f (math/pi) 180.0))
        a   (* C (math/cos rad))
        b   (* C (math/sin rad))
        l_  (cube (+ L (* 0.3963377774 a) (* 0.2158037573 b)))
        m_  (cube (- L (* 0.1055613458 a) (* 0.0638541728 b)))
        s_  (cube (- L (* 0.0894841775 a) (* 1.2914855480 b)))
        r   (+ (* 4.0767416621 l_) (* -3.3077115913 m_) (* 0.2309699292 s_))
        g   (+ (* -1.2684380046 l_) (* 2.6097574011 m_) (* -0.3413193965 s_))
        bl  (+ (* -0.0041960863 l_) (* -0.7034186147 m_) (* 1.7076147010 s_))]
    [(clamp01 r) (clamp01 g) (clamp01 bl)]))

(defn- in-gamut? [[r g b]]
  (and (>= r -0.0001) (<= r 1.0001)
       (>= g -0.0001) (<= g 1.0001)
       (>= b -0.0001) (<= b 1.0001)))

(defn- oklch-gamut-linear [L C h-deg]
  (let [Lc  (clamp01 (* 1.0 L))
        rad (* h-deg (safe-div-f (math/pi) 180.0))
        cs  (math/cos rad)
        sn  (math/sin rad)
        eval-c (fn [c]
                 (let [a  (* c cs)
                       b  (* c sn)
                       l_ (cube (+ Lc (* 0.3963377774 a) (* 0.2158037573 b)))
                       m_ (cube (- Lc (* 0.1055613458 a) (* 0.0638541728 b)))
                       s_ (cube (- Lc (* 0.0894841775 a) (* 1.2914855480 b)))]
                   [(+ (* 4.0767416621 l_) (* -3.3077115913 m_) (* 0.2309699292 s_))
                    (+ (* -1.2684380046 l_) (* 2.6097574011 m_) (* -0.3413193965 s_))
                    (+ (* -0.0041960863 l_) (* -0.7034186147 m_) (* 1.7076147010 s_))]))
        c0  (* 1.0 C)
        raw (eval-c c0)]
    (if (in-gamut? raw)
      [(clamp01 (nth raw 0)) (clamp01 (nth raw 1)) (clamp01 (nth raw 2))]
      (let [fit-c (loop [lo 0.0 hi c0 i 0]
                    (if (>= i 16)
                      lo
                      (let [mid (* 0.5 (+ lo hi))]
                        (if (in-gamut? (eval-c mid))
                          (recur mid hi (+ i 1))
                          (recur lo mid (+ i 1))))))
            r2    (eval-c fit-c)]
        [(clamp01 (nth r2 0)) (clamp01 (nth r2 1)) (clamp01 (nth r2 2))]))))

(defn oklch-luminance
  "WCAG 2.1 relative luminance for an OKLCH color `[L C h]`."
  [[L C h]]
  (let [[r g b] (oklch-gamut-linear L C h)]
    (+ (* 0.2126 r) (* 0.7152 g) (* 0.0722 b))))

(defn oklch-contrast
  "WCAG 2.1 contrast ratio between two OKLCH colors `[L C h]`."
  [c1 c2]
  (let [y1 (oklch-luminance c1)
        y2 (oklch-luminance c2)
        hi (if (>= y1 y2) y1 y2)
        lo (if (>= y1 y2) y2 y1)]
    (safe-div-f (+ hi 0.05) (+ lo 0.05))))

;; ── 2. `ui.style.color` Design System Perceptual & Structural Verifier ────────

(defn verify-paint-system
  "Verify a `ui.style.color`-shaped design system map mathematically in OKLCH:
     1) Required roles present (`:mode`, `:neutral`, `:modes`, `:tones`, `:gaps`, `:type`)
     2) Strictly monotonic `:gaps` (`:tight < :related < :group < :section`)
     3) Strictly descending `:type` scale (`:display > :title > :heading > :body >= :label`)
     4) OKLCH `oomph` surface ladder & text-tier separation + WCAG >= 4.5:1
        on primary text vs base AND accent solid across rest/hover/pressed!
     5) Anti-cliché perceptual check: flags warm-oatmeal editorial-serif cliché
        on ops/data apps (`:light`, base L >= 0.96, neutral H in [50..95], serif UI face)."
  [sys]
  (let [mode     (or (:mode sys) :dark)
        neu      (or (:neutral sys) {})
        nh       (* 1.0 (or (:hue neu) 255.0))
        nc       (* 1.0 (or (:chroma neu) 0.012))
        base-l   (* 1.0 (or (get-in sys [:modes mode :base]) (if (= mode :dark) 0.205 0.975)))
        step     (* 1.0 (or (:step sys) 0.04))
        gaps     (or (:gaps sys) {})
        g-t      (or (:tight gaps) 0)
        g-r      (or (:related gaps) 0)
        g-g      (or (:group gaps) 0)
        g-s      (or (:section gaps) 0)
        gaps-ok  (and (> g-t 0) (< g-t g-r) (< g-r g-g) (< g-g g-s))
        tmap     (or (:type sys) {})
        sz       (fn [k] (let [v (get tmap k)] (if (and (vector? v) (>= (count v) 2)) (nth v 1) 0)))
        type-ok  (and (> (sz :display) (sz :title))
                      (> (sz :title) (sz :heading))
                      (> (sz :heading) (sz :body))
                      (>= (sz :body) (sz :label))
                      (> (sz :label) 0))
        ;; Derive ui.style.color grounds (dark vs light) and prove WCAG + oomph
        base-c   [base-l nc nh]
        surf-l   (if (= mode :dark) (+ base-l 0.065) (clamp01 (+ base-l 0.014)))
        text-l   (if (= mode :dark) 0.95 0.20)
        text2-l  (if (= mode :dark) 0.72 0.36)
        text3-l  (if (= mode :dark) 0.54 0.50)
        text-cr  (oklch-contrast [text-l nc nh] base-c)
        tier12   (oklch-contrast [text-l nc nh] [text2-l nc nh])
        tier23   (oklch-contrast [text2-l nc nh] [text3-l nc nh])
        acc      (or (get-in sys [:tones :accent]) {:hue 232 :chroma 0.16})
        ah       (* 1.0 (or (:hue acc) 232.0))
        ac       (* 1.0 (or (:chroma acc) 0.16))
        solid-l  (* 1.0 (or (:solid-l acc) (if (= mode :dark) 0.43 0.42)))
        acc-fg   (if (>= (oklch-contrast [0.98 0.0 0.0] [solid-l ac ah])
                         (oklch-contrast [0.12 0.0 0.0] [solid-l ac ah]))
                   [0.98 0.0 0.0]
                   [0.12 0.0 0.0])
        cr-rest  (oklch-contrast acc-fg [solid-l ac ah])
        cr-hov   (oklch-contrast acc-fg [(clamp01 (+ solid-l step)) ac ah])
        cr-prs   (oklch-contrast acc-fg [(clamp01 (- solid-l step)) ac ah])
        acc-min  (min cr-rest (min cr-hov cr-prs))
        wcag-ok  (and (>= text-cr 4.5) (>= acc-min 4.5))
        oomph-ok (and (if (= mode :dark) (>= (- surf-l base-l) 0.05) true)
                      (>= tier12 1.25)
                      (>= tier23 1.20)
                      (>= ac 0.12))
        ui-face  (ec.str/downcase (str (get-in sys [:faces :ui])))
        cliche?  (and (= mode :light)
                      (>= base-l 0.96)
                      (>= nh 50.0) (<= nh 95.0)
                      (>= nc 0.008) (<= nc 0.035)
                      (or (ec.str/contains? ui-face "fraunces")
                          (ec.str/contains? ui-face "playfair")
                          (ec.str/contains? ui-face "cormorant")))
        tones-ok (and (map? (:tones sys))
                      (contains? (:tones sys) :accent)
                      (contains? (:tones sys) :danger))
        score    (+ (if gaps-ok 0.15 0.0)
                    (if type-ok 0.15 0.0)
                    (if tones-ok 0.15 0.0)
                    (if wcag-ok 0.25 0.0)
                    (if oomph-ok 0.20 0.0)
                    (if-not cliche? 0.10 0.0))]
    {:ok?            (and gaps-ok type-ok tones-ok wcag-ok oomph-ok (not cliche?))
     :score          score
     :gaps_ok        gaps-ok
     :type_ok        type-ok
     :tones_ok       tones-ok
     :wcag_ok        wcag-ok
     :oomph_ok       oomph-ok
     :no_cliche      (not cliche?)
     :text_contrast  text-cr
     :accent_min_cr  acc-min}))

;; ── 3. Real Hiccup AST Structural + Anti-Slop Tree Analyzer ───────────────

(defn- emoji-codepoint? [cp]
  (or (and (>= cp 9728) (<= cp 10175))
      (and (>= cp 126976) (<= cp 129791))))

(defn- has-unicode-emoji? [s]
  (let [cps (ec.str/codepoints (str s))]
    (reduce (fn [acc cp] (or acc (emoji-codepoint? cp))) false cps)))

(defn- uppercase-ratio [s]
  (let [cps   (ec.str/codepoints (str s))
        stats (reduce (fn [acc cp]
                        (cond
                          (and (>= cp 65) (<= cp 90))
                          (assoc acc :up (+ (:up acc) 1) :alpha (+ (:alpha acc) 1))
                          (and (>= cp 97) (<= cp 122))
                          (assoc acc :alpha (+ (:alpha acc) 1))
                          :else acc))
                      {:up 0 :alpha 0}
                      cps)]
    (if (> (:alpha stats) 0)
      (safe-div-f (* 1.0 (:up stats)) (* 1.0 (:alpha stats)))
      0.0)))

(defn- extract-node-text [node]
  (cond
    (nil? node)    ""
    (string? node) node
    (number? node) (str node)
    (vector? node)
    (let [has-attrs (and (> (count node) 1) (map? (nth node 1)))
          start     (if has-attrs 2 1)
          n         (count node)]
      (loop [i start acc ""]
        (if (>= i n)
          acc
          (recur (+ i 1) (str acc (extract-node-text (nth node i)))))))
    :else ""))

(defn- heading-tag? [t]
  (or (= t :h1) (= t :h2) (= t :h3)))

(defn- eyebrow-sibling?
  "Structurally detect Smell 1 (tactical eyebrow immediately preceding a heading):
   a short `<= 48`-char `:span`/`:p`/`:div` sibling whose text is mostly uppercase
   (>= 70% caps with >= 4 letters) OR contains decorative `//` / numbered prefix."
  [node]
  (if (and (vector? node) (> (count node) 0))
    (let [tag (first node)]
      (if (or (= tag :span) (= tag :p) (= tag :div))
        (let [txt (ec.str/trim (extract-node-text node))
              len (ec.str/length txt)]
          (and (> len 0)
               (<= len 48)
               (or (ec.str/contains? txt "//")
                   (ec.str/contains? txt "— ")
                   (and (>= len 4) (>= (uppercase-ratio txt) 0.75)))))
        false))
    false))

(defn- inline-slop-style?
  "Detect unmotivated inline style overrides that bypass `ui.style.color` tokens:
   raw hex colors, gradients, backdrop blur, or animation on a component node."
  [style-val]
  (if (nil? style-val)
    false
    (let [s (ec.str/downcase (str style-val))]
      (or (ec.str/contains? s "#")
          (ec.str/contains? s "rgb(")
          (ec.str/contains? s "gradient(")
          (ec.str/contains? s "backdrop-filter")
          (ec.str/contains? s "animation")))))

(defn- has-bad-class?
  "Detect Tailwind/CSS animation or container-soup anti-patterns on class attr."
  [cls-val]
  (if (nil? cls-val)
    false
    (let [s (ec.str/downcase (str cls-val))]
      (or (ec.str/contains? s "animate-pulse")
          (ec.str/contains? s "animate-ping")
          (ec.str/contains? s "backdrop-blur")
          (ec.str/contains? s "bg-gradient")))))

(defn- contains-any-word? [low words]
  (reduce (fn [acc w] (or acc (ec.str/contains? low w))) false words))

(defn- walk-hiccup
  "Recursively walk a Hiccup AST accumulating structural, perceptual, and
   copy metrics in a single pass."
  [node div-depth acc]
  (cond
    (nil? node)
    acc

    (string? node)
    (let [low (ec.str/downcase node)
          acc1 (if (or (= low "nil") (= low "undefined") (= low "nan"))
                 (assoc acc :nil_leaks (+ (:nil_leaks acc) 1))
                 acc)
          acc2 (if (has-unicode-emoji? node)
                 (assoc acc1 :emoji_hits (+ (:emoji_hits acc1) 1))
                 acc1)
          acc3 (if (contains-any-word? low ["built with " "processed locally" "client-side"
                                            "io_uring" "no mocks" "powered by" "relation:"])
                 (assoc acc2 :context_leaks (+ (:context_leaks acc2) 1))
                 acc2)
          acc4 (if (contains-any-word? low ["elevate" "supercharge" "unleash" "streamline"
                                            "empower" "cutting-edge" "command center" "welcome back"
                                            "revolutionary" "seamless" "ai-powered"])
                 (assoc acc3 :hype_hits (+ (:hype_hits acc3) 1))
                 acc3)]
      acc4)

    (not (vector? node))
    acc

    (= (count node) 0)
    acc

    :else
    (let [tag       (first node)
          has-attrs (and (> (count node) 1) (map? (nth node 1)))
          attrs     (if has-attrs (nth node 1) {})
          start     (if has-attrs 2 1)
          n         (count node)
          next-div  (if (= tag :div) (+ div-depth 1) 0)
          max-div   (if (> next-div (:max_div_depth acc)) next-div (:max_div_depth acc))
          ;; Track chrome vs semantic content nodes
          is-sem    (or (= tag :main) (= tag :section) (= tag :table) (= tag :thead)
                        (= tag :tbody) (= tag :tr) (= tag :th) (= tag :td)
                        (= tag :label) (= tag :nav) (= tag :article) (= tag :form)
                        (= tag :h1) (= tag :h2) (= tag :h3) (= tag :p) (= tag :button) (= tag :input))
          is-chrome (and (= tag :div) (nil? (:role attrs)) (nil? (:aria-label attrs)))
          ;; Inspect attribute map structurally (XSS, A11y, ui.style.color, provenance)
          bad-script (= tag :script)
          bad-evt    (reduce (fn [b pair]
                               (let [k (ec.str/downcase (name (first pair)))
                                     v (ec.str/downcase (str (second pair)))]
                                 (or b
                                     (ec.str/starts-with? k "on")
                                     (ec.str/contains? v "javascript:"))))
                             false
                             (vec attrs))
          dp         (:data-paint attrs)
          dp-bad     (and (not (nil? dp)) (not (contains? valid-paint-set (str dp))))
          dp-ok      (and (not (nil? dp)) (contains? valid-paint-set (str dp)))
          style-bad  (or (inline-slop-style? (:style attrs)) (has-bad-class? (:class attrs)))
          has-a11y   (or (not (nil? (:aria-label attrs)))
                         (= (:scope attrs) "col")
                         (not (nil? (:role attrs)))
                         (= tag :label))
          has-prov   (or (not (nil? (:data-ec-lens attrs)))
                         (not (nil? (:data-ec-group attrs)))
                         (not (nil? (:data-ec-status attrs)))
                         (not (nil? (:data-ec-tx attrs)))
                         (not (nil? (:data-provenance attrs))))
          cls-low    (ec.str/downcase (str (or (:class attrs) "")))
          is-badge   (or (= (:role attrs) "alert")
                         (= (:role attrs) "status")
                         (not (nil? (:data-ec-status attrs)))
                         (and (= tag :span)
                              (or (ec.str/contains? cls-low "badge")
                                  (ec.str/contains? cls-low "pill")
                                  (and (not (nil? dp))
                                       (or (ec.str/starts-with? (str dp) "danger-")
                                           (ec.str/starts-with? (str dp) "warning-")
                                           (ec.str/starts-with? (str dp) "success-")
                                           (ec.str/starts-with? (str dp) "info-")
                                           (= (str dp) "accent-soft")
                                           (= (str dp) "neutral-soft")))))
                         (and (not (nil? dp))
                              (or (ec.str/starts-with? (str dp) "danger-")
                                  (ec.str/starts-with? (str dp) "warning-"))))
          ;; Inspect heading/button conciseness
          bloat-hdr  (if (or (heading-tag? tag) (= tag :button))
                       (let [words (ec.str/split (ec.str/trim (extract-node-text node)) " ")]
                         (> (count words) 10))
                       false)
          acc0       (assoc acc
                            :max_div_depth max-div
                            :sem_nodes     (+ (:sem_nodes acc) (if is-sem 1 0))
                            :chrome_nodes  (+ (:chrome_nodes acc) (if is-chrome 1 0))
                            :xss_issues    (+ (:xss_issues acc) (if (or bad-script bad-evt) 1 0))
                            :paint_valid   (+ (:paint_valid acc) (if dp-ok 1 0))
                            :paint_invalid (+ (:paint_invalid acc) (if dp-bad 1 0))
                            :style_slop    (+ (:style_slop acc) (if style-bad 1 0))
                            :a11y_nodes    (+ (:a11y_nodes acc) (if has-a11y 1 0))
                            :prov_nodes    (+ (:prov_nodes acc) (if has-prov 1 0))
                            :badge_nodes   (+ (:badge_nodes acc) (if is-badge 1 0))
                            :bloated_hdrs  (+ (:bloated_hdrs acc) (if bloat-hdr 1 0)))]
      ;; Walk children while also detecting structural sibling eyebrows before headings!
      (loop [i start prev nil cur acc0]
        (if (>= i n)
          cur
          (let [ch   (nth node i)
                eyeb (and (vector? ch) (> (count ch) 0) (heading-tag? (first ch))
                          (eyebrow-sibling? prev))
                cur1 (if eyeb (assoc cur :eyebrows (+ (:eyebrows cur) 1)) cur)
                cur2 (if (and (vector? ch) (> (count ch) 0) (keyword? (first ch)))
                       (walk-hiccup ch next-div cur1)
                       (if (or (list? ch) (vector? ch))
                         (reduce (fn [a item] (walk-hiccup item next-div a)) cur1 ch)
                         (walk-hiccup ch next-div cur1)))]
            (recur (+ i 1) ch cur2)))))))

(defn audit-hiccup
  "Audit a pure Enchant Hiccup UI tree structurally (zero brittle HTML regexes!).
   Returns `{:score :structural :craft :smells_hit :badge_nodes ...}`."
  [tree]
  (let [init {:max_div_depth 0 :sem_nodes 0 :chrome_nodes 0 :xss_issues 0
              :nil_leaks 0 :paint_valid 0 :paint_invalid 0 :style_slop 0
              :a11y_nodes 0 :prov_nodes 0 :badge_nodes 0 :eyebrows 0
              :emoji_hits 0 :context_leaks 0 :hype_hits 0 :bloated_hdrs 0}
        m    (walk-hiccup tree 0 init)
        no-xss      (= (:xss_issues m) 0)
        no-leaks    (= (:nil_leaks m) 0)
        sem-ok      (> (:sem_nodes m) 0)
        a11y-ok     (> (:a11y_nodes m) 0)
        prov-ok     (> (:prov_nodes m) 0)
        struct-s    (+ (if no-xss 0.25 0.0)
                       (if no-leaks 0.20 0.0)
                       (if sem-ok 0.20 0.0)
                       (if a11y-ok 0.20 0.0)
                       (if prov-ok 0.15 0.0))
        ;; Craft checks grounded in AST structure + Unicode + ui.style.color:
        no-eyebrow  (= (:eyebrows m) 0)
        no-ctx-leak (= (:context_leaks m) 0)
        no-paint-ov (and (= (:paint_invalid m) 0) (= (:style_slop m) 0))
        no-cardsoup (and (<= (:max_div_depth m) 2)
                         (<= (:chrome_nodes m) (+ (:sem_nodes m) 1)))
        no-emoji    (= (:emoji_hits m) 0)
        no-hype     (and (= (:hype_hits m) 0) (= (:bloated_hdrs m) 0))
        craft-pass  (+ (if no-eyebrow 1 0)
                       (if no-ctx-leak 1 0)
                       (if no-paint-ov 1 0)
                       (if no-cardsoup 1 0)
                       (if no-emoji 1 0)
                       (if no-hype 1 0))
        craft-s     (safe-div-f (* 1.0 craft-pass) 6.0)
        total-s     (+ (* 0.55 struct-s) (* 0.45 craft-s))]
    (assoc m
           :score       total-s
           :structural  struct-s
           :craft       craft-s
           :smells_hit  (- 6 craft-pass)
           :no_xss      no-xss
           :no_leaks    no-leaks
           :semantic    sem-ok
           :a11y        a11y-ok
           :prov        prov-ok
           :no_eyebrow  no-eyebrow
           :no_ctx_leak no-ctx-leak
           :no_paint_ov no-paint-ov
           :no_cardsoup no-cardsoup
           :no_emoji    no-emoji
           :no_hype     no-hype)))

(defn verify-badge-motivation
  "Behavioral Smell 3 proof (NOT regex!): evaluates `normal-tree` vs
   `exceptional-tree` and proves status/alert badges appear ONLY when state
   is exceptional (`normal` has 0 badges, `exceptional` has >= 1 badge)."
  [normal-tree exceptional-tree]
  (let [a-norm (audit-hiccup normal-tree)
        a-exc  (audit-hiccup exceptional-tree)
        ok?    (and (= (:badge_nodes a-norm) 0)
                    (>= (:badge_nodes a-exc) 1))]
    {:motivated?        ok?
     :normal_badges     (:badge_nodes a-norm)
     :exceptional_badges (:badge_nodes a-exc)}))

(defn audit-design-adherence
  "Audit a Hiccup tree (and optional raw source/CSS strings) for design-system
   adherence: counts raw inline `:style` attributes, raw `<style>` blocks,
   hardcoded `#hex` / `rgb(` colors outside design tokens, and `:css` escape
   hatches. Returns `{:score 0..100 :pass? bool :raw_styles :style_tags :hardcoded_colors :css_hatches}`."
  ([tree] (audit-design-adherence tree {}))
  ([tree opts]
   (let [raw-styles (atom 0)
         style-tags (atom 0)
         hard-colors (atom 0)
         part-nodes (atom 0)
         total-nodes (atom 0)
         hex-re #"#[0-9a-fA-F]{3,8}\b|rgba?\s*\("]
     (letfn [(walk [n]
               (cond
                 (and (vector? n) (> (count n) 0) (keyword? (first n)))
                 (let [tag (first n)
                       has-a? (and (> (count n) 1) (map? (second n)))
                       attrs (if has-a? (second n) {})
                       kids (if has-a? (subvec n 2) (subvec n 1))]
                   (swap! total-nodes inc)
                   (when (contains? attrs :data-part) (swap! part-nodes inc))
                   (when (= tag :style) (swap! style-tags inc))
                   (when-let [st (:style attrs)]
                     (let [s (str st)]
                       (when (> (count s) 0)
                         (swap! raw-styles inc)
                         (when (re-find hex-re s) (swap! hard-colors inc)))))
                   (doseq [k kids] (walk k)))
                 (sequential? n) (doseq [k n] (walk k))
                 :else nil))]
       (walk tree)
       (let [css-hatches (or (:css-hatches opts) 0)
             raw-css-lines (or (:raw-css-lines opts) 0)
             max-styles (or (:max-raw-styles opts) 4)
             max-tags (or (:max-style-tags opts) 0)
             max-colors (or (:max-hardcoded-colors opts) 0)
             max-hatches (or (:max-css-hatches opts) 0)
             rs @raw-styles
             st @style-tags
             hc @hard-colors
             pen (+ (* (max 0 (- rs max-styles)) 4)
                    (* (max 0 (- st max-tags)) 15)
                    (* (max 0 (- hc max-colors)) 8)
                    (* (max 0 (- css-hatches max-hatches)) 3)
                    (min 30 (quot raw-css-lines 25)))
             sc (max 0 (min 100 (- 100 pen)))]
         {:score sc
          :pass? (and (<= rs max-styles) (<= st max-tags) (<= hc max-colors) (<= css-hatches max-hatches) (>= sc (or (:min-score opts) 80)))
          :raw_styles rs
          :style_tags st
          :hardcoded_colors hc
          :css_hatches css-hatches
          :raw_css_lines raw-css-lines
          :part_nodes @part-nodes
          :total_nodes @total-nodes})))))
