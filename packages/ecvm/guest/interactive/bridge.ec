;; The only inbound route is from the hypervisor (CID 2). Each stream
;; starts with a big-endian TCP port, followed by raw duplex bytes.
(ns bridge)

(defn drop-stream [streams fd]
  (let [peer (:peer (get streams fd))]
    (ec.unix/close fd)
    (when peer (ec.unix/close peer))
    (dissoc streams fd peer)))

(defn connect [streams fd header]
  (if (< (count header) 2)
    (assoc streams fd {:header header})
    (let [port (+ (* 256 (first header)) (second header))
          peer (ec.kvm/tcp-connect "127.0.0.1" port)]
      (cond
        (neg? peer) (drop-stream streams fd)
        (= :closed (ec.unix/write fd "+"))
        (do (ec.unix/close peer) (drop-stream streams fd))
        :else (assoc streams fd {:peer peer} peer {:peer fd})))))

(defn pump [streams fd]
  (if-let [{:keys [header peer]} (get streams fd)]
    (let [data (ec.unix/read fd (if peer 65536 (- 2 (count header))))]
      (cond
        (= data :eof) (drop-stream streams fd)
        (nil? data) streams
        (nil? peer) (connect streams fd (into header (ec.data.bytes/to-list data)))
        (= :closed (ec.unix/write peer data)) (drop-stream streams fd)
        :else streams))
    streams))

(defn main []
  (let [listener (ec.kvm/vsock-listen 5000)]
    (ec.io.files/write "/run/relay-ready" "")
    (loop [streams {}]
      (let [ready (ec.os/poll (conj (vec (keys streams)) listener) 1000)
            next-streams (reduce pump streams ready)]
        (recur
          (if-let [[fd cid] (ec.kvm/vsock-accept listener)]
            (if (and (= cid 2) (< (count next-streams) 128))
              (assoc next-streams fd {:header []})
              (do (ec.unix/close fd) next-streams))
            next-streams))))))
