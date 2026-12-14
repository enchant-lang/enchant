; vm/io.bl — a per-request group-leader proxy (ports Daemon.IO).
;
; ══ WHAT MOVED HERE (FUP-082 T2/D2-D3) ══════════════════════════════════════
;
; A command's stdout/stdin must become wire frames. This is a process running
; the Erlang I/O-server protocol: set as a command's group leader, every
; put_chars (IO.puts, a printed value) becomes a :stdout frame, every get_line
; becomes a :stdin request. It is pure BEAM message protocol — bl implements it
; the same way Elixir did. Output is chunked ≤64KiB and sent SYNCHRONOUSLY, so a
; slow client applies backpressure instead of growing the daemon heap.
;
;   (io/start conn id)          → proxy pid; set a worker's group_leader to it
;   (io/finish proxy)           → the final seq (flush marker)

(ns vm.io
  (:require [vm.wire :as wire]))

(def CHUNK 65536)

(defn- send-chunks [send-fn id stream seq bin]
  (if (= 0 (ec.str/byte-size bin))
    seq
    (let [take (ec.core.numbers/min CHUNK (ec.str/byte-size bin))
          chunk (ec.core.functions/apply :binary :part (list bin 0 take))
          rest (ec.core.functions/apply :binary :part (list bin take (- (ec.str/byte-size bin) take)))
          frame (if (= stream :stderr) (wire/stderr id seq chunk) (wire/stdout id seq chunk))]
      (send-fn frame)                     ; synchronous = bounded backpressure
      (send-chunks send-fn id stream (+ seq 1) rest))))

(defn- normalize [chars]
  (cond
    (ec.core.types/binary? chars) chars
    ;; chardata, not iodata: io_lib:format("~ts", ["✓"]) yields code points
    ;; above 255, which iolist_to_binary refuses and a daemon would then drop
    ;; the whole request's output on.
    (ec.core.types/list? chars) (ec.core.functions/apply :unicode :characters_to_binary (list chars))
    :else (ec.core.functions/apply :unicode :characters_to_binary
            (list (ec.core.functions/apply :io_lib :format (list "~p" (list chars)))))))

(defn request-chars
  "The text a `:put_chars` io request carries, as a binary. FOUR shapes arrive:
   `{:put_chars chars}`, `{:put_chars enc chars}`, and the two CALL forms
   `{:put_chars m f args}` / `{:put_chars enc m f args}` -- the one `io:format`
   sends: the I/O server is expected to MAKE the call (`io_lib:format(\"~ts~n\",
   [x])`) to get the text. Taking the last element of a call form yields the
   ARGUMENT LIST, which is how a daemon answered `(println 1)` with `~ts~n1`."
  [req]
  (let [n (ec.core.collections.tuple/size req)]
    (cond
      (= n 5) (normalize (ec.core.functions/apply (elem req 2) (elem req 3) (elem req 4)))
      (and (= n 4) (ec.core.types/atom? (elem req 1)) (ec.core.types/atom? (elem req 2)))
      (normalize (ec.core.functions/apply (elem req 1) (elem req 2) (elem req 3)))
      :else (normalize (elem req (- n 1))))))

;; handle one io_request body → {reply new-seq}
(defn- handle-io [send-fn id seq req stream]
  (cond
    ;; {:put_chars, enc, chars} | {:put_chars, chars}
    (and (ec.core.types/tuple? req) (= :put_chars (elem req 0)))
    (tuple :ok (send-chunks send-fn id stream seq (request-chars req)))

    ;; setopts / getopts / geometry — benign replies
    (and (ec.core.types/tuple? req) (= :setopts (elem req 0))) (tuple :ok seq)
    (= req :getopts) (tuple (list (tuple :binary true) (tuple :encoding :unicode)) seq)
    (and (ec.core.types/tuple? req) (= :get_geometry (elem req 0)))
    (tuple (if (= :columns (elem req 1)) 80 24) seq)

    ;; get_line / get_chars → stdin request (kept minimal: EOF for now)
    (and (ec.core.types/tuple? req)
         (contains? #{:get_line :get_chars :get_until} (elem req 0)))
    (tuple :eof seq)

    :else (tuple (tuple :error :request) seq)))

(declare drain-late-stderr unpublish-proxy!)

(defn- io-loop [send-fn id seq]
  (receive
    [:io_request from reply-as req]
    (let [r (handle-io send-fn id seq req :stdout)]
      (ec.system.process/send from (tuple :io_reply reply-as (elem r 0)))
      (io-loop send-fn id (elem r 1)))

    ;; a write to :standard_error by a process this proxy leads, routed here by
    ;; the stderr router: same connection, same order as the stdout around it
    [:bl_stderr_request from reply-as req]
    (let [r (handle-io send-fn id seq req :stderr)]
      (ec.system.process/send from (tuple :io_reply reply-as (elem r 0)))
      (io-loop send-fn id (elem r 1)))

    [:finish from ref]
    (do (ec.system.process/send from (tuple :finished ref seq)) (drain-late-stderr))

    (after 1800000 (unpublish-proxy! (ec.system.process/self)))))

;; ── stderr: one router in front of the VM's :standard_error ────────────────
;;
;; `IO.puts(:stderr, …)`, `io:format(standard_error, …)` and every library that
;; reports on stderr address ONE registered process for the whole VM. In a warm VM
;; that is the VM's log, so a command's error — written by the CLI on stderr, as a
;; cold run writes it — never reached the client that ran it. The router takes the
;; registered name; a request from a process whose group leader is a live request
;; proxy becomes that request's :stderr frames, and every other request goes to the
;; original device untouched. Call sites stay as they are: a cold VM has no router
;; and its :standard_error is the terminal.

(def PROXIES :bl_vm_io_proxies)
(def PT-ORIGINAL (tuple :vm_io :standard_error))
(def PT-ROUTER (tuple :vm_io :stderr_router))

(defn- original-stderr []
  (ec.core.functions/apply :persistent_term :get (list PT-ORIGINAL :undefined)))

(defn- publish-proxy! [pid]
  (when (not (= :undefined (ets/whereis PROXIES)))
    (ets/insert PROXIES (tuple pid)))
  pid)

(defn- unpublish-proxy! [pid]
  (when (not (= :undefined (ets/whereis PROXIES)))
    (ets/delete PROXIES pid))
  :ok)

(defn- drain-late-stderr
  "After the flush marker, a stderr write the router forwarded before the proxy
   left the table may still arrive. Its writer is blocked on the reply, so it goes
   to the original device and is answered; nothing waits forever on a proxy that
   is gone."
  []
  (receive
    [:bl_stderr_request from reply-as req]
    (let [device (original-stderr)]
      (if (ec.system.process/process? device)
        (ec.system.process/send device (tuple :io_request from reply-as req))
        (ec.system.process/send from (tuple :io_reply reply-as :ok)))
      (drain-late-stderr))
    (after 1000 :ok)))

(defn- route-stderr [original msg]
  (if (and (ec.core.types/tuple? msg) (= 4 (ec.core.collections.tuple/size msg)) (= :io_request (elem msg 0)))
    (let [from (elem msg 1)
          gl (if (ec.system.process/process? from)
               (let [info (ec.system.process/info from :group_leader)]
                 (if (ec.core.types/tuple? info) (elem info 1) :undefined))
               :undefined)]
      (if (and (ec.system.process/process? gl) (ets/member PROXIES gl))
        (ec.system.process/send gl (tuple :bl_stderr_request from (elem msg 2) (elem msg 3)))
        (ec.system.process/send original msg)))
    (ec.system.process/send original msg)))

(defn- router-loop [original]
  (receive
    msg (do (try (route-stderr original msg) (catch _ (ec.system.process/send original msg)))
            (router-loop original))))

(defn install-stderr-router!
  "Put the request-aware router in front of this VM's :standard_error. Idempotent;
   call once when a warm VM starts serving. Returns the router pid."
  []
  (let [existing (ec.core.functions/apply :persistent_term :get (list PT-ROUTER :undefined))]
    (if (and (ec.system.process/process? existing) (ec.system.process/alive? existing)
             (= existing (ec.system.process/lookup :standard_error)))
      existing
      (let [original (ec.system.process/lookup :standard_error)
            parent (ec.system.process/self)
            router (spawn
                     (fn []
                       (ets/new PROXIES (list :named_table :public :set (tuple :read_concurrency true)))
                       (ec.system.process/send parent (tuple :bl_stderr_router_ready (ec.system.process/self)))
                       (router-loop original)))]
        (receive
          [:bl_stderr_router_ready r] :ok
          (after 5000 :ok))
        (ec.core.functions/apply :persistent_term :put (list PT-ORIGINAL original))
        (ec.core.functions/apply :persistent_term :put (list PT-ROUTER router))
        ;; a process holds one registered name, so the router is known by
        ;; persistent_term and takes only :standard_error
        (when (ec.system.process/process? original)
          (ec.system.process/unregister :standard_error)
          (ec.system.process/register :standard_error router))
        router))))

(defn start-with-send
  "Spawn a group-leader proxy for request `id` that emits frames via `send-fn`
   (a 1-arg fn taking framed bytes). Returns the proxy pid; set a worker's group
   leader to it with erlang/group_leader. Under the stderr router, the stderr of
   every process it leads streams back as :stderr frames."
  [send-fn id]
  ;; A plain BEAM process: the proxy runs only this namespace's I/O protocol and
  ;; the request's `send-fn`, never user code, so the owned-start protocol (env
  ;; conveyance, execution registration: ~0.6 ms a request) buys it nothing.
  (publish-proxy! (ec.system.process/start (fn [] (io-loop send-fn id 0)))))

(defn finish
  "Flush marker: tell the proxy no more output is coming; returns the final seq.
   The proxy leaves the stderr table first, so later stderr writes by processes
   it still leads go to the VM's own stderr."
  [proxy]
  (unpublish-proxy! proxy)
  (let [ref (ec.core.functions/apply :ec.system.process :make-ref (list))]
    (ec.system.process/send proxy (tuple :finish (ec.system.process/self) ref))
    (receive
      [:finished r seq] seq
      (after 5000 0))))
