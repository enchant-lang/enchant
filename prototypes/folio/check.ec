(ns folio-check
  (:require [clojure.string :as str]
            [ec.code.notebook :as f] [lab :as lab]
            [scenario.runner.kit :as kit] [scenario.runner.nle :as nle]))

(defn check [what ok]
  (if ok (println "pass" what)
    (do (println "FAIL" what) (ec.sys/exit 1))))

(def doc (f/document lab/sample))
(def fare (f/cell doc "fare"))
(def trip (f/replay fare lesson/lesson))
(def change (f/proposal doc "fare" trip))
(def rewritten "(defn fare [km] (-> 2 (* km) inc))")
(check "nested headings" (= 2 (count (:path (f/cell doc "pair")))))
(check "reader cone" (= [["fare"] ["pair"] ["promise"]] (:impact change)))
(check "all lesson selections" (and (= :proven (:verdict trip)) (= rewritten (:after change))))
(check "a cycle terminates"
  (= [["a"] ["b"]]
    (f/impact (f/document "#+begin_src enchant :id a\n(def a b)\n#+end_src\n#+begin_src enchant :id b\n(def b a)\n#+end_src") "a")))
(check "no evaluation in scripts" (= :refuted (:verdict (f/replay fare [{:command :run/eval}]))))
(check "transcript survives printing" (= trip (read-string (pr-str trip))))
(let [moved (str "旅 🟢\n" lab/sample)
      stale (str/replace moved "inc" "dec")
      duplicate (str moved "\n" lab/sample)]
  (check "move through unrelated prose" (= (str/replace moved (:code fare) rewritten) (:source (f/apply-proposal moved change))))
  (doseq [src [stale duplicate (str/replace moved ":id fare" ":id fare :frozen")]]
    (let [result (f/apply-proposal src change)]
      (check "reject stale, duplicate or frozen" (and (:error result) (= src (:source result))))))
  (check "reject fence injection" (:error (f/apply-proposal moved (assoc change :after "0\n#+end_src\n1"))))
  (let [crlf (str/replace moved "\n" "\r\n") d (f/document crlf)]
    (check "CRLF round trip" (= (str/replace crlf (:code fare) rewritten)
                               (:source (f/apply-proposal crlf (f/proposal d "fare" trip)))))))
(let [s (lab/fresh)
      play (lab/event s [:tour false])
      end (reduce lab/event play (mapv (fn [ch] [:ed/key {:key :char :ch ch}]) ["l" "l" "l" "T"]))
      reviewed (lab/event end [:ed/run :file/save])
      accepted (lab/event reviewed [:apply])
      failed (lab/event s [:tour true])]
  (check "original editor surface" (str/includes? (pr-str (lab/screen (assoc s :ui/target :web))) ":code-surface"))
  (check "real keys advance the lesson" (= 5 (get-in end [:tour :at])))
  (check "review does not write" (and (= :review (:page reviewed)) (= lab/sample (:source reviewed))))
  (check "apply only the cell" (= (str/replace lab/sample (:code fare) rewritten) (:source accepted)))
  (check "history retained" (= (:code fare) (get-in (lab/event accepted [:ed/run :hist/undo]) [:editor :src])))
  (check "cancel restores selection" (= (:editor s) (:editor (lab/event end [:back]))))
  (check "failure seeks to four" (= 4 (get-in failed [:tour :at])))
  (check "refuted run cannot apply" (:notice (lab/event (lab/seek failed 5) [:apply])))
  (check "branch at step four" (nil? (:tour (lab/event failed [:ed/run :struct/raise])))))
(let [c (fn [i msg] {:step i :msg msg :verdict :refuted :evidence {:view {:why msg}}})
      run {:steps [{:i 1} {:i 2}] :claims [(c 2 "later") (c 1 "a") (c 1 "b") (c 9 "outside")]}
      ledger (pr-str (nle/inspector-claims run 1))]
  (check "failure wrap" (= [2 1] (mapv #(kit/next-failure run %) [1 2])))
  (check "same-step witnesses" (= ["a" "b"] (mapv :msg (kit/failures-at run 1))))
  (check "distinct rows" (and (str/includes? ledger "ic-1") (str/includes? ledger "ic-2")))
  (check "deck seeks by step" (str/includes? (pr-str (nle/transport-deck run 1)) "failure · 2")))
(let [s (reduce lab/event (lab/fresh) [[:record] [:ed/run :nav/in] [:ed/run :nav/next]])
      replay (lab/event s [:replay])]
  (check "record two real moves" (= 2 (count (get-in s [:recording :steps]))))
  (check "rehearse your own selection" (= :proven (get-in replay [:tour :run :verdict])))
  (check "restore recording" (= (:editor s) (:editor (lab/event replay [:back])))))
(let [moved (str "New heading text\n" lab/sample)
      edited (str/replace moved "(fare km)" "(ferry km)")
      index (f/refresh doc edited)
      state (reduce lab/event (lab/fresh) [[:page :book] [:source edited] [:focus "pair"]])]
  (check "incremental index equals cold read" (= index (f/document edited)))
  (check "old callers are retracted" (= [["fare"]] (f/impact index "fare")))
  (check "new callers are linked" (= [["ferry"] ["pair"] ["promise"]] (f/impact index "ferry")))
  (check "new source reaches editor" (str/includes? (get-in state [:editor :src]) "(ferry km)"))
  (check "stale index refuses writes" (:error (f/apply-indexed doc edited change))))
