;; ecvm/network/relay.ec — inside the guest: 127.0.0.1:3128 -> host vsock port 1080.
;;
;; Programs reach the network through http(s)_proxy=http://127.0.0.1:3128.
;; Each connection is carried over vsock to the host's control plane, which
;; decides (per VM) where it may go. The guest has no other network at all.
(ns ecvm.network.relay)

(def HOST-CID 2)
(def PROXY-PORT 1080)
(def LISTEN-PORT 3128)

(defn close-pair [pairs fd]
  (let [peer (get pairs fd)]
    (ec.unix/close fd)
    (when peer (ec.unix/close peer))
    (dissoc pairs fd peer)))

(defn accept-all [lfd pairs]
  (loop [pairs pairs]
    (if-let [cfd (ec.tcp/accept lfd)]
      ;; Right after a restore the guest may not have its new CID yet (the
      ;; transport reset is asynchronous): retry for up to a second.
      (let [vfd (loop [tries 0]
                  (or (try (ec.kvm/vsock-connect HOST-CID PROXY-PORT) (catch e nil))
                      (when (< tries 20) (ec.os/poll [] 50) (recur (inc tries)))))]
        (if vfd
          (recur (assoc pairs cfd vfd vfd cfd))
          (do (ec.unix/write cfd "HTTP/1.1 502 Bad Gateway\r\n\r\nno host proxy\n")
              (ec.unix/close cfd)
              (recur pairs))))
      pairs)))

(defn pump [pairs fd]
  (let [data (ec.unix/read fd 65536)]
    (cond
      (= data :eof) (close-pair pairs fd)
      (nil? data) pairs
      :else (if (= :closed (ec.unix/write (get pairs fd) data))
              (close-pair pairs fd)
              pairs))))

(defn run []
  (let [lfd (ec.tcp/listen "127.0.0.1" LISTEN-PORT)]
    (loop [pairs {}]
      (let [ready (ec.os/poll (vec (cons lfd (keys pairs))) 1000)
            pairs (reduce (fn [pairs fd]
                            (cond
                              (= fd lfd) (accept-all lfd pairs)
                              (contains? pairs fd) (pump pairs fd)
                              :else pairs))
                          pairs ready)]
        (recur pairs)))))

(run)
