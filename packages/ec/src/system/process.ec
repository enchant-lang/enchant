(ns ^:native ec.system.process
  "Spawn, monitor and communicate with lightweight processes.")

(defn start
  ([f] (ec.system.process/spawn f))
  ([m f args] (ec.system.process/spawn (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn start-linked
  ([f] (ec.system.process/spawn-link f))
  ([m f args] (ec.system.process/spawn-link (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn watch [_kind pid] (ec.system.process/monitor pid))
(defn unwatch
  ([ref] (ec.system.process/demonitor ref))
  ([ref _opts] (ec.system.process/demonitor ref)))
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
    (ec.system.process/port-open exe pargs pkt)))
(defn write-port [port data] (ec.system.process/port-send port (ec.data.bytes/from-iolist data)))
(defn clear-local
  ([] :ok)
  ([k] (ec.system.process/pdict-delete k)))
(defn create-alias
  ([] (ec.system.process/alias))
  ([_opts] (ec.system.process/alias)))
(defn start-monitored [f]
  (let [p (ec.system.process/spawn f)
        r (ec.system.process/monitor p)]
    (tuple p r)))
(defn lookup [nm]
  (or (ec.system.process/whereis nm)
      (ec.table/get :__ec_persistent_term__ [:agent nm] nil)
      :undefined))
(defn set-flag [flag val] (Process/flag flag val))
(defn process? [x]
  (or (ec.system.process/pid? x)
      (and (map? x) (= :ec.http/server (:__type x)))))

(defn id-chars [id] (ec.data.bytes/to-list (str id)))
