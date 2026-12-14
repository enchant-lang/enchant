; packages/compiler/src/datalog/shape.ec — the vocabulary of the N+1 class, in one place.
;
; Two tools recognise "a store read inside a per-element loop": deodorant's
; `datalog/n+1-read` smell (file by file, at lint time) and codebase's
; `:call/loop-depth` fact behind `bl ask nplus1` (whole corpus, from the
; indexed store). They must agree on what a loop is and what a read is, or a
; site one reports and the other misses is a bug report about the tools
; rather than about the code. So both read these two sets and neither
; defines its own.

(ns compiler.datalog.shape)

(def LOOP-HEADS
  "Collection forms whose function argument (or body) runs once per element."
  #{"map" "mapv" "mapcat" "for" "doseq" "reduce" "filter" "filterv" "remove"
    "keep" "some" "every?" "run!" "pmap" "each" "map-indexed" "reduce-kv"
    "update-vals" "group-by" "sort-by" "frequencies"})

(def STORE-READ-NAMES
  "Callee NAMES (the part after the slash) that read a datom store per call.
   `datom/db` is deliberately absent: it is an O(1) snapshot, never a read."
  #{"pull" "pull-many" "q" "entity" "entity-datoms" "datoms" "attr-datoms"
    "range-datoms" "attribute-page" "datoms-many" "count-datoms" "eids-by" "explain"})

(def EXPENSIVE-AUTH-NAMES
  "Auth operations that perform Ed25519 signing/verification or full Datalog
   authorization per call; inside a loop these are the auth N+1 class."
  #{"authorize" "issue" "attenuate" "verified-facts" "session-of"})

(def WILDCARD-READ-NAMES
  "Datom read operations whose read footprint cannot be narrowed to a finite
   attribute set and therefore force LiveView / `datom/memo` to fail closed to `:all`."
  #{"entity" "entity-datoms" "basis-t"})

(defn callee-name
  "The NAME part of a callee symbol string: `datom/pull` → `pull`."
  [callee]
  (let [parts (split callee "/")]
    (if (> (count parts) 1) (nth parts (- (count parts) 1)) callee)))

(defn vocabulary
  "Shared call classification for code indexing and source migration."
  []
  (let [hit (ec.system.process/pdict-get :datalog-shape-vocab)]
    (if (and (some? hit) (not= :undefined hit))
      hit
      (let [value {:loops LOOP-HEADS :reads STORE-READ-NAMES
                   :auth EXPENSIVE-AUTH-NAMES :wildcards WILDCARD-READ-NAMES
                   :callee-name callee-name}]
        (ec.system.process/pdict-put :datalog-shape-vocab value)
        value))))
