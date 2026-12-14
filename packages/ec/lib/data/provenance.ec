;; Compact invalidation evidence shared by tooling and stored-data readers.
(ns data.provenance)

(defn- digest [native-counters]
  ;; Both callers below receive only SDK-owned counter tuples. Hash that
  ;; native data directly: no recursive public key normalization, footprint
  ;; walk, duplicated namespace tree, or retained native scope reference.
  (when native-counters
    (crypto/hash :sha256 (ec.data.bytes/term-encode native-counters (list :deterministic)))))

(defn definition-revision
  "32-byte receipt over live definition/code publication counters. Work
   follows scope depth, independent of definition/namespace count. Dead/busy
   scopes decline; no definitions, callables or scope references are retained."
  [] (digest (BeamLisp.Env/definition_context)))

(defn namespace-revision
  "32-byte receipt over a fixed SDK consumer's namespace dependency counters.
   Work follows named dependencies and scope depth, never definition count.
   Unrelated lazy loading preserves reuse. Unknown/busy/dead scopes decline."
  [namespaces] (digest (BeamLisp.Env/namespace_generations (to-list namespaces))))
