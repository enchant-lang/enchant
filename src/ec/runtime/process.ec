(ns ^:native ec.runtime.process
  "Spawn, monitor and communicate with lightweight processes.")

(defn start
  ([f] (ec.runtime.process/spawn f))
  ([m f args] (ec.runtime.process/spawn (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn start-linked
  ([f] (ec.runtime.process/spawn-link f))
  ([m f args] (ec.runtime.process/spawn-link (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn watch [_kind pid] (ec.runtime.process/monitor pid))
(defn unwatch
  ([ref] (ec.runtime.process/demonitor ref))
  ([ref _opts] (ec.runtime.process/demonitor ref)))
(defn open-port [spec opts]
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
    (ec.runtime.process/port-open exe pargs pkt)))
(defn write-port [port data] (ec.runtime.process/port-send port (ec.data.bytes/from-iolist data)))
(defn clear-local
  ([] :ok)
  ([k] (ec.runtime.process/pdict-delete k)))
(defn create-alias
  ([] (ec.runtime.process/alias))
  ([_opts] (ec.runtime.process/alias)))
(defn start-monitored [f]
  (let [p (ec.runtime.process/spawn f)
        r (ec.runtime.process/monitor p)]
    (tuple p r)))
(defn lookup [nm]
  (or (ec.runtime.process/whereis nm)
      (ec.table/get :__ec_persistent_term__ [:agent nm] nil)
      :undefined))
(defn set-flag [flag val] (Process/flag flag val))
(defn process? [x]
  (or (ec.runtime.process/pid? x)
      (and (map? x) (= :ec.http/server (:__type x)))))

(defn id-chars [id] (ec.data.bytes/to-list (str id)))
