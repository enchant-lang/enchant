;; ecvm/network/proxy.ec — per-VM egress, decided by the control plane.
;;
;; Guests have no network. Their relay carries each connection over vsock to
;; this proxy, which sees the VM's CID, reads one HTTP request head
;; (CONNECT host:port, or an absolute http:// URL), checks that VM's allowlist,
;; and only then connects out. Every decision is reported through `on-fact`.
(ns ecvm.network.proxy
  (:require [clojure.string :as str]))

(def PORT 1080)

;; Allowlist entries: "example.com" or "*.example.com".
(defn allowed? [allow host]
  (let [h (str/lower-case host)]
    (boolean (some (fn [a]
                     (let [a (str/lower-case a)]
                       (if (str/starts-with? a "*.")
                         (or (= h (subs a 2)) (str/ends-with? h (subs a 1)))
                         (= h a))))
                   allow))))

(defn parse-head [head]
  (let [[line & _] (str/split-lines head)
        [method target _] (str/split (str/trim line) #" ")]
    (cond
      (= method "CONNECT")
      (let [[h p] (str/split target #":" 2)]
        {:mode :connect :host h :port (if p (read-string p) 443)})
      (and target (str/starts-with? target "http://"))
      (let [rest-url (subs target 7)
            slash (or (str/index-of rest-url "/") (count rest-url))
            hostport (subs rest-url 0 slash)
            path (let [p (subs rest-url slash)] (if (= p "") "/" p))
            [h p] (str/split hostport #":" 2)]
        {:mode :forward :host h :port (if p (read-string p) 80) :method method :path path})
      :else {:mode :bad})))

(defn start [] {:lfd (ec.kvm/vsock-listen PORT) :conns {}})

(defn fds [px] (cons (:lfd px) (keys (:conns px))))

(defn close-conn [px fd]
  (let [c (get-in px [:conns fd])
        peer (:peer c)]
    (ec.unix/close fd)
    (when peer (ec.unix/close peer))
    (update px :conns dissoc fd peer)))

(defn reject [px fd status why on-fact cid]
  (ec.unix/write fd (str "HTTP/1.1 " status "\r\nContent-Type: text/plain\r\n\r\n" why "\n"))
  (on-fact cid :net/denied why)
  (close-conn px fd))

;; The request head is complete: decide, connect, splice.
(defn decide [px fd policy-of on-fact]
  (let [c (get-in px [:conns fd])
        buf (:buf c)
        end (str/index-of buf "\r\n\r\n")
        head (subs buf 0 end)
        body (subs buf (+ end 4))
        req (parse-head head)
        cid (:cid c)
        allow (:allow (policy-of cid))]
    (cond
      (= :bad (:mode req)) (reject px fd "400 Bad Request" "only CONNECT or absolute http:// requests" on-fact cid)
      (not (allowed? allow (:host req))) (reject px fd "403 Forbidden" (str "blocked by ecvm policy: " (:host req)) on-fact cid)
      :else
      (let [ip (ec.kvm/resolve (:host req))
            ofd (if ip (ec.kvm/tcp-connect ip (:port req)) -1)]
        (if (< ofd 0)
          (reject px fd "502 Bad Gateway" (str "cannot reach " (:host req)) on-fact cid)
          (do
            (if (= :connect (:mode req))
              (ec.unix/write fd "HTTP/1.1 200 Connection established\r\n\r\n")
              ;; origin-form request line, the rest of the head unchanged
              (let [rest-head (str/join "\r\n" (rest (str/split-lines head)))]
                (ec.unix/write ofd (str (:method req) " " (:path req) " HTTP/1.1\r\n" rest-head "\r\n\r\n" body))))
            (when (and (= :connect (:mode req)) (pos? (count body))) (ec.unix/write ofd body))
            (on-fact cid :net/connected (str (:host req) ":" (:port req)))
            (-> px
                (assoc-in [:conns fd] {:cid cid :peer ofd :phase :pipe})
                (assoc-in [:conns ofd] {:cid cid :peer fd :phase :pipe}))))))))

(defn on-readable [px fd policy-of on-fact]
  (if (= fd (:lfd px))
    (loop [px px]
      (if-let [[cfd cid] (ec.kvm/vsock-accept (:lfd px))]
        (recur (assoc-in px [:conns cfd] {:cid cid :buf "" :phase :head}))
        px))
    (let [c (get-in px [:conns fd])
          data (ec.unix/read fd 65536)]
      (cond
        (nil? c) px
        (= data :eof) (close-conn px fd)
        (nil? data) px
        (= :pipe (:phase c)) (if (= :closed (ec.unix/write (:peer c) data)) (close-conn px fd) px)
        :else
        (let [buf (str (:buf c) (ec.data.bytes/to-string data))
              px (assoc-in px [:conns fd :buf] buf)]
          (cond
            (str/includes? buf "\r\n\r\n") (decide px fd policy-of on-fact)
            (> (count buf) 16384) (reject px fd "431 Request Header Fields Too Large" "head too large" on-fact (:cid c))
            :else px))))))
