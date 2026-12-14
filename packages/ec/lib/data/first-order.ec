; One raw-term validator shared with the native compiler kernel. No provider
; initialization is needed to validate compiler data during SDK staging.
(ns data.first-order)

(defn check!
 "Return value unchanged after bounded raw first-order validation. Admit scalar
  data, exact decimals, proper lists/maps, symbols and native vectors/sets
  (including legacy vectors with omitted nil metadata). No lazy
  forcing, Enumerable/protocol dispatch, opaque callbacks or ambient var reads.
  Options: :max-nodes (16384), :max-bytes (1048576), :max-depth (64)."
 ([value] (BeamLisp.CompilerData/check_first_order! value))
 ([value options] (BeamLisp.CompilerData/check_first_order! value options)))

(defn encode!
 "Encode bounded first-order data as uncompressed native ETF. No callbacks,
  handles or protocol dispatch. Options use the same budgets as check!."
 ([value] (encode! value {}))
 ([value options]
  (check! value options)
  (let [bytes (ec.data.bytes/term-encode value)]
   (when (> (ec.str/byte-size bytes) (:max-bytes options 1048576))
    (throw (ex-info "First-order wire exceeds its byte budget" {:kind :data/wire-too-large}))) bytes)))

(defn decode!
 "Decode one bounded closed ETF value. Check raw tags, depth, compression,
  trailing bytes and opaque handles BEFORE allocating runtime objects. Safe
  decoding refuses new atoms; the receiving contract/schema must exist first."
 ([bytes] (decode! bytes {}))
 ([bytes options]
  (when-not (and (ec.core.types/binary? bytes) (map? options)
                 (ec.core.types/integer? (:max-bytes options 1048576))
                 (<= 1 (:max-bytes options 1048576) 1048576)
                 (<= (ec.str/byte-size bytes) (:max-bytes options 1048576)))
   (throw (ex-info "First-order wire exceeds its byte budget" {:kind :data/wire-too-large})))
  (try
   (BeamLisp.CompilerData/check_closed_etf! bytes)
   (check! (ec.data.bytes/term-decode bytes (list :safe)) options)
   (catch _ (throw (ex-info "Invalid first-order wire value" {:kind :data/invalid-wire}))))))
