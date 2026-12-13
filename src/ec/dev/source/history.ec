;; ec.dev.source.history — every edit as a bitemporal transaction.
;;
;; Each command (or each stretch of typing in insert mode) commits one
;; transaction to an `ec.data.history`: what changed (the splices), the change that
;; undoes it, who made it, which definitions it touched, and the selection
;; before and after. Undo is not a rewind: it is a new transaction carrying
;; the inverse, so the log only grows and every past state stays readable.
;;
;; Two times are kept, as Continuity keeps them:
;;   transaction time  when an edit was made (its place in the log)
;;   valid time        when the code it produced was live: from the moment it
;;                     was saved or evaluated, until it was replaced
;; so "what had I written by then" and "what was running then" are both
;; questions the history can answer.
;;
;; The image is durable per file under .enchant/edit-history/, so history and
;; undo survive closing the editor, and refuse to apply when the file changed
;; on disk in between.
(ns ^:native ec.dev.source.history
  (:require [clojure.string :as str]
            [ec.data.history :as image]
            [ec.dev.source.ops :as ops]))

(def ^:private forever 9007199254740991)

(defn now-ms [] (ec.lang.time/unix-now :millisecond))

(defn digest [src] (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str src))))

(defn- history-dir [path]
  (when path
    (str ".enchant/edit-history/" (subs (digest (str (ec.io.fs/expand-path path))) 0 16))))

(defn- restore-undo
  "Edits that lead, unbroken, to the text now on disk: those can be undone."
  [records src-hash]
  (loop [rs (reverse (filter (fn [r] (contains? #{:edit :undo :redo} (:kind r))) records)) want src-hash acc ()]
    (let [r (first rs)]
      (if (and r (= want (:hash-after r)))
        (recur (rest rs) (:hash-before r) (if (= :edit (:kind r)) (cons r acc) acc))
        (vec acc)))))

(defn open
  "History for the file at `path` holding `src`. Durable when it can be."
  [path src]
  (let [dir (history-dir path)
        img (or (when dir
                  (try (ec.io.fs/mkdir-p ".enchant/edit-history") (image/open-store-image dir)
                       (catch _ nil)))
                (image/new-image))
        records (vec (keep (fn [e] (some (fn [d] (when (= :edit/record (nth d 2)) (nth d 3))) (:datoms e)))
                           (:tx-log img)))
        h (digest src)]
    {:image img :records records :undo (restore-undo records h) :redo []
     :durable? (= :store (:backend img)) :resumed (count records)}))

(defn close! [hist] (try (image/close-image! (:image hist)) (catch _ nil)) nil)

(defn- transact [hist record window]
  (let [r (try (image/transact (:image hist) [[:add [:edit (inc (count (:records hist)))] :edit/record record]] window)
               (catch _ (image/transact-memory (:image hist) [[:add [:edit (inc (count (:records hist)))] :edit/record record]])))]
    (assoc hist :image (:image r) :records (conj (:records hist) (assoc record :tx (:tx-id r))))))

(defn commit
  "Record an edit: `steps` are the changes made, in order, from `before` (the
   source they were made on). Returns the history with it on the undo stack."
  [hist {:keys [op label by steps before after sel-before sel-after forms typed deduced]}]
  (if (empty? (filter seq steps))
    hist
    (let [inverse (loop [ss steps src before acc ()]
                    (if (empty? ss) (vec acc)
                      (let [s (first ss)] (recur (rest ss) (ops/apply-change src s) (cons (ops/invert src s) acc)))))
          record {:kind :edit :op op :label label :by (or by "you") :at (now-ms)
                  :steps steps :inverse inverse :sel-before sel-before :sel-after sel-after
                  :forms (vec (distinct forms)) :hash-before (digest before) :hash-after (digest after)}
          ;; typed by hand: what the keys said, and the operations found in it
          record (cond-> record typed (assoc :typed typed) (seq deduced) (assoc :deduced deduced))
          hist (transact hist record nil)]
      (assoc hist :undo (conj (:undo hist) (peek (:records hist))) :redo []))))

(defn- replay [src steps] (reduce (fn [s c] (ops/apply-change s c)) src steps))

(defn undo
  "Undo the last edit as a new transaction. {:hist :src :sel :record} or nil."
  [hist src]
  (when-let [r (peek (:undo hist))]
    (if (not= (digest src) (:hash-after r))
      {:hist (assoc hist :undo [] :redo []) :src src :error "The file changed since this edit, so it cannot be undone safely."}
      (let [out (replay src (:inverse r))
            hist (transact hist {:kind :undo :op :undo :label (str "Undo " (:label r)) :by "you" :at (now-ms)
                                 :of (:tx r) :steps (:inverse r) :inverse (:steps r) :forms (:forms r)
                                 :hash-before (digest src) :hash-after (digest out)} nil)]
        {:hist (assoc hist :undo (pop (:undo hist)) :redo (conj (:redo hist) r))
         :src out :sel (:sel-before r) :record r}))))

(defn redo [hist src]
  (when-let [r (peek (:redo hist))]
    (let [out (replay src (:steps r))
          hist (transact hist {:kind :redo :op :redo :label (str "Redo " (:label r)) :by "you" :at (now-ms)
                               :of (:tx r) :steps (:steps r) :inverse (:inverse r) :forms (:forms r)
                               :hash-before (digest src) :hash-after (digest out)} nil)]
      {:hist (assoc hist :redo (pop (:redo hist)) :undo (conj (:undo hist) r))
       :src out :sel (:sel-after r) :record r})))

(defn mark-live
  "The code now in `src` became live (saved or evaluated) at this instant:
   a fact whose valid time starts now and runs until replaced."
  [hist src how forms]
  (let [t (now-ms)]
    (transact hist {:kind :live :op how :label (case how :save "Saved" :eval "Evaluated" "Live") :by "you" :at t
                    :hash-after (digest src) :forms (vec forms) :steps [] :inverse []}
              [t forever])))

(defn live-since
  "When the code with hash `h` most recently became live, or nil."
  [hist h]
  (some (fn [r] (when (and (= :live (:kind r)) (= h (:hash-after r))) (:at r))) (rseq (:records hist))))

(defn timeline
  "Edits and live marks, newest first, for people to read."
  [hist]
  (vec (rseq (:records hist))))

(defn source-as-of
  "The source as it stood just after the `k`th record (1-based), walking back
   from `src` (the source now) through the inverses of what came after."
  [hist src k]
  (reduce (fn [s r] (if (seq (:inverse r)) (replay s (:inverse r)) s))
          src
          (reverse (subvec (:records hist) (min k (count (:records hist)))))))

(defn ago
  "How long ago `ms` was, in words."
  [ms]
  (let [d (quot (- (now-ms) ms) 1000)]
    (cond (< d 5) "just now" (< d 60) (str d "s ago") (< d 3600) (str (quot d 60) "m ago")
          (< d 86400) (str (quot d 3600) "h ago") :else (str (quot d 86400) "d ago"))))
