(ns logic.lean.census (:require [logic.lean :as lean] [logic.lean.modules :as modules]))

;; Read the private module table independently of the editor index.
;; This is input accounting. Imported names alone cannot certify bodies.
(defn- require! [ok reason item]
  (when-not ok (throw (ex-info "Invalid compiled inventory" {:reason reason :item item}))))

(defn- name? [xs]
  (and (vector? xs) (seq xs)
       (every? #(or (and (string? %) (seq %)) (and (int? %) (<= 0 %))) xs)))

(defn- entries [module data]
  (let [rows (get data "entries") extra (get data "extra")]
    (require! (and (string? module) (seq module) (= module (get data "module"))
                   (vector? rows) (vector? extra) (every? name? extra)) :compiled-module module)
    (doseq [row rows]
      (require! (and (vector? row) (= 4 (count row))) :compiled-row row)
      (let [[name kind unsafe partial] row]
        (require! (and (name? name)
                       (contains? #{"types" "ctors" "recs" "axiom" "quot" "opaque" "def" "thm"} kind)
                       (or (true? unsafe) (false? unsafe)) (or (true? partial) (false? partial))
                       (or (not partial) (= "def" kind))) :compiled-row row)))
    (require! (= (count rows) (count (set (map first rows)))) :compiled-duplicate module)
    rows))

(defn arguments
  "Render every safe, total entry as a separate leanexport argument.
   Preserve the module table order. An unrenderable name stops the batch."
  [module data]
  (vec (keep (fn [[name _ unsafe partial]]
               (when-not (or unsafe partial)
                 (let [text (modules/export-argument name)]
                   (require! (= name (modules/kernel-name text)) :compiled-name name)
                   text)))
             (entries module data))))

(defn compare-export
  "Classify each compiled entry against the export's complete name and
   kind inventory. Keep code generator extras separate from declarations."
  [module data manifest]
  (let [rows (entries module data) wire (into {} manifest)]
    (require! (= (count wire) (count manifest)) :duplicate-export module)
    (reduce
      (fn [s [name kind unsafe partial]]
        (let [actual (get wire name)]
          (cond
            (or unsafe partial)
            (update s :excluded conj {:name name :kind kind :unsafe unsafe :partial partial :export-kind actual})
            (nil? actual) (update s :missing conj name)
            (not= kind actual) (update s :mismatched conj {:name name :expected kind :actual actual})
            :else (update s :matched inc))))
      {:total (count rows) :matched 0 :excluded [] :missing [] :mismatched []
       :codegen-names (count (get data "extra")) :compiler-proof-authority false}
      rows)))

(defn tally
  "Count entries in one compiled table. A partial or unsafe declaration
   contributes once to exclusions, even when both flags are present."
  [module data]
  (let [rows (entries module data)]
    (reduce
      (fn [s [_ kind unsafe partial]]
        (let [s (update-in s [:kinds kind] (fnil inc 0))]
          (if (or partial unsafe)
            (-> s (update :excluded inc)
                (update :partial + (if partial 1 0))
                (update :unsafe + (if unsafe 1 0)))
            (update s :candidates inc))))
      {:entries (count rows) :kinds {} :partial 0 :unsafe 0 :excluded 0 :candidates 0
       :codegen-names (count (get data "extra"))}
      rows)))

(defn overlaps
  "List every claimant for a segmented name that occurs in multiple
   compiled tables. Even equal kinds can have different proof bodies."
  [listing]
  (let [seen (atom #{}) owners (atom {}) repeated (atom {})
        collect (fn [n row]
                  (let [module (get row "module") rows (entries module row)]
                    (require! (not (contains? @seen module)) :compiled-duplicate-module module)
                    (swap! seen conj module)
                    (doseq [[name kind unsafe partial] rows]
                      (let [claim [module kind unsafe partial]]
                        (if-let [owner (get @owners name)]
                          (swap! repeated assoc name (conj (get @repeated name [owner]) claim))
                          (swap! owners assoc name claim))))
                    (+ n (count rows))))
        n (lean/fold-records listing collect 0)]
    (require! (seq @seen) :compiled-empty listing)
    {:modules (count @seen) :entries n :distinct-names (count @owners)
     :shared-names (count @repeated)
     :claims (mapv (fn [[name claims]] {:name name :claims claims})
                   (sort-by (fn [[name _]] (ec.data.json/encode name)) @repeated))
     :compiler-proof-authority false}))
