(ns logic.proof.point-profile
 (:require [logic.proof.evaluate :as evaluator] [logic.proof.graph-question :as question]
           [logic.proof.coordinates :as coordinates] [logic.proof.data-graph :as graph] [logic.proof.resources.word :as word]
           [logic.proof.resources.text :as text] [logic.proof.scalar-text-value :as text-value] [logic.proof.resources.typed :as typed]))

;; One closed dispatcher for owner turns and fresh pure readers. No backend,
;; request runtime, caller callbacks or executable policy definitions live here.
(def numeric :bl/managed-numeric-graph-preview-v2)
(def numeric-word :bl/managed-numeric-word-graph-preview-v1)
(def numeric-word-text :bl/managed-numeric-word-scalar-text-graph-preview-v1)
(def wide-native :bl/managed-native-term-graph-preview-v1)
(def reply-profile :bl/managed-graph-reply-preview-v3)
(def defaults {:profile numeric :owner-ms 30000 :limits {}})
(defn- require! [ok why]
 (when-not ok (throw (ex-info (str "proof.point-profile: " why) {:kind :point-profile}))))
(defn evaluation-profile [policy]
 (case (:profile policy)
  :bl/managed-numeric-graph-preview-v2 evaluator/direct-numeric-graph-profile
  :bl/managed-numeric-word-graph-preview-v1 evaluator/word-graph-profile
  :bl/managed-numeric-word-scalar-text-graph-preview-v1 evaluator/text-graph-profile
  (throw (ex-info "proof.point-profile: unknown checking profile" {}))))
(defn point-replay-installed? [policy]
 (contains? #{numeric numeric-word numeric-word-text} (:profile policy)))
(defn settings [overrides]
 (require! (and (map? overrides) (every? #{:profile :owner-ms :limits} (keys overrides))) "closed settings required")
 (graph/encode overrides)
 (let [options (merge defaults overrides)]
  (require! (and (int? (:owner-ms options)) (<= 1 (:owner-ms options) 60000)) "owner deadline 1..60000 required")
  (assoc options :limits (if (= wide-native (:profile options)) (typed/settings (:limits options))
                          (evaluator/graph-resource-limits (evaluation-profile options) (:limits options))))))
(defn data-vocabulary
 "Initialize this SDK's fixed policy schemas before data decoding. No graph
  value chooses a module or becomes an application atom. These are ordinary
  policy data, not an admission token or native capability."
 [] [(settings {}) (settings {:profile numeric-word}) (settings {:profile numeric-word-text}) (settings {:profile wide-native})])

(defn reply-header [policy]
 (if (= numeric (:profile policy)) {:formal/managed-graph-reply 2 :reply-profile numeric}
  (do (require! (contains? #{numeric-word numeric-word-text wide-native} (:profile policy)) "known reply profile required")
      {:formal/managed-graph-reply 3 :reply-profile reply-profile})))
(defn reply-header? [policy raw]
 (let [header (reply-header policy)]
  (and (int? (:formal/managed-graph-reply raw))
       (= header (select-keys raw [:formal/managed-graph-reply :reply-profile])))))
(defn with-question [subject policy consume]
 (let [configuration (settings policy)]
  (if (= wide-native (:profile configuration))
   (question/with-wide-keys subject (:limits configuration) consume)
   (question/with-policy-keys subject {:profile (evaluation-profile configuration) :limits (:limits configuration)} consume))))
(defn coordinate-profile [policy]
 (evaluation-profile policy)
 (case (:profile policy)
  :bl/managed-numeric-word-graph-preview-v1 coordinates/word-profile
  :bl/managed-numeric-word-scalar-text-graph-preview-v1 coordinates/text-profile
  coordinates/profile))
(defn read-coordinates [policy data]
 (evaluation-profile policy)
 (case (:profile policy)
  :bl/managed-numeric-word-graph-preview-v1 (coordinates/prepare-numeric-word data)
  :bl/managed-numeric-word-scalar-text-graph-preview-v1 (coordinates/prepare-numeric-word-text data)
  (coordinates/prepare data)))
(defn native-coordinate
 "Convert only the named primitive wire shape. Canonical value checks and
  derived work remain in the actual point, never in unmetered decoding."
 [policy wire]
 (evaluation-profile policy)
 (cond
  (not (and (vector? wire) (seq wire))) (evaluator/unavailable :malformed-native-coordinate)
  (and (contains? #{"bool" "int"} (first wire)) (= 2 (count wire))) (second wire)
  (and (= "real" (first wire)) (= 3 (count wire))) {:formal/real [(second wire) (nth wire 2)]}
  (and (contains? #{numeric-word numeric-word-text} (:profile policy)) (= "bv" (first wire)) (= 3 (count wire)))
   {:formal/bv [(second wire) (nth wire 2)]}
  (and (= numeric-word-text (:profile policy)) (= "text" (first wire)) (= 2 (count wire))) (second wire)
  :else (evaluator/unavailable {:kind (first wire) :reason (get wire 1 :native-coordinate-unavailable)})))
(defn- describe-installed-points
 "Describe the language checking policy. This is not a native capability
  probe, completeness claim, certificate, Source or compiler proof."
 [overrides]
 (let [policy (settings overrides) texts? (= numeric-word-text (:profile policy))
       words? (or texts? (= numeric-word (:profile policy)))]
  (cond-> {:profile (:profile policy) :policy policy :evaluation-profile (evaluation-profile policy)
   :coordinate-profile (coordinate-profile policy) :reply-header (reply-header policy)
   :sorts (cond texts? [:bool :int :real [:bv 1 4096] :string] words? [:bool :int :real [:bv 1 4096]] :else [:bool :int :real])
   :word-operations (when words? (vec (sort word/operations)))
   :admission :fresh-original-graph :point-replay :sdk-private-primitives
   :resources :prospective-literal-and-demanded-point-policy
   :native-support :requires-backend-evidence :certificates :not-checked
   :quantifier-replay :not-supported :source-connection :not-established :compiler-proof-authority false}
   texts? (assoc :text-operations (vec (sort text/operations)) :text-domain text-value/domain))))

(defn describe
 "Separate typed admission, independent replay, proof strategies and native support."
 [overrides]
 (let [policy (settings overrides)]
  (if (= wide-native (:profile policy))
   {:profile wide-native :policy policy :admission-profile typed/profile
    :admission :fresh-original-graph :admission-operations :installed-term-constructors
    :sorts [:bool :int :real :string :rounding :bv :fp :array :seq :enum :uninterpreted]
    :point-replay :not-installed :evaluation-profile :not-installed :coordinate-profile :not-installed
    :replayed-operations [] :installed-proof-strategies [] :reply-header (reply-header policy)
    :resources :prospective-raw-scalar-and-descriptor-policy :admission-limits typed/limits
    :native-support :requires-backend-evidence :certificates :not-checked
    :string-domain-connection :not-established :source-connection :not-established
    :compiler-proof-authority false}
   (describe-installed-points overrides))))
