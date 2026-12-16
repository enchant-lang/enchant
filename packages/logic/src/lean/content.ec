(ns logic.lean.content (:require [logic.lean :as lean]))

;; A catalog is a comparison of export inputs. It contains no judgments.
;; A group's identity covers all sibling declarations, computation rules
;; and referenced groups. Ignore local binder labels and elaboration hints
;; on binders, as the kernel uses de Bruijn indices. References inside
;; an inductive block stay local.
(defn- digest [v]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.json/encode v))))

;; Literal typing and conversion introduce constants absent from the
;; explicit syntax. Keep their local group identities in each literal key.
(def ^:private naturals [["Nat"] ["Nat" "zero"] ["Nat" "succ"]])
(def ^:private strings (into naturals [["String"] ["String" "ofList"] ["List" "nil"]
                                       ["List" "cons"] ["Char"] ["Char" "ofNat"]]))

(defn- expressions [g prior local encode memo stable]
  (let [ref (fn [name]
              (if (contains? local name) (do (when stable (reset! stable false)) [name :local])
                [name (or (get prior name)
                          (throw (ex-info "Missing earlier group" {:reason :dependency :name name})))]))]
    (lean/term-reader g
      (fn [_ node children _]
        (let [[op a b] node [x y z] children]
          (when (and stable (or (= op :nat) (= op :string))
                     (some #(not (contains? prior %)) (if (= op :nat) naturals strings)))
            (reset! stable false))
          (encode (case op
                    :nat [node (mapv #(get prior %) naturals)]
                    :string [node (mapv #(get prior %) strings)]
                    :const [:const (ref a) b]
                    :project [:project (ref a) b x]
                    :app [:app x y]
                    :pi [:pi x y]
                    :lambda [:lambda x y]
                    :let [:let x y z]
                    :metadata [:metadata x b]
                    node))))
      memo)))

(defn- declaration [path term item]
  (let [rule (fn [r] (-> r (update "ctor" path) (update "rhs" term)))]
    (cond-> (-> item (update "name" path) (update "levelParams" #(mapv path %))
                     (update "type" term))
      (contains? item "value") (update "value" term)
      (contains? item "induct") (update "induct" path)
      (contains? item "ctors") (update "ctors" #(mapv path %))
      (contains? item "all") (update "all" #(mapv path %))
      (contains? item "rules") (update "rules" #(mapv rule %)))))

(defn- normalize-group [prior g row encode memo stable]
  (let [[tag data] (first row)
        members (if (= tag "inductive")
                  (mapcat (fn [k] (map #(vector k %) (get data k))) ["types" "ctors" "recs"])
                  [[tag data]])
        path #(lean/name-at g %)
        names (mapv #(path (get (second %) "name")) members)
        term (expressions g prior (set names) encode memo stable)
        block (mapv (fn [[k item]] [k (declaration path term item)]) members)]
    [names block]))

(defn normalize
  "Resolve wire IDs within one declaration group. Encode each expression
   bottom-up using its child results. A reference must be local or earlier."
  [prior g row encode]
  (normalize-group prior g row encode nil nil))

(defn fingerprints
  "Compute signature and opaque proof digests for one ordered receipt.
   Reuse a bounded prefix of stable expression results inside this file."
  [path]
  (let [memo (atom {})
        step (fn [{:keys [prior proofs]} g row]
               ;; Group-local references acquire their final digest only
               ;; after admission. A missing literal dependency may also
               ;; appear later. Roll back the entire group in either case.
               (let [before @memo stable (atom true)
                     [names block] (normalize-group prior g row digest memo stable)
                     [kind item] (first block)
                     theorem (= "thm" kind)
                     signature (digest (if theorem [[kind (dissoc item "value")]] block))]
                 (cond
                   (not @stable) (reset! memo before)
                   (> (count @memo) 16384) (reset! memo {}))
                 {:prior (reduce #(assoc %1 %2 signature) prior names)
                  :proofs (if theorem (assoc proofs (first names) (get item "value")) proofs)}))]
    (second (lean/fold-file path step {:prior {} :proofs {}}))))

(def catalog-schema "lean-content-v2")

(defn index-group
  "Extend the content index from a declaration in the current export stream."
  [prior g row]
  (let [[names block] (normalize prior g row digest)
        key (digest [catalog-schema block])]
    (reduce #(assoc %1 %2 key) prior names)))

(defn catalog
  "Map qualified names to dependency-sensitive group digests while reading in export order."
  [path]
  (second (lean/fold-file path index-group {})))

(defn combine
  "Coalesce repeated groups across exports and reject conflicting versions."
  [prior incoming]
  (reduce (fn [index [name key]]
            (if-let [old (get index name)]
              (if (= old key) index
                (throw (ex-info "Conflicting Lean declarations"
                                {:reason :conflict :name name :previous old :incoming key})))
              (assoc index name key)))
          prior incoming))
