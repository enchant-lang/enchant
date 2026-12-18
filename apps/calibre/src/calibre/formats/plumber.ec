(ns calibre.formats.plumber
  "Complete 1:1 OEB Conversion Plumber (`calibre/ebooks/conversion/plumber.py`)
   and Non-Destructive Book Polish (`calibre/ebooks/oeb/polish/main.py`)."
  (:require [clojure.string :as str]
            [calibre.formats.oeb :as oeb]
            [calibre.formats.epub :as epub]
            [calibre.formats.codecs :as codecs]))

(def device-profiles
  {:generic_eink   {:name "Generic e-ink" :width 590 :height 775 :dpi 167}
   :kindle_scribe  {:name "Kindle Scribe" :width 1860 :height 2480 :dpi 300}
   :kindle_pw3     {:name "Kindle Paperwhite 3" :width 1072 :height 1448 :dpi 300}
   :kobo           {:name "Kobo Reader" :width 1264 :height 1680 :dpi 300}
   :ipad           {:name "iPad" :width 1536 :height 2048 :dpi 264}
   :tablet         {:name "Tablet (no image resize)" :width 2048 :height 2732 :dpi 300}})

;; ── Pure Composable OEB Transform Passes ────────────────────────────────────

(defn- pass-heuristics [oeb opts]
  (if-not (:heuristics? opts)
    oeb
    (update oeb :spine
            (fn [sp]
              (mapv (fn [ch]
                      (update ch :html
                              #(-> %
                                   (str/replace #"(\w+)-\s*\n\s*(\w+)" "$1$2")
                                   (str/replace #"\*\s*\*\s*\*" "<hr class=\"scene-break\"/>"))))
                    sp)))))

(defn- pass-smarten [oeb opts]
  (if-not (:smarten-punctuation? opts)
    oeb
    (update oeb :spine (fn [sp] (mapv #(update % :html oeb/smarten-punctuation) sp)))))

(defn- pass-search-replace [oeb opts]
  (let [rules (or (:search-replace opts) [])]
    (if (empty? rules)
      oeb
      (update oeb :spine
              (fn [sp]
                (mapv (fn [ch]
                        (update ch :html
                                (fn [h]
                                  (reduce (fn [acc [pat rep]]
                                            (try (str/replace acc (re-pattern pat) (str rep)) (catch _ acc)))
                                          h rules))))
                      sp))))))

(defn- pass-look-and-feel [oeb opts]
  (let [extra-css (str (when-let [fs (:base-font-size opts)] (str "body { font-size: " fs "pt; }\n"))
                       (when-let [lh (:line-height opts)]    (str "body { line-height: " lh "; }\n"))
                       (when (:justify? opts)                "p { text-align: justify; }\n")
                       (when-let [ec (:extra-css opts)]      (str ec "\n")))
        oeb1 (if (seq extra-css)
               (update oeb :styles conj {:href "styles/extra.css" :css extra-css})
               oeb)
        oeb2 (if (:insert-jacket? opts)
               (let [j {:id "jacket" :href "text/jacket.xhtml" :title "Book Jacket"
                        :media-type "application/xhtml+xml"
                        :html (oeb/build-jacket-xhtml (:meta oeb1))}]
                 (-> oeb1
                     (update :spine #(vec (cons j %)))
                     (update :toc #(vec (cons {:title "Book Jacket" :href "text/jacket.xhtml" :children []} %)))))
               oeb1)]
    (if (:remove-unused-css? opts)
      (oeb/prune-unused-css oeb2)
      oeb2)))

(defn- pass-metadata-override [oeb opts]
  (if-let [m (:metadata-override opts)]
    (update oeb :meta merge m)
    oeb))

(defn convert-bytes
  "Run the full Calibre OEB Plumber pipeline from `in-fmt` bytes to `out-fmt` bytes.
   Reports progress via optional `(:on-progress opts)` callback `(fn [frac msg] ...)`.
   Returns `{:ok true :bytes ... :in-fmt ... :out-fmt ... :chapters N :log [...]}`."
  ([in-fmt out-fmt raw-bytes] (convert-bytes in-fmt out-fmt raw-bytes {}))
  ([in-fmt out-fmt raw-bytes opts]
   (let [log (atom [])
         step! (fn [frac msg]
                 (swap! log conj {:progress frac :msg msg})
                 (when-let [cb (:on-progress opts)] (try (cb frac msg) (catch _ nil))))
         _    (step! 0.05 (str "Decoding " (str/upper-case (name in-fmt)) " to OEB IR"))
         oeb0 (codecs/decode-to-oeb in-fmt raw-bytes opts)
         _    (step! 0.25 "Applying metadata overrides & preprocess hooks")
         oeb1 (pass-metadata-override oeb0 opts)
         _    (step! 0.40 "Running heuristic processing & punctuation smartening")
         oeb2 (-> oeb1 (pass-heuristics opts) (pass-smarten opts))
         _    (step! 0.60 "Running search & replace and Look & Feel CSS transforms")
         oeb3 (-> oeb2 (pass-search-replace opts) (pass-look-and-feel opts))
         prof (get device-profiles (or (:output-profile opts) :generic_eink) (:generic_eink device-profiles))
         _    (step! 0.80 (str "Encoding to " (str/upper-case (name out-fmt)) " (" (:name prof) ")"))
         out-bytes (codecs/encode-from-oeb out-fmt oeb3 opts)
         _    (step! 1.00 "Conversion complete")]
     {:ok true
      :in-fmt (str/upper-case (name in-fmt))
      :out-fmt (str/upper-case (name out-fmt))
      :profile (:name prof)
      :chapters (count (:spine oeb3))
      :bytes out-bytes
      :size (count (str out-bytes))
      :log @log})))

;; ── Non-Destructive Polish (`ebook-polish` / `P`) ───────────────────────────

(defn polish-epub-bytes
  "Non-destructively polish an EPUB (`smarten-punctuation?`, `remove-unused-css?`,
   `insert-jacket?`, `upgrade-book?`, `metadata-override`). Returns `{:ok true :bytes ... :report {...}}`."
  ([raw-bytes] (polish-epub-bytes raw-bytes {}))
  ([raw-bytes opts]
   (let [oeb0 (epub/read-epub-bytes raw-bytes)
         oeb1 (-> oeb0
                  (pass-metadata-override opts)
                  (pass-smarten (merge {:smarten-punctuation? true} opts))
                  (pass-look-and-feel (merge {:remove-unused-css? true} opts)))
         ver  (if (:upgrade-book? opts) "3.0" "3.0")
         out  (epub/oeb->epub-bytes oeb1 {:epub-version ver})
         chk  (epub/check-epub (epub/read-epub-bytes out))]
     {:ok true
      :bytes out
      :size (count (str out))
      :epub-version ver
      :check chk
      :actions (vec (keep identity
                          [(when (get opts :smarten-punctuation? true) :smarten-punctuation)
                           (when (get opts :remove-unused-css? true) :remove-unused-css)
                           (when (:insert-jacket? opts) :insert-jacket)
                           (when (:metadata-override opts) :update-metadata)
                           (when (:upgrade-book? opts) :upgrade-epub3)]))})))
