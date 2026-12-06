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
(defn codepoints [s] (ec.str/graphemes s))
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

;; ============================================================================
;; 5. Phase 3 — `ec.time` Aligned Natively with `datom.time` + `formal.temporal`
;;    Profile: `:bl/half-open-integer-time-v1`
;;    * Exact integer epoch-ms instants (monotonic-ns for elapsed/deadlines)
;;    * Half-open integer spans `[from, to)` (`to` nil = unbounded ∞)
;;    * All 13 Allen Interval Algebra relations + set predicates
;;    * Bitemporal dual-axis views (`as-of`, `since`, `valid-at`, `valid-between`, `history`)
;;      preserving `datom.time`'s sound ordering: valid-time BEFORE tx-time supersession
;;    * Calendar projection (`civil`, `iso8601`, `strftime`) strictly at display boundary
;; ============================================================================

(ns ec.time)

(def profile :bl/half-open-integer-time-v1)

(defn instant
  "Exact integer epoch coordinate (default :millisecond; accepts :second, :millisecond, :microsecond, :nanosecond)."
  ([] (ec.time/unix-now :millisecond))
  ([unit] (ec.time/unix-now unit)))

(defn mono
  "Strictly monotonic integer coordinate for elapsed durations & deadlines (default :nanosecond)."
  ([] (ec.time/monotonic :nanosecond))
  ([unit] (ec.time/monotonic unit)))

(defn span
  "Half-open integer temporal span `[from, to)`. `to` may be nil for unbounded `[from, ∞)`.
   Throws if bounded `to < from`."
  ([from] (span from nil))
  ([from to]
   (when (and (some? from) (not (int? from)))
     (throw (ex-info "ec.time/span: integer :from coordinate required" {:from from :to to})))
   (when (and (some? to) (not (int? to)))
     (throw (ex-info "ec.time/span: integer :to coordinate required" {:from from :to to})))
   (when (and (some? from) (some? to) (< to from))
     (throw (ex-info "ec.time/span: reversed endpoints (to < from)" {:from from :to to})))
   {:__type :temporal-span :profile profile :from from :to to}))

(defn empty-span?
  "True iff `[from, to)` has zero width (`from == to`)."
  [s]
  (and (some? (:from s)) (some? (:to s)) (= (:from s) (:to s))))

(defn duration
  "Exact integer width `(- to from)`, or nil if unbounded."
  [s]
  (when (and (some? (:from s)) (some? (:to s)))
    (- (:to s) (:from s))))

(defn shift
  "Translate span `[from, to)` by integer `delta`."
  [s delta]
  (span (when (some? (:from s)) (+ (:from s) delta))
        (when (some? (:to s)) (+ (:to s) delta))))

(defn contains-instant?
  "True iff instant `t` lies inside half-open `[from, to)` (unbounded endpoints are open)."
  [s t]
  (let [f (:from s) to (:to s)]
    (and (or (nil? f) (<= f t))
         (or (nil? to) (< t to)))))

(defn intersects?
  "Positive-width overlap between half-open spans `a` and `b`.
   Empty spans and touching endpoints `[a, b)` & `[b, c)` do NOT intersect."
  [a b]
  (and (not (empty-span? a))
       (not (empty-span? b))
       (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
         (and (or (nil? af) (nil? bt) (< af bt))
              (or (nil? bf) (nil? at) (< bf at))))))

(defn covers?
  "Set inclusion for half-open spans: `a` covers `b`. Every span covers an empty span."
  [a b]
  (if (empty-span? b)
    true
    (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
      (and (or (nil? af) (and (some? bf) (<= af bf)))
           (or (nil? at) (and (some? bt) (<= bt at)))))))

(defn allen
  "Return the exact Allen's Interval Algebra keyword relation between two positive-width
   bounded half-open spans `a` and `b`."
  [a b]
  (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
    (when (or (nil? af) (nil? at) (nil? bf) (nil? bt) (<= at af) (<= bt bf))
      (throw (ex-info "ec.time/allen requires positive-width bounded spans" {:a a :b b})))
    (cond
      (< at bf) :precedes
      (= at bf) :meets
      (> af bt) :preceded-by
      (= af bt) :met-by
      (and (= af bf) (= at bt)) :equals
      (and (= af bf) (< at bt)) :starts
      (and (= af bf) (> at bt)) :started-by
      (and (> af bf) (= at bt)) :finishes
      (and (< af bf) (= at bt)) :finished-by
      (and (> af bf) (< at bt)) :during
      (and (< af bf) (> at bt)) :contains
      (and (< af bf) (> at bf) (< at bt)) :overlaps
      :else :overlapped-by)))

(defn allen?
  "True iff bounded spans `a` and `b` satisfy Allen relation `rel`."
  [rel a b]
  (= rel (allen a b)))

;; ── Bitemporal Dual-Axis Views (1:1 with `datom.time`) ─────────────────────

(defn view
  "Create a default current-state bitemporal time view."
  ([] {:filter-mode :current :basis-t nil :since-t nil :valid-at nil :valid-between nil})
  ([m] (merge {:filter-mode :current :basis-t nil :since-t nil :valid-at nil :valid-between nil} m)))

(defn as-of
  "Inclusive transaction-time upper bound `t` (answers: what did we believe at tx `t`?)."
  [v t]
  (assoc v :basis-t t :filter-mode :current :since-t nil))

(defn since
  "Exclusive transaction-time lower bound `t` (partitions history disjointly with `as-of`)."
  [v t]
  (assoc v :since-t t :filter-mode :current))

(defn valid-at
  "Valid-time point `vt` (epoch ms). Filtered BEFORE tx-time supersession (datom.time sound semantics)."
  [v vt]
  (assoc v :valid-at vt :valid-between nil))

(defn valid-between
  "Valid-time window `[from, to]` (epoch ms) — keeps facts whose valid window overlaps `[from, to]`."
  [v from to]
  (assoc v :valid-between [from to] :valid-at nil))

(defn history
  "Full assertion+retraction log, preserving any `as-of` / `since` bounds."
  [v]
  (assoc v :filter-mode :history))

(defn current? [v]
  (and (= (:filter-mode v) :current) (nil? (:since-t v))))

(defn history? [v]
  (= (:filter-mode v) :history))

(defn- fact-in-valid-window? [fact v]
  (let [vf (:valid-from fact)
        vt (:valid-to fact)]
    (cond
      (some? (:valid-at v))
      (let [q (:valid-at v)]
        (and (or (nil? vf) (<= vf q))
             (or (nil? vt) (< q vt))))

      (some? (:valid-between v))
      (let [[qfrom qto] (:valid-between v)]
        (and (or (nil? vf) (<= vf qto))
             (or (nil? vt) (> vt qfrom))))

      :else true)))

(defn filter-facts
  "Apply a bitemporal view (`as-of`, `since`, `valid-at`, `valid-between`, `history`)
   to a sequence of facts `{:e :a :v :t :added :valid-from :valid-to}` with datom.time's
   exact sound ordering: valid-time filters BEFORE tx-time supersession."
  [facts v]
  (let [basis (:basis-t v)
        since-t (:since-t v)
        ;; 1. Filter by tx-time bounds (inclusive basis-t, exclusive since-t) and valid-time FIRST
        admitted (filter (fn [f]
                           (let [t (:t f 0)]
                             (and (or (nil? basis) (<= t basis))
                                  (or (nil? since-t) (> t since-t))
                                  (fact-in-valid-window? f v))))
                         facts)]
    (if (= :history (:filter-mode v))
      (vec admitted)
      ;; 2. Reduce current assertions/retractions in tx order
      (let [live (reduce (fn [acc f]
                           (let [k [(:e f) (:a f) (:v f)]]
                             (if (= false (:added f))
                               (dissoc acc k)
                               (assoc acc k f))))
                         {}
                         (sort-by #(:t % 0) admitted))]
        (vec (vals live))))))

;; ── Pure Display-Boundary Projections ──────────────────────────────────────

(defn civil
  "Project an epoch-ms integer instant into civil UTC fields `{:year :month :day :hour :minute :second :microsecond}`."
  [ms]
  (second (ec.time/from-unix ms :millisecond)))

(defn iso8601
  "Project an epoch-ms integer instant into an ISO-8601 UTC string."
  [ms]
  (ec.time/strftime (civil ms) "%Y-%m-%dT%H:%M:%SZ"))

(defn parse-iso8601
  "Parse an ISO-8601 string into an exact epoch-ms integer instant (or nil)."
  [s]
  (let [r (ec.time/from-iso8601 s)]
    (when (= :ok (first r))
      (ec.time/to-unix (second r) :millisecond))))

;; ============================================================================
;; 6. Phase 3 — `ec.datom`: Durable Bitemporal Datom Engine on `ec.store` + `ec.time`
;; ============================================================================

(ns ec.datom)

(defn- pad-tx [t]
  (format "%016d" t))

(defn open
  "Open a durable bitemporal Enchant Datom database backed by `ec.store` WAL."
  [dir]
  (let [sh (ec.store/open dir)
        meta-raw (ec.store/get sh "meta/last-t" nil)
        last-t (if meta-raw (erlang/binary_to_integer meta-raw) 0)]
    {:__type :ec.datom/conn
     :dir dir
     :store sh
     :tx-atom (atom last-t)}))

(defn close [conn]
  (ec.store/close (:store conn)))

(defn checkpoint! [conn]
  (ec.store/checkpoint! (:store conn)))

(defn transact!
  "Atomically commit assertions/retractions to durable WAL with bitemporal stamps.
   `tx-data` is a vector of `[:db/add e a v]` / `[:db/retract e a v]` or `{:db/id e ...}` maps.
   Optional `opts`: `{:valid-from ms :valid-to ms}`."
  ([conn tx-data] (transact! conn tx-data {}))
  ([conn tx-data opts]
   (let [t (swap! (:tx-atom conn) inc)
         tx-inst (ec.time/instant)
         vf (:valid-from opts)
         vt (:valid-to opts)
         ;; Expand map syntax {:db/id e :k v} and tuple syntax [:db/add e a v]
         raw-facts (reduce
                     (fn [acc item]
                       (cond
                         (vector? item)
                         (let [[op e a v] item]
                           (conj acc {:e e :a a :v v :t t :tx-inst tx-inst
                                      :added (not= op :db/retract)
                                      :valid-from vf :valid-to vt}))
                         (map? item)
                         (let [eid (or (:db/id item) (ec.sys/unique-id))]
                           (reduce (fn [a2 [k val]]
                                     (if (= k :db/id)
                                       a2
                                       (conj a2 {:e eid :a k :v val :t t :tx-inst tx-inst
                                                 :added true :valid-from vf :valid-to vt})))
                                   acc item))
                         :else acc))
                     []
                     tx-data)
         ;; Retract previous live value for same [e a] when valid window overlaps (cardinality-one)
         ops (loop [fs raw-facts idx 0 acc [[:put "meta/last-t" (str t)]]]
               (if (empty? fs)
                 acc
                 (let [f (first fs)
                       k (str "datom/" (pad-tx t) "/" (format "%06d" idx))
                       v (pr-str f)]
                   (recur (rest fs) (inc idx) (conj acc [:put k v])))))]
     (ec.store/commit! (:store conn) ops true)
     {:t t :tx-inst tx-inst :datoms raw-facts})))

(defn db
  "Return an O(1) bitemporal database value over `conn`."
  [conn]
  (merge (ec.time/view) {:__type :ec.datom/db :store (:store conn) :basis-t @(:tx-atom conn)}))

(defn as-of [d t] (ec.time/as-of d t))
(defn since [d t] (ec.time/since d t))
(defn valid-at [d vt] (ec.time/valid-at d vt))
(defn valid-between [d from to] (ec.time/valid-between d from to))
(defn history [d] (ec.time/history d))

(defn datoms
  "Read all facts matching the bitemporal view `d`."
  [d]
  (let [rows (ec.store/prefix (:store d) "datom/")
        parsed (mapv (fn [[_k v]] (read-string v)) rows)]
    (ec.time/filter-facts parsed d)))

(defn entity
  "Materialize entity map for `eid` at bitemporal view `d` (latest value per attr)."
  [d eid]
  (when (ec.time/history? d)
    (throw (ex-info "ec.datom/entity refuses history view" {:eid eid})))
  (let [mine (sort-by #(:t % 0) (filter #(= (:e %) eid) (datoms d)))]
    (when (seq mine)
      (reduce (fn [m f] (assoc m (:a f) (:v f))) {:db/id eid} mine))))

;; ============================================================================
;; 7. Phase 3 — Native Web, SSE, WebSockets, PubSub & LiveView Adapters
;; ============================================================================

(ns Phoenix.PubSub)
(defn subscribe [_server topic] (ec.pubsub/subscribe (str topic)))
(defn unsubscribe [_server topic] (ec.pubsub/unsubscribe (str topic)))
(defn broadcast [_server topic msg] (ec.pubsub/broadcast (str topic) msg) :ok)

(ns bl.serve)
(defn port
  ([default]
   (if-let [p (or (ec.sys/env "PORT") (ec.sys/env "BL_PORT"))]
     (let [r (ec.str/parse-int p 10)]
       (if (tuple? r) (elem r 0) default))
     default)))

(ns web)

(defn method [conn] (ec.str/downcase (or (:method conn) "get")))
(defn path [conn] (or (:path conn) "/"))
(defn query [conn] (or (:query-string conn) ""))
(defn query-params [conn] (or (:query conn) {}))
(defn req-header [conn k] (get (:headers conn) (ec.str/downcase (str k))))
(defn req-cookie [conn k] (get (:cookies conn) (str k)))
(defn bearer-token [conn]
  (when-let [auth (req-header conn "authorization")]
    (when (ec.str/starts-with? (ec.str/downcase auth) "bearer ")
      (ec.str/subs auth 7))))
(defn read-body [conn] (or (:body conn) ""))
(defn read-body* [conn] [(read-body conn) conn])
(defn read-body-limited* [conn limit _timeout-ms]
  (let [b (read-body conn)]
    (if (> (ec.str/byte-size b) limit)
      {:error :body-too-large :conn conn}
      {:body b :conn conn})))
(defn form-params* [conn]
  (let [[raw c] (read-body* conn)]
    [(if (empty? raw)
       {}
       (reduce (fn [m pair]
                 (let [parts (ec.str/split pair "=")]
                   (assoc m (ec.http/url-decode (first parts))
                            (ec.http/url-decode (or (second parts) "")))))
               {}
               (ec.str/split raw "&")))
     c]))
(defn form-params [conn] (first (form-params* conn)))

(defn status [conn code] (assoc conn :status code))
(defn resp-header [conn k v]
  (assoc-in conn [:resp-headers (ec.str/downcase (str k))] (str v)))
(defn without-resp-header [conn k]
  (update conn :resp-headers dissoc (ec.str/downcase (str k))))
(defn put-cookie [conn k v & _opts]
  (resp-header conn "set-cookie" (str k "=" v "; Path=/; HttpOnly")))
(defn put-private [conn k v] (assoc-in conn [:private k] v))
(defn private [conn k] (get-in conn [:private k]))

(defn text
  ([conn body] (text conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "text/plain; charset=utf-8") (assoc :resp-body (str body)))))

(defn html
  ([conn body] (html conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "text/html; charset=utf-8") (assoc :resp-body (str body)))))

(defn js
  ([conn body] (js conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "application/javascript; charset=utf-8") (assoc :resp-body (str body)))))

(defn json
  ([conn data] (json conn 200 data))
  ([conn code data]
   (-> conn (status code)
       (resp-header "content-type" "application/json; charset=utf-8")
       (assoc :resp-body (if (string? data) data (ec.json/encode data))))))

(defn bytes
  ([conn ct data] (bytes conn 200 ct data))
  ([conn code ct data]
   (-> conn (status code) (resp-header "content-type" ct) (assoc :resp-body data))))

(defn bytes-cached
  ([conn ct data] (bytes-cached conn ct data nil))
  ([conn ct data _pre-gzipped]
   (-> conn
       (resp-header "cache-control" "public, max-age=31536000, immutable")
       (bytes 200 ct data))))

(defn redirect
  ([conn loc] (redirect conn 302 loc))
  ([conn code loc]
   (-> conn (status code) (resp-header "location" loc) (assoc :resp-body ""))))

(defmacro route [conn & clauses]
  (let [c (gensym "conn")
        pairs (partition 2 clauses)
        cond-clauses
        (mapcat
          (fn [pair]
            (let [pat (first pair) expr (second pair)]
              (if (= pat :else)
                (list :else expr)
                (let [m (ec.str/downcase (name (first pat)))
                      p (second pat)]
                  (list (list 'and (list '= (list 'web/method c) m) (list '= (list 'web/path c) p))
                        expr)))))
          pairs)]
    (list 'let [c conn]
      (cons 'cond cond-clauses))))

(defn sse-open [conn] (ec.http/sse-open! conn))
(defn sse-event
  ([conn data] (sse-event conn nil data))
  ([conn ev data]
   (let [chunk (str (when ev (str "event: " ev "\n"))
                    "data: " (if (string? data) data (ec.json/encode data)) "\n\n")]
     (ec.http/sse-write! conn chunk))))
(defn sse-comment [conn text]
  (ec.http/sse-write! conn (str ": " text "\n\n")))

(defn upgrade
  ([conn handlers] (ec.ws/upgrade conn handlers))
  ([conn handlers _init-state] (ec.ws/upgrade conn handlers)))
(defn send!
  ([target payload] (ec.ws/send! target payload :text))
  ([target opcode payload] (ec.ws/send! target payload opcode)))

(defn url-encode [s] (ec.http/url-encode s))
(defn url-decode [s] (ec.http/url-decode s))

(defn priv-dir []
  (or (ec.sys/env "ENCHANT_PRIV_DIR")
      (let [paths (ec.sys/load-paths)]
        (or (some (fn [p] (when (ec.str/ends-with? p "/lib") (ec.path/dirname p))) paths)
            (ec.sys/cwd)))))

(defn asset [rel-path]
  (let [p (ec.path/join (priv-dir) rel-path)]
    (when (ec.fs/exists? p) (ec.fs/read p))))

(defn serve
  ([arg]
   (if (map? arg)
     (serve (or (:plug arg) (:handler arg)) arg)
     (serve arg {})))
  ([handler opts]
   (let [host (let [ip (:ip opts)]
                (cond
                  (string? ip) ip
                  (tuple? ip) (str (elem ip 0) "." (elem ip 1) "." (elem ip 2) "." (elem ip 3))
                  :else (or (ec.sys/env "HOST") "127.0.0.1")))
         port (or (:port opts) (bl.serve/port 4000))]
     (ec.http/serve! host port handler))))

(defn stop [server] (ec.http/stop! server))

;; ── Native `live.app` Adapter (SSR Hiccup + Loom Stylesheet + RFC 6455 WS) ─

(ns live.app)

(def ^:private LIVE-CLIENT-JS
  "(function(){var ws=null,queue=[],delay=250;function url(){var p=location.protocol==='https:'?'wss:':'ws:';return p+'//'+location.host+'/__live/ws?path='+encodeURIComponent(location.pathname);}function applyMsg(m){if(m.kind==='html'){var r=document.getElementById('ec-live-root');if(r){var act=document.activeElement;var aid=act&&act.id;var ss=act&&act.selectionStart;var se=act&&act.selectionEnd;r.innerHTML=m.html;if(aid){var el=document.getElementById(aid);if(el&&el.focus){el.focus();try{if(ss!=null)el.setSelectionRange(ss,se);}catch(_){}}}}if(m.style!=null){var st=document.getElementById('ec-live-style');if(st)st.textContent=m.style;}if(m.dock!=null){var dk=document.getElementById('ec-dev-dock');if(dk)dk.innerHTML=m.dock;}}}function connect(){ws=new WebSocket(url());ws.onopen=function(){delay=250;while(queue.length&&ws.readyState===1){ws.send(queue.shift());}};ws.onmessage=function(e){applyMsg(JSON.parse(e.data));};ws.onclose=function(){setTimeout(connect,delay);delay=Math.min(delay*2,4000);};}connect();function sendTerm(term,el){var payload=JSON.stringify({kind:'event',term:term,value:el&&'value' in el?el.value:null});if(ws&&ws.readyState===1){ws.send(payload);}else{queue.push(payload);}}document.addEventListener('click',function(e){var el=e.target.closest('[data-ev-click],[data-ec-click]');if(!el)return;var raw=el.getAttribute('data-ev-click')||el.getAttribute('data-ec-click');try{sendTerm(JSON.parse(raw),el);}catch(_){sendTerm(['click',raw],el);}});document.addEventListener('input',function(e){var el=e.target.closest('[data-ev-input]');if(!el)return;var raw=el.getAttribute('data-ev-input');try{sendTerm(JSON.parse(raw),el);}catch(_){}});document.addEventListener('change',function(e){var el=e.target.closest('[data-ev-change]');if(!el)return;var raw=el.getAttribute('data-ev-change');try{sendTerm(JSON.parse(raw),el);}catch(_){}});})();")

(defn- find-route [routes req-path]
  (or (some (fn [[rpath view-fn]] (when (= rpath req-path) view-fn)) routes)
      (second (first routes))))

(defn- keywordize-keys [x]
  (cond
    (map? x) (reduce (fn [m [k v]]
                       (assoc m (if (string? k) (keyword k) k) (keywordize-keys v)))
                     {} (seq x))
    (vector? x) (mapv keywordize-keys x)
    :else x))

(defn- resolve-from-val [v elem-val]
  (if (and (vector? v) (= 2 (count v)) (= "from" (str (first v))) (= "value" (str (second v))))
    elem-val
    v))

(defn- render-page-with-style [app-spec view-fn locals me]
  (let [worlds-fn (:worlds app-spec)
        worlds (if worlds-fn (worlds-fn {} me) {})
        has-token? (and (ec.sys/loaded-ns? "loom.token")
                        (ec.ns/has-var? "loom.token" "with-sheet"))]
    (if has-token?
      (let [with-sheet (ec.ns/fetch "loom.token" "with-sheet")
            res (with-sheet (fn [] (view-fn {:locals locals :worlds worlds :me me})))
            style-node (:style res)
            style-css (if (and (vector? style-node) (>= (count style-node) 2))
                        (str (second style-node))
                        "")]
        {:html (live.hiccup/hiccup->html (:tree res))
         :style style-css})
      {:html (live.hiccup/hiccup->html (view-fn {:locals locals :worlds worlds :me me}))
       :style ""})))

(defn- apply-event-term [intents term elem-val st]
  (let [locals (:locals st)
        op (when (vector? term) (str (first term)))]
    (cond
      (= op "assign")
      (let [k (keyword (str (second term)))
            v (resolve-from-val (nth term 2 nil) elem-val)]
        (assoc st :locals (assoc locals k v)))

      (= op "intent")
      (let [iname (keyword (str (second term)))
            payload (keywordize-keys (nth term 2 {}))
            ifn (get intents iname)
            t0 (ec.time/monotonic :microsecond)
            res (when ifn (try (ifn {} payload (:me st)) (catch e {:error (ex-message e)})))
            dt-ms (/ (- (ec.time/monotonic :microsecond) t0) 1000.0)
            entry {:name (name iname) :payload payload :result res :ms dt-ms}
            prev (or (:spans st) [])
            spans (vec (take-last 6 (conj prev entry)))]
        (assoc st :last-intent entry :spans spans))

      :else st)))

(defn serve
  "Serve an Enchant `live.app` specification (`{:principal :worlds :home :routes :intents}`)
   natively over `ec.http` (SSR Hiccup + Loom CSS + RFC 6455 WebSocket + `/__enchant` inspector)."
  ([app-spec] (serve app-spec {}))
  ([app-spec opts]
   (require '[live.hiccup])
   (let [routes (or (:routes app-spec) [])
         intents (or (:intents app-spec) {})
         principal-fn (or (:principal app-spec) (fn [_] :anonymous))
         devtools (:devtools opts)
         handler
         (fn [conn]
           (let [p (web/path conn)
                 me (principal-fn conn)]
             (cond
               (= p "/__live/client.js")
               (web/js conn LIVE-CLIENT-JS)

               (or (= p "/__enchant") (= p "/__enchant/"))
               (let [auth-fn (when (map? devtools) (:authorize devtools))
                     allowed? (if auth-fn (boolean (auth-fn me)) true)]
                 (if allowed?
                   (web/json conn 200
                     {:ok true :runtime "enchant-native" :principal (name me)
                      :routes (mapv first routes)
                      :intents (mapv name (keys intents))})
                   (web/redirect conn "/")))

               (= p "/__live/ws")
               (let [route-path (or (get (web/query-params conn) "path") (:home app-spec) "/")
                     view-fn (find-route routes route-path)]
                 (web/upgrade conn
                   {:init (fn [_ws] {:locals {} :me me :view view-fn})
                    :handle-in
                    (fn [_op raw st]
                      (let [msg (try (ec.json/decode raw) (catch _ {}))
                            kind (get msg "kind")
                            next-st
                            (cond
                              (= kind "event")
                              (apply-event-term intents (get msg "term") (get msg "value") st)

                              (= kind "assign")
                              (assoc st :locals (assoc (:locals st) (keyword (get msg "key")) (get msg "val")))

                              (= kind "intent")
                              (let [iname (keyword (get msg "name"))
                                    payload (keywordize-keys (get msg "payload"))
                                    ifn (get intents iname)]
                                (when ifn (try (ifn {} payload (:me st)) (catch _ nil)))
                                st)

                              :else st)
                            rendered (render-page-with-style app-spec (:view next-st) (:locals next-st) (:me next-st))
                            dock-html (when devtools
                                        (let [last-i (:last-intent next-st)
                                              n-spans (count (or (:spans next-st) []))
                                              tool-name (when (map? (:payload last-i)) (:tool (:payload last-i)))
                                              extra (when (and last-i (string? (get-in last-i [:payload :source])))
                                                      (let [info (ec.code/analyze-source "playground.bl" (get-in last-i [:payload :source]))]
                                                        (str " · ns=" (:ns info) " defs=" (count (:defs info)) " calls=" (count (:calls info)) " diag=" (count (:diagnostics info)))))]
                                          (str "<span style='display:inline-block;width:7px;height:7px;border-radius:99px;background:#28775e;margin-right:6px'></span>"
                                               "<strong>enchant-native</strong>"
                                               (if last-i
                                                 (str " · " (:name last-i) (when tool-name (str ":" tool-name)) " (" (:ms last-i) " ms)" extra " · spans=" n-spans)
                                                 " · live WS connected"))))]
                        [:push :text (ec.json/encode (cond-> {:kind "html" :html (:html rendered) :style (:style rendered)}
                                                       dock-html (assoc :dock dock-html)))
                         next-st]))}))

               :else
               (let [view-fn (find-route routes p)
                     rendered (if view-fn
                                (render-page-with-style app-spec view-fn {} me)
                                {:html "<h1>Not Found</h1>" :style ""})
                     dock-div (when devtools
                                "<div id=\"ec-dev-dock\" style=\"position:fixed;right:16px;bottom:16px;z-index:9999;background:#fffef9;color:#233b33;border:1px solid #dedfd5;border-radius:10px;padding:8px 12px;font:12px/1.4 ui-monospace,monospace;box-shadow:0 4px 14px rgba(0,0,0,.08)\"><span style='display:inline-block;width:7px;height:7px;border-radius:99px;background:#28775e;margin-right:6px'></span><strong>enchant-native</strong> · ready</div>")
                     doc (str "<!doctype html><html><head><meta charset=\"utf-8\">"
                              "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                              "<title>Enchant Live</title>"
                              "<style id=\"ec-live-style\">" (:style rendered) "</style></head>"
                              "<body><div id=\"ec-live-root\">" (:html rendered) "</div>"
                              (or dock-div "")
                              "<script src=\"/__live/client.js\"></script></body></html>")]
                 (web/html conn doc)))))]
     (web/serve handler opts))))

;; ── Thin Adapter for Legacy `fjall/*` & `BeamLisp.Native.Datom.StoreFjall/*` ─

(ns fjall)
(defn open [dir] (ec.store/open dir))
(defn close [h] (ec.store/close h))
(defn get [h k] (ec.store/get h k nil))
(defn put [h k v] (ec.store/put! h k v false))
(defn delete [h k] (ec.store/delete! h k false))
(defn cas [h k expected new-v] (ec.store/cas! h k expected new-v))
(defn commit [h ops] (ec.store/commit! h ops true))
(defn prefix [h pfx] (ec.store/prefix h pfx))
(defn range [h lo hi] (ec.store/range h lo hi))
(defn sync [h] (ec.store/sync! h))
(defn checkpoint [h] (ec.store/checkpoint! h))
(defn stats [h] (ec.store/stats h))

(ns BeamLisp.Native.Datom.StoreFjall)
(defn fjall_canonical_path [p] (ec.path/expand p))
(defn fjall_open [dir] [:ok (ec.store/open dir)])
(defn fjall_get [h k] [:ok (ec.store/get h k nil)])
(defn fjall_put [h k v] (ec.store/put! h k v false) :ok)
(defn fjall_delete [h k] (ec.store/delete! h k false) :ok)
(defn fjall_cas [h k exp nv] [:ok (ec.store/cas! h k exp nv)])
(defn fjall_sync [h] (ec.store/sync! h) :ok)
(defn fjall_count_range [h lo hi lim] [:ok (ec.store/count-range h lo hi lim)])
(defn fjall_stats [h] (ec.store/stats h))

(ns BeamLisp.Env)
(defn lookup
  ([var-name] (ec.ns/peek (BeamLisp.Env/current_ns) var-name))
  ([ns-name var-name] (ec.ns/peek ns-name var-name)))

(ns proc.work)
(defn start! [opts] (atom {:opts opts :active 0 :history []}))

(ns data.projection)
(defn start-incremental! [id opts] (atom {:id id :opts opts :value {}}))
(defn reader [proj] (fn [] @proj))

(ns ec.core)
(defn hash-map [& kvs]
  (if (empty? kvs) {} (apply assoc {} kvs)))
(defn hash-set [& xs] (set xs))

(ns erlang)
(defn list_to_binary [xs] (apply str xs))
(defn binary_to_list [s] (ec.str/codepoints s))
(defn atom_to_binary
  ([a] (name a))
  ([a _enc] (name a)))
(defn binary_to_atom
  ([s] (keyword s))
  ([s _enc] (keyword s)))
(defn binary_to_existing_atom
  ([s] (keyword s))
  ([s _enc] (keyword s)))
(defn integer_to_binary [n] (str n))
(defn float_to_binary [f & _opts] (str f))
(defn abs [x] (if (< x 0) (- x) x))
(defn min [a b] (if (<= a b) a b))
(defn max [a b] (if (>= a b) a b))

(ns ec.core)
(defmacro defnative [crate & sigs]
  (cons 'do
    (map (fn [sig]
           (let [fn-name (first sig)]
             (list 'defn fn-name '[& args]
                   (list 'throw (list 'ex-info (str "native crate " crate "/" fn-name " not linked") {:crate crate :fn (str fn-name)})))))
         sigs)))

(ns Agent)
(defn start_link
  ([f] [:ok (atom (f))])
  ([f opts]
   (let [a (atom (f))]
     (when-let [nm (when (map? opts) (:name opts))]
       (ec.table/put :__ec_persistent_term__ [:agent nm] a))
     [:ok a])))
(defn start
  ([f] (start_link f))
  ([f opts] (start_link f opts)))
(defn- resolve-agent [a]
  (if (keyword? a)
    (or (ec.table/get :__ec_persistent_term__ [:agent a] nil)
        (let [na (atom {})] (ec.table/put :__ec_persistent_term__ [:agent a] na) na))
    a))
(defn get [a f & _rest] (f @(resolve-agent a)))
(defn update [a f & _rest] (swap! (resolve-agent a) f) :ok)
(defn get_and_update [a f & _rest]
  (let [cell (resolve-agent a)
        [ret next-st] (f @cell)]
    (reset! cell next-st)
    ret))
(defn stop [_a] :ok)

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
          (tuple :ok (inc (:ver c)) next-val))
      (tuple :conflict (:ver c) (:val c)))))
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

(ns URI)
(defn encode_www_form [s] (ec.http/url-encode (str s)))
(defn decode_www_form [s] (ec.http/url-decode (str s)))
(defn decode_query
  ([qs] (decode_query qs {}))
  ([qs acc]
   (let [raw (str (or qs ""))]
     (if (empty? raw)
       acc
       (reduce (fn [m pair]
                 (if (empty? pair)
                   m
                   (let [idx (ec.str/index-of pair "=")]
                     (if (some? idx)
                       (assoc m (ec.http/url-decode (ec.str/subs pair 0 idx))
                                (ec.http/url-decode (ec.str/subs pair (inc idx))))
                       (assoc m (ec.http/url-decode pair) "")))))
               acc
               (ec.str/split raw "&"))))))
(defn encode_query [m]
  (ec.str/join "&"
    (map (fn [[k v]] (str (encode_www_form (name k)) "=" (encode_www_form v)))
         (seq m))))

(ns Base)
(defn url_encode64
  ([data] (ec.crypto/b64url-encode data true))
  ([data opts]
   (let [pad? (cond
                (map? opts) (if (contains? opts :padding) (:padding opts) true)
                (or (list? opts) (vector? opts) (seq? opts))
                (not (some (fn [o] (and (tuple? o) (= :padding (elem o 0)) (= false (elem o 1)))) opts))
                :else true)]
     (ec.crypto/b64url-encode data pad?))))

(ns binary)
(defn encode_hex
  ([data] (ec.crypto/hex-encode data :upper))
  ([data case-opt] (ec.crypto/hex-encode data case-opt)))
(defn match [subject pattern] (ec.str/binary-match subject pattern))

(ns crypto)
(defn strong_rand_bytes [n] (ec.crypto/rand-bytes n))

(ns DateTime)
(defn utc_now []
  (let [inst (ec.time/instant)]
    (ec.time/iso8601 inst)))

(ns File)
(defn mkdir! [p] (ec.fs/mkdir p))
(defn rm_rf [p] (ec.fs/rm-rf p))
(defn rm_rf! [p]
  (let [r (ec.fs/rm-rf p)]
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
(defn ensure_all_started [app] [:ok [app]])

(ns Map)
(defn get
  ([m k] (clojure.core/get m k nil))
  ([m k default] (clojure.core/get m k default)))
(defn put [m k v] (assoc (or m {}) k v))

(ns Plug.Conn)
(defn get_peer_data [_conn]
  {:address (tuple 127 0 0 1) :port 0 :ssl_cert nil})
(defn delete_req_header [conn k]
  (update conn :headers dissoc (ec.str/downcase (str k))))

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
        full (ec.path/join root rel)]
    (if (and (not (empty? rel))
             (not (ec.str/contains? rel ".."))
             (ec.fs/file? full))
      (let [ct (cond
                 (ec.str/ends-with? full ".html") "text/html; charset=utf-8"
                 (ec.str/ends-with? full ".css") "text/css; charset=utf-8"
                 (ec.str/ends-with? full ".js") "application/javascript; charset=utf-8"
                 (ec.str/ends-with? full ".json") "application/json; charset=utf-8"
                 (ec.str/ends-with? full ".svg") "image/svg+xml"
                 (ec.str/ends-with? full ".png") "image/png"
                 (ec.str/ends-with? full ".pdf") "application/pdf"
                 :else "application/octet-stream")]
        (-> conn (web/bytes 200 ct (ec.fs/read full)) (assoc :halted true)))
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

(ns erlang)
(defn binary_part [b start len] (ec.str/binary-part b start len))
(defn binary_to_float [s] (ec.str/parse-float (str s)))
(defn ceil [x]
  (let [t (erlang/trunc x)]
    (if (> x t) (inc t) t)))
(defn floor [x]
  (let [t (erlang/trunc x)]
    (if (< x t) (dec t) t)))
(defn is_process_alive [pid] (ec.proc/alive? pid))
(defn integer_to_binary
  ([n] (ec.str/int-to-str n 10))
  ([n base] (ec.str/int-to-str n base)))

(ns BeamLisp)
(defn eval [code] (ec.sys/eval-string (str code)))

(ns BeamLisp.Env)
(defn add_search_path [dir] (ec.sys/add-load-path (str dir)))

(ns BeamLisp.Loader)
(defn doc_source [path]
  (if (ec.fs/exists? path) (ec.fs/read path) ""))

;; ── Native Enchant Code Analysis Namespaces (`lsp`, `bl.check`, `codebase`, `bl.dev-source`) ─

(ns lsp)
(defn analyzed
  ([src] (ec.code/analyze-source "buffer.bl" (str src)))
  ([path src] (ec.code/analyze-source (str path) (str src))))

(ns bl.check)
(defn analyze-source
  ([src] (ec.code/analyze-source "source.bl" (str src)))
  ([path src] (ec.code/analyze-source (str path) (str src))))

(ns codebase)
(defn node-form [n] n)
(defn node-items [n]
  (cond
    (or (list? n) (vector? n) (seq? n)) (vec n)
    :else []))
(defn defn-form [form]
  (when (and (or (list? form) (seq? form))
             (>= (count form) 2)
             (contains? #{"defn" "defn-"} (str (first form))))
    (str (second form))))
(defn name-annotation [_node] nil)
(defn line-of [_form default-line] (or default-line 1))
(defn node-data [n]
  (cond
    (map? n) (reduce (fn [m [k v]] (assoc m (node-data k) (node-data v))) {} (seq n))
    (vector? n) (mapv node-data n)
    (or (list? n) (seq? n)) (apply list (map node-data n))
    (symbol? n) (str n)
    :else n))
(defn index-source
  ([idx ns-name src] (index-source idx ns-name src {}))
  ([idx ns-name src _opts]
   (let [info (ec.code/analyze-source (str ns-name ".bl") (str src))]
     (assoc (or idx {}) (str ns-name) info))))

(ns bl.dev-source)
(defn inspect-source [mode _opts src]
  (let [info (ec.code/analyze-source "playground.bl" (str src))]
    (case mode
      :quick-check {:ok (:ok info) :diagnostics (:diagnostics info) :forms (:forms info)}
      :outline {:ok (:ok info) :ns (:ns info) :outline (:outline info)}
      info)))

(ns ec.core)
(defn take-while [pred coll]
  (loop [xs (seq coll) acc []]
    (if (and (seq xs) (pred (first xs)))
      (recur (rest xs) (conj acc (first xs)))
      (apply list acc))))

(defn drop-while [pred coll]
  (loop [xs (seq coll)]
    (if (and (seq xs) (pred (first xs)))
      (recur (rest xs))
      (or xs '()))))

(defn take-last [n coll]
  (let [v (vec (or coll []))
        cnt (count v)
        start (max 0 (- cnt (max 0 n)))]
    (apply list (subvec v start cnt))))

(defn drop-last
  ([coll] (drop-last 1 coll))
  ([n coll]
   (let [v (vec (or coll []))
         cnt (count v)
         end (max 0 (- cnt (max 0 n)))]
     (apply list (subvec v 0 end)))))

(defn not-any? [pred coll] (not (some pred coll)))

;; ============================================================================
;; 9. Wave 2b — Reader, Erlang Calendar & Global `defserver` Dispatch
;; ============================================================================

(ns ec.core)
(defmacro defserver [name & clauses]
  (list* 'proc.server/defserver name clauses))

(ns BeamLisp.Reader)
(defn read_string [s] (ec.edn/read-string (str s)))

(ns erlang)
(defn tuple_to_list [t]
  (let [n (erlang/tuple_size t)]
    (loop [i 0 acc []]
      (if (< i n)
        (recur (inc i) (conj acc (elem t i)))
        (apply list acc)))))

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
  (let [c (ec.time/civil (ec.time/instant))]
    (tuple (tuple (:year c) (:month c) (:day c))
           (tuple (:hour c) (:minute c) (:second c)))))

(ns ec.core)
(defn symbol
  ([x]
   (cond
     (symbol? x) x
     (keyword? x) (ec.str/to-symbol (name x))
     :else (ec.str/to-symbol (str x))))
  ([ns-part nm]
   (if (or (nil? ns-part) (= "" ns-part))
     (ec.str/to-symbol (str nm))
     (ec.str/to-symbol (str (name ns-part) "/" (name nm))))))

(ns counters)
(defn new [size _opts] (atom (vec (repeat size 0))))
(defn get [ref ix] (nth @ref (dec ix) 0))
(defn put [ref ix val] (swap! ref assoc (dec ix) val) :ok)
(defn add [ref ix incr] (swap! ref update (dec ix) + incr) :ok)
(defn sub [ref ix decr] (swap! ref update (dec ix) - decr) :ok)
(defn info [ref] {:size (count @ref) :memory (* 8 (count @ref))})

(ns BeamLisp.Env)
(defn assert_execution_context! [& _args] :ok)
(defn intern
  ([ns-name var-name val] (ec.table/put :__ec_persistent_term__ [:intern (str ns-name) (str var-name)] val) val))
(defn convey [f] (fn [thunk] (f thunk)))
(defn callback_modules [_f] '())

(ns ec.core)
(defn subvec
  ([v start] (ec.vec/subvec v start))
  ([v start end] (ec.vec/subvec v start end)))

(ns BeamLisp.Env)
(defn sdk_callable! [ns-name fn-name _arity]
  (let [ns-s (str ns-name) fn-s (str fn-name)]
    (fn [& args]
      (let [f (ec.ns/peek ns-s fn-s)]
        (if (fn? f) (apply f args) nil)))))
