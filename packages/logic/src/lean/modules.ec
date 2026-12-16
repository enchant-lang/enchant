(ns logic.lean.modules)

;; Lean's editor index identifies source declarations and direct imports.
;; It omits generated kernel declarations. Use it only to schedule exports.
(defn- validate! [ok reason name]
  (when-not ok (throw (ex-info "Invalid Lean module index" {:reason reason :module name}))))

(defn- segments [name]
  (validate! (and (string? name) (seq name) (not (String/contains? name "/"))
                  (not (String/contains? name "\\"))) :module-name name)
  (let [parts (String/split name ".")]
    (validate! (and (every? seq parts) (= name (string/join "." parts))) :module-name name)
    parts))

(defn reader [dir]
  (fn [name]
    (let [file (str dir "/" (string/join "/" (segments name)) ".ilean")]
      (ec.data.json/decode (File/read! file)))))

(defn schedule
  "Emit one source index per module in import order under root's prefix.
   Report direct imports outside that prefix as explicit boundaries."
  [root read-index emit!]
  (let [prefix (first (segments root))
        done (atom #{}) visiting (atom #{}) boundary (atom #{}) total (atom 0)
        owners (atom {}) overlaps (atom {})]
    (letfn [(visit [name]
              (cond
                (contains? @done name) nil
                (not= prefix (first (segments name))) (swap! boundary conj name)
                :else
                (do
                  (validate! (not (contains? @visiting name)) :cycle name)
                  (swap! visiting conj name)
                  (let [index (read-index name)
                        imports (get index "directImports")
                        decls (get index "decls")]
                    (validate! (and (= name (get index "module")) (= 5 (get index "version"))
                                    (vector? imports) (map? decls)
                                    (every? #(and (string? %) (seq %)) (keys decls))) :index name)
                    (doseq [edge imports]
                      (validate! (and (vector? edge) (= 4 (count edge))
                                      (every? #(or (true? %) (false? %)) (rest edge))) :import name)
                      (visit (first edge)))
                    ;; A printed name can occur in more than one index.
                    ;; Preserve all claimants until kernel names and contents
                    ;; have been resolved by the actual export.
                    (doseq [root-name (keys decls)]
                      (if-let [first-owner (get @owners root-name)]
                        (swap! overlaps assoc root-name
                               (conj (get @overlaps root-name [first-owner]) name))
                        (swap! owners assoc root-name name)))
                    (emit! {:module name :imports imports :roots (vec (sort (keys decls)))})
                    (swap! total + (count decls))
                    (swap! visiting disj name)
                    (swap! done conj name)))))]
      (visit root)
      {:status :scheduled :modules (count @done) :source-declarations @total
       :distinct-source-names (count @owners) :overlaps @overlaps
       :external-imports (vec (sort @boundary)) :compiler-proof-authority false})))

;; An editor root is a printed name. Preserve quoted components and
;; distinguish numeric indices from strings, even in private names.
(defn kernel-name [root]
  (validate! (and (string? root) (seq root) (not (String/contains? root "\n"))
                  (not (String/contains? root "\r"))) :root root)
  (let [parts (re-seq #"«[^«»]+»|[^.«»]+" root)]
    (validate! (= root (string/join "." parts)) :root root)
    (mapv (fn [part]
            (cond
              (= "«" (subs part 0 1)) (subs part 1 (dec (count part)))
              (re-matches #"[0-9]+" part)
              (let [n (parse-long part)]
                (validate! (and (int? n) (= part (str n))) :number root)
                n)
              :else part))
          parts)))

(defn export-argument
  "Render a printed root or segmented name for leanexport's name literal reader. Quote each
   string component independently, including generated _@ segments."
  [root]
  (string/join "." (map #(if (int? %) (str %) (str "«" % "»")) (if (vector? root) root (kernel-name root)))))
