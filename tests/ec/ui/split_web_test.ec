;; ui.internal.split.web and ui.internal.split.persistence — the JSON and event-stream face of split
;; apps, and the durable log behind an app that keeps history.
;;
;;   ec test tests/ec/ui/split_web_test.ec
(ns test.ec.ui.split-web-test
  (:require [clojure.test :refer [deftest is testing run-ns-report]]
            [ui.split :as split]
            [ui.internal.split.web :as w]
            [ui.internal.split.persistence :as slog]
            [ui.internal.split.authority :as authority]))

(ec.sys/add-load-path "examples/split")
(require '[shopping])

;; ── sessions ─────────────────────────────────────────────────────────────────

(def secret (ec.io.crypto/rand-bytes 32))
(def other (ec.io.crypto/rand-bytes 32))

(deftest a-session-cookie-verifies-and-tamper-is-refused
  (let [sid "abcdefghijklmnopqrstuvwxyzAB"
        mac (w/cookie-mac secret sid)
        good (str sid "." mac)]
    (testing "a signed id round-trips"
      (is (= 43 (count mac)))
      (is (= sid (w/cookie-sid secret good))))
    (testing "any change is a stranger"
      (is (nil? (w/cookie-sid secret (str "b" (subs good 1)))))
      (is (nil? (w/cookie-sid secret (str (subs good 0 (dec (count good))) (if (= "A" (subs good (dec (count good)))) "B" "A")))))
      (is (nil? (w/cookie-sid other good))))
    (testing "junk never throws"
      (doseq [junk [nil "" "." "a.b.c" "short.mac" (str sid ".") (str "." mac)]]
        (is (nil? (w/cookie-sid secret junk)))))))

;; ── the codec ────────────────────────────────────────────────────────────────

(defn tiny-init [] {:n 0})
(defn tiny-bump [s a] (update s :n + (:by a)))
(defn tiny-keep [s _] s)

(split/defapp tiny
  {:wire {:board [:record {:n [:int 0 99]}]
          :item [:record {:name [:text 1 3] :kids [:list 2 :item]}]}
   :server {:init tiny-init :snapshot :board}
   :intents {:bump {:params {:by [:int 1 9]} :apply tiny-bump}
             :name {:params {:it :item} :apply tiny-keep}
             :pay {:params {:cents :exact} :apply tiny-keep}}})

(defn proposal [op args]
  {"request" 1 "revision" 0 "digest" (:digest tiny) "nonce" "tabtabtab:1" "op" op "args" args})

(deftest the-codec-decodes-by-the-contract
  (testing "a declared op with well-typed args decodes to data"
    (let [[tag p] (w/decode-proposal tiny (proposal "bump" {"by" 4}))]
      (is (= :ok tag))
      (is (= [{:by 4} :bump nil] [(:args p) (:op p) (:actor p)]))))
  (testing "a proposal that names its own actor has the wrong keys"
    (is (= [:bad 400 :malformed-proposal] (w/decode-proposal tiny (assoc (proposal "bump" {"by" 4}) "actor" "ana")))))
  (testing "an unknown op, a wrong digest, a malformed nonce"
    (is (= [:bad 400 :unknown-intent] (w/decode-proposal tiny (proposal "drop-table" {}))))
    (is (= [:bad 409 :client-outdated] (w/decode-proposal tiny (assoc (proposal "bump" {"by" 4}) "digest" "x"))))
    (is (= [:bad 400 :malformed-proposal] (w/decode-proposal tiny (assoc (proposal "bump" {"by" 4}) "nonce" "short:1")))))
  (testing "args outside their type"
    (doseq [args [{"by" 0} {"by" 10} {"by" 4.5} {"by" "4"} {} {"by" 4 "extra" 1}]]
      (is (= [:bad 400 :malformed-args] (w/decode-proposal tiny (proposal "bump" args))) (pr-str args)))))

(deftest text-nesting-and-lists-are-bounded
  (let [ok? (fn [it] (= :ok (first (w/decode-proposal tiny (proposal "name" {"it" it})))))
        node (fn node [d] {"name" "x" "kids" (if (zero? d) [] [(node (dec d))])})]
    (is (ok? {"name" "🍌🍌🍌" "kids" []}))
    (is (not (ok? {"name" "🍌🍌🍌🍌" "kids" []})))
    (is (not (ok? {"name" "" "kids" []})))
    (is (ok? (node 5)))
    (is (not (ok? (node 30))))
    (is (not (ok? {"name" "x" "kids" [(node 0) (node 0) (node 0)]})))))

(deftest exact-integers-travel-as-digits
  (testing "decode: a safe number or the digits of a big one"
    (is (= {:cents 12} (:args (second (w/decode-proposal tiny (proposal "pay" {"cents" 12}))))))
    (is (= {:cents 9007199254740993}
           (:args (second (w/decode-proposal tiny (proposal "pay" {"cents" "9007199254740993"}))))))
    (doseq [bad ["0009007199254740993" "12" "9007199254740993.5" 1.5 "-"]]
      (is (= :bad (first (w/decode-proposal tiny (proposal "pay" {"cents" bad})))) (pr-str bad))))
  (testing "encode: past 2^53 an integer leaves as its digits"
    (is (= {:a 12 :b "9007199254740993" :c ["-9007199254740993"]}
           (w/wire-json {:a 12 :b 9007199254740993 :c [-9007199254740993]})))))

;; ── the durable log ──────────────────────────────────────────────────────────

(defn scratch [stem]
  (str (ec.sys/tmp-dir) "/ui-split-test-" (ec.sys/pid) "-" (ec.sys/unique-id) "/" stem))

(deftest the-log-keeps-commits-in-order-and-has-one-owner
  (let [path (scratch "tiny.fjall")
        log (slog/open path "tiny")]
    (slog/append! log {:entry {:revision 1 :op :bump} :args {:by 2} :nonce "tabtabtab:1" :actor nil})
    (slog/append! log {:entry {:revision 2 :op :bump} :args {:by 3} :nonce "tabtabtab:2" :actor "ana"})
    (let [cs (slog/commits log)]
      (is (= [1 2] (mapv :revision cs)))
      (is (= [nil "ana"] (mapv :actor cs)))
      (is (= {:by 3} (:args (second cs)))))
    (testing "as proposals, each against the revision before it"
      (is (= [0 1] (mapv :revision (slog/proposals log "d"))))
      (is (= ["d" "d"] (mapv :digest (slog/proposals log "d")))))
    (testing "a second open while the owner lives is refused, naming the owner"
      (is (= (str (ec.sys/pid)) (slog/owner path)))
      (let [why (try (slog/open path "tiny") :opened (catch e (ex-message e)))]
        (is (string? why))
        (is (ec.str/contains? why "already served by OS process"))))
    (testing "closing gives the ownership up"
      (slog/close log)
      (is (nil? (slog/owner path))))
    (testing "an owner left by a process that is gone is taken over"
      (let [stale (scratch "stale.fjall")]
        (ec.io.files/mkdir-p (ec.io.path/dirname stale))
        (ec.io.files/symlink "99999999" (str stale ".owner"))
        (let [l2 (slog/open stale "tiny")]
          (is (= (str (ec.sys/pid)) (slog/owner stale)))
          (slog/close l2)
          (ec.io.files/rm-rf (ec.io.path/dirname stale)))))
    (ec.io.files/rm-rf (ec.io.path/dirname path))))

;; ── an app that keeps history, across a restart ──────────────────────────────

(defn counter-init [] {:n 0})
(defn counter-add [s a] (update s :n + (:by a)))
(defn counter-problem [b a] (when (< 99 (+ (:n b) (:by a))) :too-many))
(defn counter-people [] [{:id "ana" :name "Ana" :role :lead}])

(split/defapp counter
  {:wire {:board [:record {:n [:int 0 99]}]}
   :server {:init counter-init :snapshot :board :history 5 :people counter-people}
   :intents {:add {:params {:by [:int 1 9]} :check counter-problem :apply counter-add :predict :apply}}})

(deftest history-is-decided-again-at-the-next-start
  (let [data (ec.io.path/dirname (scratch "x"))
        host (split/start! counter {:data data})
        s (split/seat! host {:as "ana"})]
    (split/act! s [:intent :add {:by 2}] [:intent :add {:by 3}] [:intent :undo {}])
    (is (= [3 2] [(:revision (:sync @(:state-atom s))) (:n (:board @(:state-atom s)))]))
    (is (= "ana" (:actor (first (slog/commits (:log host))))))
    (split/stop! host)
    (testing "a new authority replays the log: same revision, same board, same undo"
      (let [w (authority/replay counter (authority/initial counter)
                                [{:request 1 :revision 0 :digest (:digest counter) :nonce "a:1" :actor "ana" :op :add :args {:by 2}}
                                 {:request 2 :revision 1 :digest (:digest counter) :nonce "a:2" :actor "ana" :op :add :args {:by 3}}
                                 {:request 3 :revision 2 :digest (:digest counter) :nonce "a:3" :actor "ana" :op :undo :args {}}])]
        (is (= [3 2] [(:revision w) (:n (:state w))]))
        (is (= "add" (:says (:redo (authority/history-summary (:h w))))))))
    (ec.io.files/rm-rf data)))

;; ── over HTTP ────────────────────────────────────────────────────────────────

(defn post [url body headers]
  (ec.http/request {:method "POST" :url url :timeout-ms 4000
                    :headers (merge {"content-type" "application/json"} headers)
                    :body (if (string? body) body (ec.data.json/encode body))}))

(defn fetch [url headers] (ec.http/request {:method "GET" :url url :timeout-ms 4000 :headers headers}))

(defn json [r] (ec.data.json/decode (:body r)))

(defn intent [digest n rev op args]
  {"request" n "revision" rev "digest" digest "nonce" (str "tabtabtab:" n) "op" op "args" args})

(defn stream-text
  "Everything the event stream `ref` delivers until it contains `marker`."
  [marker]
  (loop [acc "" tries 0]
    (if (or (ec.str/contains? acc marker) (< 40 tries))
      acc
      (recur (receive m (let [parts (ec.core.collections.tuple/element-at-1 2 m)]
                          (if (= :stream (ec.core.collections.tuple/element-at-1 2 parts))
                            (str acc (ec.core.collections.tuple/element-at-1 3 parts))
                            acc))
                      (after 300 acc))
             (inc tries)))))

(deftest one-app-over-http
  (let [app shopping/shopping
        served (w/serve app {:port 0})
        base (:url served)
        d (:digest app)]
    (try
      (testing "who is being served"
        (let [j (json (fetch (str base "/api/app") {}))]
          (is (= ["shopping" d] [(get j "app") (get j "digest")]))
          (is (= "basket" (get-in j ["contract" "snapshot"])))))
      (testing "a commit, a stale proposal, a refusal, a duplicate: each its own status"
        (let [ok (post (str base "/api/intent") (intent d 1 0 "tick" {"id" 1 "got" true}) {})
              stale (post (str base "/api/intent") (intent d 2 0 "tick" {"id" 3 "got" true}) {})
              refused (post (str base "/api/intent") (intent d 3 1 "tick" {"id" 1 "got" true}) {})
              again (post (str base "/api/intent") (intent d 1 0 "tick" {"id" 1 "got" true}) {})]
          (is (= [200 true 1] [(:status ok) (get (json ok) "ok") (get (json ok) "revision")]))
          (is (= [409 "stale-revision"] [(:status stale) (get (json stale) "reason")]))
          (is (= [422 "already-so"] [(:status refused) (get (json refused) "reason")]))
          (is (= [200 true 1] [(:status again) (get (json again) "duplicate") (get (json again) "revision")]))
          (is (= "no-store" (get (:headers ok) "cache-control")))))
      (testing "garbage is refused before the authority sees it"
        (is (= 400 (:status (post (str base "/api/intent") (intent d 4 1 "tick" {"id" 1 "got" "yes"}) {}))))
        (is (= 400 (:status (post (str base "/api/intent") (assoc (intent d 4 1 "tick" {"id" 1 "got" true}) "actor" "ana") {}))))
        (is (= 400 (:status (post (str base "/api/intent") "{not json" {}))))
        (is (= 415 (:status (post (str base "/api/intent") (intent d 4 1 "clear" {}) {"content-type" "text/plain"}))))
        (is (= 413 (:status (post (str base "/api/intent") (assoc (intent d 4 1 "clear" {}) "pad" (apply str (repeat 5000 "x"))) {}))))
        (is (= 409 (:status (post (str base "/api/intent") (intent "0000" 4 1 "clear" {}) {})))))
      (testing "a write must come from this server's own origin, to this server's own name"
        (is (= 403 (:status (post (str base "/api/intent") (intent d 4 1 "clear" {}) {"origin" "http://evil.example"}))))
        (is (= 200 (:status (post (str base "/api/intent") (intent d 4 1 "clear" {}) {"origin" base}))))
        (is (= 403 (:status (fetch (str base "/api/app") {"host" "evil.example"}))))
        (is (= 405 (:status (fetch (str base "/api/intent") {}))))
        (is (= 405 (:status (post (str base "/api/events") {} {})))))
      (testing "an app without people or history has neither route"
        (is (= 404 (:status (fetch (str base "/api/me") {}))))
        (is (= 404 (:status (fetch (str base "/api/peek?revision=1") {}))))
        (is (= 404 (:status (fetch (str base "/anything-else") {})))))
      (testing "the event stream says hello, then every commit"
        (let [r (ec.http/stream-start {:method "GET" :url (str base "/api/events") :timeout-ms 8000})
              hello (stream-text "event: hello")]
          (is (ec.str/contains? hello "\"revision\":2"))
          (post (str base "/api/intent") (intent d 5 2 "tick" {"id" 3 "got" true}) {})
          (let [snap (stream-text "event: snapshot")]
            (is (ec.str/contains? snap "\"op\":\"tick\""))
            (is (ec.str/contains? snap "\"revision\":3")))
          (ec.http/stream-cancel (second r))))
      (finally (w/stop served)))))

(deftest several-apps-with-people-and-history
  (let [data (ec.io.path/dirname (scratch "x"))
        served (w/serve [["shopping" shopping/shopping] ["counter" counter]]
                        {:port 0 :data data :index "<h1>apps</h1>" :hosts ["apps.example.org"]})
        base (:url served)
        c (str base "/counter")
        d (:digest counter)]
    (try
      (testing "each app under its own name; the index at the root"
        (is (= "<h1>apps</h1>" (:body (fetch (str base "/") {}))))
        (is (= "counter" (get (json (fetch (str c "/api/app") {})) "app")))
        (is (= "shopping" (get (json (fetch (str base "/shopping/api/app") {})) "app")))
        (is (= 404 (:status (fetch (str base "/nobody/api/app") {})))))
      (testing "a public host named in :hosts is answered"
        (is (= 200 (:status (fetch (str c "/api/app") {"host" "apps.example.org"}))))
        (is (= 401 (:status (post (str c "/api/intent") (intent d 1 0 "add" {"by" 2})
                                  {"host" "apps.example.org" "origin" "https://apps.example.org"})))))
      (testing "an app with a roster refuses a stranger and a proposal with no session"
        (is (= 401 (:status (post (str c "/api/intent") (intent d 1 0 "add" {"by" 2}) {}))))
        (is (= 403 (:status (post (str c "/api/login") {"user" "mallory"} {}))))
        (is (nil? (get (json (fetch (str c "/api/me") {})) "person"))))
      (let [login (post (str c "/api/login") {"user" "ana"} {})
            cookie (first (ec.str/split (get (:headers login) "set-cookie") ";"))
            me {"cookie" cookie}]
        (testing "signing in gives a cookie scoped to the app"
          (is (= 200 (:status login)))
          (is (ec.str/contains? (get (:headers login) "set-cookie") "Path=/counter/"))
          (is (ec.str/contains? (get (:headers login) "set-cookie") "HttpOnly"))
          (is (= "Ana" (get-in (json (fetch (str c "/api/me") me)) ["person" "name"]))))
        (testing "the actor is stamped from the session; history can be peeked and undone"
          (let [r1 (post (str c "/api/intent") (intent d 1 0 "add" {"by" 2}) me)
                r2 (post (str c "/api/intent") (intent d 2 1 "add" {"by" 3}) me)
                r3 (post (str c "/api/intent") (intent d 3 2 "undo" {}) me)]
            (is (= [200 200 200] (mapv :status [r1 r2 r3])))
            (is (= "ana" (get (first (get (json r1) "recent")) "actor")))
            (is (= 2 (get-in (json r3) ["board" "n"])))
            (is (= 5 (get-in (json (fetch (str c "/api/peek?revision=2") {})) ["board" "n"])))
            (is (= 400 (:status (fetch (str c "/api/peek?revision=abc") {}))))))
        (testing "signing out ends the session"
          (is (= 200 (:status (post (str c "/api/logout") {} me))))
          (is (= 401 (:status (post (str c "/api/intent") (intent d 4 3 "add" {"by" 1}) me))))))
      (finally (w/stop served) (ec.io.files/rm-rf data)))))

(let [r (run-ns-report "test.ec.ui.split-web-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (doseq [f (:failed r)] (println "FAILED" (pr-str f)))
  (assert (= 0 (count (:failed r))))
  (assert (< 0 (count (:passed r)))))
