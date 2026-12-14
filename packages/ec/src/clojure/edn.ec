;; Pure-Enchant `clojure.edn` implementation.
;; Safe, non-evaluating EDN reader & writer supporting `:readers`, `:default`, `:eof`.

(ns clojure.edn
  (:refer-clojure :exclude [read read-string]))

(defn- resolve-tagged [val readers default-fn]
  (cond
    (tagged-literal? val)
    (let [tag (:tag val)
          form (resolve-tagged (:form val) readers default-fn)
          rf (or (get readers tag)
                 (get default-data-readers tag))]
      (cond
        rf (rf form)
        default-fn (default-fn tag form)
        :else (throw (ex-info (str "No reader function for tag " tag) {:tag tag :form form}))))

    (vector? val)
    (let [m (meta val)
          res (mapv #(resolve-tagged % readers default-fn) val)]
      (if m (with-meta res m) res))

    (list? val)
    (let [m (meta val)
          res (apply list (map #(resolve-tagged % readers default-fn) val))]
      (if m (with-meta res m) res))

    (set? val)
    (let [m (meta val)
          res (into (empty val) (map #(resolve-tagged % readers default-fn) val))]
      (if m (with-meta res m) res))

    (map? val)
    (let [m (meta val)
          res (reduce (fn [acc [k v]]
                        (assoc acc
                               (resolve-tagged k readers default-fn)
                               (resolve-tagged v readers default-fn)))
                      (empty val)
                      val)]
      (if m (with-meta res m) res))

    :else val))

(defn read-string
  "Reads one object from the string s. Returns nil when s is nil or empty.
   Optional opts map supports:
     :eof     - value to return on empty input (default nil)
     :readers - map of tag symbols to data-reader functions
     :default - function of [tag form] called when no reader matches tag"
  ([s]
   (read-string {} s))
  ([opts s]
   (let [eof (get opts :eof nil)
         readers (get opts :readers)
         default-fn (get opts :default)]
     (if (or (nil? s) (= "" (ec.str/trim (str s))))
       eof
       (let [prev-readers *data-readers*
             prev-default *default-data-reader-fn*]
         (try
           (when (map? readers)
             (set! ec.core/*data-readers* (merge prev-readers readers)))
           (when default-fn
             (set! ec.core/*default-data-reader-fn* default-fn))
           (let [raw (ec.edn/read-string (str s))]
             (if (or (map? readers) default-fn)
               (resolve-tagged raw (or readers {}) default-fn)
               raw))
           (finally
             (set! ec.core/*data-readers* prev-readers)
             (set! ec.core/*default-data-reader-fn* prev-default))))))))

(defn read
  "Reads the next object from a string or reader stream."
  ([stream] (read {} stream))
  ([opts stream]
   (read-string opts (if (string? stream) stream (str stream)))))

(defn- quote-string [s]
  (str "\""
       (-> s
           (ec.str/replace "\\" "\\\\")
           (ec.str/replace "\"" "\\\"")
           (ec.str/replace "\n" "\\n")
           (ec.str/replace "\r" "\\r")
           (ec.str/replace "\t" "\\t"))
       "\""))

(defn- write-val [v depth]
  (when (> depth 256)
    (throw (ex-info "EDN data exceeds maximum nesting depth (256)" {:depth depth})))
  (let [sub (fn [x] (write-val x (inc depth)))
        join-sp (fn [xs]
                  (loop [s (seq xs) out []]
                    (if s
                      (recur (next s) (if (empty? out) (conj out (first s)) (conj (conj out " ") (first s))))
                      (apply str out))))]
    (cond
      (nil? v) "nil"
      (true? v) "true"
      (false? v) "false"
      (string? v) (quote-string v)
      (or (number? v) (keyword? v) (symbol? v)) (pr-str v)
      (inst? v) (pr-str v)
      (uuid? v) (pr-str v)
      (tagged-literal? v) (str "#" (:tag v) " " (sub (:form v)))
      (vector? v) (str "[" (join-sp (mapv sub v)) "]")
      (list? v) (str "(" (join-sp (mapv sub v)) ")")
      (set? v) (str "#{" (join-sp (sort (mapv sub v))) "}")
      (map? v) (str "{" (loop [s (seq (sort (mapv (fn [[k val]] (str (sub k) " " (sub val))) v))) out []]
                          (if s
                            (recur (next s) (if (empty? out) (conj out (first s)) (conj (conj out ", ") (first s))))
                            (apply str out)))
                    "}")
      :else (throw (ex-info "EDN write-string does not support non-data values" {:value v})))))

(defn write-string
  "Serialize finite EDN data deterministically without truncation."
  [value]
  (write-val value 0))
