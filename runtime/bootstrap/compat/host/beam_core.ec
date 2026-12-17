;; Core BEAM/Elixir compatibility adapters (loaded on boot)

(ns bl.json)
(defn- key-convert [v mode]
  (cond
    (= mode :string) v
    (map? v) (reduce (fn [m [k val]]
                       (assoc m (if (string? k) (keyword k) k) (key-convert val mode)))
                     {} (seq v))
    (vector? v) (mapv (fn [x] (key-convert x mode)) v)
    :else v))
(defn encode
  ([v] (ec.data.json/encode v))
  ([v _opts] (ec.data.json/encode v)))
(defn decode
  ([s] (ec.data.json/decode s))
  ([s opts]
   (let [res (ec.data.json/decode s)
         mode (if (map? opts) (or (:keys opts) :string) :string)]
     (if (= mode :string) res (key-convert res mode)))))
(defn try-encode [v] (try [:ok (ec.data.json/encode v)] (catch e [:error (ex-message e)])))
(defn try-decode
  ([s] (try [:ok (decode s)] (catch e [:error (ex-message e)])))
  ([s opts] (try [:ok (decode s opts)] (catch e [:error (ex-message e)]))))

(ns Jason)
(defn encode! [v] (ec.data.json/encode v))
(defn decode! [s] (ec.data.json/decode s))
(defn encode [v] (try [:ok (ec.data.json/encode v)] (catch e [:error (ex-message e)])))
(defn decode [s] (try [:ok (ec.data.json/decode s)] (catch e [:error (ex-message e)])))

(ns filename)
(defn basename [p] (ec.io.path/basename p))

(ns Path)
(defn join
  ([parts] (ec.io.path/join parts))
  ([a b] (ec.io.path/join a b))
  ([a b & more] (apply ec.io.path/join a b more)))
(defn basename [p] (ec.io.path/basename p))
(defn dirname [p] (ec.io.path/dirname p))
(defn rootname
  ([p] (ec.io.path/rootname p))
  ([p ext] (ec.io.path/rootname p ext)))
(defn expand
  ([p] (ec.io.path/expand p))
  ([p base] (ec.io.path/expand p base)))
(defn wildcard [pat] (ec.io.path/wildcard pat))
(defn relative_to [p cwd]
  (let [ap (ec.io.path/expand p)
        ac (ec.io.path/expand cwd)
        pref (if (ec.str/ends-with? ac "/") ac (str ac "/"))]
    (cond
      (= ap ac) "."
      (ec.str/starts-with? ap pref) (subs ap (count pref))
      :else p)))

(ns File)
(defn read! [p] (ec.io.files/read p))
;; {:ok value} / {:error reason} results are tuples, as on BEAM, so code that
;; compares with (tuple :ok bytes) or reads them with elem/second agrees on both.
(defn read [p] (try (tuple :ok (ec.io.files/read p)) (catch e (tuple :error (ex-message e)))))
(defn write!
  ([p data] (ec.io.files/write p data))
  ([p data opts]
   (if (and (or (list? opts) (vector? opts) (seq? opts)) (some #(= :append %) opts))
     (ec.io.files/append p data)
     (ec.io.files/write p data))))
(defn write
  ([p data] (try (ec.io.files/write p data) (catch e (tuple :error (ex-message e)))))
  ([p data opts]
   (try
     (if (and (or (list? opts) (vector? opts) (seq? opts)) (some #(= :append %) opts))
       (ec.io.files/append p data)
       (ec.io.files/write p data))
     (catch e (tuple :error (ex-message e))))))
(defn exists? [p] (ec.io.files/exists? p))
(defn dir? [p] (ec.io.files/dir? p))
(defn regular? [p] (ec.io.files/file? p))
(defn ls! [p] (ec.io.files/ls p))
(defn ls [p] (try (tuple :ok (ec.io.files/ls p)) (catch e (tuple :error (ex-message e)))))
(defn mkdir_p! [p] (ec.io.files/mkdir-p p))
(defn mkdir_p [p] (try (ec.io.files/mkdir-p p) (catch e (tuple :error (ex-message e)))))
(defn rm [p] (ec.io.files/rm p))
(defn rm! [p] (let [r (ec.io.files/rm p)] (if (= r :ok) :ok (throw (ex-info (str "File/rm! failed: " p) {:path p})))))
(defn rename [a b] (ec.io.files/rename a b))
(defn rename! [a b] (let [r (ec.io.files/rename a b)] (if (= r :ok) :ok (throw (ex-info (str "File/rename! failed: " a) {:src a :dst b})))))
(defn stat [p] (let [[st m] (ec.io.files/stat p)] (tuple st m)))
(defn stat! [p] (let [[st m] (ec.io.files/stat p)] (if (= st :ok) m (throw (ex-info (str "File/stat! failed: " p) {:path p})))))
(defn lstat [p] (let [[st m] (ec.io.files/lstat p)] (tuple st m)))
(defn lstat! [p] (let [[st m] (ec.io.files/lstat p)] (if (= st :ok) m (throw (ex-info (str "File/lstat! failed: " p) {:path p})))))
(defn read_link [p] (let [[st m] (ec.io.files/read-link p)] (tuple st m)))
(defn mkdir [p]
  (if (ec.io.files/exists? p)
    (tuple :error :eexist)
    (try (ec.io.files/mkdir p) :ok (catch e (tuple :error (ex-message e))))))
(defn ln_s [target link] (ec.io.files/symlink target link))
(defn chmod! [p mode] (ec.io.files/chmod p mode))
(defn chmod [p mode] (try (ec.io.files/chmod p mode) :ok (catch e (tuple :error (ex-message e)))))
(defn cwd! [] (ec.sys/cwd))
(defn stream!
  ([p] (ec.io.files/read-lines p))
  ([p _modes] (ec.io.files/read-lines p)))
(defn open! [p & _modes] p)
(defn close [_f] :ok)

(ns String)
(defn trim [s] (ec.str/trim s))
(defn trim_leading [s] (ec.str/trim-left s))
(defn trim_trailing
  ([s] (ec.str/trim-right s))
  ([s suffix]
   (let [ss (str s) sf (str suffix)]
     (if (ec.str/ends-with? ss sf)
       (ec.str/subs ss 0 (- (count ss) (count sf)))
       ss))))
(defn downcase [s] (ec.str/downcase s))
(defn upcase [s] (ec.str/upcase s))
(defn split
  ([s] (ec.str/split s))
  ([s sep] (ec.str/split s sep))
  ([s sep opts]
   (let [m (cond
             (map? opts) opts
             (or (list? opts) (vector? opts) (seq? opts))
             (reduce (fn [acc item]
                       (cond
                         (tuple? item) (assoc acc (elem item 0) (elem item 1))
                         (and (vector? item) (>= (count item) 2)) (assoc acc (first item) (second item))
                         :else acc))
                     {} opts)
             :else opts)]
     (ec.str/split s sep m))))
(defn replace
  ([s pat rep]
   (if (string? pat)
     (ec.str/replace s pat rep)
     (ec.re/replace pat s rep true)))
  ([s pat rep opts]
   (if (string? pat)
     (ec.str/replace s pat rep opts)
     (let [g (if (map? opts) (not= false (:global opts)) true)]
       (ec.re/replace pat s rep g)))))
(defn starts_with? [s prefix] (ec.str/starts-with? s prefix))
(defn ends_with? [s suffix] (ec.str/ends-with? s suffix))
(defn contains? [s sub] (ec.str/contains? s sub))
(defn to_charlist [s] (ec.str/codepoints s))
(defn graphemes [s] (ec.str/graphemes s))
(defn codepoints [s] (ec.str/graphemes s))
(defn length [s] (ec.str/length s))
;; A negative start counts from the end, as in both arities of
;; ec.str/slice and in the tier's StrSlice opcodes.
(defn slice
  ([s start len] (ec.str/slice s start len))
  ([s start] (ec.str/slice s start)))
(defn last [s] (ec.str/last s))
(defn to_atom [s] (keyword (str s)))
(defn valid? [s] (string? s))

(ns Regex)
(defn compile!
  ([pat] (ec.re/compile pat))
  ([pat opts] (ec.re/compile pat opts)))
(defn match? [re s] (ec.re/match? re s))
(defn run
  ([re s] (ec.re/find re s))
  ([re s opts]
   (let [pairs (if (map? opts) (map (fn [[k v]] (tuple k v)) (seq opts)) opts)
         idx? (some (fn [o] (and (tuple? o) (= :return (elem o 0)) (= :index (elem o 1)))) pairs)]
     (if idx? (ec.re/find-index re s) (ec.re/find re s)))))
(defn scan [re s] (ec.re/scan re s))
(defn replace
  ([re s rep] (ec.re/replace re s rep true))
  ([re s rep opts]
   (let [global? (if (map? opts) (not= false (:global opts)) true)]
     (ec.re/replace re s rep global?))))
(defn split
  ([re s] (ec.re/split re s))
  ([re s opts]
   (let [m (cond
             (map? opts) opts
             (or (list? opts) (vector? opts) (seq? opts))
             (reduce (fn [acc item]
                       (if (tuple? item)
                         (assoc acc (elem item 0) (elem item 1))
                         acc))
                     {} opts)
             :else {})]
     (ec.re/split re s m))))

(ns System)
(defn get_env
  ([] (ec.sys/envs))
  ([k] (ec.sys/env k))
  ([k default] (ec.sys/env k default)))
(defn fetch_env! [k] (ec.sys/fetch-env! k))
(defn argv [] (ec.sys/argv))
(defn find_executable [prog] (ec.sys/find-exec prog))
(defn cmd
  ([prog args] (let [r (ec.sys/cmd prog args {})] (tuple (first r) (second r))))
  ([prog args opts]
   (let [m (cond
             (map? opts) opts
             (seq? opts) (reduce (fn [acc item]
                                   (if (and (or (vector? item) (tuple? item)) (>= (count item) 2))
                                     (assoc acc (first item) (second item))
                                     acc))
                                 {} opts)
             :else {})
         r (ec.sys/cmd prog args m)]
     (tuple (first r) (second r)))))
(defn monotonic_time
  ([] (ec.core.time/monotonic :nanosecond))
  ([unit] (ec.core.time/monotonic unit)))
(defn system_time
  ([] (ec.core.time/unix-now :nanosecond))
  ([unit] (ec.core.time/unix-now unit)))
(defn os_time
  ([] (ec.core.time/unix-now :nanosecond))
  ([unit] (ec.core.time/unix-now unit)))
(defn halt
  ([] (ec.sys/exit 0))
  ([code] (ec.sys/exit code)))

(ns IO)
(defn write
  ([s] (ec.sys/write-out s))
  ([dev s]
   (if (= dev :stderr)
     (ec.sys/write-err s)
     (ec.sys/write-out s))))
(defn binwrite
  ([s] (ec.sys/write-out s))
  ([dev s] (write dev s)))
(defn puts [s] (ec.sys/write-out (str s "\n")))
(defn read
  ([mode] (read :stdio mode))
  ([_dev mode]
   (if (= mode :line)
     (ec.io/read-line)
     (ec.io/read-line))))

(ns Base)
(defn encode16
  ([data] (ec.io.crypto/hex-encode data :upper))
  ([data opts]
   (let [case-opt (cond
                    (map? opts) (:case opts)
                    (seq? opts) (some (fn [x] (when (or (vector? x) (tuple? x)) (let [k (if (tuple? x) (elem x 0) (first x)) v (if (tuple? x) (elem x 1) (second x))] (when (= :case k) v)))) opts)
                    :else :upper)]
     (ec.io.crypto/hex-encode data (or case-opt :upper)))))
(defn encode64 [data] (ec.io.crypto/b64-encode data))
(defn decode64! [s] (ec.io.crypto/b64-decode s))
(defn decode64 [s] (try [:ok (ec.io.crypto/b64-decode s)] (catch _ :error)))

(ns crypto)
(defn hash [_alg data] (ec.io.crypto/sha256 data))
(defn hash_init [_alg] (ec.io.crypto/hash-init))
(defn hash_update [ctx data] (ec.io.crypto/hash-update ctx data))
(defn hash_final [ctx] (ec.io.crypto/hash-final ctx))

(ns DateTime)
(defn from_unix
  ([ts] (ec.core.time/from-unix ts :second))
  ([ts unit] (ec.core.time/from-unix ts unit)))
(defn to_unix
  ([dt] (ec.core.time/to-unix dt :second))
  ([dt unit] (ec.core.time/to-unix dt unit)))
(defn from_iso8601 [s] (ec.core.time/from-iso8601 s))

(ns Calendar)
(defn strftime [dt fmt] (ec.core.time/strftime dt fmt))

(ns Integer)
(defn parse
  ([s] (ec.str/parse-int s 10))
  ([s base] (ec.str/parse-int s base)))
(defn to_string
  ([n] (ec.str/int-to-str n 10))
  ([n base] (ec.str/int-to-str n base)))

(ns Enum)
(defn take [coll n] (vec (core/take n coll)))
(defn join
  ([coll] (join coll ""))
  ([coll sep]
   (let [xs (vec (or coll []))]
     (if (core/empty? xs)
       ""
       (core/reduce (fn [acc x] (str acc sep x)) (str (first xs)) (rest xs))))))
(defn uniq [coll] (vec (distinct coll)))
(defn to_list [coll] (apply list coll))

(ns Process)
(defn sleep [ms] (ec.system.process/sleep ms))
(defn whereis [nm] (ec.system.process/whereis nm))
(defn send_after [pid msg ms] (ec.system.process/send-after pid msg ms))
(defn alive? [pid]
  (cond
    (nil? pid) false
    (ec.system.process/pid? pid) (ec.system.process/alive? pid)
    (and (map? pid) (= :ec.http/server (:__type pid))) (ec.http/server-alive? pid)
    :else false))
(defn monitor [pid] (ec.system.process/monitor pid))
(defn demonitor
  ([ref] (ec.system.process/demonitor ref))
  ([ref _opts] (ec.system.process/demonitor ref)))
(defn get
  ([k] (ec.system.process/pdict-get k))
  ([k default] (ec.system.process/pdict-get k default)))
(defn put [k v] (ec.system.process/pdict-put k v))
(defn delete [k] (ec.system.process/pdict-delete k))

(ns ets)
(def ^:private __ets_owners (ec.table/new :__ec_ets_owners__))
(defn whereis [nm] (ec.table/whereis nm))
(defn new [nm opts]
  (let [named? (and (or (list? opts) (vector? opts) (seq? opts))
                    (some #(= :named_table %) opts))
        tab (if named?
              (ec.table/new nm)
              (ec.table/new-anon (name nm)))]
    (ec.table/put __ets_owners tab (ec.system.process/self))
    tab))
(defn give_away [tab pid gift]
  (ec.table/put __ets_owners tab pid)
  (try (ec.system.process/send pid (tuple :"ETS-TRANSFER" tab (ec.system.process/self) gift)) (catch _ nil))
  true)
(defn info
  ([tab]
   (let [sz (ec.table/size tab)]
     (if (= sz :undefined)
       :undefined
       (list (tuple :size sz) (tuple :name tab) (tuple :type :ordered_set)
             (tuple :owner (or (ec.table/get __ets_owners tab nil) (ec.system.process/self)))
             (tuple :memory (* 64 (inc sz)))))))
  ([tab item]
   (let [sz (ec.table/size tab)]
     (if (= sz :undefined)
       :undefined
       (case item
         :size sz
         :name tab
         :type :ordered_set
         :memory (* 64 (inc sz))
         :owner (or (ec.table/get __ets_owners tab nil) (ec.system.process/self))
         :protection :public
         :undefined)))))
(defn- insert-one [tab row]
  (let [k (if (tuple? row) (elem row 0) (ec.core.collections.seq/first row))
        full (if (tuple? row) row (apply tuple row))]
    (ec.table/put tab k full)))
(defn insert [tab obj]
  (if (or (list? obj) (vector? obj) (seq? obj))
    (do (doseq [row obj] (insert-one tab row)) true)
    (do (insert-one tab obj) true)))
(defn insert_new [tab obj]
  (let [row (if (or (list? obj) (vector? obj) (seq? obj)) (ec.core.collections.seq/first obj) obj)
        k (if (tuple? row) (elem row 0) (ec.core.collections.seq/first row))
        full (if (tuple? row) row (apply tuple row))]
    (ec.table/put-new tab k full)))
(defn lookup [tab k]
  (let [v (ec.table/get tab k :__ets_miss__)]
    (if (= v :__ets_miss__)
      '()
      (list (if (tuple? v) v (tuple k v))))))
(defn take [tab k]
  (if-let [v (ec.table/take tab k)]
    (list (if (tuple? v) v (tuple k v)))
    '()))
(defn member [tab k]
  (not= :__ets_miss__ (ec.table/get tab k :__ets_miss__)))
(defn delete
  ([tab] (ec.table/delete __ets_owners tab) (ec.table/drop tab) true)
  ([tab k] (ec.table/delete tab k) true))
(defn delete_all_objects [tab] (ec.table/clear tab) true)
(defn delete_object [tab obj]
  (let [k (if (tuple? obj) (elem obj 0) (ec.core.collections.seq/first obj))
        cur (ec.table/get tab k :__ets_miss__)]
    (when (= cur obj) (ec.table/delete tab k))
    true))
(defn first [tab] (ec.table/first tab))
(defn last [tab] (ec.table/last tab))
(defn next [tab k] (ec.table/next tab k))
(defn prev [tab k] (ec.table/prev tab k))
(defn update_counter
  ([tab k op] (update_counter tab k op nil))
  ([tab k op default-row]
   (let [cur (ec.table/get tab k :__ets_miss__)
         row (if (= cur :__ets_miss__)
               (or default-row (tuple k 0))
               (if (tuple? cur) cur (tuple k cur)))
         pos (if (tuple? op) (dec (elem op 0)) 1)
         inc-by (if (tuple? op) (elem op 1) op)
         prev-n (or (elem row pos) 0)
         next-n (+ prev-n inc-by)
         elems (vec (ec.core.collections.tuple/to-list row))
         new-row (apply tuple (assoc elems pos next-n))]
     (ec.table/put tab k new-row)
     next-n)))
(defn update_element [tab k spec]
  (let [cur (ec.table/get tab k :__ets_miss__)]
    (if (= cur :__ets_miss__)
      false
      (let [row (if (tuple? cur) cur (tuple k cur))
            elems (vec (ec.core.collections.tuple/to-list row))
            specs (if (tuple? spec) [spec] (vec spec))
            updated (reduce (fn [v sp] (assoc v (dec (elem sp 0)) (elem sp 1))) elems specs)]
        (ec.table/put tab k (apply tuple updated))
        true))))
(defn tab2list [tab]
  (apply list (map (fn [pair]
                     (let [v (elem pair 1)]
                       (if (tuple? v) v pair)))
                   (ec.table/entries tab))))

(ns BeamLisp)
(defn argv [] (ec.sys/argv))

(ns BeamLisp.AOTCache)
(defn compiler_key [] "enchant-native-0.1")

(ns BeamLisp.Loader)
(defn search_dirs [] (ec.sys/load-paths))
(defn source_path [ns-name] (ec.sys/source-path ns-name))
(defn ns_home [ns-name] (ec.io.path/dirname (or (ec.sys/source-path ns-name) ".")))
(defn ensure_loaded [ns-name] (ec.sys/ensure-loaded ns-name))
(defn source_content [ns-name] (when-let [p (ec.sys/source-path ns-name)] (ec.io.files/read p)))

(ns BeamLisp.Env)
(defn loaded_ns? [ns-name] (ec.sys/loaded-ns? ns-name))
(defn local_var? [ns-name var-name] (ec.ns/has-var? ns-name var-name))
(defn fetch! [ns-name var-name] (ec.ns/fetch ns-name var-name))
(defn fetch [ns-name var-name]
  (let [r (ec.ns/peek ns-name var-name)]
    (if (and (tuple? r) (= :ok (elem r 0))) r :error)))
(defn peek [ns-name var-name] (ec.ns/peek ns-name var-name))
(defn alias_target [ns-name alias-name] (ec.ns/alias-target ns-name alias-name))
(defn doc_string [_ns _sym] nil)
(defn callable_scope [identity]
  (let [scopes (ec.system.process/pdict-get :bl_callable_scopes)]
    (when (map? scopes)
      (get scopes identity))))
(defn with_callable_scope
  ([identity methods action]
   (with_callable_scope identity methods nil action))
  ([identity methods _dependencies action]
   (let [before (ec.system.process/pdict-get :bl_callable_scopes)
         next (assoc (if (map? before) before {}) identity methods)]
     (try
       (ec.system.process/pdict-put :bl_callable_scopes next)
       (action)
       (finally
         (if (nil? before)
           (ec.system.process/pdict-delete :bl_callable_scopes)
           (ec.system.process/pdict-put :bl_callable_scopes before)))))))

(ns Exception)
(defn message [e]
  (cond
    (string? e) e
    (and (map? e) (string? (:message e))) (:message e)
    (and (map? e) (some? (:message e))) (str (:message e))
    :else (str e)))

(ns Elixir.Exception)
(defn message [e] (Exception/message e))

(ns interop)
;; Native Enchant interop marker

(ns Map)
(defn delete [m k] (ec.map/dissoc m k))

(ns binary)
(defn split
  ([s pat] (ec.str/split s pat))
  ([s pat _opts] (ec.str/split s pat)))

(ns BeamLisp.Ns.Rt)
(defn map-multi [f c1 more-colls]
  (let [cs (mapv #(vec (or % [])) (cons c1 more-colls))]
    (loop [i 0 acc []]
      (if (every? #(< i (count %)) cs)
        (recur (inc i) (conj acc (apply f (mapv #(nth % i) cs))))
        acc))))

(ns BeamLisp.Refs)
(defn spawn_exec
  ([f] (ec.system.process/spawn f))
  ([f mode]
   (cond
     (= mode :monitor)
     (let [p (ec.system.process/spawn f)
           r (ec.system.process/monitor p)]
       [p r])
     (= mode :link) (ec.system.process/spawn f)
     (fn? mode) (ec.system.process/spawn mode)
     :else (ec.system.process/spawn f))))
(defn future_exec [f]
  (let [a (atom {:done false :val nil})]
    (ec.system.process/spawn (fn [] (reset! a {:done true :val (f)})))
    a))

(ns BeamLisp.LazySeq)
(defn share_callback [f] f)

(ns BeamLisp.LazyMemo)
(defn seen [] (atom #{}))
(defn seen_admit [seen-atom keys]
  (let [res (reduce
              (fn [[s flags] k]
                (if (contains? s k)
                  [s (conj flags false)]
                  [(conj s k) (conj flags true)]))
              [@seen-atom []]
              keys)]
    (reset! seen-atom (first res))
    (apply list (second res))))

(ns persistent_term)
(ec.table/new :__ec_persistent_term__)
(defn get
  ([k] (ec.table/get :__ec_persistent_term__ k nil))
  ([k default] (ec.table/get :__ec_persistent_term__ k default)))
(defn put [k v] (ec.table/put :__ec_persistent_term__ k v) :ok)
(defn erase [k] (ec.table/delete :__ec_persistent_term__ k))

(ns interop)
(defn ->json [v] (ec.data.json/encode v))
(defn from-json [s] (ec.data.json/decode s))

(ns BeamLisp.Record)
(defn record? [x] (and (map? x) (some? (:__type x))))
(defn record_module? [_] false)
(defn fields_of [x] (if (map? x) (vec (remove #(= % :__type) (keys x))) []))
(defn info [x] (when (record? x) {:type (:__type x) :fields (fields_of x)}))

(ns data.bounded-cache)
(defn footprint [x] (count (str x)))
(defn key-data
  ([x] x)
  ([x _depth] x))
(defn fingerprint [x] (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str x))))
(defn create [name & _opts] (ec.table/new name))
(defn ready! [name] (ec.table/new name) true)
(defn get [name k] (ec.table/get name k nil))
(defn lookup [name key revision]
  (ec.table/new name)
  (let [entry (ec.table/get name key nil)]
    (if (and (vector? entry) (= (first entry) revision))
      {:hit? true :value (second entry)}
      {:hit? false})))
(defn put!
  ([name k v] (ec.table/new name) (ec.table/put name k v) v)
  ([name k rev v] (ec.table/new name) (ec.table/put name k [rev v]) v)
  ([name k rev v & _opts] (ec.table/new name) (ec.table/put name k [rev v]) v))
(defn forget! [name key] (ec.table/new name) (ec.table/delete name key) true)
(defn computation-revision [revision _f] revision)
(defn value [name key revision f]
  (let [hit (lookup name key revision)]
    (if (:hit? hit)
      (:value hit)
      (let [v (f)]
        (when (< (ec.table/size name) 4096)
          (put! name key revision v))
        v))))
(defn key-identities [name] (apply list (ec.table/keys name)))
(defn stats [name] {:size (ec.table/size name) :bytes 0})
(defn clear! [name] (ec.table/clear name) :ok)

(ns BeamLisp.Reactive)
(defn derive [_deps f] {:__ec_derived_fn__ f})

(ns clojure.re)
(defn re-pattern [s] (ec.re/compile s))
(defn regex? [x] (ec.re/regex? x))
(defn re-quote-replacement [s] (ec.str/replace (ec.str/replace (str s) "\\" "\\\\") "$" "\\$"))
(defn re-find [re s] (core/re-find re s))
(defn re-matches [re s] (core/re-matches re s))
(defn re-seq [re s] (core/re-seq re s))

;; ============================================================================
;; 7. Phase 3 — Native Web, SSE, WebSockets, PubSub & LiveView Adapters
;; ============================================================================

(ns Phoenix.PubSub)
(defn subscribe [_server topic] (ec.pubsub/subscribe (str topic)))
(defn unsubscribe [_server topic] (ec.pubsub/unsubscribe (str topic)))
(defn broadcast [_server topic msg] (ec.pubsub/broadcast (str topic) msg) :ok)

(ns BeamLisp.Native.Datom.StoreFjall)
(defn __nif_loaded__ [] true)
(defn fjall_canonical_path [p] (ec.io.path/expand p))
(defn fjall_open [dir] (ec.data.store/open dir))
(defn fjall_write_admitted [_h] true)
(defn fjall_get [h k] (ec.data.store/get h k nil))
(defn fjall_put [h k v] (ec.data.store/put! h k v false) :ok)
(defn fjall_delete [h k] (ec.data.store/delete! h k false) :ok)
(defn fjall_cas [h k exp nv] (let [ok (ec.data.store/cas! h k exp nv)] (tuple ok (if ok nv (ec.data.store/get h k nil)))))
(defn fjall_commit [h ops] (ec.data.store/commit! h ops false) :ok)
(defn fjall_sync [h] (ec.data.store/sync! h) :ok)
(defn fjall_close [h] (ec.data.store/close h) :ok)
(defn fjall_count_range [h lo hi lim] (ec.data.store/count-keys h lo hi lim))
(defn fjall_stats [h] (ec.data.store/stats h))
(defn fjall_raw_page [h start after stop rows max-bytes]
  (let [pg (ec.data.store/range-page h start after stop rows false max-bytes)]
    (tuple (apply list (map (fn [e] (tuple (nth e 0) (nth e 1))) (:entries pg)))
           (:last pg) (:done? pg) (:bytes pg))))
(defn fjall_resolve_chunk [h start after hi limit mode]
  (let [mode-kw (if (tuple? mode) (elem mode 0) mode)
        max-bytes (when (and (tuple? mode) (>= (ec.core.collections.tuple/size mode) 2)) (elem mode 1))
        rev? (or (= mode-kw :datoms-reverse) (= mode-kw :datoms-data-reverse))
        pairs? (or (= mode-kw :pairs) (= mode-kw :pairs-data))
        r (ec.data.store/page h start after hi limit rev? max-bytes)
        rows (apply list (map (fn [e]
                                (let [d (datom.codec.value/decode-slot (nth e 1))]
                                  (if pairs? [(nth e 0) d] d)))
                              (:entries r)))]
    {"n" (count (:entries r)) "last" (:last r) "datoms" rows "pairs" rows
     "bytes" (:bytes r) "byte-limited" (:byte-limited? r) "opaque-value" false}))
(defn fjall_resolve_prefixes [h ranges]
  (let [out (volatile! [])]
    (doseq [r ranges]
      (ec.data.store/visit h (when (some? (nth r 0)) [(nth r 0) true]) (when (some? (nth r 1)) [(nth r 1) true]) false
                           (fn [_ v] (vswap! out conj (datom.codec.value/decode-slot v)) true)))
    {"n" (count @out) "datoms" (apply list @out)}))
(defn fjall_resolve_prefixes_data [h ranges] (fjall_resolve_prefixes h ranges))
(defn fjall_generation_blob_open [_d] nil)
(defn fjall_generation_blob_guard [_d] :ok)
(defn fjall_generation_blob_writable [_g] true)
(defn fjall_generation_blob_close [_g] :ok)
(defn fjall_sync_directory [_d] :ok)

(ns BeamLisp.NamespaceInterface)
(defn defining-heads []
  {"def" "value" "defrecord" "record" "deftype" "type"
   "defprotocol" "protocol" "defmulti" "multi" "defserver" "server"})

(ns BeamLisp.Env)
(defn lookup
  ([var-name] (ec.ns/peek (BeamLisp.Env/current_ns) var-name))
  ([ns-name var-name] (ec.ns/peek ns-name var-name)))
(defn definition_context
  "The runtime's definition generation: it changes whenever any definition does."
  [] {:generation (ec.env/generation)})
(defn namespace_generations
  "{ns generation} for `namespaces`; a namespace's generation changes with
   every definition in it."
  [namespaces] (ec.env/ns-generations namespaces))

(ns proc.work)
(defn start! [opts] (atom {:opts opts :active 0 :history []}))

(ns Agent)
(ec.table/new :__ec_agents__)
(defn- opts-name [opts]
  (cond
    (map? opts) (:name opts)
    (or (list? opts) (vector? opts) (seq? opts))
    (some (fn [o] (when (and (tuple? o) (= :name (elem o 0))) (elem o 1))) opts)
    :else nil))
(defn- agent-entry [initial]
  {:state (atom initial) :lock (ec.system.process/lock)})
(defn- ensure-agents-table! []
  (when (not= :__ec_agents__ (ec.table/whereis :__ec_agents__))
    (ec.table/raw-new :__ec_agents__))
  :__ec_agents__)
(defn- registry-lock []
  (let [key [:agent/registry-lock]]
    (or (ec.table/get :__ec_agents__ key nil)
        (do (ensure-agents-table!)
            (ec.table/put-new :__ec_agents__ key (ec.system.process/lock))
            (ec.table/get :__ec_agents__ key nil)))))
(defn- start-agent [nm entry]
  (if-let [existing (when nm (ec.system.process/whereis nm))]
    (tuple :error (tuple :already_started existing))
    (let [pid (ec.system.process/spawn (fn [] (receive [:__ec_agent_stop__] :ok)))]
      ;; Publish the cell before the name. Resolving either name or pid must
      ;; enter the same lock, even during the first concurrent connect.
      (ensure-agents-table!)
      (ec.table/put :__ec_agents__ pid entry)
      (when nm (ec.system.process/register nm pid))
      (tuple :ok pid))))
(defn start_link
  ([f] (start_link f nil))
  ([f opts]
   (let [nm (opts-name opts)]
     (if nm
       (ec.system.process/with-lock (registry-lock)
         (fn []
           (if-let [existing (ec.system.process/whereis nm)]
             (tuple :error (tuple :already_started existing))
             (start-agent nm (agent-entry (f))))))
       (start-agent nil (agent-entry (f)))))))
(defn start
  ([f] (start_link f nil))
  ([f opts] (start_link f opts)))
(defn- resolve-agent [a]
  (let [id (if (keyword? a) (or (ec.system.process/whereis a) a) a)]
    (or (ec.table/get :__ec_agents__ id nil)
        (when (keyword? id)
          (ensure-agents-table!)
          (ec.table/put-new :__ec_agents__ id (agent-entry {}))
          (ec.table/get :__ec_agents__ id nil))
        (throw (ex-info "Agent unavailable" {})))))
(defn- with-agent [a f]
  ;; Agent callbacks may commit external writes. Never run one in a
  ;; retrying atom update or release the lock between read and publication.
  (let [entry (resolve-agent a)]
    (ec.system.process/with-lock (:lock entry) (fn [] (f (:state entry))))))
(defn get [a f & _rest]
  (with-agent a (fn [cell] (f @cell))))
(defn update [a f & _rest]
  (with-agent a (fn [cell] (reset! cell (f @cell)) :ok)))
(defn get_and_update [a f & _rest]
  (with-agent a
    (fn [cell]
      (let [res (f @cell)
            ret (if (tuple? res) (elem res 0) (first res))
            next-st (if (tuple? res) (elem res 1) (second res))]
        (reset! cell next-st)
        ret))))
(defn stop [a & _rest]
  (let [pid (if (keyword? a) (ec.system.process/whereis a) a)]
    (when pid
      (ec.system.process/send pid [:__ec_agent_stop__])
      (ec.table/delete :__ec_agents__ pid))
    (when (keyword? a) (ec.table/delete :__ec_agents__ a))
    :ok))

(ns queue)
(defn new [] [])
(defn in [item q] (conj (vec q) item))
(defn in_r [item q] (vec (cons item q)))
(defn out [q]
  (let [v (vec q)]
    (if (empty? v)
      (tuple :empty v)
      (tuple (tuple :value (first v)) (vec (rest v))))))
(defn out_r [q]
  (let [v (vec q)]
    (if (empty? v)
      (tuple :empty v)
      (tuple (tuple :value (last v)) (vec (butlast v))))))
(defn is_empty [q] (empty? q))
(defn len [q] (count q))
(defn to_list [q] (apply list q))
(defn from_list [xs] (vec xs))
(defn peek [q] (if (empty? q) :empty (tuple :value (first q))))

(ns BeamLisp.LazyMemo)
(defn create_ref [init]
  (atom {:id (ec.sys/unique-id) :ver 0 :val init}))
(defn read [cell] (:val @cell))
(defn read_versioned [cell]
  (let [c @cell] (tuple (:ver c) (:val c))))
(defn exchange_version [cell expected-ver next-val & _opts]
  (let [c @cell]
    (if (= expected-ver (:ver c))
      (do (reset! cell (assoc c :ver (inc (:ver c)) :val next-val))
          :ok)
      :retry)))
(defn id [cell] (if (map? @cell) (:id @cell) 0))
(defn stats [] {:refs 0})

;; ============================================================================
;; 8. Wave 2 — Native Code Tools + Full Dossier/Observatory Host Adapters
;; ============================================================================

(ns String)
(defn to_integer
  ([s] (to_integer s 10))
  ([s base]
   (let [r (ec.str/parse-int (ec.str/trim (str s)) base)]
     (if (tuple? r)
       (elem r 0)
       (throw (ex-info (str "invalid integer: " s) {:value s :base base}))))))
(defn pad_leading
  ([s cnt] (ec.str/pad-leading (str s) cnt " "))
  ([s cnt pad] (ec.str/pad-leading (str s) cnt (str pad))))

(ns Base)
(defn url_encode64
  ([data] (ec.io.crypto/b64url-encode data true))
  ([data opts]
   (let [pad? (cond
                (map? opts) (if (contains? opts :padding) (:padding opts) true)
                (or (list? opts) (vector? opts) (seq? opts))
                (not (some (fn [o] (and (tuple? o) (= :padding (elem o 0)) (= false (elem o 1)))) opts))
                :else true)]
     (ec.io.crypto/b64url-encode data pad?))))
(defn url_decode64!
  ([s] (ec.io.crypto/b64url-decode s))
  ([s _opts] (ec.io.crypto/b64url-decode s)))
(defn url_decode64
  ([s] (try (tuple :ok (ec.io.crypto/b64url-decode s)) (catch _ :error)))
  ([s _opts] (try (tuple :ok (ec.io.crypto/b64url-decode s)) (catch _ :error))))

(ns binary)
(defn encode_hex
  ([data] (ec.io.crypto/hex-encode data :upper))
  ([data case-opt] (ec.io.crypto/hex-encode data case-opt)))
(defn match [subject pattern] (ec.str/binary-match subject pattern))

(ns crypto)
(defn strong_rand_bytes [n] (ec.io.crypto/rand-bytes n))

(ns DateTime)
(defn utc_now []
  (let [inst (ec.core.time/instant)]
    (ec.core.time/iso8601 inst)))

(ns File)
(defn mkdir! [p] (ec.io.files/mkdir p))
(defn rm_rf [p] (ec.io.files/rm-rf p))
(defn rm_rf! [p]
  (let [r (ec.io.files/rm-rf p)]
    (if (and (vector? r) (= :ok (first r)))
      (second r)
      (throw (ex-info (str "rm_rf! failed: " p) {:result r})))))

(ns System)
(defn pid [] (ec.sys/pid))
(defn put_env
  ([k v] (ec.sys/set-env! k v))
  ([m] (doseq [[k v] (seq m)] (ec.sys/set-env! k v)) :ok))
(defn delete_env [k] (ec.sys/set-env! k nil))
(defn tmp_dir! [] (ec.sys/tmp-dir))
(defn unique_integer
  ([] (ec.sys/unique-id))
  ([_mods] (ec.sys/unique-id)))

(ns Application)
(ec.table/new :__ec_app_env__)
(defn get_env
  ([app k] (ec.table/get :__ec_app_env__ [app k] nil))
  ([app k default] (ec.table/get :__ec_app_env__ [app k] default)))
(defn put_env
  ([app k v] (ec.table/put :__ec_app_env__ [app k] v) :ok)
  ([app k v _opts] (ec.table/put :__ec_app_env__ [app k] v) :ok))
(defn ensure_all_started [app] (tuple :ok (list app)))

(ns Map)
(defn get
  ([m k] (ec.core/map-get m k nil))
  ([m k default] (ec.core/map-get m k default)))
(defn put [m k v] (assoc (or m {}) k v))

(ns Plug.Static)
(defn init [opts]
  (let [m (reduce (fn [acc item]
                    (if (tuple? item)
                      (assoc acc (elem item 0) (elem item 1))
                      acc))
                  {} opts)]
    m))
(defn call [conn opts]
  (let [root (or (:from opts) ".")
        parts (or (:path_info conn) [])
        rel (ec.str/join "/" parts)
        full (ec.io.path/join root rel)]
    (if (and (not (empty? rel))
             (not (ec.str/contains? rel ".."))
             (ec.io.files/file? full))
      (let [ct (cond
                 (ec.str/ends-with? full ".html") "text/html; charset=utf-8"
                 (ec.str/ends-with? full ".css") "text/css; charset=utf-8"
                 (ec.str/ends-with? full ".js") "application/javascript; charset=utf-8"
                 (ec.str/ends-with? full ".json") "application/json; charset=utf-8"
                 (ec.str/ends-with? full ".svg") "image/svg+xml"
                 (ec.str/ends-with? full ".png") "image/png"
                 (ec.str/ends-with? full ".pdf") "application/pdf"
                 :else "application/octet-stream")]
        (-> conn (web/bytes 200 ct (ec.io.files/read full)) (assoc :halted true)))
      conn)))

(ns List)
(defn myers_difference [xs ys]
  (let [a (vec (or xs []))
        b (vec (or ys []))]
    (cond
      (= a b) (if (empty? a) '() (list (tuple :eq (apply list a))))
      (empty? a) (list (tuple :ins (apply list b)))
      (empty? b) (list (tuple :del (apply list a)))
      :else
      (let [n (count a) m (count b)
            pref (loop [i 0]
                   (if (and (< i n) (< i m) (= (nth a i) (nth b i)))
                     (recur (inc i))
                     i))
            suff (loop [k 0]
                   (if (and (< (+ pref k) n) (< (+ pref k) m)
                            (= (nth a (- n 1 k)) (nth b (- m 1 k))))
                     (recur (inc k))
                     k))
            mid-a (subvec a pref (- n suff))
            mid-b (subvec b pref (- m suff))
            ops []
            ops (if (> pref 0) (conj ops (tuple :eq (apply list (subvec a 0 pref)))) ops)
            ops (if (> (count mid-a) 0) (conj ops (tuple :del (apply list mid-a))) ops)
            ops (if (> (count mid-b) 0) (conj ops (tuple :ins (apply list mid-b))) ops)
            ops (if (> suff 0) (conj ops (tuple :eq (apply list (subvec a (- n suff) n)))) ops)]
        (apply list ops)))))

(ns BeamLisp)
(defn eval [code] (ec.sys/eval-string (str code)))

(ns BeamLisp.Env)
(defn add_search_path [dir] (ec.sys/add-load-path (str dir)))

(ns BeamLisp.Loader)
(defn doc_source [path]
  (if (ec.io.files/exists? path) (ec.io.files/read path) ""))

;; ── Native Enchant Code Analysis Namespaces (`lsp`, `bl.check`, `codebase`, `bl.dev-source`) ─

(ns BeamLisp.Reader)
(defn read_string
  ([s] (apply list (ec.edn/read-string-all (str s))))
  ([s _file] (apply list (ec.edn/read-string-all (str s)))))
(defn read_all
  ([s] (apply list (ec.edn/read-string-all (str s))))
  ([s _file] (apply list (ec.edn/read-string-all (str s)))))

(ns calendar)
;; Exact proleptic Gregorian calendar matching Erlang `:calendar` (`{0,1,1} => 0`, `{1970,1,1} => 719528`).
(defn- civil->unix-days [y m d]
  (let [yy (if (<= m 2) (dec y) y)
        era (let [q (quot yy 400)] (if (and (< yy 0) (not= 0 (rem yy 400))) (dec q) q))
        yoe (- yy (* era 400))
        doy (+ (quot (+ (* 153 (+ m (if (> m 2) -3 9))) 2) 5) d -1)
        doe (+ (* yoe 365) (quot yoe 4) (- (quot yoe 100)) doy)]
    (+ (* era 146097) doe -719468)))

(defn date_to_gregorian_days
  ([tup] (date_to_gregorian_days (elem tup 0) (elem tup 1) (elem tup 2)))
  ([y m d] (+ 719528 (civil->unix-days y m d))))

(defn gregorian_days_to_date [gdays]
  (let [z (+ (- gdays 719528) 719468)
        era (let [q (quot z 146097)] (if (and (< z 0) (not= 0 (rem z 146097))) (dec q) q))
        doe (- z (* era 146097))
        yoe (quot (- (+ doe (- (quot doe 1460)) (quot doe 36524)) (quot doe 146096)) 365)
        y (+ yoe (* era 400))
        doy (- doe (+ (* 365 yoe) (quot yoe 4) (- (quot yoe 100))))
        mp (quot (+ (* 5 doy) 2) 153)
        d (+ doy (- (quot (+ (* 153 mp) 2) 5)) 1)
        m (+ mp (if (< mp 10) 3 -9))
        y (if (<= m 2) (inc y) y)]
    (tuple y m d)))

(defn day_of_the_week
  ([tup] (day_of_the_week (elem tup 0) (elem tup 1) (elem tup 2)))
  ([y m d]
   ;; {1970,1,1} (gdays=719528) was Thursday (4); Erlang returns 1=Mon..7=Sun
   (let [gd (date_to_gregorian_days y m d)
         r (rem (+ (- gd 719528) 3) 7)
         r (if (< r 0) (+ r 7) r)]
     (inc r))))

(defn universal_time []
  (let [c (ec.core.time/civil (ec.core.time/instant))]
    (tuple (tuple (:year c) (:month c) (:day c))
           (tuple (:hour c) (:minute c) (:second c)))))

(ns BeamLisp.Env)
(defn assert_execution_context! [& _args] nil)
(defn intern
  ([ns-name var-name val] (ec.table/put :__ec_persistent_term__ [:intern (str ns-name) (str var-name)] val) val))
(defn convey [f] f)
(defn callback_modules [_f] '())

(ns BeamLisp.Env)
(defn sdk_callable! [ns-name fn-name _arity]
  (let [ns-s (str ns-name) fn-s (str fn-name)]
    (fn [& args]
      (let [f (ec.ns/peek ns-s fn-s)]
        (if (fn? f) (apply f args) nil)))))

;; ============================================================================
;; 10. Wave 3 — Datom Engine, Agent Registry & LiveView Adapters
;; ============================================================================

(ns BeamLisp.Loader.Server)
(defn worker_call [f] (f (fn [g] g)))

(ns BeamLisp.Env)
(defn ns_ready_in? [_scopes ns-name] (ec.sys/loaded-ns? (str ns-name)))
(defn load_sdk_library! [ns-name] (ec.sys/ensure-loaded (str ns-name)))

(ns BeamLisp.Ns.Rt)
(defn unwrap-meta [x] x)

;; ── Wave 3 Datom Host & Runtime Adapters ───────────────────────────────────

(ns BeamLisp.Ns.Rt)
(defn decimal? [x] (ec.core/decimal? x))
(defn invocable?
  ([x] (ec.core/ifn? x))
  ([x _arity] (ec.core/ifn? x)))
(defn semantic-key [x] x)

(ns BeamLisp.Record)
(defn persisted_record? [x] (record? x))

(ns BeamLisp.Execution)
(def ^:private __exec_tbl (ec.table/new :ec_execution_registrations))
(def ^:private __exec_seq (atom 0))
(defn register!
  ([f] (register! f nil))
  ([f modules]
   (let [id (swap! __exec_seq inc)
         st {:id id :kind :execution-registration :status :active
             :fn f :owner (ec.system.process/self) :code-rows (if (coll? modules) (count modules) 0)
             :modules modules :meta nil}]
     (ec.table/put __exec_tbl id st)
     id)))
(defn observe
  ([id] (ec.table/get __exec_tbl id {:id id :kind :execution-registration :status :cancelled}))
  ([id field]
   (let [st (observe id)]
     (get st (if (keyword? field) field (keyword (str field))))))
  ([_kind _meta f] (if (fn? f) (f) f)))
(defn prepare-handoff! [id owner]
  (let [st (observe id)]
    (if (= :active (:status st))
      (let [new-id (swap! __exec_seq inc)
            target (assoc st :id new-id :status :pending :owner owner :source-id id)
            prep {:id id :owner owner :status :pending :accepted new-id}]
        (ec.table/put __exec_tbl new-id target)
        (ec.table/put __exec_tbl [:handoff new-id] prep)
        prep)
      {:id id :owner owner :status :cancelled})))
(defn accept-handoff!
  ([prepared] (accept-handoff! prepared nil))
  ([prepared _request]
   (let [new-id (or (:accepted prepared) (:id prepared))
         src-id (:id prepared)
         target (observe new-id)
         src (observe src-id)]
     (cond
       (= :active (:status target))
       {:status :accepted :registration new-id}
       (and (= :pending (:status target)) (= :active (:status src)))
       (do
         (ec.table/put __exec_tbl new-id (assoc target :status :active :owner (or (:owner prepared) (ec.system.process/self))))
         {:status :accepted :registration new-id})
       :else
       {:status :cancelled}))))
(defn handoff-status [prepared]
  {:status (or (:status prepared) :pending)})
(defn invoke! [id args]
  (let [st (observe id)]
    (if (and (= :active (:status st)) (fn? (:fn st)))
      {:status :completed :value (apply (:fn st) (or args []))}
      {:status :cancelled})))
(defn close! [id]
  (when-let [st (ec.table/get __exec_tbl id nil)]
    (ec.table/put __exec_tbl id (assoc st :status :cancelled)))
  :ok)
(defn metadata! [id]
  (:meta (observe id)))
(defn put-metadata! [id v]
  (when-let [st (ec.table/get __exec_tbl id nil)]
    (ec.table/put __exec_tbl id (assoc st :meta v)))
  v)
(defn restrict! [id]
  (when-let [st (ec.table/get __exec_tbl id nil)]
    (ec.table/put __exec_tbl id (assoc st :restricted true)))
  :ok)

(ns BeamLisp.Env)
(defn env_id [] 1)
(defn publication_epoch [] 1)
(defn code_lease_active? [] false)
(defn ns_ready? [ns-name] (ec.sys/loaded-ns? (str ns-name)))
(defn source_data_decode_required? [] false)
(defn decode_data_term! [x] (ec.data.bytes/term-decode x))
(defn with_generation_lock [_id f] (f))
(defn with_owned_code_execution ([f] (f)) ([_ f] (f)) ([_ _ f] (f)))
(defn with_owned_generation_execution ([f] (f)) ([_ f] (f)) ([_ _ f] (f)))
(defn retain_code! [& _args] :ok)
(defn release_code! [& _args] :ok)
(defn run_code! [_m f] (f))
(defn fetch_exact! [ns-name var-name] (ec.ns/fetch (str ns-name) (str var-name)))
(def ^:private __core_ops
  {"=" = "not=" not= "<" < "<=" <= ">" > ">=" >=
   "+" + "-" - "*" * "/" / "quot" quot "rem" rem
   "inc" inc "dec" dec "min" min "max" max "abs" abs
   "not" not "nil?" nil? "some?" some? "number?" number?
   "int?" int? "integer?" integer? "string?" string? "keyword?" keyword?
   "symbol?" symbol? "boolean" boolean "boolean?" boolean?
   "str" str "name" name "namespace" namespace "count" count "empty?" empty?
   "contains?" contains? "get" get "nth" nth "first" first "second" second "last" last
   "re-find" (fn [re s] (ec.re/find re s)) "re-matches" (fn [re s] (ec.re/match? re s))})
(defn source_public_fetch [ns-name var-name]
  (let [vn (str var-name)
        ns (str ns-name)]
    (cond
      (ec.str/contains? vn "/")
      (let [parts (ec.str/split vn "/")
            qns (first parts)
            qfn (second parts)]
        (if (ec.ns/has-var? qns qfn)
          [:ok (ec.ns/fetch qns qfn)]
          :error))
      (ec.ns/has-var? ns vn) [:ok (ec.ns/fetch ns vn)]
      (contains? __core_ops vn) [:ok (get __core_ops vn)]
      (ec.ns/has-var? "ec.core" vn) [:ok (ec.ns/fetch "ec.core" vn)]
      (ec.ns/has-var? "core" vn) [:ok (ec.ns/fetch "core" vn)]
      :else :error)))
(defn source_execution_observation! [& _args] {:ok true})
(defn begin_native_command_boundary! [& _args] :ok)
(defn end_native_command_boundary! [& _args] :ok)
(defn assert_native_command_context! [& _args] :ok)
(defn assert_native_command_turn! [& _args] :ok)
(defn assert_native_command_bootstrap_context! [& _args] :ok)
(defn assert_native_command_census_context! [& _args] :ok)
(defn assert_native_command_retirement_context! [& _args] :ok)
(defn assert_native_command_callback_inactive! [& _args] :ok)
(defn assert_native_framework_execution! [& _args] :ok)
(defn native_command_critical_active? [& _args] false)
(defn with_native_command_callback! ([f] (f)) ([_opts f] (f)))
(defn register_native_command! [& _args] :ok)
(defn dispatch_native_command! [& _args] :legacy)
(defn retire_native_command! [& _args] :ok)
(defn refresh_native_command_cells! [& _args] :ok)
(defn native_command_evidence! [& _args] {:ok true})
(defn native_command_retirement_blocker! [& _args] nil)
(defn native_command_unknown! [& _args] :ok)
(defn native_process_start_evidence! [& _args] {:ok true})
(defn namespace_generations ([] {}) ([_x] {}))

(ns String)
(defn valid? [s] (ec.data.bytes/valid-utf8? s))

(ns Map)
(defn merge [a b] (ec.core/map-merge (or a {}) (or b {})))

(ns binary)
(defn at [b pos] (ec.data.bytes/at b pos))
(defn copy
  ([b] (ec.data.bytes/copy b 1))
  ([b n] (ec.data.bytes/copy b n)))
(defn part
  ([b pos len] (ec.str/binary-part b pos len))
  ([b pos-len] (ec.str/binary-part b (elem pos-len 0) (elem pos-len 1))))
(defn encode_unsigned
  ([n] (ec.data.bytes/encode-unsigned n :big))
  ([n endian] (ec.data.bytes/encode-unsigned n endian)))
(defn decode_unsigned
  ([b] (ec.data.bytes/decode-unsigned b :big))
  ([b endian] (ec.data.bytes/decode-unsigned b endian)))
(defn decode_hex [s] (ec.data.bytes/hex-decode s))
(defn replace
  ([subject pat rep] (ec.str/replace subject pat rep false))
  ([subject pat rep opts]
   (let [global? (and (or (list? opts) (vector? opts) (seq? opts))
                      (some #(= :global %) opts))]
     (ec.str/replace subject pat rep (boolean global?)))))

(ns lists)
(defn append
  ([xs] (apply list (apply concat xs)))
  ([a b] (apply list (concat a b))))
(defn sort
  ([xs] (apply list (ec.core/seq-sort xs)))
  ([f xs] (apply list (ec.core/seq-sort f xs))))

(ns maps)
(defn new [] {})
(defn get
  ([k m] (ec.core/map-get m k))
  ([k m default] (ec.core/map-get m k default)))
(defn put [k v m] (assoc (or m {}) k v))
(defn remove [k m] (ec.map/dissoc (or m {}) k))
(defn is_key [k m] (contains? (or m {}) k))
(defn keys [m] (apply list (ec.core/map-keys (or m {}))))
(defn to_list [m] (apply list (map (fn [[k v]] (tuple k v)) (seq (or m {})))))
(defn from_list [xs]
  (reduce (fn [acc pair]
            (assoc acc (if (tuple? pair) (elem pair 0) (first pair))
                       (if (tuple? pair) (elem pair 1) (second pair))))
          {} xs))
(defn iterator [m] (to_list m))
(defn next [it]
  (if (empty? it)
    :none
    (let [pair (first it)]
      (tuple (elem pair 0) (elem pair 1) (rest it)))))

(ns string)
(defn split
  ([s pat]
   (let [idx (ec.str/index-of (str s) (str pat))]
     (if (nil? idx)
       (list (str s))
       (list (ec.str/subs (str s) 0 idx) (ec.str/subs (str s) (+ idx (count (str pat))))))))
  ([s pat where]
   (if (= where :all)
     (apply list (ec.str/split (str s) (str pat)))
     (split s pat))))
(defn trim [s & _rest] (ec.str/trim (str s)))
(defn lowercase [s] (ec.str/downcase (str s)))
(defn uppercase [s] (ec.str/upcase (str s)))
(defn length [s] (ec.str/length (str s)))
(defn find [s pat & _rest]
  (let [idx (ec.str/index-of (str s) (str pat))]
    (if (nil? idx) :nomatch (ec.str/subs (str s) idx))))

(ns string)
(defn slice
  ([s start] (ec.str/slice (str s) start))
  ([s start len] (ec.str/slice (str s) start len)))
(defn replace
  ([s pat rep] (ec.str/replace (str s) (str pat) (str rep) false))
  ([s pat rep where] (ec.str/replace (str s) (str pat) (str rep) (= where :all))))

(ns lists)
(defn join [sep xs] (apply list (interpose sep xs)))
(defn flatten [xs] (apply list (flatten xs)))
(defn usort [xs] (apply list (distinct (ec.core/seq-sort xs))))
(defn member [x xs] (boolean (some #(= % x) xs)))
(defn nth [n xs] (nth (vec xs) (dec n)))
(defn foldl [f acc xs] (reduce (fn [a x] (f x a)) acc xs))
(defn map [f xs] (apply list (ec.core/seq-map f xs)))
(defn filter [f xs] (apply list (ec.core/seq-filter f xs)))
(defn any [f xs] (boolean (some f xs)))
(defn all [f xs] (every? f xs))
(defn keyfind [k n xs]
  (or (some (fn [t] (when (and (tuple? t) (= (elem t (dec n)) k)) t)) xs)
      false))

(ns ets)
(defn- unwrap-const [x]
  (if (and (tuple? x) (= 2 (ec.core.collections.tuple/size x)) (= :const (elem x 0)))
    (elem x 1)
    x))
(defn select_replace [tab spec]
  (let [clause (ec.core.collections.seq/first spec)
        guards (elem clause 1)
        body (ec.core.collections.seq/first (elem clause 2))
        ;; Extract {:const key} and {:const current} from guards when present
        eq-guards (filter (fn [g] (and (tuple? g) (= :"=:=" (elem g 0)))) guards)
        k-g (some (fn [g] (when (= :"$1" (elem g 1)) (unwrap-const (elem g 2)))) eq-guards)
        v-g (some (fn [g] (when (= :"$2" (elem g 1)) (unwrap-const (elem g 2)))) eq-guards)
        rep-tup (if (and (tuple? body) (= 1 (ec.core.collections.tuple/size body))) (elem body 0) body)
        new-v (when (and (tuple? rep-tup) (>= (ec.core.collections.tuple/size rep-tup) 2)) (unwrap-const (elem rep-tup 1)))]
    (if (some? k-g)
      (let [cur (ec.table/get tab k-g :__ets_miss__)
            cur-v (if (tuple? cur) (elem cur 1) cur)]
        (if (and (not= cur :__ets_miss__) (or (nil? v-g) (= cur-v v-g)))
          (do (ec.table/put tab k-g (tuple k-g new-v)) 1)
          0))
      0)))
(defn- matches-row? [pat row]
  (cond
    (= :_ pat) true
    (tuple? pat)
    (and (tuple? row)
         (= (ec.core.collections.tuple/size pat) (ec.core.collections.tuple/size row))
         (every? (fn [i] (matches-row? (elem pat i) (elem row i)))
                 (range (ec.core.collections.tuple/size pat))))
    :else (= pat row)))

(defn select_delete [tab spec]
  ;; Support the repository's literal tuple patterns and expiry guard.
  ;; Refuse other guards before deleting anything. A concurrent replacement
  ;; between enumeration and removal must survive the sweep.
  (let [clause (ec.core.collections.seq/first spec)
        pat (elem clause 0)
        guards (elem clause 1)
        guard (ec.core.collections.seq/first guards)
        expiry? (and (= pat (tuple :_ :"$1" :_)) (= 1 (count guards))
                     (tuple? guard) (= 3 (ec.core.collections.tuple/size guard))
                     (= :"=<" (elem guard 0)) (= :"$1" (elem guard 1)) (int? (elem guard 2)))]
    (when-not (and (= 1 (count spec))
                   (or (= (list true) (elem clause 2)) (= (list :true) (elem clause 2)))
                   (or (empty? guards) expiry?))
      (throw (ex-info "Unsupported select_delete match specification" {})))
    (reduce (fn [cnt pair]
              (let [k (elem pair 0) v (elem pair 1)]
                (if (and (if expiry?
                           (and (tuple? v) (= 3 (ec.core.collections.tuple/size v))
                                (int? (elem v 1)) (<= (elem v 1) (elem guard 2)))
                           (matches-row? pat v))
                         (some? (ec.table/take tab k v)))
                  (inc cnt) cnt)))
            0 (ec.table/entries tab))))
(defn match_delete [tab pat] (select_delete tab (list (tuple pat '() '(true)))))
(defn select [tab _spec] (tab2list tab))

(ns BeamLisp.Env)
(def ^:private __own_store (ec.table/new :ec_beam_lisp_env_own))
(defn lookup_own [k]
  (let [v (ec.table/get __own_store k :__not_found__)]
    (if (= v :__not_found__) :error (tuple :ok v))))
(defn put_key
  ([k v] (ec.table/put __own_store k v) :ok)
  ([_env k v] (ec.table/put __own_store k v) :ok))
(defn with_scope_commit [_env f] (f))

(ns code)
(defn ensure_loaded [m] (if (= m :Elixir.BeamLisp.Native.Datom.StoreFjall) (tuple :module m) (tuple :error :nofile)))

(ns Process)
(defn register [pid nm] (ec.system.process/register nm pid) true)
(defn unregister [nm] (ec.system.process/unregister nm) true)
(defn whereis [nm] (let [p (ec.system.process/whereis nm)] (if (nil? p) nil p)))

(ns BeamLisp)
(defn cwd [] (File/cwd!))

(ns Enum)
(defn map [coll f] (apply list (core/map f coll)))
(defn filter [coll pred] (apply list (core/filter pred coll)))
(defn reject [coll pred] (apply list (core/remove pred coll)))
(defn reduce
  ([coll f] (core/reduce (fn [a x] (f x a)) coll))
  ([coll acc f] (core/reduce (fn [a x] (f x a)) acc coll)))
(defn each [coll f] (doseq [x coll] (f x)) :ok)
(defn any?
  ([coll] (boolean (some identity coll)))
  ([coll pred] (boolean (some pred coll))))
(defn all?
  ([coll] (every? identity coll))
  ([coll pred] (every? pred coll)))
(defn count [coll] (core/count coll))
(defn empty? [coll] (core/empty? coll))
(defn member? [coll x] (boolean (some #(= % x) coll)))
(defn find
  ([coll pred] (some #(when (pred %) %) coll))
  ([coll default pred] (let [r (some #(when (pred %) %) coll)] (if (nil? r) default r))))
(defn uniq [coll] (apply list (distinct coll)))
(defn sort
  ([coll] (apply list (core/sort coll)))
  ([coll cmp] (apply list (core/sort cmp coll))))
(defn reverse [coll] (apply list (core/reverse coll)))
(defn take [coll n] (apply list (core/take n coll)))
(defn drop [coll n] (apply list (core/drop n coll)))
(defn at
  ([coll i] (nth coll i nil))
  ([coll i default] (nth coll i default)))
(defn flat_map [coll f] (apply list (mapcat f coll)))
(defn with_index
  ([coll] (with_index coll 0))
  ([coll offset] (apply list (map-indexed (fn [i x] (tuple x (+ offset i))) coll))))
(defn into [coll target] (core/into target coll))
(defn to_list [coll] (apply list coll))

(ns BeamLisp.Env)
(defn isolated ([f] (f)) ([_opts f] (f)))
(defn fork ([] 1) ([_p] 1) ([_p _opts] 1))
(defn with_env [_e f] (f))
(defn destroy [_e] :ok)
(defn match [_pat] (list))
(defn caps ([] :all) ([_e] :all))
(defn allowed? ([_m] true) ([_e _m] true))

(ns BeamLisp.Loader)
(defn source_relatives [ns]
  (let [base (ec.str/replace (str ns) "." "/")
        alt (ec.str/replace base "-" "_")]
    (apply list (distinct [(str base ".bl") (str alt ".bl") (str base ".bl.org") (str alt ".bl.org") (str base ".ec")]))))
(defn search_dirs [] (apply list (ec.sys/load-paths)))
(defn read_source [path] (File/read! path))

(ns BeamLisp.AOTCache)
(defn compiler_key [] "enchant-native-1")

(ns persistent_term)
(def ^:private __pt (ec.table/new :ec_persistent_term))
(defn put [k v] (ec.table/put __pt k v) :ok)
(defn get
  ([k]
   (let [v (ec.table/get __pt k :__pt_missing__)]
     (if (= v :__pt_missing__)
       (throw (ex-info (str "persistent_term badarg: " k) {}))
       v)))
  ([k default]
   (let [v (ec.table/get __pt k :__pt_missing__)]
     (if (= v :__pt_missing__) default v))))
(defn erase [k] (ec.table/delete __pt k) true)

(ns BeamLisp.Env)
(defn selected_execution_graph_id [] nil)
(defn selected_execution_graph_field [_f] nil)
(defn executing_generation? [] false)
(defn source_execution_active? [] false)
(defn source_critical_target? [& _] false)
(defn execution_origin [] nil)

(ns Base)
(defn decode16
  ([s] (decode16 s nil))
  ([s _opts]
   (let [t (ec.str/trim (str s))]
     (if (and (even? (count t)) (ec.re/match? "^[0-9a-fA-F]*$" t))
       (tuple :ok (ec.data.bytes/hex-decode t))
       :error))))
(defn decode16!
  ([s] (decode16! s nil))
  ([s opts]
   (let [r (decode16 s opts)]
     (if (and (tuple? r) (= :ok (elem r 0))) (elem r 1) (throw (ex-info "Base.decode16!: invalid hex" {}))))))

(ns crypto)
(defn generate_key
  ([_alg _params] (ec.io.crypto/ed25519-keypair nil))
  ([_alg _params priv] (ec.io.crypto/ed25519-keypair priv)))
(defn sign [_alg _digest msg key]
  (let [seed (if (seq? key) (first key) key)]
    (ec.io.crypto/ed25519-sign msg seed)))
(defn verify [_alg _digest msg sig key]
  (let [pk (if (seq? key) (first key) key)]
    (ec.io.crypto/ed25519-verify msg sig pk)))
(defn mac [_type _sub key data]
  (ec.io.crypto/hmac-sha256 key data))
;; AEAD: AES-256-GCM only; every other cipher refuses by name.
(defn crypto_one_time_aead
  ([cipher key iv in aad enc?]
   (when-not (= cipher :aes_256_gcm)
     (throw (ex-info (str "crypto: unsupported AEAD " cipher) {:cipher cipher})))
   (if (true? enc?)
     (ec.io.crypto/aes-256-gcm-encrypt key iv in aad)
     (throw (ex-info "crypto: AEAD decrypt needs a tag" {:cipher cipher}))))
  ([cipher key iv in aad tag enc?]
   (when-not (= cipher :aes_256_gcm)
     (throw (ex-info (str "crypto: unsupported AEAD " cipher) {:cipher cipher})))
   (if (true? enc?)
     (ec.io.crypto/aes-256-gcm-encrypt key iv in aad)
     (let [plain (ec.io.crypto/aes-256-gcm-decrypt key iv in aad tag)]
       (if (nil? plain) :error plain)))))
(defn hash_equals [a b] (ec.io.crypto/ct-eq a b))

(ns string)
(defn to_integer [s]
  (let [txt (if (string? s) s (ec.str/from-unicode s))
        r (ec.str/parse-int txt)]
    (if (tuple? r) r (tuple :error :no_integer))))
(defn trim [s] (ec.str/trim (str s)))
(defn lowercase [s] (ec.str/downcase (str s)))
(defn uppercase [s] (ec.str/upcase (str s)))

(ns BeamLisp.Env)
(defn adopt_sdk_runtime! [& _args] :ok)

(ns BeamLisp.Env)
(defn adopt_framework! [& _args] :ok)
(defn adopt_runtime_floor! [& _args] :ok)

(ns BeamLisp.Loader.Server)
(defn run
  ([f] (f))
  ([f _timeout] (f)))
(defn worker_call
  ([f] (f (fn [g] g)))
  ([_lane f] (f (fn [g] g)))
  ([_lane f _timeout] (f (fn [g] g))))
(defn lane [_r] nil)
(defn lanes [] {})
(defn stop_lane [_r] :ok)
(defn start_link [& _] (tuple :ok (ec.system.process/self)))

(ns DateTime)
(defn- dt-pad2 [n] (let [v (or n 0)] (if (< v 10) (str "0" v) (str v))))
(defn- dt-pad4 [n] (let [s (str (or n 0))] (cond (>= (count s) 4) s (= (count s) 3) (str "0" s) (= (count s) 2) (str "00" s) :else (str "000" s))))
(defn from_unix
  ([ts] (from_unix ts :second))
  ([ts unit]
   (let [r (ec.core.time/from-unix ts unit)]
     (if (and (vector? r) (= :ok (first r)))
       (tuple :ok (second r))
       (tuple :error r)))))
(defn from_unix!
  ([ts] (from_unix! ts :second))
  ([ts unit]
   (let [r (ec.core.time/from-unix ts unit)]
     (if (and (vector? r) (= :ok (first r)))
       (second r)
       (throw (ex-info "DateTime/from_unix! failed" {:ts ts :unit unit}))))))
(defn to_iso8601 [dt]
  (cond
    (string? dt) dt
    (and (map? dt) (some? (:year dt)))
    (str (dt-pad4 (:year dt)) "-" (dt-pad2 (:month dt)) "-" (dt-pad2 (:day dt))
         "T" (dt-pad2 (:hour dt)) ":" (dt-pad2 (:minute dt)) ":" (dt-pad2 (:second dt)) "Z")
    :else (ec.core.time/iso8601 dt)))

(ns calendar)
(defn local_time [] (universal_time))
(defn date_to_gregorian_days
  ([tup] (Date/to_gregorian_days (Date/new! (elem tup 0) (elem tup 1) (elem tup 2))))
  ([y m d] (Date/to_gregorian_days (Date/new! y m d))))
(defn gregorian_days_to_date [days]
  (let [d (Date/from_gregorian_days days)]
    (tuple (:year d) (:month d) (:day d))))

(ns crypto)
(defn pbkdf2_hmac [_digest password salt iterations key-len]
  (ec.io.crypto/pbkdf2-hmac password salt iterations key-len))

(ns re)
(defn- trim-trailing-empty [xs]
  (let [v (vec xs)]
    (loop [n (count v)]
      (if (and (> n 0) (= "" (nth v (dec n))))
        (recur (dec n))
        (apply list (subvec v 0 n))))))
(defn split
  ([s pat] (apply list (ec.re/split pat (str s))))
  ([s pat opts]
   (let [parts (ec.re/split pat (str s))]
     (if (and (or (list? opts) (vector? opts) (seq? opts)) (some #(= :trim %) opts))
       (trim-trailing-empty parts)
       (apply list parts)))))
(defn run
  ([s pat] (if-let [m (ec.re/find pat (str s))] (tuple :match (apply list m)) :nomatch))
  ([s pat _opts] (if-let [m (ec.re/find pat (str s))] (tuple :match (apply list m)) :nomatch)))

(ns BeamLisp.Env)
(defn source_capture_context! [] {:env 1})
(defn source_bind_context! [_tok] :ok)
(defn source_with_env! [_e f] (f))
(defn source_mailbox_context! [] :ok)
(defn source_execution_active? [] false)
(defn execution_origin [] :native)
(defn source_critical_target? [_t _f] false)

(ns String)
(defn normalize
  ([s] (str s))
  ([s _form] (str s)))

(ns os)
(defn getpid []
  (String/to_charlist (ec.sys/pid)))
(defn type [] (tuple :unix :linux))

(ns BeamLisp)
(defn argv [] (apply list (or (ec.sys/argv) [])))
(defn with_cwd [_cwd f] (f))
(defn with_argv [_argv f] (f))

(ns BeamLisp.Env)
(defn with_code_lease [_mods f] (f))
(defn own_names [_ns] (list))
(defn undefine_var [_ns _nm] :ok)

(ns BeamLisp.Refs)
(defn spawn_owned
  ([f] (ec.system.process/spawn f))
  ([f mode] (spawn_owned f mode nil))
  ([f mode _mods]
   (let [p (ec.system.process/spawn f)]
     (cond
       (= mode :monitor) (tuple p (ec.system.process/monitor p))
       (= mode :link) (do (ec.system.process/link p) p)
       :else p))))

(ns Process)
(defn flag [k v]
  (let [pk [:$proc_flag k]
        old (ec.system.process/pdict-get pk false)]
    (ec.system.process/pdict-put pk v)
    old))

(ns file)
(defn change_mode [p mode]
  (try (ec.io.files/chmod p mode) :ok (catch e (tuple :error (ex-message e)))))
(defn list_dir [dir]
  (try
    (tuple :ok (map ec.str/codepoints (ec.io.files/ls dir)))
    (catch e (tuple :error :enoent))))

(ns String)
(defn duplicate [s n]
  (let [s (str s) n (max 0 (or n 0))]
    (apply str (repeat n s))))
(defn reverse [s]
  (apply str (ec.core/reverse (seq (str s)))))
(defn to_integer
  ([s] (ec.data.codec/parse-integer (ec.str/trim (str s))))
  ([s base] (ec.data.codec/parse-integer (ec.str/trim (str s)) base)))

(ns DateTime)
(defn shift_zone! [dt tz]
  (let [offset-sec (cond
                     (or (= tz "UTC") (= tz "Etc/UTC")) 0
                     (= tz "Africa/Casablanca") 3600
                     (= tz "Europe/Paris") 3600
                     (= tz "Europe/London") 0
                     :else 0)
        unix-ms (if (map? dt) (ec.core.time/to-unix dt :millisecond) 0)
        shifted (ec.core.time/from-unix (+ unix-ms (* offset-sec 1000)) :millisecond)]
    (if (map? shifted) (assoc shifted :time_zone tz :utc_offset offset-sec) shifted)))

(ns System)
(def ^:private __sig_traps (ec.table/new :__ec_sig_traps__))
(defn trap_signal
  ([sig f] (trap_signal sig (ec.system.process/make-ref) f))
  ([sig id f]
   (ec.table/put __sig_traps [sig id] f)
   (tuple :ok id)))
(defn untrap_signal [sig id]
  (ec.table/delete __sig_traps [sig id])
  :ok)

(ns calendar)
(defn is_leap_year [y]
  (and (integer? y)
       (or (= 0 (rem y 400))
           (and (= 0 (rem y 4)) (not= 0 (rem y 100))))))
(defn last_day_of_the_month [y m]
  (cond
    (contains? #{1 3 5 7 8 10 12} m) 31
    (contains? #{4 6 9 11} m) 30
    (= m 2) (if (is_leap_year y) 29 28)
    :else 0))
(defn valid_date
  ([tup] (and (tuple? tup) (= 3 (ec.core.collections.tuple/size tup))
              (valid_date (elem tup 0) (elem tup 1) (elem tup 2))))
  ([y m d]
   (and (integer? y) (integer? m) (integer? d)
        (>= m 1) (<= m 12)
        (>= d 1) (<= d (last_day_of_the_month y m)))))
(defn datetime_to_gregorian_seconds [dt]
  (let [d (elem dt 0) t (elem dt 1)]
    (+ (* (date_to_gregorian_days d) 86400)
       (* (elem t 0) 3600)
       (* (elem t 1) 60)
       (elem t 2))))
(defn gregorian_seconds_to_datetime [secs]
  (let [days (quot secs 86400)
        rem-s (rem secs 86400)
        h (quot rem-s 3600)
        m (quot (rem rem-s 3600) 60)
        s (rem rem-s 60)]
    (tuple (gregorian_days_to_date days) (tuple h m s))))

(ns file)
(defn- path->str [p]
  (cond
    (string? p) p
    (or (list? p) (vector? p)) (ec.str/from-unicode p)
    :else (str p)))
(defn change_mode [p mode]
  (try (ec.io.files/chmod (path->str p) mode) :ok (catch e (tuple :error (ex-message e)))))
(defn open [p modes]
  (let [ps (path->str p)
        mlist (if (or (list? modes) (vector? modes) (seq? modes)) modes (list))
        write? (some #(or (= :write %) (= :append %)) mlist)]
    (cond
      (ec.io.files/exists? ps)
      (do
        (when (and (some #(= :write %) mlist) (not (some #(= :append %) mlist)))
          (ec.io.files/write ps ""))
        (tuple :ok {:__file_fd__ true :path ps :modes mlist :pos (atom 0)}))
      write?
      (do
        (ec.io.files/append ps "")
        (tuple :ok {:__file_fd__ true :path ps :modes mlist :pos (atom 0)}))
      :else
      (tuple :error :enoent))))
(defn write [fd data]
  (try
    (when (and (map? fd) (:path fd))
      (ec.io.files/append (:path fd) data))
    :ok
    (catch e (tuple :error (ex-message e)))))
(defn position [fd loc]
  (try
    (let [ps (:path fd)
          [st info] (ec.io.files/stat ps)
          sz (if (= st :ok) (or (:size info) 0) 0)
          new-pos (cond
                    (= loc :eof) sz
                    (= loc :bof) 0
                    (= loc :cur) (if (:pos fd) @(:pos fd) 0)
                    (integer? loc) loc
                    (and (tuple? loc) (= :bof (elem loc 0))) (elem loc 1)
                    (and (tuple? loc) (= :eof (elem loc 0))) (+ sz (elem loc 1))
                    (and (tuple? loc) (= :cur (elem loc 0))) (+ (if (:pos fd) @(:pos fd) 0) (elem loc 1))
                    :else 0)]
      (when (:pos fd) (reset! (:pos fd) new-pos))
      (tuple :ok new-pos))
    (catch e (tuple :error (ex-message e)))))
(defn pread [fd pos len]
  (try
    (let [data (ec.io.files/read (:path fd))
          sz (ec.str/byte-size data)]
      (if (>= pos sz)
        :eof
        (let [take-n (min len (- sz pos))]
          (tuple :ok (ec.str/binary-part data pos take-n)))))
    (catch e (tuple :error (ex-message e)))))
(defn read [fd len]
  (let [p (if (:pos fd) @(:pos fd) 0)
        r (pread fd p len)]
    (when (and (tuple? r) (= :ok (elem r 0)) (:pos fd))
      (swap! (:pos fd) + (ec.str/byte-size (elem r 1))))
    r))
(defn read_file_info
  ([p] (read_file_info p (list)))
  ([p _opts]
   (let [ps (path->str p)
         [st info] (ec.io.files/stat ps)]
     (if (= st :ok)
       ;; Erlang #file_info record tuple: {:file_info size type access atime mtime ctime mode links ...}
       (tuple :ok (tuple :file_info
                         (or (:size info) 0)
                         (or (:type info) :regular)
                         :read_write
                         (or (:mtime info) 0)
                         (or (:mtime info) 0)
                         (or (:mtime info) 0)
                         (or (:mode info) 420)
                         1 0 0 0 0 0))
       (tuple :error :enoent)))))
(defn sync [fd]
  (try
    (when (and (map? fd) (:path fd))
      (ec.io.files/sync (:path fd)))
    :ok
    (catch e (tuple :error (ex-message e)))))
(defn close [_fd] :ok)
(defn rename [src dst]
  (try (ec.io.files/rename (path->str src) (path->str dst)) :ok (catch e (tuple :error (ex-message e)))))
(defn write_file
  ([p data] (write_file p data (list)))
  ([p data opts]
   (try
     (let [ps (path->str p)]
       (ec.io.files/write ps data)
       (when (some #(= :sync %) (or opts (list)))
         (ec.io.files/sync ps))
       :ok)
     (catch e (tuple :error (ex-message e))))))
(defn read_file [p]
  (try (tuple :ok (ec.io.files/read (path->str p))) (catch e (tuple :error (ex-message e)))))
(defn delete [p]
  (try (ec.io.files/rm (path->str p)) :ok (catch e (tuple :error (ex-message e)))))

(ns BeamLisp.Env)
(defn capture [] {:generation nil :env :native})
(defn bind [_env] :ok)
(defn retain_code! [_mods] (ec.system.process/make-ref))
(defn release_code! [_lease] :ok)
(defn register_code_metadata! [_lease _meta] (ec.system.process/make-ref))
(defn with_code_metadata! [_lease _meta f] (f nil))
(defn with_env [_env f] (f))
(defn capture_native_context! [] :native-context)
(defn with_supervisor_execution! [f] (f))
(defn framework_owner_evidence [_pid] {:module :ec_native :declaration nil})
(defn adopt_framework! [& _] :ok)
(defn release_framework! [& _] :ok)
(defn verify_framework_registration! [& _] :ok)
(defn verify_native_registration! [& _] :ok)
(defn assert_managed_callback! [& _] :ok)
(defn assert_native_framework_execution! [& _] :ok)
(defn assert_native_command_callback_inactive! [& _] :ok)
(defn code_lease_active? [& _] true)
(defn code_lease_covers_generation? [& _] true)
(defn server_initializing? [& _] false)
(defn server_start_receipt! [& _] {:ok true})
(defn supervisor_start_receipt! [& _] {:ok true})
(defn native_process_start_evidence! [& _] {:ok true})

;; Iterative O(1)-stack, O(N) zero-copy `every?` / `not-every?` overriding core.bl recursive every?

(ns BeamLisp.AOTCache)
(defn enabled? [] false)

(ns Float)
(defn parse [s]
  (let [txt (str s)]
    (if-let [m (ec.re/find #"^([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(.*)$" txt)]
      (let [num-s (nth m 1)
            rest-s (nth m 2)]
        (try
          (tuple (ec.str/parse-float num-s) rest-s)
          (catch _ :error)))
      :error)))

(ns binary)
(defn split
  ([subject pat] (split subject pat (list)))
  ([subject pat opts]
   (let [txt (str subject)
         p (str pat)
         global? (and (or (list? opts) (vector? opts) (seq? opts))
                      (some #(= :global %) opts))
         trim? (and (or (list? opts) (vector? opts) (seq? opts))
                    (some #(= :trim %) opts))
         parts (if global?
                 (vec (ec.str/split txt p))
                 (let [idx (ec.str/index-of txt p)]
                   (if (nil? idx)
                     [txt]
                     [(ec.str/subs txt 0 idx) (ec.str/subs txt (+ idx (count p)))])))
         parts (if trim?
                 (loop [n (count parts)]
                   (if (and (> n 0) (= "" (nth parts (dec n))))
                     (recur (dec n))
                     (subvec parts 0 n)))
                 parts)]
     (apply list parts))))

(ns lists)
(defn nth [i xs]
  (core/nth (vec xs) (dec i)))
(defn foldl [f acc xs]
  (core/reduce (fn [a x] (f x a)) acc xs))
(defn usort
  ([xs] (apply list (distinct (ec.core/seq-sort xs))))
  ([f xs] (apply list (distinct (ec.core/seq-sort f xs)))))

(ns calendar)
(defn system_time_to_universal_time
  ([ts] (system_time_to_universal_time ts :second))
  ([ts unit]
   (let [secs (case unit
                :millisecond (quot ts 1000)
                :microsecond (quot ts 1000000)
                :nanosecond (quot ts 1000000000)
                ts)]
     (gregorian_seconds_to_datetime (+ 62167219200 secs)))))

(ns crypto)
(defn exor [a b]
  (let [n (min (ec.str/byte-size a) (ec.str/byte-size b))]
    (ec.data.bytes/from-iolist
      (loop [i 0 acc (list)]
        (if (>= i n)
          (reverse acc)
          (recur (+ i 1) (conj acc (ec.core.numbers/bit-xor (ec.data.bytes/at a i) (ec.data.bytes/at b i)))))))))

;; ============================================================================
;; Clojure Numeric Tower, Parsers & Portable Math Host Constants (Pure Enchant)
;; ============================================================================

;; First-class Value::Prim aliases for legacy BEAM runtime spellings
;; (replaces hardcoded multi-pattern match arms in `runtime/src/macro_eval.rs`).
(ns BeamLisp.ExInfo)
(def ex_info (ec.kernel/prim :ex-info))
(def ex_message (ec.kernel/prim :ex-message))
(def ex_data (ec.kernel/prim :ex-data))

(ns BeamLisp.Vector)
(def new (ec.kernel/prim :vec))

(ns BeamLisp.Ns.Rt)
(def reduced (ec.kernel/prim :reduced))
(def seq (ec.kernel/prim :seq))
