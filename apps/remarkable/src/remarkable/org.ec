(ns remarkable.org
  "Executable `.ec.org` Notebook Engine using `dev.source.org` span-preserving edits."
  (:require [clojure.string :as str]
            [dev.source.org :as src-org]
            [remarkable.eink :as eink]))

(defonce *ink-store* (atom nil))
(defonce *active-doc* (atom nil))

(defn apply-changes [src changes]
  (reduce (fn [s [from to text]]
            (str (subs s 0 from) text (subs s to)))
          src
          (reverse (sort-by first changes))))

(defn- extract-keyword [src key-name]
  (let [pat (re-pattern (str "(?im)^\\s*#\\+" key-name ":\\s*(.+)$"))]
    (when-let [m (re-find pat src)]
      (str/trim (second m)))))

(defn- parse-code-block [raw]
  (let [lines (str/split-lines raw)
        head (or (first lines) "")
        m (re-find #"(?i)^\s*#\+begin_(\w+)(?:\s+(.*))?$" head)
        btype (str/lower-case (or (second m) "src"))
        arg (str/trim (or (nth m 2 nil) ""))
        body-lines (if (> (count lines) 2)
                     (subvec (vec lines) 1 (dec (count lines)))
                     [])]
    {:btype btype :arg arg :body (str/join "\n" body-lines)}))

(defn- title-from-file [path]
  (let [fname (last (str/split (str path) #"/"))
        base (-> fname
                 (str/replace ".ec.org" "")
                 (str/replace ".org" "")
                 (str/replace ".ec" "")
                 (str/replace "-" " "))]
    (if (empty? base) fname (str (str/upper-case (subs base 0 1)) (subs base 1)))))

(defn parse-doc [path src]
  (if (src-org/org-path? path)
    (let [tree (src-org/read-tree src)
          nodes (:nodes tree)
          title (or (extract-keyword src "title") (title-from-file path))
          subtitle (or (extract-keyword src "subtitle") (extract-keyword src "date"))
          blocks
          (loop [idx 1 cur-anchor "top" out []]
            (if (>= idx (count nodes))
              out
              (let [n (nth nodes idx)
                    k (:kind n)]
                (cond
                  (= k :section)
                  (let [anc (str "section:" (or (:title n) "untitled"))]
                    (recur (inc idx) anc
                           (conj out {:kind :heading :id (:id n) :level (or (:level n) 1)
                                      :todo (:todo n) :title (or (:title n) "")
                                      :start (:start n) :end (:end n) :anchor anc})))

                  (= k :para)
                  (let [txt (str/trim (subs src (:start n) (:end n)))]
                    (recur (inc idx) cur-anchor
                           (if (str/blank? txt) out
                             (conj out {:kind :para :id (:id n) :text txt :anchor cur-anchor}))))

                  (= k :item)
                  (let [raw (str/trim (subs src (:start n) (:end n)))
                        cb (re-find #"^[-+*]\s+\[([ Xx-])\]\s*(.*)$" raw)]
                    (if cb
                      (recur (inc idx) cur-anchor
                             (conj out {:kind :check :id (:id n) :checked? (not= (second cb) " ")
                                        :text (nth cb 2) :start (:start n) :end (:end n) :anchor cur-anchor}))
                      (let [txt (str/replace raw #"^([-+*]|\d+[.)])\s+" "")]
                        (recur (inc idx) cur-anchor
                               (conj out {:kind :bullet :id (:id n) :text txt
                                          :start (:start n) :end (:end n) :anchor cur-anchor})))))

                  (= k :block)
                  (let [raw (subs src (:start n) (:end n))
                        {:keys [btype arg body]} (parse-code-block raw)]
                    (cond
                      (and (= btype "src")
                           (let [lang (first (str/split (str/lower-case arg) #"\s+"))]
                             (or (= lang "enchant") (= lang "beam-lisp") (= lang "clojure") (= lang ""))))
                      (recur (inc idx) cur-anchor
                             (conj out {:kind :code :id (:id n) :lang (if (str/blank? arg) "enchant" arg)
                                        :code body :anchor cur-anchor}))

                      (= btype "paper")
                      (let [parts (str/split (str/trim arg) #"\s+")
                            style (if (= (first parts) "dots") :dots :lined)
                            label (if (> (count parts) 1) (str/join " " (rest parts)) "Notes")]
                        (recur (inc idx) cur-anchor
                               (conj out {:kind :canvas :id (:id n) :style style :label label
                                          :height 340 :anchor cur-anchor})))

                      :else
                      (recur (inc idx) cur-anchor
                             (conj out {:kind :quote :id (:id n) :text (str/trim body) :anchor cur-anchor}))))

                  :else
                  (recur (inc idx) cur-anchor out)))))]
      {:path path :org? true :title title :subtitle subtitle :src src :tree tree :blocks blocks
       :cell-count (count (filter #(= (:kind %) :code) blocks))
       :todo-count (count (filter #(or (:todo %) (= (:kind %) :check)) blocks))})
    {:path path :org? false :title (title-from-file path) :subtitle "Enchant script"
     :src src :tree nil
     :blocks [{:kind :code :id 1 :lang "enchant" :code (str/trim src) :anchor "script"}]
     :cell-count 1 :todo-count 0}))

(defn format-eval-result [v]
  (cond
    (nil? v) ["nil"]
    (string? v) (vec (str/split-lines v))
    (and (vector? v) (every? string? v)) v
    (map? v) (vec (map (fn [[k val]] (str (pr-str k) "  " (pr-str val))) v))
    (sequential? v) (mapv pr-str (take 14 v))
    :else [(pr-str v)]))

(defn eval-cell! [code]
  (let [t0 (ec.core.time/monotonic)]
    (try
      (let [forms (ec.edn/read-string-all code)
            val (reduce (fn [_ form] (eval form)) nil forms)
            dt (- (ec.core.time/monotonic) t0)]
        {:ok? true :lines (format-eval-result val) :ms dt})
      (catch e
        {:ok? false :lines [(str "Error: " e)] :ms (- (ec.core.time/monotonic) t0)}))))

(defn toggle-todo-in-src [doc block]
  (when (and (:org? doc) (:tree doc))
    (let [res (src-org/cycle-todo (:tree doc) [(:start block) (:start block)])]
      (when-let [ch (:change res)]
        (apply-changes (:src doc) ch)))))

(defn toggle-check-in-src [doc block]
  (when (and (:org? doc) (:tree doc))
    (let [res (src-org/toggle-checkbox (:tree doc) [(:start block) (:start block)])]
      (when-let [ch (:change res)]
        (apply-changes (:src doc) ch)))))

(defn measure-block [block inner-w results]
  (let [k (:kind block)]
    (cond
      (= k :heading)
      (let [lvl (:level block)
            px (cond (= lvl 1) 40 (= lvl 2) 32 :else 26)
            lh (+ (eink/line-height :serif-bold px) 8)
            pad-top (if (= lvl 1) 24 16)]
        (assoc block :px px :lh lh :pad-top pad-top :height (+ pad-top lh 10)))

      (= k :para)
      (let [px 27
            lh (+ (eink/line-height :serif px) 10)
            lines (eink/wrap-words (:text block) :serif px inner-w)]
        (assoc block :px px :lh lh :lines lines :height (+ (* (count lines) lh) 14)))

      (or (= k :check) (= k :bullet))
      (let [px 27
            lh (+ (eink/line-height :serif px) 10)
            indent 48
            lines (eink/wrap-words (:text block) :serif px (- inner-w indent))]
        (assoc block :px px :lh lh :indent indent :lines lines
               :height (+ (max 42 (* (count lines) lh)) 10)))

      (= k :quote)
      (let [px 25
            lh (+ (eink/line-height :serif-italic px) 10)
            lines (eink/wrap-words (:text block) :serif-italic px (- inner-w 44))]
        (assoc block :px px :lh lh :lines lines :height (+ (* (count lines) lh) 22)))

      (= k :code)
      (let [cpx 21
            clh (+ (eink/line-height :mono cpx) 7)
            code-lines (vec (take 14 (str/split-lines (or (:code block) ""))))
            res (get results (:id block))
            res-lines (when res (vec (take 10 (mapcat #(eink/wrap-words % :mono 20 (- inner-w 44)) (:lines res)))))
            head-h 44
            code-h (+ (* (max 1 (count code-lines)) clh) 20)
            res-h (if (seq res-lines) (+ (* (count res-lines) (+ (eink/line-height :mono 20) 6)) 28) 0)]
        (assoc block :cpx cpx :clh clh :code-lines code-lines
               :result res :res-lines res-lines
               :head-h head-h :code-h code-h :res-h res-h
               :height (+ head-h code-h res-h 20)))

      (= k :canvas)
      (assoc block :height (+ (or (:height block) 340) 20))

      :else
      (assoc block :height 40))))

(defonce *paginate-cache* (atom {}))

(defn paginate [doc inner-w avail-h results]
  (let [k [(:path doc) (:src doc) inner-w avail-h results]]
    (if-let [hit (get @*paginate-cache* k)]
      hit
      (let [measured (mapv #(measure-block % inner-w results) (:blocks doc))
            pages (if (empty? measured)
                    [[]]
                    (loop [bs measured cur [] y 0 pages []]
                      (if (empty? bs)
                        (if (seq cur) (conj pages cur) pages)
                        (let [b (first bs)
                              bh (:height b)]
                          (if (and (seq cur) (> (+ y bh) avail-h))
                            (recur bs [] 0 (conj pages cur))
                            (recur (rest bs) (conj cur (assoc b :rel-y y)) (+ y bh) pages))))))]
        (swap! *paginate-cache* (fn [m] (assoc (if (> (count m) 16) {} m) k pages)))
        pages))))
