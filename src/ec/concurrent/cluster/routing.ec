(ns ^:native ec.concurrent.cluster.routing
  (:require [ec.concurrent.cluster :as cl]))

;; ============================================================================
;; ec.concurrent.cluster.routing — Proof-Carrying Zero-Copy MPK / TCP Multi-Tenant Mesh
;;
;; 100% pure Enchant transport planner over per-function QTT linearity proofs
;; (`:qtt-fns` in `ec.anf/inspect`), hardware dual-key MPK zero-copy handoff
;; (`ec.mpk/zero-copy-transfer`), and remote `ec.concurrent.cluster` TCP RPC.
;; ============================================================================

(defn plan-route
  "Inspect `src` for `fn-name`'s QTT linearity certificate.
   Routes:
     - same-host + all-params-QTT-linear -> `:mpk-zero-copy` (hardware PKRU handoff)
     - same-host + aliased/non-linear    -> `:mpk-copy-on-transfer`
     - remote-host                       -> `:cluster-tcp`"
  [src fn-name same-host?]
  (let [info  (ec.anf/inspect src)
        qfns  (:qtt-fns (:deep info))
        entry (first (filter (fn [q] (= (:fn q) fn-name)) qfns))
        lin?  (and (some? entry) (= (:all-linear? entry) true))]
    {:fn          fn-name
     :same-host?  same-host?
     :all-linear? lin?
     :transport   (cond
                    (not same-host?) :cluster-tcp
                    lin?             :mpk-zero-copy
                    :else            :mpk-copy-on-transfer)}))

(defn send-mesh!
  "Transmit `payload` across `route` (produced by `plan-route`).
   For `:mpk-zero-copy`, executes hardware dual-key MPK ownership transfer;
   for `:mpk-copy-on-transfer`, copies payload safely across realms;
   for `:cluster-tcp`, sends binary-framed RPC to `(:host opts)` / `(:port opts)`."
  ([route payload] (send-mesh! route payload {}))
  ([route payload opts]
   (let [tr (:transport route)]
     (cond
       (= tr :mpk-zero-copy)
       (let [bin (ec.data.bytes/term-encode payload)
             rep (ec.mpk/zero-copy-transfer bin)]
         {:transport   :mpk-zero-copy
          :hw-mpk      (:hw-mpk rep)
          :pkey-a      (:pkey-a rep)
          :pkey-b      (:pkey-b rep)
          :bytes       (:bytes rep)
          :transfer-ns (:transfer-ns rep)
          :decoded     (ec.data.bytes/term-decode (:payload rep))})

       (= tr :mpk-copy-on-transfer)
       (let [bin (ec.data.bytes/term-encode payload)]
         {:transport :mpk-copy-on-transfer
          :hw-mpk    false
          :bytes     (ec.str/byte-size bin)
          :decoded   (ec.data.bytes/term-decode bin)})

       (= tr :cluster-tcp)
       (let [host (or (:host opts) "127.0.0.1")
             port (:port opts)
             res  (cl/rpc! host port payload 2000)]
         {:transport :cluster-tcp
          :rpc       res})

       :else
       {:error :unknown-transport :transport tr}))))

(defn touch-realm-lru!
  "Acquire a hardware MPK protection key for `realm-id` through the global
   hardware MPK LRU multiplexer."
  [realm-id]
  (ec.mpk/lru-touch! realm-id))

(defn lru-stats
  "Inspect live hardware MPK LRU multiplexer hits, misses, and evictions."
  []
  (ec.mpk/lru-stats))

(defn send-mpk-gpu!
  "Transmit a float vector from a QTT-linear producer directly through a
   CPU-`wrpkru`-SEALED host page into Vulkan GPU DMA via `VK_EXT_external_memory_host`
   with zero staging `memcpy`!"
  [src fn-name float-vec]
  (let [route (plan-route src fn-name true)]
    (if (not= (:transport route) :mpk-zero-copy)
      {:ok false :reason :not-qtt-linear :route route}
      (let [rep (ec.compute.gpu/mpk-zero-copy-dma float-vec)]
        (assoc rep :ok true :route route)))))
