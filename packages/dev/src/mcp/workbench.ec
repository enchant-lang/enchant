;; dev.mcp.workbench — Polyglot Living Workspace Extension for `dev.mcp.server`.
;;
;; Attached to `dev.mcp.server` when `ec mcp --workbench` runs (zero `env.ec`
;; required). Composes Enchant's canonical owners instead of duplicating them:
;;   - `datom` + `datom.store.durable` (`{:layout :paged-ranges}` ECR2) + `datom.time`
;;   - `dev.source.polyglot` + `dev.source.change` + `dev.source.transaction`
;;   - `dev.notebook` (living append-only `.ec.org` session transcript)
;;   - `logic` + `logic.proof` + exact integer/Ratio branch-and-bound partitioning
;;   - Pure-Enchant LSP stdio client (`Content-Length` JSON-RPC 2.0) -> Datom graph
;;   - `ui.render.web` Hiccup view rendering & fail-closed `ecvmd` HTTP lease client

(ns ^:native dev.mcp.workbench
  "Polyglot cognitive workbench attached to dev.mcp.server."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [datom]
            [datom.store.durable :as durable]
            [datom.time :as dtime]
            [dev.notebook :as book]
            [dev.source.change :as ch]
            [dev.source.polyglot :as poly]
            [dev.source.transaction :as tx]
            [logic]
            [logic.proof :as proof]
            [logic.proof.query :as pquery]
            [logic.proof.term :as pterm]
            [logic.proof.value :as pval]
            [ui.render.web :as ui-web]))

;; ── Helpers ──────────────────────────────────────────────────────────────────

(defn- now-ms [] (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- default-state-dir [root]
  (let [home (or (try (ec.sys/env "HOME") (catch _ nil)) "/tmp")
        h (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or root ".")))) 0 12)]
    (str home "/.cache/enchant/workbench/" h)))

(defn- resolve-under-root
  "Resolve `rel-or-abs` strictly inside `root` (fails closed on path escape)."
  [root rel-or-abs]
  (let [r-abs (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
        p-str (str (or rel-or-abs ""))
        p-abs (if (str/starts-with? p-str "/")
                (ec.io.files/expand-path p-str "/")
                (ec.io.files/expand-path p-str r-abs))
        prefix (if (str/ends-with? r-abs "/") r-abs (str r-abs "/"))]
    (when-not (or (= p-abs r-abs) (str/starts-with? p-abs prefix))
      (throw (ex-info (str "path escapes workspace root: " p-str) {:path p-str :root r-abs})))
    p-abs))

(defn- parse-valid-time [v]
  (cond
    (nil? v) nil
    (int? v) v
    (string? v)
    (let [iv (dtime/read-iso8601 v)]
      (* 1000 (:from iv)))
    :else (throw (ex-info (str "invalid valid-time value: " (pr-str v)) {:value v}))))

;; ── Durable ECR2 Bitemporal Datom Graph (Memory + Code + Receipts) ──────────

(def ^:private workbench-schema
  [;; Working-memory facts
   {:db/ident :wb.fact/id         :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.fact/entity     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/attr       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/value      :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/tags       :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/source     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/confidence :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/at         :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   ;; Polyglot code graph (populated by LSP or dev.source.polyglot CST)
   {:db/ident :code.sym/key       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :code.sym/file      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.sym/lang      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/name      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.sym/kind      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/line      :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/start     :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/end       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/basis     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/source    :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; Atomic multi-file transaction receipts
   {:db/ident :wb.tx/id           :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.tx/label        :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/files        :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/status       :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/at           :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])

(defn- open-memory! [dir memory-only?]
  (let [store (when (and (not memory-only?) (string? dir) (> (count dir) 0))
                (ec.io.files/mkdir-p dir)
                ;; Explicit :layout :paged-ranges enables true ECR2 persistent page directories.
                (durable/open dir {:layout :paged-ranges}))
        conn (if store (datom/connect-with store) (datom/connect))]
    (datom/install-schema! conn workbench-schema)
    {:conn conn :store store :dir (when store dir) :layout (if store :paged-ranges :memory)}))

(defn- close-memory! [mem]
  (when mem
    (when (:store mem)
      (durable/checkpoint! (:store mem)))
    (when (:conn mem)
      (datom/close! (:conn mem)))))

(defn- fact-row->map [ent]
  {"id"         (:wb.fact/id ent)
   "entity"     (:wb.fact/entity ent)
   "attr"       (:wb.fact/attr ent)
   "value"      (:wb.fact/value ent)
   "tags"       (vec (or (:wb.fact/tags ent) []))
   "source"     (:wb.fact/source ent)
   "confidence" (:wb.fact/confidence ent)
   "at"         (:wb.fact/at ent)})

(defn- assert-facts! [mem args]
  (let [conn (:conn mem)
        raw-facts (cond
                    (vector? (get args "facts")) (get args "facts")
                    (or (get args "entity") (get args "attr")) [args]
                    :else [])]
    (if (empty? raw-facts)
      {:ok false :error "provide 'facts' array or 'entity'+'attr'+'value'"}
      (try
        (let [now (now-ms)
              vf (parse-valid-time (get args "valid_from"))
              vt (parse-valid-time (get args "valid_to"))
              ids (atom [])
              fact-tx (vec (map-indexed
                            (fn [idx f]
                              (let [fid (or (get f "id") (gen-id "fact"))
                                    tags (vec (map str (or (get f "tags") [])))
                                    conf (let [c (get f "confidence")]
                                           (if (number? c) c 1))]
                                (swap! ids conj fid)
                                {:db/id (- -1 idx)
                                 :wb.fact/id fid
                                 :wb.fact/entity (str (or (get f "entity") "general"))
                                 :wb.fact/attr (str (or (get f "attr") "note"))
                                 :wb.fact/value (get f "value")
                                 :wb.fact/tags tags
                                 :wb.fact/source (str (or (get f "source") "agent"))
                                 :wb.fact/confidence conf
                                 :wb.fact/at now}))
                            raw-facts))
              tx-data (if (or (some? vf) (some? vt))
                        (conj fact-tx (cond-> {:db/id :db/current-tx}
                                        (some? vf) (assoc :db.valid/from vf)
                                        (some? vt) (assoc :db.valid/to vt)))
                        fact-tx)]
          (datom/transact! conn tx-data)
          ;; Batched WAL sync on write; full ECR2 checkpoint happens on close/compact.
          (when (:store mem)
            (durable/sync! (:store mem)))
          {:ok true
           :count (count fact-tx)
           :fact_ids @ids
           :basis_t (datom/basis-t (datom/db conn))
           :valid_from vf
           :valid_to vt
           :layout (name (:layout mem))})
        (catch e
          {:ok false :error (str e)})))))

(defn- query-memory [mem args]
  (try
    (let [base-db (datom/db (:conn mem))
          as-of-t (get args "as_of")
          valid-t (parse-valid-time (get args "valid_at"))
          db1 (if (int? as-of-t) (datom/as-of base-db as-of-t) base-db)
          db (if (some? valid-t) (datom/valid-at db1 valid-t) db1)
          raw-q (get args "query")]
      (if (and (string? raw-q) (> (count (str/trim raw-q)) 0))
        (let [qform (edn/read-string raw-q)
              rows (vec (datom/q qform db))]
          {:ok true :mode "datalog" :basis_t (datom/basis-t db)
           :valid_at valid-t :count (count rows) :rows rows})
        (let [ent-f (get args "entity")
              attr-f (get args "attr")
              tag-f (get args "tag")
              search-f (when-let [s (get args "search")] (str/lower-case (str s)))
              lim (or (get args "limit") 100)
              eids (cond
                     (and (string? ent-f) (seq ent-f)) (vec (datom/eids-by db :wb.fact/entity ent-f))
                     (and (string? attr-f) (seq attr-f)) (vec (datom/eids-by db :wb.fact/attr attr-f))
                     :else (mapv first (datom/q '[:find ?e :where [?e :wb.fact/id _]] db)))
              pulled (if (seq eids) (datom/pull-many db '[*] eids) [])
              filtered
              (->> pulled
                   (filter (fn [r]
                             (and (if (and (string? ent-f) (seq ent-f)) (= ent-f (:wb.fact/entity r)) true)
                                  (if (and (string? attr-f) (seq attr-f)) (= attr-f (:wb.fact/attr r)) true)
                                  (if (and (string? tag-f) (seq tag-f))
                                    (boolean (some #(= tag-f %) (or (:wb.fact/tags r) [])))
                                    true)
                                  (if (and search-f (seq search-f))
                                    (str/includes?
                                     (str/lower-case
                                      (str (:wb.fact/entity r) " " (:wb.fact/attr r) " "
                                           (pr-str (:wb.fact/value r)) " " (:wb.fact/source r)))
                                     search-f)
                                    true))))
                   (sort-by #(or (:wb.fact/at %) 0))
                   vec)
              trimmed (if (and (int? lim) (> lim 0) (> (count filtered) lim))
                        (subvec filtered (- (count filtered) lim))
                        filtered)]
          {:ok true :mode "filter" :basis_t (datom/basis-t db)
           :valid_at valid-t :count (count trimmed)
           :facts (mapv fact-row->map trimmed)})))
    (catch e
      {:ok false :error (str e)})))

;; ── Append-Only Living `.ec.org` Session Transcript ──────────────────────────

(defn- clip-text [s max-len]
  (let [t (str (or s ""))]
    (if (> (count t) max-len)
      (str (subs t 0 max-len) "\n;; ... clipped (" (count t) " chars)")
      t)))

(defn- format-org-result [cid res]
  (let [out (str (or (:out res) ""))
        body (cond
               (not (:ok res)) (str out ";; error: " (or (:error res) (:status res)))
               (str/blank? out) (str (:value res))
               :else (str out (:value res)))
        clipped (clip-text body 4000)
        lines (str/split-lines clipped)]
    (str "#+RESULTS: " cid "\n"
         (str/join "\n" (map #(str ": " %) lines))
         "\n\n")))

(defn record-eval-cell!
  "Append one REPL evaluation cell + `#+RESULTS:` block to the workbench's
   append-only `.ec.org` living session transcript."
  [wb code res]
  (when (and wb (string? code) (not (str/blank? code)))
    (let [n (swap! (:cell-seq wb) inc)
          cid (str "c" n)
          block (str "#+begin_src enchant :id " cid "\n"
                     (str/trim-newline code)
                     "\n#+end_src\n\n"
                     (format-org-result cid res))]
      (swap! (:transcript-buf wb) str block)
      (when-let [p (:transcript-path wb)]
        (try (ec.io.files/append p block) (catch _ nil)))
      cid)))

(defn- transcript-summary [wb]
  (let [txt (if-let [p (:transcript-path wb)]
              (if (ec.io.files/exists? p) (ec.io.files/read p) @(:transcript-buf wb))
              @(:transcript-buf wb))
        doc (book/document txt)]
    {:ok true
     :path (:transcript-path wb)
     :basis (:basis doc)
     :cells_count (count (:cells doc))
     :cells (mapv (fn [c] {:id (:explicit-id c) :line (inc (:code-from c))
                           :defs (vec (sort (:defs c))) :balanced? (:balanced? c)})
                  (:cells doc))}))

;; ── Pure-Enchant LSP Stdio Client -> Datom Code Graph ────────────────────────

(defn- lsp-frame [msg-map]
  (let [body (ec.data.json/encode msg-map)
        hdr (str "Content-Length: " (ec.str/byte-size body) "\r\n\r\n")]
    (ec.data.bytes/pack [:bytes (str hdr body)])))

(defn- try-parse-lsp-frame [buf]
  (let [sep (str/index-of buf "\r\n\r\n")]
    (when sep
      (let [hdr (subs buf 0 sep)
            m (re-find #"(?i)Content-Length:\s*(\d+)" hdr)
            clen (when m (edn/read-string (second m)))
            body-start (+ sep 4)
            rest-str (subs buf body-start)]
        (when (and (int? clen) (>= (ec.str/byte-size rest-str) clen))
          ;; LSP payloads are UTF-8 JSON; slice exact bytes safely via bytes API.
          (let [all-b (ec.data.bytes/pack [:bytes rest-str])
                frame-b (ec.data.bytes/part all-b 0 clen)
                tail-b (ec.data.bytes/part all-b clen (- (ec.data.bytes/size all-b) clen))]
            {:msg (ec.data.json/decode (ec.data.bytes/to-string frame-b))
             :rest (ec.data.bytes/to-string tail-b)}))))))

(defn- lsp-read-until! [out-fd buf-atom target-id timeout-ms]
  (let [end (+ (ec.kvm/mono-ns) (* (or timeout-ms 5000) 1000000))]
    (loop []
      (if-let [parsed (try-parse-lsp-frame @buf-atom)]
        (do
          (reset! buf-atom (:rest parsed))
          (if (= target-id (get (:msg parsed) "id"))
            {:ok true :msg (:msg parsed)}
            (recur)))
        (if (> (ec.kvm/mono-ns) end)
          {:ok false :error :lsp-timeout}
          (do
            (ec.os/poll [out-fd] 20)
            (let [b (try (ec.kvm/read-nb out-fd 65536) (catch _ :eof))]
              (cond
                (= b :eof) {:ok false :error :lsp-eof}
                (pos? (count b))
                (do (swap! buf-atom str (ec.data.bytes/to-string b)) (recur))
                :else (recur)))))))))

(defn- lsp-kind->str [k]
  (case k
    1 "file" 2 "module" 3 "namespace" 5 "class" 6 "method" 7 "property"
    8 "field" 9 "constructor" 10 "enum" 11 "interface" 12 "function"
    13 "variable" 14 "constant" 23 "struct" (str "sym-" k)))

(defn- flatten-lsp-symbols [syms rel-file lang file-basis]
  (let [out (atom [])]
    (letfn [(walk [xs]
              (doseq [s xs]
                (let [nm (str (or (get s "name") ""))
                      rng (or (get s "range") (get-in s ["location" "range"]))
                      ln (inc (or (get-in rng ["start" "line"]) 0))
                      kind (lsp-kind->str (get s "kind"))]
                  (when (seq nm)
                    (swap! out conj {:file rel-file :lang (name lang) :name nm :kind kind
                                     :line ln :start 0 :end 0 :basis file-basis :source "lsp"}))
                  (when (vector? (get s "children"))
                    (walk (get s "children"))))))]
      (walk (or syms []))
      @out)))

(defn lsp-symbols!
  "Query an external LSP server (`argv`, e.g. [\"ec\" \"lsp\"] or
   [\"typescript-language-server\" \"--stdio\"]) for document symbols of `abs-file`."
  [root argv abs-file rel-file lang file-basis]
  (let [[pid in-fd out-fd] (ec.kvm/spawn argv)
        buf (atom "")
        uri (str "file://" abs-file)
        root-uri (str "file://" (ec.io.files/expand-path (or root ".") (ec.sys/cwd)))
        src (ec.io.files/read abs-file)]
    (try
      (ec.kvm/write in-fd (lsp-frame {"jsonrpc" "2.0" "id" 1 "method" "initialize"
                                      "params" {"processId" nil "rootUri" root-uri "capabilities" {}}}))
      (let [init-r (lsp-read-until! out-fd buf 1 5000)]
        (when-not (:ok init-r)
          (throw (ex-info (str "LSP initialize failed: " (:error init-r)) init-r)))
        (ec.kvm/write in-fd (lsp-frame {"jsonrpc" "2.0" "method" "initialized" "params" {}}))
        (ec.kvm/write in-fd (lsp-frame {"jsonrpc" "2.0" "method" "textDocument/didOpen"
                                        "params" {"textDocument" {"uri" uri "languageId" (name lang)
                                                                  "version" 1 "text" src}}}))
        (ec.kvm/write in-fd (lsp-frame {"jsonrpc" "2.0" "id" 2 "method" "textDocument/documentSymbol"
                                        "params" {"textDocument" {"uri" uri}}}))
        (let [sym-r (lsp-read-until! out-fd buf 2 5000)]
          (ec.kvm/write in-fd (lsp-frame {"jsonrpc" "2.0" "id" 3 "method" "shutdown" "params" nil}))
          (ec.kvm/write in-fd (lsp-frame {"jsonrpc" "2.0" "method" "exit" "params" nil}))
          (if (:ok sym-r)
            {:ok true :source "lsp"
             :symbols (flatten-lsp-symbols (get (:msg sym-r) "result") rel-file lang file-basis)}
            {:ok false :error (str (:error sym-r))})))
      (finally
        (try (ec.kvm/kill-tree pid 9) (catch _ nil))
        (try (ec.kvm/close in-fd) (catch _ nil))
        (try (ec.kvm/close out-fd) (catch _ nil))))))

;; ── Polyglot Structural Indexing & Atomic Gate-Verified Transactions ─────────

(defn- index-file-into-datom! [wb rel-file lsp-cmd]
  (let [abs (resolve-under-root (:root wb) rel-file)
        src (ec.io.files/read abs)
        tree (poly/read-tree src rel-file)
        lang (:lang tree)
        file-basis (:basis tree)
        syms-res (if (and (vector? lsp-cmd) (seq lsp-cmd))
                   (lsp-symbols! (:root wb) (mapv str lsp-cmd) abs rel-file lang file-basis)
                   {:ok true :source "cst"
                    :symbols (mapv (fn [nd]
                                     {:file rel-file :lang (name lang) :name (:name nd)
                                      :kind (name (:kind nd)) :line (:line nd)
                                      :start (:start nd) :end (:end nd)
                                      :basis file-basis :source "cst"})
                                   (poly/outline tree))})]
    (if-not (:ok syms-res)
      syms-res
      (let [conn (:conn (:memory wb))
            tx-rows (vec (map-indexed
                          (fn [idx s]
                            {:db/id (- -1 idx)
                             :code.sym/key (str (:file s) "#" (:name s) "#" (:line s))
                             :code.sym/file (:file s)
                             :code.sym/lang (:lang s)
                             :code.sym/name (:name s)
                             :code.sym/kind (:kind s)
                             :code.sym/line (:line s)
                             :code.sym/start (:start s)
                             :code.sym/end (:end s)
                             :code.sym/basis (:basis s)
                             :code.sym/source (:source s)})
                          (:symbols syms-res)))]
        (when (seq tx-rows)
          (datom/transact! conn tx-rows)
          (when (:store (:memory wb))
            (durable/sync! (:store (:memory wb)))))
        {:ok true :file rel-file :lang (name lang) :basis file-basis
         :source (:source syms-res) :symbols_count (count tx-rows)
         :symbols (:symbols syms-res)}))))

(defn- prepare-edit [root edit]
  (let [rel (str (or (get edit "file") ""))
        abs (resolve-under-root root rel)
        orig (ec.io.files/read abs)
        cur-basis (poly/basis orig)
        req-basis (get edit "basis")
        _ (when (and (string? req-basis) (not= req-basis cur-basis))
            (throw (ex-info (str "stale basis for " rel)
                            {:error :stale-basis :file rel :expected req-basis :actual cur-basis})))
        tree (poly/read-tree orig rel)
        allow-unbal? (boolean (get edit "allow_unbalanced"))
        computed
        (cond
          (some? (get edit "node"))
          (let [r (poly/replace-node-change tree (get edit "node") (str (or (get edit "text") "")))]
            (when (:error r) (throw (ex-info (str "node edit failed: " (:error r)) r)))
            r)

          (vector? (get edit "changes"))
          (let [cs (mapv (fn [c] [(nth c 0) (nth c 1) (str (nth c 2))]) (get edit "changes"))
                after (ch/apply-change orig cs)
                inv (ch/invert orig cs)
                _ (when-not (= orig (ch/apply-change after inv))
                    (throw (ex-info (str "non-invertible splice on " rel) {:file rel})))
                at (poly/read-tree after (:lang tree))]
            {:basis cur-basis :after-basis (poly/basis after)
             :change cs :inverse inv :after after
             :balanced? (poly/balanced? at) :errors (:errors at)})

          :else
          (throw (ex-info (str "edit for " rel " requires 'node'+'text' or 'changes'") {:file rel})))]
    (when (and (not allow-unbal?) (not (:balanced? computed)))
      (throw (ex-info (str "edit leaves unbalanced delimiters in " rel)
                      {:error :unbalanced :file rel :errors (:errors computed)})))
    (assoc computed :file rel :abs abs :orig orig)))

(defn- handle-code! [wb args]
  (let [action (str (or (get args "action") "tree"))]
    (try
      (case action
        "tree"
        (let [rel (str (or (get args "file") ""))
              abs (resolve-under-root (:root wb) rel)
              tree (poly/read-tree (ec.io.files/read abs) rel)]
          {:ok true :file rel :lang (name (:lang tree)) :basis (:basis tree)
           :balanced? (poly/balanced? tree) :errors (:errors tree)
           :outline (poly/outline tree)})

        "index"
        (let [files (cond
                      (vector? (get args "files")) (get args "files")
                      (string? (get args "file")) [(get args "file")]
                      :else [])
              lsp-cmd (get args "lsp_cmd")]
          (if (empty? files)
            {:ok false :error "provide 'file' or 'files' array to index"}
            (let [results (mapv #(index-file-into-datom! wb (str %) lsp-cmd) files)
                  ok? (every? :ok results)]
              {:ok ok? :indexed (count (filter :ok results))
               :symbols_total (reduce + 0 (map #(or (:symbols_count %) 0) results))
               :files results})))

        "tx"
        (let [label (str (or (get args "label") "workbench-tx"))
              raw-edits (get args "edits")
              verify-argv (get args "verify")
              dry-run? (boolean (get args "dry_run"))]
          (if-not (and (vector? raw-edits) (seq raw-edits))
            {:ok false :error "provide non-empty 'edits' array"}
            (let [prepared (mapv #(prepare-edit (:root wb) %) raw-edits)]
              (if dry-run?
                {:ok true :dry_run true :label label
                 :files (mapv #(select-keys % [:file :basis :after-basis :balanced? :change :inverse]) prepared)}
                (let [tx0 (reduce (fn [t e]
                                    (tx/stage-write t (:abs e) (:after e) {:existed true :content (:orig e)}))
                                  (assoc (tx/begin-tx label) :root (:root wb))
                                  prepared)
                      committed (tx/commit-tx! tx0)
                      verify-res (when (and (vector? verify-argv) (seq verify-argv))
                                   (let [[out code] (ec.sys/cmd (str (first verify-argv))
                                                                (mapv str (rest verify-argv))
                                                                {:stderr_to_stdout true :cwd (:root wb)})]
                                     {:exit code :out out}))]
                  (if (and verify-res (not= 0 (:exit verify-res)))
                    (do
                      (tx/rollback-tx! committed)
                      {:ok false :rolled_back true :label label
                       :verify_exit (:exit verify-res) :verify_out (:out verify-res)})
                    (let [tid (gen-id "tx")
                          file-names (mapv :file prepared)]
                      (swap! (:tx-log wb) assoc tid committed)
                      (datom/transact! (:conn (:memory wb))
                                       [{:db/id -1 :wb.tx/id tid :wb.tx/label label
                                         :wb.tx/files file-names :wb.tx/status "committed"
                                         :wb.tx/at (now-ms)}])
                      (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
                      {:ok true :tx_id tid :label label
                       :verified? (some? verify-res)
                       :verify_out (when verify-res (:out verify-res))
                       :files (mapv #(select-keys % [:file :basis :after-basis :inverse]) prepared)})))))))

        "undo"
        (let [tid (str (or (get args "tx_id") ""))
              committed (get @(:tx-log wb) tid)]
          (if-not committed
            {:ok false :error (str "unknown tx_id: " tid)}
            (do
              (tx/rollback-tx! committed)
              (swap! (:tx-log wb) dissoc tid)
              (datom/transact! (:conn (:memory wb))
                               [{:db/id -1 :wb.tx/id tid :wb.tx/status "rolled-back"}])
              {:ok true :tx_id tid :status "rolled-back"})))

        {:ok false :error (str "unknown wb_code action: " action)})
      (catch e
        {:ok false :error (str e)}))))

;; ── Honest Exact Reasoning (`wb_reason`: prove, search, exact partition) ────

(defn- compile-proof-expr [env expr]
  (cond
    (boolean? expr) (pterm/bool expr)
    (int? expr)     (pterm/int expr)
    (symbol? expr)  (pterm/variable (name expr) (get env (name expr) pterm/Int))
    (sequential? expr)
    (let [op (first expr)
          args (mapv #(compile-proof-expr env %) (rest expr))]
      (case op
        +       (reduce (fn [a b] (pterm/app :add pterm/Int [a b] nil)) args)
        -       (if (= 1 (count args))
                  (pterm/app :neg pterm/Int args nil)
                  (reduce (fn [a b] (pterm/app :sub pterm/Int [a b] nil)) args))
        *       (reduce (fn [a b] (pterm/app :mul pterm/Int [a b] nil)) args)
        >=      (pterm/app :ge pterm/Bool args nil)
        <=      (pterm/app :le pterm/Bool args nil)
        >       (pterm/app :gt pterm/Bool args nil)
        <       (pterm/app :lt pterm/Bool args nil)
        =       (pterm/app :eq pterm/Bool args nil)
        not     (pterm/app :not pterm/Bool args nil)
        and     (pterm/app :and pterm/Bool args nil)
        or      (pterm/app :or pterm/Bool args nil)
        =>      (pterm/app :implies pterm/Bool args nil)
        implies (pterm/app :implies pterm/Bool args nil)
        (throw (ex-info (str "unsupported proof operator: " op) {:op op}))))
    :else (throw (ex-info (str "unsupported proof expression: " (pr-str expr)) {:expr expr}))))

(defn- compile-proof-statement [stmt]
  (if (:formal/query stmt)
    stmt
    (let [env (reduce-kv (fn [m k v]
                           (assoc m (if (keyword? k) (name k) (str k))
                                  (case v :bool pterm/Bool :int pterm/Int pterm/Int)))
                         {} (or (:vars stmt) {}))]
      (pquery/prove (pval/lift (compile-proof-expr env (:goal stmt)))
                    {:id (or (:id stmt) :wb-theorem)
                     :assumptions (mapv #(compile-proof-expr env %) (or (:assumptions stmt) []))}))))

(defn- lpt-pack [sorted k]
  (reduce (fn [bins item]
            (let [best-idx (loop [i 1 best 0 best-w (:total (nth bins 0))]
                             (if (>= i k)
                               best
                               (let [w (:total (nth bins i))]
                                 (if (< w best-w) (recur (inc i) i w) (recur (inc i) best best-w)))))
                  b (nth bins best-idx)]
              (assoc bins best-idx {:total (+ (:total b) (:weight item))
                                    :items (conj (:items b) item)})))
          (vec (repeat k {:total 0 :items []}))
          sorted))

(defn- exact-branch-and-bound [sorted k upper-bins]
  (let [n (count sorted)
        best-ms (atom (reduce max 0 (map :total upper-bins)))
        best-bins (atom upper-bins)
        total-w (reduce + 0 (map :weight sorted))
        lower-bound (max (:weight (first sorted)) (quot (+ total-w (dec k)) k))]
    (letfn [(dfs [idx loads assign]
              (when (< lower-bound @best-ms)
                (if (= idx n)
                  (let [ms (reduce max 0 loads)]
                    (when (< ms @best-ms)
                      (reset! best-ms ms)
                      (reset! best-bins
                              (reduce (fn [bs i]
                                        (let [bi (nth assign i)
                                              it (nth sorted i)]
                                          (update bs bi (fn [b] {:total (+ (:total b) (:weight it))
                                                                 :items (conj (:items b) it)}))))
                                      (vec (repeat k {:total 0 :items []}))
                                      (range n)))))
                  (let [w (:weight (nth sorted idx))]
                    (loop [bi 0 seen #{}]
                      (when (< bi k)
                        (let [cur (nth loads bi)
                              next-load (+ cur w)]
                          (when (and (not (contains? seen cur))
                                     (< next-load @best-ms))
                            (dfs (inc idx) (assoc loads bi next-load) (conj assign bi)))
                          (recur (inc bi) (conj seen cur)))))))))]
      (dfs 0 (vec (repeat k 0)) [])
      @best-bins)))

(defn- solve-partition [args t0]
  (let [k (let [kr (get args "bins")] (if (and (int? kr) (> kr 0)) kr 2))
        raw-items (cond
                    (vector? (get args "items"))
                    (map-indexed
                     (fn [i it]
                       (if (map? it)
                         {:name (str (or (get it "name") (get it "id") (str "item-" i)))
                          :weight (or (get it "weight") (get it "ms") (get it "cost") 0)}
                         {:name (str "item-" i) :weight it}))
                     (get args "items"))
                    (vector? (get args "weights"))
                    (map-indexed (fn [i w] {:name (str "item-" i) :weight w}) (get args "weights"))
                    :else nil)]
    (if (empty? raw-items)
      {:ok false :mode "partition" :error "provide 'items' or 'weights'" :ms (- (now-ms) t0)}
      (let [all-int? (every? #(int? (:weight %)) raw-items)
            sorted (vec (sort-by #(- (:weight %)) raw-items))
            lpt (lpt-pack sorted k)
            exact? (and all-int? (<= (count sorted) 14) (<= k 6))
            packed (if exact? (exact-branch-and-bound sorted k lpt) lpt)
            totals (mapv :total packed)
            total-sum (reduce + 0 totals)
            makespan (reduce max 0 totals)
            ideal (if (> k 0) (/ total-sum k) 0)]
        {:ok true
         :mode "partition"
         :algorithm (if exact? "branch-and-bound" "lpt")
         :optimality (if exact? "exact" "heuristic")
         :bins_count k
         :items_count (count sorted)
         :total_weight total-sum
         :ideal_per_bin (pr-str ideal)
         :makespan makespan
         :totals totals
         :bins (mapv (fn [idx b]
                       {"bin" idx "total" (:total b)
                        "items" (mapv #(hash-map "name" (:name %) "weight" (:weight %)) (:items b))})
                     (range k) packed)
         :ms (- (now-ms) t0)}))))

(defn- handle-reason! [args]
  (let [mode (str (or (get args "mode") "prove"))
        t0 (now-ms)]
    (case mode
      "partition" (solve-partition args t0)
      "prove"
      (try
        (let [stmt-raw (get args "statement")
              stmt (if (string? stmt-raw) (edn/read-string stmt-raw) stmt-raw)
              q (compile-proof-statement stmt)
              opts (cond-> {}
                     (int? (get args "nodes")) (assoc :nodes (get args "nodes"))
                     (int? (get args "rows"))  (assoc :rows (get args "rows")))
              res (proof/produce q opts)]
          {:ok (= :checked (:status res)) :mode "prove"
           :status (name (:status res)) :reason (when (:reason res) (name (:reason res)))
           :nodes (get-in res [:search :nodes]) :result (pr-str res) :ms (- (now-ms) t0)})
        (catch e
          {:ok false :mode "prove" :error (str e) :ms (- (now-ms) t0)}))
      "search"
      (let [code (str (or (get args "code") ""))]
        (if (str/blank? code)
          {:ok false :mode "search" :error "provide 'code' with (run n q ...)" :ms (- (now-ms) t0)}
          (let [wrapped (str "(do (require '[logic :refer [run fresh conde === numbero symbolo booleo stringo]]) "
                             "(let [== logic/===] " code "))")
                r (ec.eval/eval-captured "user" wrapped)]
            (if (:ok r)
              (let [sols (:value r)]
                {:ok true :mode "search"
                 :count (if (sequential? sols) (count sols) 1)
                 :solutions (pr-str sols) :out (:out r) :ms (- (now-ms) t0)})
              {:ok false :mode "search" :error (:error r)
               :hint "Use `(run n q goal...)` with symbol `q` (not `[q]`)." :ms (- (now-ms) t0)}))))
      {:ok false :mode mode :error (str "unknown wb_reason mode: " mode)})))

;; ── Reactive Hiccup View (via `ui.render.web`) & Fail-Closed `ecvmd` Lease ──

(defn render-rows-view
  "Compile structured rows into a portable Loom/Hiccup table tree via `ui.render.web/compile-tree`."
  [title rows]
  (let [cols (vec (sort-by str (distinct (mapcat #(if (map? %) (keys %) ["value"]) rows))))
        tree [:div {:look [:stack :group]}
              [:h2 (str title " (" (count rows) " rows)")]
              [:table
               [:thead
                (into [:tr] (mapv (fn [c] [:th (if (keyword? c) (name c) (str c))]) cols))]
               (into [:tbody]
                     (mapv (fn [r]
                             (into [:tr]
                                   (mapv (fn [c]
                                           (let [v (if (map? r) (get r c) r)]
                                             [:td (cond (nil? v) "" (string? v) v :else (pr-str v))]))
                                         cols)))
                           rows))]]]
    (ui-web/compile-tree tree)))

(defn ecvm-lease-exec!
  "Execute `cmd` in a configured `ecvmd` lease (base64-framed; fails closed if
   `~/.config/ecvm/{url,key}` is absent)."
  [cmd]
  (let [dir (str (or (try (ec.sys/env "HOME") (catch _ nil)) "") "/.config/ecvm/")
        url-f (str dir "url")
        key-f (str dir "key")]
    (if-not (and (ec.io.files/exists? url-f) (ec.io.files/exists? key-f))
      {:ok false :error :ecvmd-not-configured
       :hint "Start ecvmd so ~/.config/ecvm/{url,key} exists."}
      (let [url (str/trim (ec.io.files/read url-f))
            key (str/trim (ec.io.files/read key-f))
            wire (str "echo " (ec.io.crypto/b64-encode (str cmd))
                      " | base64 -d | sh >/tmp/.out 2>&1; r=$?; base64 /tmp/.out; exit $r")
            resp (ec.http/request
                  {:method "POST" :url (str url "/api/lease") :timeout-ms 15000
                   :headers {"content-type" "application/json" "x-ecvm-key" key "x-ecvm-local" key}
                   :body (ec.data.json/encode {:action "exec" :cmd wire})})]
        (if (= 200 (:status resp))
          {:ok true :response (ec.data.json/decode (:body resp))}
          {:ok false :status (:status resp) :body (:body resp)})))))

;; ── Realm Prelude & Public Workbench Lifecycle ───────────────────────────────

(def ^:private active-wb (atom nil))

(def ^:private workbench-prelude
  "(require '[clojure.string :as str] '[clojure.set :as set]
            '[datom] '[datom.time :as dtime] '[logic] '[logic.proof :as proof]
            '[dev.source.polyglot :as poly] '[dev.source.change :as ch])
   (def *data-readers*
     (merge (or *data-readers* {})
            {'json ec.data.json/decode
             'time datom.time/read-iso8601
             'd    (fn [q]
                     (when-not (and (vector? q) (some #{:find} q) (some #{:where} q))
                       (throw \"#d[...] expects a Datalog vector with :find and :where\"))
                     q)}))
   (defn slurp [src]
     (let [s (str src)]
       (if (or (ec.str/starts-with? s \"http://\") (ec.str/starts-with? s \"https://\"))
         (:body (ec.http/request {:method \"GET\" :url s :timeout-ms 15000}))
         (ec.io.files/read s))))
   (defn spit [path content & opts]
     (let [m (if (seq opts) (apply hash-map opts) {})]
       (if (:append m)
         (ec.io.files/append (str path) (str content))
         (ec.io.files/write (str path) (str content)))
       nil))
   (defn read-json [path] (ec.data.json/decode (slurp path)))
   (defn parse-json [s] (ec.data.json/decode s))
   (defn to-json [v] (ec.data.json/encode v))
   (defn read-lines [path] (vec (clojure.string/split-lines (slurp path))))
   (defn ls [dir] (ec.io.files/ls (str dir)))
   (defn glob [pat] (ec.io.files/glob (str pat)))
   (defn sh [prog & args]
     (let [[out code] (ec.sys/cmd (str prog) (mapv str args) {:stderr_to_stdout true})]
       {:exit code :out out}))
   (defn wb-db [] (dev.mcp.workbench/current-db))
   (defn wb-q [query] (datom/q query (wb-db)))")

(defn current-db
  "Return the current Datom DB value of the active workbench."
  []
  (when-let [wb @active-wb]
    (datom/db (:conn (:memory wb)))))

(def tool-specs
  [{:name        "wb_code"
    :description "Polyglot structural code intelligence & atomic gate-verified multi-file editing for ANY language (TS/JS/Rust/Go/Python/JSON/Org/Enchant). Actions: 'tree' (lossless CST outline + SHA-256 basis), 'index' (populate Datom code graph via external LSP lsp_cmd or zero-dep CST), 'tx' (atomic WAL multi-file structural edit via dev.source.transaction with stale-basis checks, reversible inverse splices, and automatic rollback if verify argv fails), 'undo' (atomic multi-file rollback by tx_id)."
    :inputSchema {:type "object"
                  :properties {"action"  {:type "string" :enum ["tree" "index" "tx" "undo"]}
                               "file"    {:type "string"}
                               "files"   {:type "array" :items {:type "string"}}
                               "lsp_cmd" {:type "array" :items {:type "string"} :description "Optional LSP server argv, e.g. [\"typescript-language-server\" \"--stdio\"] or [\"ec\" \"lsp\"]"}
                               "label"   {:type "string"}
                               "edits"   {:type "array" :description "Array of {file, basis, node+text | changes:[[from to text]]}"}
                               "verify"  {:type "array" :items {:type "string"} :description "Argv gate command run inside tx; non-zero exit rolls back all files automatically"}
                               "dry_run" {:type "boolean"}
                               "tx_id"   {:type "string"}}
                  :required ["action"]}}

   {:name        "wb_memory"
    :description "Durable ECR2 (:paged-ranges) bitemporal Datom working memory + unified code graph + append-only .ec.org session transcript. Actions: 'assert' (supports valid_from/valid_to epoch ms or ISO-8601), 'query' (filters, raw Datalog over facts/code.sym/wb.tx, as_of tx-time & valid_at valid-time), 'transcript' (inspect living .ec.org session cells)."
    :inputSchema {:type "object"
                  :properties {"action"     {:type "string" :enum ["assert" "query" "transcript"]}
                               "entity"     {:type "string"}
                               "attr"       {:type "string"}
                               "value"      {}
                               "tags"       {:type "array" :items {:type "string"}}
                               "source"     {:type "string"}
                               "confidence" {:type "number"}
                               "facts"      {:type "array"}
                               "valid_from" {:description "Valid-time start (epoch ms or ISO-8601 string)"}
                               "valid_to"   {:description "Valid-time end (epoch ms or ISO-8601 string)"}
                               "tag"        {:type "string"}
                               "search"     {:type "string"}
                               "query"      {:type "string" :description "Raw Datalog query over facts, :code.sym/*, or :wb.tx/*"}
                               "as_of"      {:type "integer"}
                               "valid_at"   {:description "Valid-time instant (epoch ms or ISO-8601 string)"}
                               "limit"      {:type "integer"}}
                  :required ["action"]}}

   {:name        "wb_reason"
    :description "Honest exact reasoning: mode='prove' (certified Bool/linear-Int proofs via logic.proof), mode='search' (uKanren relational search), mode='partition' (exact integer branch-and-bound for <=14 items/<=6 bins, or honestly labeled exact-Ratio LPT heuristic for larger inputs)."
    :inputSchema {:type "object"
                  :properties {"mode"      {:type "string" :enum ["prove" "search" "partition"]}
                               "statement" {:type "string"}
                               "code"      {:type "string"}
                               "bins"      {:type "integer"}
                               "items"     {:type "array"}
                               "weights"   {:type "array"}
                               "nodes"     {:type "integer"}
                               "rows"      {:type "integer"}}
                  :required ["mode"]}}])

(defn open-workbench!
  "Initialize polyglot workbench state attached to a `dev.mcp.server` handle.
   Loads the `wb` prelude (including `#json`, `#d`, `#time` data readers) into
   the realm's initial namespace."
  [root init-ns opts]
  (let [mem-only? (boolean (:memory-only? opts))
        sdir (or (:dir opts) (default-state-dir root))
        mem (open-memory! sdir mem-only?)
        tpath (when-not mem-only? (str sdir "/session.ec.org"))
        header (str "#+title: Enchant Workbench Session (" (or root ".") ")\n\n")]
    (when (and tpath (not (ec.io.files/exists? tpath)))
      (ec.io.files/write tpath header))
    (let [wb {:root (or root ".")
              :dir (when-not mem-only? sdir)
              :memory mem
              :tx-log (atom {})
              :cell-seq (atom 0)
              :transcript-path tpath
              :transcript-buf (atom header)}]
      (reset! active-wb wb)
      (let [r (ec.eval/eval-captured (or init-ns "user") (str "(do\n" workbench-prelude "\n)"))]
        (when-not (:ok r)
          (close-memory! mem)
          (throw (ex-info (str "workbench prelude failed: " (:error r)) r))))
      wb)))

(defn close-workbench!
  "Checkpoint and close the workbench's durable ECR2 Datom store."
  [wb]
  (when wb
    (when (= @active-wb wb) (reset! active-wb nil))
    (close-memory! (:memory wb)))
  :ok)

(defn call-tool!
  "Dispatch `wb_code`, `wb_memory`, or `wb_reason` against `wb`."
  [wb tool-name args]
  (let [a (or args {})]
    (case tool-name
      "wb_code"   (handle-code! wb a)
      "wb_memory" (case (str (or (get a "action") "query"))
                    "assert"     (assert-facts! (:memory wb) a)
                    "query"      (query-memory (:memory wb) a)
                    "transcript" (transcript-summary wb)
                    {:ok false :error (str "unknown wb_memory action: " (get a "action"))})
      "wb_reason" (handle-reason! a)
      {:ok false :error (str "unknown workbench tool: " tool-name)})))
