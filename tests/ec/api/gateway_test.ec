(ns api.gateway-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.ballot :as b]
            [datom.replica.repair :as repair]
            [integrations.sync.ownership :as gate] [dev.verify.model :as model]))

(def p (a/causal-plan "office" {:owner :register}))
(def names ["A" "B" "C"])
(def group (b/group "host" names))
(def root (store/fresh-path ".gateway"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn edit! [c nonce job]
  (let [e (a/prepare (d/db c) p nonce [[job :owner :put "Ada"]])]
    (a/accept! c p e)
    e))

(let [voters (mapv #(open % b/schema) names)
      peers (mapv b/local voters names)
      dir (fn [is] (b/directory group (mapv #(nth peers %) is)))
      left (dir [0 1]) right (dir [1 2]) last-pair (dir [0 2])
      x (open "x" a/schema) y (open "y" a/schema)
      read-at (fn [route owner c] (gate/resolver route "feed" p "review" owner c))]
  (try
    (doseq [n (range 3)] (b/enroll! (nth voters n) group (nth names n)))
    (let [e (edit! x "x" "one") f (edit! y "y" "two")
          first-state (gate/assign! left "feed" p "review" nil "east" x [(:id e)])
          east (read-at left "east" x) west (read-at right "west" y)
          initial (east)
          change #(gate/assign! right "feed" p "review" first-state "west" y [(:id f)])]
      (assert (string? initial))
      (assert (nil? (west)))
      (assert (= :no-quorum (refused (read-at (dir [0]) "east" x))))
      (assert (= :wrong-gateway (refused #(gate/current! left "feed" p "other"))))
      ;; Matching heights cannot replace the missing assignment.
      (assert (= :behind (refused change)))
      (assert (= initial (east)))
      (a/accept! y p e)
      (let [second-state (change)]
        (assert (= 2 (count (:floor second-state))))
        (assert (nil? (east)))
        (assert (string? (west)))
        (assert (= :behind (refused (read-at right "west" x))))
        (assert (= :route-changed (refused change)))
        (a/accept! x p f)
        (let [back (gate/assign! last-pair "feed" p "review" second-state "east" x [])
              returned (east)]
          (assert (and (string? returned) (not= initial returned)))
          (assert (nil? (west)))
          (let [closed (gate/withdraw! right "feed" p "review" back)]
            (assert (= :withdrawn (refused #(gate/assign! left "feed" p "review" closed "east" x []))))
            (assert (= :route-changed (refused #(gate/assign! left "feed" p "review" nil "east" x []))))
            (doseq [route [left right last-pair]]
              (assert (= closed (gate/current! route "feed" p "review")))
              (assert (nil? ((read-at route "east" x)))))))))
    (finally
      (doseq [c (into voters [x y])] (d/close! c))
      (doseq [n (into names ["x" "y"]) ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))

;; Model the gate separately from the provider's decision. A local allow
;; cannot compensate for a missing vote, a different owner or a stale copy.
(defn gate-law [[owner quorum covered scope]]
  (let [dir {:ballot/group (:id group)}
        id (a/digest ["required"])
        state {:kind :gateway.v1 :owner owner :revision 3 :stream "feed" :scope scope
               :group (:id group) :policy (:version p) :floor [id]}
        allowed (and quorum covered (= "review" scope) (= "east" owner))]
    (with-redefs [b/latest! (fn [& _] (a/check quorum :no-quorum) state)
                  a/snapshot! (fn [_ _ ids] (a/check (and covered (= [id] ids)) :behind) {})]
      (let [resolve (gate/resolver dir "feed" p "review" "east" {})]
        (= allowed (string? (try (resolve) (catch e nil))))))))

(let [cases (vec (for [owner ["east" "west" nil] quorum [true false]
                       covered [true false] scope ["review" "other"]]
                   [owner quorum covered scope]))
      proof (model/forall (model/gen-elements cases) gate-law {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 24 (:tried proof))))

(defn pull! [target source name epoch]
  (let [fetch (repair/serve source p name epoch)]
    (repair/round! target p (fn [_ _] fetch) name epoch 32 65536)))

(defn state-size [s] (ec.data.bytes/size (ec.data.bytes/term-encode s)))

;; An input advance changes revision but keeps tenure. Returning to
;; the same owner after another vote must not reopen the old endpoint.
(defn check-successor [dir prior target]
  (let [expected (inc (:revision prior))
        resolve (gate/successor-resolver dir "cuts" p "review" "west" target nil prior)
        cases (vec (for [owner ["east" "west" nil] quorum [true false]
                         offset [-1 0 1] advances [0 1]]
                     [owner quorum offset advances]))
        law (fn [[owner quorum offset advances]]
              (let [tenure (+ expected offset)
                    state (assoc prior :owner owner :tenure tenure :revision (+ tenure advances))]
                (with-redefs [b/latest! (fn [& _] (a/check quorum :no-quorum) state)
                              a/snapshot! (fn [& _] {})
                              a/check-cut! (fn [& _] true)
                              a/head (fn [& _] (:through state))]
                  (= (and quorum (= owner "west") (zero? offset))
                     (string? (try (resolve) (catch e nil)))))))
        proof (model/forall (model/gen-elements cases) law {})]
    (assert (= :proven-bounded (:modality proof)))
    (assert (= 36 (:tried proof)))))

;; Receiver already has all 35 edits from epoch 6. Its current receipt
;; from epoch 7 stops at 32. Probe admission without casting real votes.
(defn check-coverage [dir state source receiver]
  (let [db (a/snapshot! source p)
        cases (vec (for [i [0 1 31 32 33 35] epoch [6 7 8] same? [true false]]
                     [i epoch same?]))
        law (fn [[i epoch same?]]
              (let [cut {:high i :prefix (a/prefix-at db p i)}
                    prior (assoc state :through cut :epoch epoch)
                    target (if same? source receiver)
                    expected (or same? (zero? i) (= 6 epoch) (and (= 7 epoch) (<= i 32)))
                    result (try (gate/assign-through! dir "cuts" p "review" prior "west" target 2)
                                (catch e nil))]
                (= expected (some? result))))]
    (with-redefs [b/decide! (fn [_ _ _ decision] decision)]
      (let [proof (model/forall (model/gen-elements cases) law {})]
        (assert (= :proven-bounded (:modality proof)))
        (assert (= 36 (:tried proof)))))))

;; One voter record can now protect a complete history, including a
;; previous owner's requirements that arrived in a different order.
(let [voters (mapv #(open (str % "-cut") b/schema) names)
      dir (b/directory group (mapv b/local voters names))
      x (open "left" repair/schema) y (open "right" repair/schema)
      read-east (gate/resolver dir "cuts" p "review" "east" x)
      read-west (gate/resolver dir "cuts" p "review" "west" y)
      latest #(gate/current! dir "cuts" p "review")]
  (try
    (doseq [n (range 3)] (b/enroll! (nth voters n) group (nth names n)))
    (let [e (edit! x "e" "first")
          initial (gate/assign! dir "cuts" p "review" nil "east" x [(:id e)])]
      (edit! y "w" "extra")
      (assert (= :behind (refused #(gate/assign-through! dir "cuts" p "review" initial "west" y 1))))
      (let [start (gate/assign-through! dir "cuts" p "review" initial "east" x 7)
            token (read-east)
            arm (fn [d] (gate/standby d "cuts" p "review" start "west" y 2 nil (fn [] :unreachable) 1))]
        (assert (and (string? token) (= start (latest))))
        (doseq [i (range 34)] (edit! x (str "batch" i) (str "task" i)))
        (assert (= token (read-east) (read-east)))
        (let [s (latest) move #(gate/assign-through! dir "cuts" p "review" s "west" y 2)
              successor #(gate/successor-resolver dir "cuts" p "review" "west" y nil %)
              next-west (successor s)]
          (assert (nil? (next-west)))
          (check-successor dir s y)
          (assert (= :wrong-gateway (refused #(successor nil))))
          (assert (= :wrong-gateway (refused #(successor (assoc s :scope "other")))))
          (assert (= :invalid-predecessor (refused #(successor initial))))
          (assert (= 35 (get-in s [:through :high])))
          (assert (= 3 (:revision s)))
          (assert (= (state-size start) (state-size s)))
          (assert (= :cut-required (refused #(gate/assign! dir "cuts" p "review" s "west" y []))))
          (assert (= :route-changed (refused #(gate/withdraw! dir "cuts" p "review" start))))
          (assert (= 3 (:pending (pull! y x "east" 6))))
          (assert (= :behind (refused move)))
          ;; A stale observation must recheck the new cut at the same tenure.
          (assert (= :behind (refused (arm dir))))
          (assert (= :no-quorum (refused (arm (assoc dir :peers [(first (:peers dir))])))))
          (assert (zero? (:pending (pull! y x "east" 6))))
          ;; All the IDs arrived, but the receipt is for an older incarnation.
          (assert (= :unverified-cut (refused move)))
          (pull! y x "east" 7)
          (check-coverage dir s x y)
          (assert (= :unverified-cut (refused move)))
          (pull! y x "east" 7)
          (let [moved ((arm dir))]
            (assert (= (next-west) (read-west)))
            (assert (nil? ((successor start))))
            (assert (= :invalid-predecessor (refused #(successor moved))))
            (assert (= 36 (get-in moved [:through :high])))
            (assert (nil? (read-east)))
            (assert (string? (read-west)))
            (assert (= :behind (refused (gate/resolver dir "cuts" p "review" "west" x))))
            (pull! x y "west" 2)
            (assert (= :diverged (refused (gate/resolver dir "cuts" p "review" "west" x))))
            (pull! x y "west" 2)
            (let [back (gate/assign-through! dir "cuts" p "review" moved "east" x 7)]
              (assert (nil? (next-west)))
              (assert (= (read-east) ((gate/successor-resolver dir "cuts" p "review" "east" x nil moved))))
              (assert (not= token (read-east)))
              ;; Same name and epoch, different tenure. Delayed failure
              ;; evidence from the previous owner cannot evict it.
              (assert (= :route-changed (refused (arm dir))))
              (assert (= 36 (get-in back [:through :high])))
              ;; If withdrawal wins after the authority read but before
              ;; protecting an edit, the old channel cannot return a token.
              (edit! x "late" "late")
              (let [decide b/decide!]
                (with-redefs [b/decide! (fn [d stream prior proposal]
                                          (decide d stream prior (assoc prior :revision (:revision proposal) :owner nil))
                                          (decide d stream prior proposal))]
                  (assert (= :route-changed (refused read-east)))))
              (assert (nil? (read-east)))
              (assert (= :route-changed (refused (arm dir))))
              (assert (= :withdrawn (refused #(gate/assign-through! dir "cuts" p "review" (latest) "east" x 7)))))))))
    (finally
      (doseq [c (into voters [x y])] (d/close! c))
      (doseq [n ["A-cut" "B-cut" "C-cut" "left" "right"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))

;; C misses eight decisions. B accepts the ninth decision but loses its
;; reply. A retried request for revision one must never restore East.
(defn exercise-window! [g]
  (let [vs (mapv #(open % b/schema) names)
        x (open "tasks" a/schema)
        [aa bb cc] (mapv b/local vs names)
        ab (b/directory g [aa bb]) bc (b/directory g [bb cc])
        ac (b/directory g [aa cc])
        lost (assoc bb :call (fn [req]
                               (let [reply ((:call bb) req)]
                                 (when-not (= :accept (:op req)) reply))))
        move (fn [dir prior who] (gate/assign! dir "feed" p "review" prior who x []))
        keys-now #(:keys (disk/stats (:store (first vs))))
        stale {:group (:id g) :voter "A" :stream "feed" :revision 1 :number 999}]
    (try
      (doseq [n (range 3)] (b/enroll! (nth vs n) g (nth names n)))
      (assert (= :wrong-voter (refused #(b/enroll! (first vs) (b/window-group "host" names 1) "A"))))
      (assert (= :wrong-gateway
                 (refused #(b/respond! (first vs) (assoc stale :op :accept
                             :value {:revision 1 :group (:id g) :publication :counts.v1})))))
      (let [one (move ab nil "east")
            token ((gate/resolver ab "feed" p "review" "east" x))
            two (move ab one "west")
            warm (keys-now)
            eight (reduce (fn [s owner] (move ab s owner)) two
                          ["east" "west" "east" "west" "east" "west"])]
        (assert (= :no-quorum (refused #(move (b/directory g [aa lost]) eight "east"))))
        (assert (and (int? warm) (pos? warm) (= warm (keys-now))))
        (assert (:expired (b/respond! (first vs) (assoc stale :op :prepare))))
        (assert (= :resnapshot-required (refused #(b/chosen! ac "feed" 1))))
        (let [nine (gate/current! bc "feed" p "review")
              fresh ((gate/resolver ac "feed" p "review" "east" x))]
          (assert (= 9 (:revision nine)))
          (assert (and (string? fresh) (not= token fresh)))
          (gate/withdraw! ac "feed" p "review" nine)))
      (finally (doseq [v (conj vs x)] (d/close! v))))))

(let [g (b/gateway-group "host" names)]
  (try
    (let [closed (exercise-window! g)
          vs (mapv #(open % b/schema) names)
          [aa bb cc] (mapv b/local vs names)]
      (try
        (assert (= 10 (:revision closed)))
        (assert (nil? (:owner closed)))
        (doseq [pair [[bb cc] [aa bb] [aa cc]]]
          (assert (= closed (gate/current! (b/directory g pair) "feed" p "review"))))
        (finally (doseq [v vs] (d/close! v)))))
    (finally
      (doseq [n (conj names "tasks") ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))

;; Fault suspicion is a trigger only. A good round resets the counter.
(defn consecutive? [[x y z threshold]]
  (let [dir {:ballot/group (:id group)}
        state {:group (:id group) :scope "review" :stream "feed" :revision 2
               :kind :gateway.v2 :policy (:version p) :owner "east" :epoch 1 :tenure 1
               :through {:high 0 :prefix (:version p)}}
        result (atom :alive)
        step (gate/standby dir "feed" p "review" state "west" nil 1 nil #(deref result) threshold)
        outcomes [x y z]
        expected (some #(every? (fn [v] (= :unreachable v)) %) (partition threshold 1 outcomes))]
    (with-redefs [gate/current! (fn [& _] state)
                  gate/assign-through! (fn [& _] :chosen)]
      (= (boolean expected)
         (boolean (some (fn [v] (reset! result v) (= :chosen (step))) outcomes))))))

(let [modes [:alive :unreachable]
      cases (vec (for [x modes y modes z modes n [1 2 3]] [x y z n]))
      proof (model/forall (model/gen-elements cases) consecutive? {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 24 (:tried proof))))

;; The final round uses an independent budget. Any number of short
;; timeouts with healthy confirmations must leave the owner alone.
(defn confirms? [[short full threshold]]
  (let [dir {:ballot/group (:id group)}
        state {:group (:id group) :scope "review" :stream "feed" :revision 2
               :kind :gateway.v2 :policy (:version p) :owner "east" :epoch 1 :tenure 1
               :through {:high 0 :prefix (:version p)}}
        calls (atom [])
        step (gate/standby dir "feed" p "review" state "west" nil 1 nil
               (fn [] (swap! calls conj :short) short) threshold
               (fn [] (swap! calls conj :full) full))
        reach? (or (= 1 threshold) (= :unreachable short))
        choose? (and reach? (= :unreachable full))
        cycle (if reach? (conj (vec (repeat (dec threshold) :short)) :full) [:short])
        rounds (if choose? 1 3)]
    (with-redefs [gate/current! (fn [& _] state)
                  gate/assign-through! (fn [& _] (swap! calls conj :vote) :chosen)]
      (let [result (some (fn [_] (step)) (range (* rounds (count cycle))))]
        (and (= (when choose? :chosen) result)
             (= (if choose? (conj cycle :vote) (vec (apply concat (repeat rounds cycle)))) @calls))))))

(let [modes [:alive :unreachable]
      cases (vec (for [short modes full modes n [1 2 3 4]] [short full n]))
      proof (model/forall (model/gen-elements cases) confirms? {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 16 (:tried proof))))

;; East can retire a dedicated stream after West takes over. A timeout
;; after acceptance is ambiguous. Recovery must not close another slot.
(let [voters (mapv #(open (str % "-withdraw") b/schema) names)
      peers (mapv b/local voters names)
      left (b/directory group (subvec peers 0 2))
      right (b/directory group (subvec peers 1 3))
      tasks (open "withdraw-source" repair/schema)
      retire (fn [directory] (gate/withdraw! directory "cards" p "review"))]
  (try
    (doseq [i (range 3)] (b/enroll! (nth voters i) group (nth names i)))
    (assert (= :unassigned (refused #(retire left))))
    (let [east (gate/assign-through! left "cards" p "review" nil "east" tasks 1)
          west (gate/assign-through! right "cards" p "review" east "west" tasks 1)
          decide b/decide!]
      (assert (= :route-changed (refused #(gate/withdraw! left "cards" p "review" east))))
      (assert (= :wrong-gateway (refused #(gate/withdraw! left "cards" p "elsewhere"))))
      (assert (= :no-quorum (refused #(retire (assoc left :peers [(first peers)])))))
      (assert (= west (gate/current! right "cards" p "review")))
      (with-redefs [b/decide! (fn [& args]
                                (apply decide args)
                                (throw (ex-info "Dropped receipt" {:kind :lost-reply})))]
        (assert (= :lost-reply (refused #(retire left)))))
      (let [closed (retire right)]
        (assert (= (assoc west :owner nil :revision 3) closed))
        (assert (= closed (retire left)))
        (assert (= :withdrawn (refused #(gate/assign-through! right "cards" p "review" closed "west" tasks 1))))))
    (finally
      (doseq [c (conj voters tasks)] (d/close! c))
      (doseq [name (conj (mapv #(str % "-withdraw") names) "withdraw-source") ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
