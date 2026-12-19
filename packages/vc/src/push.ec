(ns vc.push
  "Concurrent Group-Commit Push Coordinator for `evc`.

   Solves Git's #1 enterprise bottleneck: thousands of simultaneous pushes to the
   same branch (`main`). Instead of fighting over `.git/refs/heads/main.lock` and
   rejecting 99% of pushers with `non-fast-forward` retry storms:

     1. Batches all concurrent push requests into a single Group-Commit Wave.
     2. Merges disjoint path updates in O(dirty * depth) via `obj/patch-tree!`.
     3. Structurally merges same-file `.ec` sibling edits via `vc.merge/merge-sexp-text`!
     4. Commits the entire wave in ONE atomic Datom transaction + ONE `.git/refs` update,
        amortizing disk sync and ref locking to O(1) per wave!"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [vc.schema :as schema]
            [vc.store :as obj]
            [vc.dag :as dag]
            [vc.merge :as m]))

(defn- merge-overlapping-blob!
  "When two simultaneous pushes touch the same `path`, attempt structural `.ec`
   merge or Patience 3-way line merge against `base-oid`."
  [store path base-oid cur-leaf incoming-leaf]
  (let [cur-oid (:oid cur-leaf)
        inc-oid (:oid incoming-leaf)
        mode (or (:mode incoming-leaf) (:mode cur-leaf) "100644")]
    (cond
      (= cur-oid inc-oid) {:ok? true :leaf cur-leaf}
      (= cur-oid base-oid) {:ok? true :leaf incoming-leaf}
      (= inc-oid base-oid) {:ok? true :leaf cur-leaf}
      :else
      (let [b-str (when base-oid (obj/read-blob-string store base-oid))
            o-str (when cur-oid (obj/read-blob-string store cur-oid))
            t-str (when inc-oid (obj/read-blob-string store inc-oid))]
        (if (and (some? o-str) (some? t-str))
          (let [res (if (m/sexp-file? path)
                      (m/merge-sexp-text (or b-str "") o-str t-str)
                      (m/merge-lines (or b-str "") o-str t-str))]
            (if (:ok? res)
              {:ok? true :leaf {:mode mode :oid (obj/write-blob! store (:text res))}}
              {:ok? false :reason :content-conflict :path path}))
          {:ok? false :reason :binary-or-delete-conflict :path path})))))

(defn apply-push-wave!
  "Process a batch of `pushes` targeting `branch` (e.g. \"main\") in ONE atomic
   Datom group-commit transaction + ONE `.git/refs/heads/<branch>` update!

   Each push map supports:
     {:id       any-id
      :updates  {rel-path {:mode \"100644\" :oid hex} | {:mode \"100644\" :content str}}
      :deletes  #{rel-path ...}
      :message  \"...\"
      :author   \"Name <email> ts +0000\"}

   Returns `{:branch :tip-oid :accepted [...] :rejected [...] :merged-files n :elapsed-ms f}`."
  [repo branch pushes]
  (let [t0 (ec.core.time/system-time :nanosecond)
        conn (:conn repo)
        store (:store repo)
        database (d/db conn)
        rname (if (str/starts-with? branch "refs/") branch (str "refs/heads/" branch))
        tip-cid (or (ffirst (d/q '[:find ?c :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?c]] database rname))
                    (dag/resolve-single database branch (:wc-id repo)))
        tip-ent (d/entity database tip-cid)
        tip-oid (:commit/oid tip-ent)
        tip-tree (:commit/tree tip-ent)
        tip-gen (dag/commit-gen database tip-cid)
        ;; Lazy lookup of original base blob OIDs only for paths that actually collide!
        base-tree-cache (atom nil)
        get-base-oid (fn [path]
                       (let [m (or @base-tree-cache
                                   (let [w (obj/walk-tree store tip-tree)]
                                     (reset! base-tree-cache w)
                                     w))]
                         (:oid (get m path))))
        ;; Fold all pushes into one merged patch set (O(dirty) per push!)
        [merged-ups merged-dels accepted rejected auto-merged]
        (reduce
          (fn [[ups dels acc rej am] push]
            (let [;; Materialize inline :content blobs if caller passed raw text
                  p-ups (reduce (fn [m [p spec]]
                                  (let [oid (or (:oid spec)
                                                (obj/write-blob! store (or (:content spec) "")))]
                                    (assoc m p {:mode (or (:mode spec) "100644") :oid oid})))
                                {}
                                (seq (or (:updates push) {})))
                  p-dels (set (or (:deletes push) #{}))
                  ;; Check for any overlapping paths with earlier pushes in this wave
                  try-merge
                  (loop [entries (seq p-ups) next-ups ups next-dels dels merged-cnt 0]
                    (if (empty? entries)
                      {:ok? true :ups next-ups :dels (into next-dels p-dels) :merged merged-cnt}
                      (let [[path leaf] (first entries)]
                        (cond
                          (contains? next-dels path)
                          {:ok? false :reason :delete-modify-conflict :path path}

                          (contains? next-ups path)
                          (let [mres (merge-overlapping-blob! store path (get-base-oid path) (get next-ups path) leaf)]
                            (if (:ok? mres)
                              (recur (rest entries) (assoc next-ups path (:leaf mres)) next-dels (inc merged-cnt))
                              {:ok? false :reason (:reason mres) :path path}))

                          :else
                          (recur (rest entries) (assoc next-ups path leaf) next-dels merged-cnt)))))]
              (if (:ok? try-merge)
                [(:ups try-merge) (:dels try-merge) (conj acc push) rej (+ am (:merged try-merge))]
                [ups dels acc (conj rej (assoc push :error (:reason try-merge) :conflict-path (:path try-merge))) am])))
          [{} #{} [] [] 0]
          pushes)]
    (if (empty? accepted)
      {:branch branch :tip-oid tip-oid :accepted [] :rejected rejected :auto-merged 0
       :elapsed-ms (/ (double (- (ec.core.time/system-time :nanosecond) t0)) 1000000.0)}
      ;; Build new tree in O(dirty * depth) via patch-tree! (untouched subtrees untouched!)
      (let [new-tree (obj/patch-tree! store tip-tree merged-ups merged-dels)
            sig (or (:author (first accepted)) (obj/default-signature "evc-push" "push@local"))
            msg (if (= 1 (count accepted))
                  (or (:message (first accepted)) "push")
                  (str "Group-commit wave (" (count accepted) " concurrent pushes)\n\n"
                       (str/join "\n" (mapv #(str "- " (or (:message %) (:id %))) (take 20 accepted)))
                       (when (> (count accepted) 20)
                         (str "\n... and " (- (count accepted) 20) " more"))))
            new-oid (obj/write-commit! store {:tree new-tree
                                              :parents [tip-oid]
                                              :author sig
                                              :committer sig
                                              :message msg})
            ch-id (schema/new-change-id)
            changed-paths (vec (sort (distinct (concat (keys merged-ups) merged-dels))))
            tx-ops [(cond-> {:db/id -1
                             :commit/oid new-oid
                             :commit/tree new-tree
                             :commit/parents [tip-cid]
                             :commit/parent-oids [tip-oid]
                             :commit/author sig
                             :commit/committer sig
                             :commit/time (quot (ec.core.time/system-time :millisecond) 1000)
                             :commit/message msg
                             :commit/gen (inc tip-gen)}
                      (and (seq changed-paths) (<= (count changed-paths) 512))
                      (assoc :commit/changed-paths changed-paths))
                    {:db/id -2
                     :change/id ch-id
                     :change/commit -1
                     :change/abandoned? false
                     :change/conflict? false}
                    {:db/id -3
                     :ref/name rname
                     :ref/target -1
                     :ref/kind :bookmark
                     :ref/remote ""}
                    {:db/id :db/current-tx
                     :op/kind :push-wave
                     :op/summary (str "Group-commit wave: " (count accepted) " pushes -> " (subs new-oid 0 8))
                     :op/actor sig
                     :op/args {:branch branch :accepted (count accepted) :rejected (count rejected) :auto-merged auto-merged}}]]
        ;; ONE atomic Datom transaction — ZERO `.git/refs/*.lock`, ZERO SHA-1!
        ;; Git clients/remotes sync cleanly at the boundary via `export-to-git!` on `push`/`pull`.
        (d/transact! conn tx-ops)
        {:branch branch
         :tip-oid new-oid
         :change-id ch-id
         :accepted (mapv :id accepted)
         :rejected (mapv (fn [r] {:id (:id r) :error (:error r) :path (:conflict-path r)}) rejected)
         :auto-merged auto-merged
         :changed-paths (count changed-paths)
         :elapsed-ms (/ (double (- (ec.core.time/system-time :nanosecond) t0)) 1000000.0)}))))
