; document/xberg-native.bl — Pure-Erlang NIF loader & Elixir-free carrier builder for xberg.
;
; Upstream xberg publishes precompiled BEAM NIF shared libraries
; (`libxberg_nif-v<ver>-nif-2.16-<target>.so`) via GitHub Releases, compiled
; with rustler against the Erlang NIF C ABI. The `.so` itself has ZERO runtime
; dependency on Elixir: `extract_async/2` accepts plain JSON binaries, and
; Rustler `NifStruct` returns are ordinary Erlang maps with `'__struct__'` keys.
;
; Why Elixir used to be dragged in: `rustler::init!("Elixir.Xberg.Native", ...)`
; requires ERTS `erlang:load_nif/2` to be called from a BEAM module whose atom
; is `'Elixir.Xberg.Native'` AND which defines a stub for every entry in the
; NIF's `ErlNifFunc[]` table.
;
; This namespace eliminates Elixir, Mix, Jason, and RustlerPrecompiled entirely:
;   1. Reads the NIF export list from either:
;      - upstream's `packages/elixir/lib/xberg/native.ex` text (plain regex, no Elixir),
;      - an existing `Elixir.Xberg.Native.beam` via OTP `:beam_lib/chunks`, or
;      - a vector of `[name arity]` pairs (e.g. from a committed manifest).
;   2. Synthesizes pure-Erlang abstract forms for `'Elixir.Xberg.Native'` (with
;      `-on_load(init/0)` calling `erlang:load_nif/2`) and a thin pure-Erlang
;      `'Elixir.Xberg'` facade implementing the entrypoints `document.xberg`
;      uses (`list_supported_formats/0`, `list_renderers/0`,
;      `list_document_extractors/0`, `list_ocr_backends/0`, `doctor/0..1`,
;      `extract_async/2`).
;   3. Compiles both directly to `.beam` in-VM using OTP's built-in `:compile`
;      module (no `elixir`, no `mix`, not even external `erlc` required) and
;      writes a pure-Erlang OTP `xberg.app` file + `priv/native/*.so`.

(ns document.xberg-native
  (:require [bl.json :as json]))

;; ── Helpers for Erlang abstract forms ────────────────────────────────────────

(defn- proper-list
  "Force any Beam Lisp sequence/vector into a strict proper Erlang list."
  [xs]
  (to-list (into [] xs)))

(defn- erl-atom [line a]
  (tuple :atom line (if (string? a) (ec.data.codec/string-to-atom a) a)))

(defn- erl-var [line s]
  (tuple :var line (ec.data.codec/string-to-atom s)))

(defn- erl-int [line n]
  (tuple :integer line n))

(defn- erl-str [line s]
  (tuple :string line (ec.data.bytes/to-list (str s))))

(defn- erl-nil [line]
  (tuple :nil line))

(defn- erl-cons [line h t]
  (tuple :cons line h t))

(defn- erl-list [line xs]
  (reduce (fn [acc x] (erl-cons line x acc))
          (erl-nil line)
          (reverse (proper-list xs))))

(defn- erl-call [line mod fun args]
  (tuple :call line
         (tuple :remote line (erl-atom line mod) (erl-atom line fun))
         (proper-list args)))

(defn- erl-match [line lhs rhs]
  (tuple :match line lhs rhs))

(defn- erl-clause [line pats guards body]
  (tuple :clause line (proper-list pats) (proper-list guards) (proper-list body)))

(defn- erl-fun [line name arity clauses]
  (tuple :function line
         (if (string? name) (ec.data.codec/string-to-atom name) name)
         arity
         (proper-list clauses)))

(defn- erl-attr [line tag val]
  (tuple :attribute line tag val))

;; ── Export discovery (zero Elixir) ───────────────────────────────────────────

(def ^:private EXCLUDED-EXPORTS
  #{:module_info :__info__ :init :__rustler_precompiled_config__})

(defn exports-from-native-ex
  "Parse NIF function `[name arity]` pairs directly from upstream
   `packages/elixir/lib/xberg/native.ex` source text — pure text scan, no Elixir."
  [source-text]
  (let [re (Regex/compile! "(?m)^\\s*def\\s+([a-z][a-zA-Z0-9_?!]*)\\s*(?:\\(([^)]*)\\))?\\s*,\\s*do:\\s*:erlang\\.nif_error\\(:nif_not_loaded\\)")
        matches (Regex/scan re (str source-text))]
    (vec
      (distinct
        (for [m (proper-list matches)
              :let [nm (nth m 1)
                    args-str (if (> (count m) 2) (String/trim (str (nth m 2))) "")
                    arity (if (= "" args-str)
                            0
                            (count (String/split args-str ",")))]
              :when (not (contains? EXCLUDED-EXPORTS (ec.data.codec/string-to-atom nm)))]
          [nm arity])))))

(defn exports-from-beam
  "Read NIF `[name arity]` pairs from an existing `Elixir.Xberg.Native.beam` via
   OTP `:beam_lib/chunks` (for migrating a local carrier off Elixir)."
  [beam-path]
  (let [r (ec.core.functions/apply :beam_lib :chunks
                        (list (ec.data.bytes/to-list (str beam-path)) (list :exports)))]
    (if (and (ec.core.types/tuple? r) (ec.core.compare/equivalent? :ok (ec.core.collections.tuple/element-at-1 1 r)))
      (let [chunks (ec.core.collections.tuple/element-at-1 2 (ec.core.collections.tuple/element-at-1 2 r))
            exps (ec.core.collections.tuple/element-at-1 2 (first (proper-list chunks)))]
        (vec
          (for [pair (proper-list exps)
                :let [a (ec.core.collections.tuple/element-at-1 1 pair)
                      ar (ec.core.collections.tuple/element-at-1 2 pair)]
                :when (not (contains? EXCLUDED-EXPORTS a))]
            [(ec.data.codec/atom-to-string a) ar])))
      (throw (ex-info (str "beam_lib failed to read exports from " beam-path) {:result r})))))

;; ── Pure-Erlang AST generation ───────────────────────────────────────────────

(defn- nif-stem
  "Strip `.so` / `.dll` / `.dylib` suffix from a NIF library filename for
   `erlang:load_nif/2`, which appends the platform extension automatically."
  [filename]
  (let [b (Path/basename (str filename))]
    (cond
      (String/ends_with? b ".so") (subs b 0 (- (count b) 3))
      (String/ends_with? b ".dll") (subs b 0 (- (count b) 4))
      (String/ends_with? b ".dylib") (subs b 0 (- (count b) 6))
      :else b)))

(defn native-forms
  "Synthesize pure-Erlang abstract forms for `'Elixir.Xberg.Native'`.
   `-on_load(init/0)` resolves the `.so` from `XBERG_NIF_PATH` (override) or
   `code:priv_dir(xberg)/native/<nif-stem>`, and stubs every NIF function."
  [exports so-stem]
  (let [exp-list (into [(tuple :init 0)]
                       (mapv (fn [[nm ar]] (tuple (ec.data.codec/string-to-atom nm) ar)) exports))
        default-path (erl-call 5 :filename :join
                               [(erl-list 5 [(erl-call 5 :code :priv_dir [(erl-atom 5 :xberg)])
                                             (erl-str 5 "native")
                                             (erl-str 5 so-stem)])])
        init-body [(erl-match 4 (erl-var 4 "Path")
                              (tuple :case 4
                                     (erl-call 4 :os :getenv [(erl-str 4 "XBERG_NIF_PATH")])
                                     (proper-list
                                       [(erl-clause 5 [(erl-atom 5 :false)] [] [default-path])
                                        (erl-clause 6 [(erl-nil 6)] [] [default-path])
                                        (erl-clause 7 [(erl-var 7 "Env")] [] [(erl-var 7 "Env")])])))
                   (erl-call 8 :erlang :load_nif [(erl-var 8 "Path") (erl-int 8 0)])]
        init-fn (erl-fun 4 :init 0 [(erl-clause 4 [] [] init-body)])
        stub-fns (vec
                   (map-indexed
                     (fn [i [nm ar]]
                       (let [line (+ 10 i)
                             args (mapv (fn [j] (erl-var line (str "_A" j))) (range ar))
                             body [(erl-call line :erlang :nif_error [(erl-atom line :nif_not_loaded)])]]
                         (erl-fun line nm ar [(erl-clause line args [] body)])))
                     exports))]
    (vec
      (concat
        [(erl-attr 1 :file (tuple (ec.data.bytes/to-list "Elixir.Xberg.Native.erl") 1))
         (erl-attr 2 :module (ec.data.codec/string-to-atom "Elixir.Xberg.Native"))
         (erl-attr 3 :export (proper-list exp-list))
         (erl-attr 3 :on_load (tuple :init 0))
         init-fn]
        stub-fns
        [(tuple :eof (+ 10 (count exports)))]))))

(defn- forward-fn [line fname arity native-fname]
  (let [args (mapv (fn [j] (erl-var line (str "A" j))) (range arity))
        call (erl-call line (ec.data.codec/string-to-atom "Elixir.Xberg.Native")
                       (ec.data.codec/string-to-atom native-fname) args)]
    (erl-fun line fname arity [(erl-clause line args [] [call])])))

(defn facade-forms
  "Synthesize pure-Erlang abstract forms for `'Elixir.Xberg'` — the thin,
   Elixir-free facade required by `document.xberg` and direct BEAM callers.
   Only wraps the actual native calls; no Jason, no Elixir structs, no Mix."
  [exports]
  (let [have (into #{} (mapv (fn [[nm ar]] [(str nm) ar]) exports))
        has? (fn [nm ar] (contains? have [nm ar]))
        zero-forwards (filterv (fn [[f _]] (has? f 0))
                               [["list_supported_formats" "list_supported_formats"]
                                ["list_renderers" "list_renderers"]
                                ["list_document_extractors" "list_document_extractors"]
                                ["list_ocr_backends" "list_ocr_backends"]
                                ["list_ocr_backend_capabilities" "list_ocr_backend_capabilities"]
                                ["list_embedding_backends" "list_embedding_backends"]
                                ["list_post_processors" "list_post_processors"]
                                ["list_validators" "list_validators"]])
        extra-defs
        (cond-> []
          (has? "extract_async" 2)
          (conj [:extract_async 2 (forward-fn 30 "extract_async" 2 "extract_async")])

          (has? "extract_batch_async" 2)
          (conj [:extract_batch_async 2 (forward-fn 31 "extract_batch_async" 2 "extract_batch_async")])

          (has? "list_ocr_backend_capabilities_for" 1)
          (conj [:list_ocr_backend_capabilities_for 1
                 (forward-fn 32 "list_ocr_backend_capabilities_for" 1 "list_ocr_backend_capabilities_for")])

          (has? "doctor" 1)
          (conj [:doctor 1 (forward-fn 33 "doctor" 1 "doctor")]
                [:doctor 0 (erl-fun 34 :doctor 0
                             [(erl-clause 34 [] []
                                [(erl-call 34 (ec.data.codec/string-to-atom "Elixir.Xberg.Native")
                                           :doctor [(erl-atom 34 :nil)])])])])

          (has? "extractionconfig_validate" 1)
          (conj [:validate_config 1 (forward-fn 35 "validate_config" 1 "extractionconfig_validate")]))
        marker-fn (erl-fun 40 :pure_erlang 0 [(erl-clause 40 [] [] [(erl-atom 40 :true)])])
        exp-list (vec
                   (concat
                     [(tuple :pure_erlang 0)]
                     (mapv (fn [[f _]] (tuple (ec.data.codec/string-to-atom f) 0)) zero-forwards)
                     (mapv (fn [[f ar _]] (tuple f ar)) extra-defs)))
        fn-forms (vec
                   (concat
                     [marker-fn]
                     (vec (map-indexed (fn [i [f nf]] (forward-fn (+ 10 i) f 0 nf)) zero-forwards))
                     (mapv (fn [[_ _ form]] form) extra-defs)))]
    (vec
      (concat
        [(erl-attr 1 :file (tuple (ec.data.bytes/to-list "Elixir.Xberg.erl") 1))
         (erl-attr 2 :module (ec.data.codec/string-to-atom "Elixir.Xberg"))
         (erl-attr 3 :export (proper-list exp-list))]
        fn-forms
        [(tuple :eof 50)]))))

(defn compile-forms!
  "Compile pure-Erlang abstract forms to `{:module mod :binary beam-bytes}`
   in-VM via OTP `:compile/forms`. Requires NO Elixir and NO external `erlc`."
  [forms]
  (let [r (ec.core.functions/apply :compile :forms (list (proper-list forms) (list :binary :return_errors)))]
    (if (and (ec.core.types/tuple? r) (ec.core.compare/equivalent? :ok (ec.core.collections.tuple/element-at-1 1 r)))
      {:module (ec.core.collections.tuple/element-at-1 2 r) :binary (ec.core.collections.tuple/element-at-1 3 r)}
      (throw (ex-info "Pure-Erlang NIF module compilation failed" {:result r})))))

;; ── Pure-Erlang OTP .app descriptor ──────────────────────────────────────────

(defn xberg-app-term
  "Standard OTP `.app` resource file — depends ONLY on `[kernel, stdlib]` (no
   Elixir, no Jason, no Rustler, no RustlerPrecompiled)."
  [version]
  (str "{application, xberg,\n"
       " [{description, \"Pure-Erlang NIF loader for Xberg (no Elixir)\"},\n"
       "  {vsn, \"" version "\"},\n"
       "  {modules, ['Elixir.Xberg', 'Elixir.Xberg.Native']},\n"
       "  {registered, []},\n"
       "  {applications, [kernel, stdlib]},\n"
       "  {env, [{pure_erlang, true}]}]}.\n"))

;; ── Carrier builder ──────────────────────────────────────────────────────────

(defn- find-nif-so [native-dir]
  (first
    (sort
      (filter (fn [f] (and (String/starts_with? f "libxberg_nif")
                           (String/ends_with? f ".so")))
              (proper-list (File/ls! native-dir))))))

(defn- infer-version [so-name]
  (let [m (Regex/run (Regex/compile! "libxberg_nif-v([0-9]+\\.[0-9]+\\.[0-9]+)") (str so-name))]
    (if (and m (> (count m) 1)) (nth m 1) "0.0.0")))

(defn- sha256-file [path]
  (str "sha256:" (String/downcase (Base/encode16 (crypto/hash :sha256 (File/read! path))))))

(defn build-carrier!
  "Build a standalone, Elixir-free BEAM carrier directory at `out-lib-dir`
   (layout: `<out-lib-dir>/xberg/{ebin,priv/native}`).

   Options:
     :native-dir   directory containing `libxberg_nif-*.so` (+ sibling `.so.*`)
     :out-lib-dir  output lib root (e.g. `vendor/librarium/xberg_native/_build/lib`)
     :exports      vector of `[name arity]` pairs (or supply `:native-ex-path` / `:from-beam`)
     :version      optional version string (inferred from `.so` filename if omitted)
     :copy-native? when true copy `.so` files instead of symlinking (default false)

   Returns `{:ok {:lib-dir :ebin-dir :priv-dir :version :so :nif-sha :exports :pure-erlang?}}`."
  [{:keys [native-dir out-lib-dir exports native-ex-path from-beam version copy-native?]}]
  (let [native-abs (Path/expand native-dir)
        so-name (find-nif-so native-abs)]
    (when-not so-name
      (throw (ex-info (str "no libxberg_nif*.so found in " native-abs) {:native-dir native-abs})))
    (let [exps (cond
                 (seq exports) exports
                 native-ex-path (exports-from-native-ex (File/read! native-ex-path))
                 from-beam (exports-from-beam from-beam)
                 :else (throw (ex-info "supply :exports, :native-ex-path, or :from-beam" {})))
          ver (or version (infer-version so-name))
          stem (nif-stem so-name)
          out-abs (Path/expand out-lib-dir)
          app-dir (Path/join (list out-abs "xberg"))
          ebin-dir (Path/join (list app-dir "ebin"))
          priv-native (Path/join (list app-dir "priv" "native"))]
      (File/mkdir_p ebin-dir)
      (File/mkdir_p priv-native)
      (let [native-bin (:binary (compile-forms! (native-forms exps stem)))
            facade-bin (:binary (compile-forms! (facade-forms exps)))]
        (File/write! (Path/join (list ebin-dir "Elixir.Xberg.Native.beam")) native-bin)
        (File/write! (Path/join (list ebin-dir "Elixir.Xberg.beam")) facade-bin)
        (File/write! (Path/join (list ebin-dir "xberg.app")) (xberg-app-term ver)))
      (doseq [f (proper-list (File/ls! native-abs))]
        (let [src (Path/join (list native-abs f))
              dst (Path/join (list priv-native f))]
          (when (or (File/regular? src) (File/exists? src))
            (when (File/exists? dst) (File/rm! dst))
            (if copy-native?
              (File/write! dst (File/read! src))
              (ec.core.functions/apply :file :make_symlink
                            (list (ec.data.bytes/to-list src)
                                  (ec.data.bytes/to-list dst)))))))
      (let [so-path (Path/join (list priv-native so-name))
            sha (sha256-file so-path)
            manifest {:carrier "pure-erlang-nif"
                      :elixir false
                      :version ver
                      :so so-name
                      :nif-sha sha
                      :export-count (count exps)}]
        (File/write! (Path/join (list app-dir "carrier.json")) (json/encode manifest))
        {:ok (assoc manifest
                    :lib-dir out-abs
                    :ebin-dir ebin-dir
                    :priv-dir priv-native)}))))

(defn carrier-info
  "Inspect a carrier `lib-dir` (e.g. `XBERG_RUNTIME`) without loading its NIF.
   Reports whether it is a pure-Erlang carrier (zero Elixir/Jason/Rustler deps)."
  [lib-dir]
  (let [d (Path/expand (str lib-dir))
        xberg-ebin (Path/join (list d "xberg" "ebin"))
        has-xberg (and (File/exists? (Path/join (list xberg-ebin "Elixir.Xberg.beam")))
                       (File/exists? (Path/join (list xberg-ebin "Elixir.Xberg.Native.beam"))))
        has-elixir-deps (or (File/exists? (Path/join (list d "jason")))
                            (File/exists? (Path/join (list d "rustler")))
                            (File/exists? (Path/join (list d "rustler_precompiled"))))
        manifest-path (Path/join (list d "xberg" "carrier.json"))
        manifest (when (File/exists? manifest-path)
                   (try (json/decode (File/read! manifest-path) {:keys :keyword}) (catch _ nil)))
        priv-native (Path/join (list d "xberg" "priv" "native"))
        so-name (when (File/dir? priv-native) (find-nif-so priv-native))]
    {:lib-dir d
     :valid? (boolean (and has-xberg so-name))
     :pure-erlang? (boolean (and has-xberg (not has-elixir-deps)))
     :has-elixir-deps? (boolean has-elixir-deps)
     :version (or (:version manifest) (when so-name (infer-version so-name)))
     :so so-name
     :nif-sha (or (:nif-sha manifest)
                  (when so-name (sha256-file (Path/join (list priv-native so-name)))))
     :export-count (:export-count manifest)}))

(defn load-carrier!
  "Add a pure-Erlang carrier `lib-dir` to the BEAM code path, load `:xberg`,
   and verify the NIF is live. Returns `{:ok info}` or `{:error msg}`."
  [lib-dir]
  (let [info (carrier-info lib-dir)]
    (if-not (:valid? info)
      {:error (str "not a valid xberg carrier: " lib-dir)}
      (let [ebin (Path/join (list (:lib-dir info) "xberg" "ebin"))]
        (ec.core.functions/apply :code :add_patha (list (ec.data.bytes/to-list ebin)))
        (try (ec.core.functions/apply :application :load (list :xberg)) (catch _ :ok))
        (try
          (let [fmts (ec.core.functions/apply (ec.data.codec/string-to-atom "Elixir.Xberg") :list_supported_formats (list))]
            {:ok (assoc info :loaded? true :format-count (count (proper-list fmts)))})
          (catch e
            {:error (str "pure-Erlang xberg NIF failed to load: " (try (:message e) (catch _ (str e))))}))))))
