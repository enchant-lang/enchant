;; Enchant-Native Stdlib Extensions & Legacy BEAM/Elixir Compatibility Layer
;;
;; Architecture:
;;   * The native Rust kernel (`src/host_ec.rs`) exposes ONLY minimal,
;;     capability-shaped Enchant primitives (`ec.sys/*`, `ec.fs/*`, `ec.str/*`,
;;     `ec.re/*`, `ec.json/*`, `ec.crypto/*`, `ec.time/*`, `ec.table/*`,
;;     `ec.proc/*`, `ec.net/*`).
;;   * Path manipulation (`ec.path`), reactive actor servers (`proc.server`,
;;     `proc.bus`, `proc.reg`), and legacy BEAM/Elixir host module adapters
;;     live right here in pure Enchant (`.ec`).

;; ============================================================================
;; 1. Core Enchant Extensions (loaded into root/core namespace)
;; ============================================================================

(ns ec.core)

(defn boolean [x] (if x true false))
(defn pos? [n] (> n 0))
(defn neg? [n] (< n 0))
(defn zero? [n] (= n 0))

(defn fnil
  ([f default]
   (fn
     ([a] (f (if (nil? a) default a)))
     ([a b] (f (if (nil? a) default a) b))
     ([a b c] (f (if (nil? a) default a) b c))
     ([a b c & more] (apply f (if (nil? a) default a) b c more))))
  ([f d1 d2]
   (fn
     ([a b] (f (if (nil? a) d1 a) (if (nil? b) d2 b)))
     ([a b c] (f (if (nil? a) d1 a) (if (nil? b) d2 b) c))
     ([a b c & more] (apply f (if (nil? a) d1 a) (if (nil? b) d2 b) c more)))))

(defn re-pattern [s] (ec.re/compile s))
(defn re-find [re s]
  (let [m (ec.re/find re s)]
    (when m
      (if (= 1 (count m)) (first m) m))))
(defn re-matches [re s]
  (let [m (ec.re/find re s)]
    (when (and m (= (first m) s))
      (if (= 1 (count m)) (first m) m))))
(defn re-seq [re s]
  (let [rows (ec.re/scan re s)]
    (mapv (fn [m] (if (= 1 (count m)) (first m) m)) rows)))

(defn set [coll]
  (if (nil? coll)
    #{}
    (into #{} coll)))

(defn ok
  ([st] [:ok st])
  ([st extra] [:ok st extra]))

(defn reply
  ([val st] [:reply val st])
  ([val st extra] [:reply val st extra]))

(defn noreply
  ([st] [:noreply st])
  ([st extra] [:noreply st extra]))

(defmacro cond-> [expr & clauses]
  (let [g (gensym "cond")
        steps (reduce
                (fn [acc [test step]]
                  (let [step-form (if (seq? step)
                                    (list* (first step) g (rest step))
                                    (list step g))]
                    (conj acc g (list 'if test step-form g))))
                [g expr]
                (partition 2 clauses))]
    (list 'let steps g)))

(defmacro cond->> [expr & clauses]
  (let [g (gensym "cond")
        steps (reduce
                (fn [acc [test step]]
                  (let [step-form (if (seq? step)
                                    (concat step (list g))
                                    (list step g))]
                    (conj acc g (list 'if test step-form g))))
                [g expr]
                (partition 2 clauses))]
    (list 'let steps g)))

(defmacro some-> [expr & forms]
  (let [g (gensym "some")
        steps (reduce
                (fn [acc step]
                  (let [step-form (if (seq? step)
                                    (list* (first step) g (rest step))
                                    (list step g))]
                    (conj acc g (list 'if (list 'nil? g) nil step-form))))
                [g expr]
                forms)]
    (list 'let steps g)))

(defmacro some->> [expr & forms]
  (let [g (gensym "some")
        steps (reduce
                (fn [acc step]
                  (let [step-form (if (seq? step)
                                    (concat step (list g))
                                    (list step g))]
                    (conj acc g (list 'if (list 'nil? g) nil step-form))))
                [g expr]
                forms)]
    (list 'let steps g)))

(defmacro if-some
  ([bindings then] (list 'if-some bindings then nil))
  ([bindings then else]
   (let [form (first bindings)
         tst (second bindings)
         tmp (gensym "some")]
     (list 'let [tmp tst]
       (list 'if (list 'nil? tmp)
         else
         (list 'let [form tmp] then))))))

(defmacro when-some [bindings & body]
  (let [form (first bindings)
        tst (second bindings)
        tmp (gensym "some")]
    (list 'let [tmp tst]
      (list 'when (list 'some? tmp)
        (list* 'let [form tmp] body)))))

;; ============================================================================
;; 2. Pure Enchant Path Library (`ec.path/*`)
;; ============================================================================

(ns ec.path)

(defn- strip-trailing-slash [s]
  (if (and (> (count s) 1) (ec.str/ends-with? s "/"))
    (recur (ec.str/subs s 0 (dec (count s))))
    s))

(defn join
  ([parts]
   (if (or (vector? parts) (seq? parts))
     (apply join parts)
     (str parts)))
  ([a b]
   (let [sa (str a) sb (str b)]
     (cond
       (empty? sb) sa
       (ec.str/starts-with? sb "/") sb
       (empty? sa) sb
       (ec.str/ends-with? sa "/") (str sa sb)
       :else (str sa "/" sb))))
  ([a b & more]
   (reduce join (join a b) more)))

(defn basename [p]
  (let [s (strip-trailing-slash (str p))]
    (if (= s "/")
      "/"
      (let [idx (ec.str/last-index-of s "/")]
        (if (nil? idx) s (ec.str/subs s (inc idx)))))))

(defn dirname [p]
  (let [s (strip-trailing-slash (str p))]
    (if (= s "/")
      "/"
      (let [idx (ec.str/last-index-of s "/")]
        (cond
          (nil? idx) "."
          (= idx 0) "/"
          :else (ec.str/subs s 0 idx))))))

(defn rootname
  ([p]
   (let [s (str p)
         slash (ec.str/last-index-of s "/")
         dot (ec.str/last-index-of s ".")]
     (if (and (some? dot)
              (or (nil? slash) (> dot (inc slash)))
              (> dot 0))
       (ec.str/subs s 0 dot)
       s)))
  ([p ext]
   (let [s (str p) e (str ext)]
     (if (ec.str/ends-with? s e)
       (ec.str/subs s 0 (- (count s) (count e)))
       s))))

(defn expand
  ([p] (ec.fs/expand-path p))
  ([p base] (ec.fs/expand-path p base)))

(defn wildcard [pat]
  (ec.fs/glob pat))

;; ============================================================================
;; 3. Enchant-Native Actor Server, Reactive Bus & Client Registry
;;    (`proc.server`, `proc.bus`, `proc.reg` backed directly by `ec.proc/*`)
;; ============================================================================

(ns proc.bus)

(def bus-clause :ec.proc/bus)

(defn init-state [opts]
  {:subs {}
   :demand (or (:demand opts) 64)
   :max-lag (or (:max-lag opts) 128)
   :seq 0})

(defn add-sub [st pid]
  (let [ref (ec.proc/monitor pid)]
    (assoc-in st [:subs pid]
              {:pid pid :ref ref :demand 0 :queue [] :policy :drop-oldest :max-lag 64})))

(defn configure-sub [st pid id policy max-lag]
  (let [cur (or (get-in st [:subs pid])
                {:pid pid :ref (ec.proc/monitor pid) :demand 0 :queue []})]
    (assoc-in st [:subs pid]
              (assoc cur :id id :policy (or policy :drop-oldest) :max-lag (or max-lag 64)))))

(defn- flush-sub [sub]
  (let [q (or (:queue sub) [])
        d (or (:demand sub) 0)]
    (if (and (pos? d) (seq q))
      (let [n (min d (count q))
            batch (vec (take n q))
            rem-q (vec (drop n q))]
        (ec.proc/send (:pid sub) [:events batch])
        (assoc sub :demand (- d n) :queue rem-q))
      sub)))

(defn demand-from [st pid n]
  (if-let [sub (get-in st [:subs pid])]
    (let [sub2 (flush-sub (assoc sub :demand (+ (or (:demand sub) 0) (max 1 n))))]
      (assoc-in st [:subs pid] sub2))
    st))

(defn append-event [st ev]
  (let [subs (or (:subs st) {})]
    (assoc st :subs
           (reduce
             (fn [acc [pid sub]]
               (let [q (conj (vec (or (:queue sub) [])) ev)
                     ml (or (:max-lag sub) (:max-lag st) 64)
                     q2 (if (> (count q) ml)
                          (vec (drop (- (count q) ml) q))
                          q)
                     sub2 (flush-sub (assoc sub :queue q2))]
                 (assoc acc pid sub2)))
             {}
             subs))))

(defn remove-sub [st pid]
  (update st :subs dissoc pid))

(ns proc.reg)

(def registry-clause :ec.proc/registry)

(defn init-state [keys-vec]
  {:entries {} :reg-keys (vec (or keys-vec []))})

(defn- matches? [attrs query]
  (if (empty? query)
    true
    (every? (fn [[k v]] (= (get attrs k) v)) query)))

(defn register-entry [st pid attrs]
  (let [ref (ec.proc/monitor pid)]
    (assoc-in st [:entries pid] {:pid pid :ref ref :attrs (or attrs {})})))

(defn remove-entry [st pid]
  (update st :entries dissoc pid))

(defn find-all [st query]
  (vec (keep (fn [[_ e]]
               (when (matches? (:attrs e) (or query {}))
                 (assoc (:attrs e) :pid (:pid e))))
             (or (:entries st) {}))))

(defn register [server pid attrs]
  (proc.server/call server [:proc.reg/register pid attrs] 5000))

(defn entries
  ([server] (entries server {}))
  ([server query] (proc.server/call server [:proc.reg/entries (or query {})] 5000)))

(ns proc.server)

(defn- unwrap-reply [res default-st]
  (if (vector? res)
    (case (first res)
      :ok [nil (second res)]
      :reply [(second res) (nth res 2)]
      :noreply [nil (second res)]
      [res default-st])
    [res default-st]))

(defn run-server-loop! [spec init-arg]
  (let [init-fn (:init spec)
        call-fn (:handle-call spec)
        cast-fn (:handle-cast spec)
        info-fn (:handle-info spec)
        has-bus? (:bus? spec)
        has-reg? (:reg? spec)
        [_ user-st] (unwrap-reply (if init-fn (init-fn init-arg) [:ok {}]) {})
        base-st (merge
                  (if has-bus? (proc.bus/init-state init-arg) {})
                  (if has-reg? (proc.reg/init-state (:reg-keys spec)) {})
                  (if (map? user-st) user-st {:state user-st}))]
    (loop [st base-st]
      (let [next-st
            (receive
              [:$call from ref req]
              (cond
                (and has-reg? (vector? req) (= :proc.reg/register (first req)))
                (let [st2 (proc.reg/register-entry st (second req) (nth req 2))]
                  (ec.proc/send from [:$reply ref :ok])
                  st2)
                (and has-reg? (vector? req) (= :proc.reg/entries (first req)))
                (do
                  (ec.proc/send from [:$reply ref (proc.reg/find-all st (second req))])
                  st)
                :else
                (let [res (if call-fn (call-fn req from st) [:reply :ok st])
                      [val st2] (unwrap-reply res st)]
                  (ec.proc/send from [:$reply ref val])
                  st2))

              [:$cast msg]
              (if cast-fn
                (let [[_ st2] (unwrap-reply (cast-fn msg st) st)] st2)
                st)

              [:subscribe pid]
              (if has-bus? (proc.bus/add-sub st pid) st)

              [:flow-options pid id policy max-lag]
              (if has-bus? (proc.bus/configure-sub st pid id policy max-lag) st)

              [:demand n pid]
              (if has-bus? (proc.bus/demand-from st pid n) st)

              [:DOWN _ref :process dead-pid _reason]
              (let [st1 (if has-bus? (proc.bus/remove-sub st dead-pid) st)
                    st2 (if has-reg? (proc.reg/remove-entry st1 dead-pid) st1)]
                st2)

              msg
              (if info-fn
                (let [[_ st2] (unwrap-reply (info-fn msg st) st)] st2)
                st))]
        (recur next-st)))))

(defn start
  ([spec init-arg] (start spec init-arg {}))
  ([spec init-arg opts]
   (let [caller (ec.proc/self)
         ready-ref (ec.proc/make-ref)
         nm (:name opts)
         pid (ec.proc/spawn
               (fn []
                 (when nm (ec.proc/register nm (ec.proc/self)))
                 (ec.proc/send caller [:$started ready-ref (ec.proc/self)])
                 (run-server-loop! spec init-arg)))]
     (receive
       [:$started r p] :when (= r ready-ref) p
       (after 5000 pid)))))

(defn call
  ([server req] (call server req 5000))
  ([server req timeout-ms]
   (let [ref (ec.proc/make-ref)
         me (ec.proc/self)]
     (ec.proc/send server [:$call me ref req])
     (receive
       [:$reply r val] :when (= r ref) val
       (after (or timeout-ms 5000)
         (throw (ex-info "proc.server/call timeout" {:req req})))))))

(defn cast [server msg]
  (ec.proc/send server [:$cast msg])
  :ok)

(defmacro defserver [name & clauses]
  (let [parsed (reduce
                 (fn [acc cl]
                   (let [head (first cl)]
                     (cond
                       (= head 'init)
                       (assoc acc :init (list* 'fn (second cl) (drop 2 cl)))
                       (= head 'handle-call)
                       (update acc :calls conj [(second cl) (nth cl 2) (drop 3 cl)])
                       (= head 'handle-cast)
                       (update acc :casts conj [(second cl) (nth cl 2) (drop 3 cl)])
                       (= head 'handle-info)
                       (update acc :infos conj [(second cl) (nth cl 2) (drop 3 cl)])
                       (= head 'bus)
                       (assoc acc :bus? true)
                       (= head 'registry)
                       (assoc acc :reg? true)
                       :else acc)))
                 {:calls [] :casts [] :infos [] :bus? false :reg? false}
                 clauses)
        build-call-fn (when (seq (:calls parsed))
                        (list* 'fn
                               (map (fn [[pat [from-sym st-sym] body]]
                                      (list* [pat from-sym st-sym] body))
                                    (:calls parsed))))
        build-cast-fn (when (seq (:casts parsed))
                        (list* 'fn
                               (map (fn [[pat [st-sym] body]]
                                      (list* [pat st-sym] body))
                                    (:casts parsed))))
        build-info-fn (when (seq (:infos parsed))
                        (list* 'fn
                               (map (fn [[pat [st-sym] body]]
                                      (list* [pat st-sym] body))
                                    (:infos parsed))))]
    (list 'def name
          {:name (str name)
           :bus? (:bus? parsed)
           :reg? (:reg? parsed)
           :init (:init parsed)
           :handle-call build-call-fn
           :handle-cast build-cast-fn
           :handle-info build-info-fn})))

(ns ec.core)
(def start proc.server/start)
(def call proc.server/call)
(def cast proc.server/cast)

;; ============================================================================
;; 4. Thin Pure-Enchant Legacy BEAM/Elixir Compatibility Adapters
;; ============================================================================

(ns bl.json)
(defn encode [v] (ec.json/encode v))
(defn decode [s] (ec.json/decode s))
(defn try-encode [v] (try [:ok (ec.json/encode v)] (catch e [:error (ex-message e)])))
(defn try-decode [s] (try [:ok (ec.json/decode s)] (catch e [:error (ex-message e)])))

(ns Jason)
(defn encode! [v] (ec.json/encode v))
(defn decode! [s] (ec.json/decode s))
(defn encode [v] (try [:ok (ec.json/encode v)] (catch e [:error (ex-message e)])))
(defn decode [s] (try [:ok (ec.json/decode s)] (catch e [:error (ex-message e)])))

(ns clojure.edn)
(defn read-string [s] (ec.edn/read-string s))

(ns Path)
(defn join
  ([parts] (ec.path/join parts))
  ([a b] (ec.path/join a b))
  ([a b & more] (apply ec.path/join a b more)))
(defn basename [p] (ec.path/basename p))
(defn dirname [p] (ec.path/dirname p))
(defn rootname
  ([p] (ec.path/rootname p))
  ([p ext] (ec.path/rootname p ext)))
(defn expand
  ([p] (ec.path/expand p))
  ([p base] (ec.path/expand p base)))
(defn wildcard [pat] (ec.path/wildcard pat))

(ns File)
(defn read! [p] (ec.fs/read p))
(defn read [p] (try [:ok (ec.fs/read p)] (catch e [:error (ex-message e)])))
(defn write! [p data] (ec.fs/write p data))
(defn write [p data] (try (ec.fs/write p data) (catch e [:error (ex-message e)])))
(defn exists? [p] (ec.fs/exists? p))
(defn dir? [p] (ec.fs/dir? p))
(defn regular? [p] (ec.fs/file? p))
(defn ls! [p] (ec.fs/ls p))
(defn ls [p] (try [:ok (ec.fs/ls p)] (catch e [:error (ex-message e)])))
(defn mkdir_p! [p] (ec.fs/mkdir-p p))
(defn mkdir_p [p] (try (ec.fs/mkdir-p p) (catch e [:error (ex-message e)])))
(defn rm [p] (ec.fs/rm p))
(defn rm! [p] (let [r (ec.fs/rm p)] (if (= r :ok) :ok (throw (ex-info (str "File/rm! failed: " p) {:path p})))))
(defn rename [a b] (ec.fs/rename a b))
(defn rename! [a b] (let [r (ec.fs/rename a b)] (if (= r :ok) :ok (throw (ex-info (str "File/rename! failed: " a) {:src a :dst b})))))
(defn stat [p] (ec.fs/stat p))
(defn stat! [p] (let [[st m] (ec.fs/stat p)] (if (= st :ok) m (throw (ex-info (str "File/stat! failed: " p) {:path p})))))
(defn lstat [p] (ec.fs/lstat p))
(defn lstat! [p] (let [[st m] (ec.fs/lstat p)] (if (= st :ok) m (throw (ex-info (str "File/lstat! failed: " p) {:path p})))))
(defn read_link [p] (ec.fs/read-link p))
(defn ln_s [target link] (ec.fs/symlink target link))
(defn chmod! [p mode] (ec.fs/chmod p mode))
(defn cwd! [] (ec.sys/cwd))
(defn stream!
  ([p] (ec.fs/read-lines p))
  ([p _modes] (ec.fs/read-lines p)))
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
  ([s sep opts] (ec.str/split s sep opts)))
(defn replace
  ([s pat rep] (ec.str/replace s pat rep))
  ([s pat rep opts] (ec.str/replace s pat rep opts)))
(defn starts_with? [s prefix] (ec.str/starts-with? s prefix))
(defn ends_with? [s suffix] (ec.str/ends-with? s suffix))
(defn contains? [s sub] (ec.str/contains? s sub))
(defn to_charlist [s] (ec.str/codepoints s))
(defn graphemes [s] (ec.str/graphemes s))
(defn length [s] (ec.str/length s))
(defn slice
  ([s start len] (ec.str/slice s start len))
  ([s start] (ec.str/subs s start)))
(defn last [s] (ec.str/last s))
(defn to_atom [s] (keyword (str s)))
(defn valid? [s] (string? s))

(ns Regex)
(defn compile!
  ([pat] (ec.re/compile pat))
  ([pat opts] (ec.re/compile pat opts)))
(defn match? [re s] (ec.re/match? re s))
(defn run [re s] (ec.re/find re s))
(defn scan [re s] (ec.re/scan re s))
(defn replace
  ([re s rep] (ec.re/replace re s rep true))
  ([re s rep opts]
   (let [global? (if (map? opts) (not= false (:global opts)) true)]
     (ec.re/replace re s rep global?))))
(defn split
  ([re s] (ec.re/split re s))
  ([re s opts]
   (let [parts (when (map? opts) (:parts opts))]
     (if parts (ec.re/split re s parts) (ec.re/split re s)))))

(ns System)
(defn get_env
  ([k] (ec.sys/env k))
  ([k default] (ec.sys/env k default)))
(defn fetch_env! [k] (ec.sys/fetch-env! k))
(defn argv [] (ec.sys/argv))
(defn find_executable [prog] (ec.sys/find-exec prog))
(defn cmd
  ([prog args] (ec.sys/cmd prog args {}))
  ([prog args opts]
   (let [m (cond
             (map? opts) opts
             (seq? opts) (reduce (fn [acc item]
                                   (if (and (or (vector? item) (tuple? item)) (>= (count item) 2))
                                     (assoc acc (first item) (second item))
                                     acc))
                                 {} opts)
             :else {})]
     (ec.sys/cmd prog args m))))
(defn monotonic_time
  ([] (ec.time/monotonic :nanosecond))
  ([unit] (ec.time/monotonic unit)))
(defn system_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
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

(ns Base)
(defn encode16
  ([data] (ec.crypto/hex-encode data :upper))
  ([data opts]
   (let [case-opt (cond
                    (map? opts) (:case opts)
                    (seq? opts) (some (fn [x] (when (and (or (vector? x) (tuple? x)) (= :case (first x))) (second x))) opts)
                    :else :upper)]
     (ec.crypto/hex-encode data (or case-opt :upper)))))
(defn encode64 [data] (ec.crypto/b64-encode data))
(defn decode64! [s] (ec.crypto/b64-decode s))
(defn decode64 [s] (try [:ok (ec.crypto/b64-decode s)] (catch _ :error)))

(ns crypto)
(defn hash [_alg data] (ec.crypto/sha256 data))
(defn hash_init [_alg] (ec.crypto/hash-init))
(defn hash_update [ctx data] (ec.crypto/hash-update ctx data))
(defn hash_final [ctx] (ec.crypto/hash-final ctx))

(ns DateTime)
(defn from_unix
  ([ts] (ec.time/from-unix ts :second))
  ([ts unit] (ec.time/from-unix ts unit)))
(defn to_unix
  ([dt] (ec.time/to-unix dt :second))
  ([dt unit] (ec.time/to-unix dt unit)))
(defn from_iso8601 [s] (ec.time/from-iso8601 s))

(ns Calendar)
(defn strftime [dt fmt] (ec.time/strftime dt fmt))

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
     (if (empty? xs)
       ""
       (reduce (fn [acc x] (str acc sep x)) (str (first xs)) (rest xs))))))
(defn uniq [coll] (vec (distinct coll)))
(defn to_list [coll] (apply list coll))

(ns Process)
(defn sleep [ms] (ec.proc/sleep ms))
(defn whereis [nm] (ec.proc/whereis nm))
(defn send_after [pid msg ms] (ec.proc/send-after pid msg ms))
(defn alive? [pid] (ec.proc/alive? pid))
(defn monitor [pid] (ec.proc/monitor pid))
(defn demonitor [ref] (ec.proc/demonitor ref))
(defn get
  ([k] (ec.proc/pdict-get k))
  ([k default] (ec.proc/pdict-get k default)))
(defn put [k v] (ec.proc/pdict-put k v))
(defn delete [k] (ec.proc/pdict-delete k))

(ns ets)
(defn whereis [nm] (ec.table/whereis nm))
(defn new [nm _opts] (ec.table/new nm))
(defn insert [nm row]
  (let [k (if (tuple? row) (elem row 0) (first row))
        v (if (tuple? row) (elem row 1) (second row))]
    (ec.table/put nm k v)))
(defn lookup [nm k]
  (let [v (ec.table/get nm k :__ets_miss__)]
    (if (= v :__ets_miss__)
      []
      [(tuple k v)])))
(defn delete [nm k] (ec.table/delete nm k))
(defn tab2list [nm] (ec.table/entries nm))

(ns gen_tcp)

(defn- extract-opt [opts key default]
  (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
    (or (some (fn [item]
                (when (and (or (tuple? item) (vector? item))
                           (>= (count item) 2)
                           (= key (if (tuple? item) (elem item 0) (first item))))
                  (if (tuple? item) (elem item 1) (second item))))
              xs)
        default)))

(defn listen [port opts]
  (let [packet (extract-opt opts :packet :raw)
        ifaddr (extract-opt opts :ifaddr nil)]
    (if (and (or (tuple? ifaddr) (vector? ifaddr))
             (= :local (if (tuple? ifaddr) (elem ifaddr 0) (first ifaddr))))
      (let [path (if (tuple? ifaddr) (elem ifaddr 1) (second ifaddr))]
        (ec.net/listen-unix path packet))
      (ec.net/listen-tcp "127.0.0.1" port packet))))

(defn accept
  ([listener] (ec.net/accept listener))
  ([listener _timeout] (ec.net/accept listener)))

(defn connect
  ([addr port opts] (connect addr port opts :infinity))
  ([addr port opts _timeout]
   (let [packet (extract-opt opts :packet :raw)]
     (if (and (or (tuple? addr) (vector? addr))
              (= :local (if (tuple? addr) (elem addr 0) (first addr))))
       (let [path (if (tuple? addr) (elem addr 1) (second addr))]
         (ec.net/connect-unix path packet))
       (ec.net/connect-tcp (str addr) port packet)))))

(defn send [sock data] (ec.net/send sock data))

(defn recv
  ([sock len] (ec.net/recv sock len nil))
  ([sock len timeout]
   (ec.net/recv sock len (if (= timeout :infinity) nil timeout))))

(defn close [sock] (ec.net/close sock))

(defn controlling_process [sock pid] (ec.net/controlling-process sock pid))

(ns erlang)
(defn self [] (ec.proc/self))
(defn send [target msg] (ec.proc/send target msg))
(defn whereis [nm] (ec.proc/whereis nm))
(defn register [nm pid] (ec.proc/register nm pid))
(defn is_pid [x] (ec.proc/pid? x))
(defn is_reference [x] (ec.proc/ref? x))
(defn make_ref [] (ec.proc/make-ref))
(defn monitor [_kind pid] (ec.proc/monitor pid))
(defn demonitor
  ([ref] (ec.proc/demonitor ref))
  ([ref _opts] (ec.proc/demonitor ref)))
(defn exit [pid reason] (ec.proc/exit pid reason))
(defn get
  ([k] (ec.proc/pdict-get k))
  ([k default] (ec.proc/pdict-get k default)))
(defn put [k v] (ec.proc/pdict-put k v))
(defn erase [k] (ec.proc/pdict-delete k))
(defn monotonic_time
  ([] (ec.time/monotonic :nanosecond))
  ([unit] (ec.time/monotonic unit)))
(defn system_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn unique_integer
  ([] (ec.sys/unique-id))
  ([_opts] (ec.sys/unique-id)))
(defn byte_size [x] (ec.str/byte-size x))
(defn binary_to_integer
  ([s] (binary_to_integer s 10))
  ([s base]
   (let [r (ec.str/parse-int s base)]
     (cond (tuple? r) (elem r 0) (vector? r) (first r) :else (throw (ex-info (str "badarg: " s) {}))))))
(defn phash2
  ([x] (ec.crypto/phash x 134217728))
  ([x range] (ec.crypto/phash x range)))
(defn round [x]
  (if (int? x) x (erlang/trunc (if (>= x 0) (+ x 0.5) (- x 0.5)))))
(defn open_port [spec opts]
  (let [exe (if (tuple? spec) (elem spec 1) (second spec))
        pargs (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
                (or (some (fn [it]
                            (when (and (or (tuple? it) (vector? it))
                                       (= :args (if (tuple? it) (elem it 0) (first it))))
                              (vec (if (tuple? it) (elem it 1) (second it)))))
                          xs)
                    []))
        pkt (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
              (cond
                (some (fn [it]
                        (and (or (tuple? it) (vector? it))
                             (= :packet (if (tuple? it) (elem it 0) (first it)))
                             (= 4 (if (tuple? it) (elem it 1) (second it)))))
                      xs) 4
                (some (fn [it]
                        (and (or (tuple? it) (vector? it))
                             (= :line (if (tuple? it) (elem it 0) (first it)))))
                      xs) :line
                :else :raw))]
    (ec.proc/port-open exe pargs pkt)))
(defn port_command [port data] (ec.proc/port-send port data))
(defn port_close [port] (ec.proc/port-close port))
(defn iolist_to_binary [x] (str x))

(ns BeamLisp)
(defn argv [] (ec.sys/argv))

(ns BeamLisp.AOTCache)
(defn compiler_key [] "enchant-native-0.1")

(ns BeamLisp.Loader)
(defn search_dirs [] (ec.sys/load-paths))
(defn source_path [ns-name] (ec.sys/source-path ns-name))
(defn ns_home [ns-name] (ec.path/dirname (or (ec.sys/source-path ns-name) ".")))
(defn ensure_loaded [ns-name] (ec.sys/ensure-loaded ns-name))
(defn source_content [ns-name] (when-let [p (ec.sys/source-path ns-name)] (ec.fs/read p)))

(ns BeamLisp.Env)
(defn loaded_ns? [ns-name] (ec.sys/loaded-ns? ns-name))
(defn local_var? [ns-name var-name] (ec.ns/has-var? ns-name var-name))
(defn fetch! [ns-name var-name] (ec.ns/fetch ns-name var-name))
(defn peek [ns-name var-name] (ec.ns/peek ns-name var-name))
(defn alias_target [ns-name alias-name] (ec.ns/alias-target ns-name alias-name))
(defn doc_string [_ns _sym] nil)

(ns interop)
;; Native Enchant interop marker

(ns ec.core)
(defn keyword
  ([x]
   (cond
     (keyword? x) x
     (symbol? x) (ec.str/to-keyword (str x))
     (string? x) (ec.str/to-keyword x)
     :else (ec.str/to-keyword (str x))))
  ([ns-part nm]
   (if (nil? ns-part)
     (keyword nm)
     (ec.str/to-keyword (str (name ns-part) "/" (name nm))))))

(ns Map)
(defn delete [m k] (dissoc m k))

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
(defn spawn_exec [f] (ec.proc/spawn f))
(defn future_exec [f]
  (let [a (atom {:done false :val nil})]
    (ec.proc/spawn (fn [] (reset! a {:done true :val (f)})))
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
(defn ->json [v] (ec.json/encode v))
(defn from-json [s] (ec.json/decode s))

(ns ec.core)
(defn sorted-map? [_] false)
(defn sorted-set? [_] false)
(defn sorted? [_] false)
(defn coll? [x] (or (vector? x) (list? x) (seq? x) (map? x) (set? x)))
(defn sequential? [x] (or (vector? x) (list? x) (seq? x)))
(defn associative? [x] (or (map? x) (vector? x)))
(defn counted? [x] (or (vector? x) (map? x) (set? x) (string? x) (tuple? x)))
(defn ifn? [x] (or (fn? x) (keyword? x) (map? x) (set? x) (vector? x)))
(defn char? [x] (int? x))
(defn ratio? [_] false)
(defn decimal? [_] false)
(defn bytes? [_] false)
(defn double [x] (+ 0.0 x))
(defn int [x] (erlang/trunc x))
(defn long [x] (erlang/trunc x))

(ns BeamLisp.Record)
(defn record? [x] (and (map? x) (some? (:__type x))))
(defn record_module? [_] false)
(defn fields_of [x] (if (map? x) (vec (remove #(= % :__type) (keys x))) []))
(defn info [x] (when (record? x) {:type (:__type x) :fields (fields_of x)}))

(ns data.bounded-cache)
(defn footprint [x] (count (str x)))
(defn create [name & _opts] (ec.table/new name))
(defn get [name k] (ec.table/get name k nil))
(defn put! [name k v & _opts] (ec.table/put name k v) v)
(defn clear! [_name] :ok)

(ns BeamLisp.Reactive)
(defn derive [_deps f] {:__ec_derived_fn__ f})

(ns ec.core)
(defn name [x]
  (let [raw (cond
              (string? x) x
              (keyword? x) (let [s (str x)] (if (ec.str/starts-with? s ":") (ec.str/subs s 1) s))
              (symbol? x) (str x)
              :else (str x))
        idx (ec.str/index-of raw "/")]
    (if (some? idx) (ec.str/subs raw (inc idx)) raw)))

(defn namespace [x]
  (let [raw (cond
              (string? x) x
              (keyword? x) (let [s (str x)] (if (ec.str/starts-with? s ":") (ec.str/subs s 1) s))
              (symbol? x) (str x)
              :else (str x))
        idx (ec.str/index-of raw "/")]
    (when (some? idx) (ec.str/subs raw 0 idx))))

(ns ec.core)
(defn compare [a b]
  (cond
    (= a b) 0
    (nil? a) -1
    (nil? b) 1
    (< a b) -1
    :else 1))

(defn- ec-lt? [comp-fn a b]
  (let [r (comp-fn a b)]
    (cond
      (boolean? r) r
      (number? r) (< r 0)
      :else (boolean r))))

(defn- ec-merge [comp-fn xs ys]
  (loop [a xs b ys acc []]
    (cond
      (empty? a) (concat acc b)
      (empty? b) (concat acc a)
      (ec-lt? comp-fn (first b) (first a)) (recur a (rest b) (conj acc (first b)))
      :else (recur (rest a) b (conj acc (first a))))))

(defn sort
  ([coll] (sort compare coll))
  ([comp-fn coll]
   (let [v (vec (or coll []))
         n (count v)]
     (if (<= n 1)
       (seq v)
       (let [mid (quot n 2)
             left (sort comp-fn (subvec v 0 mid))
             right (sort comp-fn (subvec v mid n))]
         (ec-merge comp-fn left right))))))

(ns ec.core)
(defn disj
  ([s] s)
  ([s k] (if (nil? s) nil (set (remove #(= % k) s))))
  ([s k & ks] (reduce disj (disj s k) ks)))

(ns ec.core)
(defn repeat
  ([x] (lazy-seq (cons x (repeat x))))
  ([n x]
   (loop [i (max 0 (int n)) acc []]
     (if (zero? i) acc (recur (dec i) (conj acc x))))))
(defn repeatedly
  ([f] (lazy-seq (cons (f) (repeatedly f))))
  ([n f]
   (loop [i (max 0 (int n)) acc []]
     (if (zero? i) acc (recur (dec i) (conj acc (f)))))))

(ns clojure.re)
(defn re-pattern [s] (ec.re/compile s))
(defn re-find [re s] (core/re-find re s))
(defn re-matches [re s] (core/re-matches re s))
(defn re-seq [re s] (core/re-seq re s))
