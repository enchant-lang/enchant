(ns ui.style.font
  "Pure-Enchant typography policy: dynamic font-face registry, CSS family-stack
   matching, weight/italic classification, `text-transform`, `letter-spacing`,
   and underline/strikethrough decoration geometry."
  (:require [clojure.string :as str]))

(defonce ^:private face-registry (atom {}))

(defn register-face!
  "Register a named font face (`:family`, `:weight`, `:italic?`, `:path` or `:bytes`).
   Loads into the native FreeType / TTF engine when available and returns a face handle."
  [spec]
  (let [family  (str/lower-case (str (or (:family spec) "sans")))
        weight  (int (or (:weight spec) 400))
        italic? (boolean (:italic? spec))
        key     [family weight italic?]
        face-id (try
                  (cond
                    (:bytes spec) (ec.font/load-face-bytes! (:bytes spec) (int (or (:index spec) 0)))
                    (:path spec)  (ec.font/load-face! (:path spec) (int (or (:index spec) 0)))
                    :else nil)
                  (catch _ nil))
        entry   (assoc spec :family family :weight weight :italic? italic? :face-id face-id)]
    (swap! face-registry assoc key entry)
    entry))

(defn registered-faces
  "Return all dynamically registered font faces."
  []
  @face-registry)

(defn clear-faces!
  "Clear the pure-Enchant dynamic font registry (useful for tests)."
  []
  (reset! face-registry {})
  true)

(defn parse-weight-style
  "Parse a Loom weight descriptor (`400`, `700`, `\"italic 400\"`, `:bold`) into
   `{:weight int :bold? bool :italic? bool}`."
  [w]
  (let [s (str (or w "400"))
        italic? (str/includes? (str/lower-case s) "italic")
        nums (re-seq #"[0-9]+" s)
        weight (cond
                 (number? w) (int w)
                 (= w :bold) 700
                 (= w :semibold) 600
                 (= w :medium) 500
                 (= w :light) 300
                 (seq nums) (parse-long (last nums))
                 :else 400)]
    {:weight weight :bold? (>= weight 600) :italic? italic?}))

(defn classify-family
  "Map a CSS font-family stack string or role keyword (`:display`, `:body`, `:ui`,
   `:data`) to a canonical generic family (`\"serif\"`, \"mono\", \"rounded\", \"sans\")."
  [stack]
  (let [s (str/lower-case (str (or stack "sans")))]
    (cond
      (or (str/includes? s "mono") (str/includes? s "consolas") (str/includes? s "menlo")) "mono"
      (or (str/includes? s "serif") (str/includes? s "garamond") (str/includes? s "palatino")
          (str/includes? s "georgia") (str/includes? s "iowan")) "serif"
      (or (str/includes? s "rounded") (str/includes? s "quicksand") (str/includes? s "nunito")) "rounded"
      :else "sans")))

(defn resolve-face
  "Resolve `{:family :weight :italic?}` against registered faces first, then fall back
   to the canonical native face key (`sans`, `sans-bold`, `mono`, `mono-bold`,
   `serif`, `serif-bold`, `serif-italic`)."
  [{:keys [family weight italic?]}]
  (let [fam (str/lower-case (str (or family "sans")))
        w   (int (or weight 400))
        it? (boolean italic?)
        reg @face-registry
        exact (get reg [fam w it?])
        by-fam (when-not exact
                 (->> (vals reg)
                      (filter #(= fam (:family %)))
                      (sort-by (fn [e] [(if (= it? (:italic? e)) 0 1) (abs (- w (:weight e)))]))
                      first))]
    (if-let [hit (or exact by-fam)]
      {:face-id (:face-id hit) :kind (or (:kind hit) fam) :family fam :weight (:weight hit) :italic? (:italic? hit) :custom? true}
      (let [gen (classify-family fam)
            bold? (>= w 600)
            kind (cond
                   (= gen "mono") (if bold? "mono-bold" "mono")
                   (= gen "serif") (cond it? "serif-italic" bold? "serif-bold" :else "serif")
                   :else (if bold? "sans-bold" "sans"))]
        {:face-id nil :kind kind :family gen :weight w :italic? it? :custom? false}))))

(defn transform-text
  "Apply portable `:text-transform` (`:uppercase`, `:lowercase`, `:capitalize`, `:none`) to `s`."
  [s mode]
  (let [src (str (or s ""))]
    (case mode
      :uppercase (str/upper-case src)
      "uppercase" (str/upper-case src)
      :lowercase (str/lower-case src)
      "lowercase" (str/lower-case src)
      :capitalize (str/join " " (map (fn [w]
                                       (if (empty? w) "" (str (str/upper-case (subs w 0 1)) (subs w 1))))
                                     (str/split src #" ")))
      "capitalize" (transform-text src :capitalize)
      src)))

(defn parse-tracking-px
  "Convert CSS/numeric letter-spacing (`\"0.12em\"`, `\"-0.02em\"`, `1.5`, `\"2px\"`) to px."
  [tracking font-px]
  (cond
    (nil? tracking) 0.0
    (number? tracking) (double tracking)
    (string? tracking)
    (let [t (str/trim tracking)]
      (cond
        (or (= t "") (= t "0") (= t "normal")) 0.0
        (str/ends-with? t "em")
        (* (double (or font-px 14.0)) (double (ec.str/parse-float (subs t 0 (- (count t) 2)))))
        (str/ends-with? t "px")
        (double (ec.str/parse-float (subs t 0 (- (count t) 2))))
        :else (try (double (ec.str/parse-float t)) (catch _ 0.0))))
    :else 0.0))

(defn decoration-rects
  "Compute decoration bar rectangles `[x y w h]` for `:underline` / `:line-through`
   over a text run at `[x y w]` with pixel size `px` and optional `:offset` / `:thickness`."
  [decoration x y w px opts]
  (when (and decoration (not= decoration :none) (pos? w))
    (let [thick (max 1.0 (double (or (:thickness opts) (max 1.0 (/ (double px) 14.0)))))
          off   (double (or (:offset opts) (* 0.16 (double px))))]
      (case decoration
        :underline [[x (+ y (* 0.92 (double px)) off) w thick]]
        :line-through [[x (+ y (* 0.52 (double px))) w thick]]
        [:underline :line-through]
        [[x (+ y (* 0.92 (double px)) off) w thick]
         [x (+ y (* 0.52 (double px))) w thick]]
        nil))))
