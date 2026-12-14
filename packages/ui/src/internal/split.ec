;; ui/defapp collects a portable application declaration, executable roles
;; and the digest exchanged by the authority and the client.
; The contract is the part both halves must agree on — wire types, the
; snapshot type, each intent's parameter record — as data. Its canonical JSON
; is hashed, and both halves carry the hash (the DIGEST): two halves built
; from different declarations refuse each other (`:client-outdated`). The JS
; build computes the same bytes, so the digest a browser carries equals
; `(:digest app)` here; `tests/bl/split/app_test.bl` pins that for every app.

(ns ui.internal.split
  (:require [ui.internal.split.protocol] [ui.internal.split.authority]))

; ── canonical JSON: the digest's bytes ────────────────────────────────────────

(defn- json-str
  "One JSON string literal, escaped exactly as the JS build escapes it: `\"`,
   `\\`, \\n, \\r, \\t, other controls as \\u00XX, everything else verbatim."
  [s]
  (str "\""
       (apply str
              (map (fn [c]
                     (cond
                       (= c 34) "\\\""
                       (= c 92) "\\\\"
                       (= c 10) "\\n"
                       (= c 13) "\\r"
                       (= c 9) "\\t"
                       (< c 32) (str "\\u00" (if (< c 16) "0" "") (String/downcase (Integer/to_string c 16)))
                       :else (ec.data.bytes/from-iolist (list c))))
                   (ec.data.bytes/to-list s)))
       "\""))

(defn- key-name [k] (if (keyword? k) (name k) (str k)))

(defn cjson
  "Canonical JSON: object keys sorted, keywords as their bare names, no
   whitespace. The contract digest is the SHA-256 of exactly these bytes."
  [v]
  (cond
    (nil? v) "null"
    (= v true) "true"
    (= v false) "false"
    (int? v) (str v)
    (string? v) (json-str v)
    (keyword? v) (json-str (name v))
    (symbol? v) (json-str (str v))
    (map? v) (str "{" (apply str (interpose "," (map (fn [k] (str (json-str (key-name k)) ":" (cjson (get v k))))
                                                     (sort-by key-name (keys v))))) "}")
    (or (vector? v) (seq? v) (set? v) (list? v)) (str "[" (apply str (interpose "," (map cjson (vec v)))) "]")
    :else (throw (ex-info "split: cjson: not contract data" {:value v}))))

(defn- hex [bin]
  (apply str (map (fn [b] (let [s (String/downcase (Integer/to_string b 16))] (if (< b 16) (str "0" s) s)))
                  (ec.data.bytes/to-list bin))))

(defn contract
  "The contract of declaration `decl` (the QUOTED data) for app `app-name`."
  [app-name decl]
  (let [history? (some? (get-in decl [:server :history]))
        intents (get decl :intents)]
    {:schema 1 :app app-name :wire (get decl :wire) :snapshot (get-in decl [:server :snapshot])
     :people (some? (get-in decl [:server :people]))
     :history history?
     :intents (reduce (fn [m op] (assoc m op {:params (get-in intents [op :params])}))
                      (if history? {:undo {:params {}} :redo {:params {}}} {})
                      (keys intents))}))

(defn digest [c] (hex (crypto/hash :sha256 (cjson c))))

; ── the declaration ───────────────────────────────────────────────────────────

(defn app
  "The app value: the declaration as data, its contract and digest, and the
   roles resolved to functions (`fns` is `decl` evaluated). `apply-arities`
   maps each intent to its :apply's arity (2, or 3 to receive the person)."
  [app-name decl fns apply-arities]
  (let [c (contract app-name decl)]
    {:name app-name :decl decl :contract c :digest (digest c)
     :server (get fns :server) :client (get fns :client)
     :intents (reduce (fn [m op] (assoc m op (assoc (get-in fns [:intents op]) :apply-arity (get apply-arities op 2))))
                      {} (keys (get fns :intents)))}))

(defn apply-arity [arglists]
  (if (some #(= 3 (count %)) arglists) 3 2))

(defmacro defapp
  "Bind intent functions without calling them during contract construction."
  [app-name decl]
  (let [arities (reduce (fn [m [op intent]]
                          (let [f (:apply intent)]
                            (assoc m op
                              (cond
                                (symbol? f) `(apply-arity (:arglists (meta (var ~f))))
                                (and (seq? f) (vector? (second f))) (apply-arity [(second f)])
                                :else 2))))
                        {} (:intents decl))]
    `(def ~app-name (app ~(str app-name) '~decl ~decl ~arities))))
