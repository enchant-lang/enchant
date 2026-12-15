(ns dev.smell
  "Architecture policy and reports for ec smell. Inputs are static facts from the source reader.")

(def rules
  "Stable diagnostic codes, severity, title and the next useful action."
  {"namespace-path" ["error" "Namespace and file disagree" "Move the file or correct its full ns declaration."]
   "duplicate-provider" ["error" "Two files provide one namespace" "Keep one provider on the load path."]
   "cycle" ["error" "Circular dependency" "Extract the shared operation or reverse one dependency."]
   "undeclared-dependency" ["error" "Missing package dependency" "Preview ec smell --fix or declare the dependency in env.ec."]
   "package-app" ["error" "A package imports an application" "Move the reusable operation into a package."]
   "private-import" ["error" "Import crosses an internal boundary" "Use the owner's public API or expose a narrow operation."]
   "review-boundary" ["error" "Review ownership crossed" "Keep proposals local to their menu. Give the host sole ownership of decisions and effects."]
   "review-surface" ["error" "Extra public review operation" "Keep propose! in gen.harness.review and run!, view, preview and answer! in dev.review. Put helpers under internal."]
   "api-break" ["error" "Public API changed without a migration" "Restore the contract or add a working Smell migration and a downstream test."]
   "cli-drift" ["error" "CLI documentation is out of sync" "Rebuild ec and run ./bin/ec man -o docs/man/man1/ec.1."]
   "markdown" ["error" "New Markdown document" "Write the document as .ec.org and use Enchant source cells."]
   "source" ["error" "Cannot inspect source" "Correct the reader error so the package can be checked."]
   "similar" ["warning" "Similar implementations" "Compare captured variables and required namespaces before sharing the implementation."]
   "wide-api" ["warning" "Large public namespace" "Review callers with ec ask modules and group related operations behind a smaller entry point."]
   "deep-name" ["warning" "Deeply nested namespace" "Check whether each name segment helps callers find this operation."]
   "native" ["review" "New native code needs a rationale" "Explain the host constraint in a Native rationale comment or implement it in Enchant."]
   "compatibility" ["review" "Compatibility namespace with no local callers" "Check downstream programs and SDK compatibility before changing this API."]
   "unused" ["review" "No incoming static imports" "Search external callers, native bindings and dynamic loads before removal."]})

(defn- finding [[code file line evidence]]
  (let [[level title fix] (get rules code)]
    (assert level (str "Unknown architecture rule " code))
    {:rule code :severity level :file file :line line :title title :evidence evidence :fix fix}))

(defn- style [color code text]
  (if color (str "\u001b" "[" code "m" text "\u001b" "[0m") text))

(defn- card [color f]
  (let [level (:severity f)
        badge (get {"error" ["1;31" "× ERROR"] "warning" ["1;33" "! WARN"] "review" ["1;36" "? REVIEW"]} level)]
    (str (style color (first badge) (second badge)) "  " (:title f) "  [" (:rule f) "]\n"
         "  " (style color "1" (:file f)) ":" (:line f) "\n"
         "  " (:evidence f) "\n"
         "  → " (:fix f))))

(defn- count-label [n word]
  (str n " " word (if (= n 1) "" "s")))

(defn- review-rules [[file line ns exports public? _ _ _ refs]]
  (let [client (= ns "gen.harness.review")
        host (= ns "dev.review")
        child (or (starts-with? ns "gen.harness.review.") (starts-with? ns "dev.review."))
        allowed (cond client #{"propose!"} host #{"run!" "view" "preview" "answer!"}
                      (and child public?) #{})
        extra (when allowed (remove #(contains? allowed %) exports))
        forbidden (cond
                    (or client (starts-with? ns "gen.harness.review.")) (remove #{"clojure.string" "ec.str"} refs)
                    (or host (starts-with? ns "dev.review."))
                    (filter #(or (= "gen" %) (starts-with? % "gen.")) refs)
                    (or (= ns "gen.harness") (starts-with? ns "gen.harness."))
                    (filter #(or (= "dev.review" %) (starts-with? % "dev.review.")) refs))]
    (filterv some?
      [(when (seq extra) ["review-surface" file line (str ns " exports " (ec.str/join ", " extra))])
       (when (seq forbidden) ["review-boundary" file line (str ns " → " (ec.str/join ", " forbidden))])])))

(defn- advice [[file line name exports public? referenced? application?]]
  (let [parts (split name ".")]
    (filterv some?
      [(when (and public? (> (count exports) 40))
         ["wide-api" file line (str name " exports " (count exports) " names")])
       (when (> (count parts) 5)
         ["deep-name" file line name])
       (when (and (not referenced?) (not application?) (> (count parts) 1)
                  (not (= "main" (last parts))))
         [(if (or (= "clojure" (first parts)) (some #(= % "compat") parts))
            "compatibility" "unused")
          file line (str name " has no static callers in the scanned roots.")])])))

(defn report
  "Render all findings in JSON and a compact preview in a terminal."
  [rows modules files base json? color]
  (let [items (mapv finding (concat rows (mapcat review-rules modules)
                                    (mapcat advice (filter #(nth % 7) modules))))
        group (fn [level] (filterv (fn [f] (= (:severity f) level)) items))
        errors (group "error") warnings (group "warning") reviews (group "review")
        ordered (vec (concat errors warnings reviews))
        ok (empty? errors)
        shown (take 12 (concat errors (take 8 warnings) (take 4 reviews)
                               (drop 8 warnings) (drop 4 reviews)))
        more (- (count ordered) (count shown))
        counts {:errors (count errors) :warnings (count warnings) :reviews (count reviews)}]
    {:ok ok
     :can-add-deps (not-any? #(contains? #{"cycle" "duplicate-provider" "source" "namespace-path"
                                          "package-app" "private-import" "review-boundary"} (:rule %)) errors)
     :text
     (if json?
       (ec.data.json/encode {:schema 1 :ok ok :base base :files files :counts counts :findings ordered})
       (str (style color "1" "EC SMELL") "  ·  " (count-label files "source") "  ·  " base "\n\n"
            (when (seq shown) (str (ec.str/join "\n\n" (mapv (fn [f] (card color f)) shown)) "\n\n"))
            (when (> more 0) (str "  + " more " more findings. Run ec smell --json for the full report.\n\n"))
            (style color (if ok "1;32" "1;31") (if ok "✓ PASS" "× BLOCKED"))
            "  " (count-label (count errors) "error") "  ·  " (count-label (count warnings) "warning")
            "  ·  " (count-label (count reviews) "review")))}))
