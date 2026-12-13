; bl/dev-overlay.bl — a checkout VM runs the tree's library sources (U15).
;
; In a checkout, an edit to a `runtime/support` or `runtime/library` source used to be an
; engine edit: the next command replaced the VM and prepared a whole SDK
; (~440 s for one file, under a tenth of it compiling). Here the warm VM
; compiles the edited unit over the SDK unit of the same name instead, VM-wide,
; so library code calling it — not only the project — runs the edit
; (`BeamLisp.Env/install_dev_sdk_unit!`). The client keys the realm, not the
; VM, on these files (tools/drop/src/dev_reload.rs), so the realm retires as
; it does for a project edit and this pass runs before it reopens.
;
; Which files: `nix/dev-reload.json`. Its `compiler` sources feed the compiler
; key and its `restart` sources serve the request itself; an edit to one stays
; an engine edit (a new VM on the SDK prepared for it). If one differs from the
; running SDK anyway (a reused SDK), this says so instead of looking fresh.
;
; Reverting a file compiles the SDK's own source again: the SDK's code runs,
; from rows bound to the SDK's source digest (the recompiled BEAMs are not
; byte-identical to the image's, so the rows stay). `scripts/prepare-checkout-sdk` builds every edit into a real SDK;
; a released or store SDK has no checkout root and never runs this.
;
; Limits: a `def` captured by another namespace keeps its old value until that
; namespace reloads, and a macro edit reaches only code compiled after it (the
; project recompiles when its realm retires). A NEW library file is not an SDK
; unit: it needs an SDK preparation. A unit that defines a server owner (such
; as `data.bounded-cache/owner`) or whose code a live process pins cannot be
; swapped in place: it is held, never half-loaded, and the SDK's code keeps
; running for it, with a note once per digest.

(ns bl.dev-overlay)

(defn- state-key []
  ;; One state per checkout root (a VM serves one; a test may point at another).
  (tuple :bl.dev-overlay/state (System/get_env "BL_CHECKOUT_ROOT")))

(defn- state [] (persistent_term/get (state-key) {:applied {} :failed {} :noted #{}}))

(defn- put-state! [s] (persistent_term/put (state-key) s) s)

(defn- beneath? [parent child]
  (or (= parent child) (String/starts_with? child (str parent "/"))))

(defn policy
  "`nix/dev-reload.json` of the checkout `root`, or nil."
  [root]
  (let [path (Path/join root "nix/dev-reload.json")]
    (when (File/regular? path)
      (let [p (Jason/decode! (File/read! path))]
        (when (= 1 (get p "version"))
          {:roots (get p "roots") :extensions (get p "extensions")
           :compiler (get p "compiler") :restart (get p "restart")})))))

(defn held
  "Why `relative` is not reloaded in place, or nil when it is."
  [policy relative]
  (cond
    (some (fn [c] (beneath? c relative)) (:compiler policy)) :compiler
    (some (fn [c] (beneath? c relative)) (:restart policy)) :restart
    :else nil))

;; M4: `scan` used to list the library roots with two `Path/wildcard`
;; walks per root and read every checkout file and its SDK twin in full on
;; every new request generation, a project edit included: 46-84 ms for 643
;; files. It now walks the roots once, stats each source once, and reads a
;; file only when its stat stamp is not one it has already compared. The
;; SDK side is an immutable store tree, so a verdict holds while the checkout
;; file's stamp does. A stamp is reused only when it was settled when compared
;; (its mtime and ctime at least `racy-seconds` older than the scan, the rule
;; git's index and the client's digest cache use): a later write moves mtime
;; and ctime past that moment, and ctime cannot be set from user space.
(defn- racy-seconds [] 2)

(defn- stamp
  "[size inode mtime ctime device] of a regular file (followed through links), or
   :directory, or nil."
  [path]
  (let [info (file/read_file_info path (list (tuple :time :posix)))]
    (when (= :ok (ec.core.collections.tuple/element-at-1 1 info))
      (let [r (ec.core.collections.tuple/element-at-1 2 info) type (ec.core.collections.tuple/element-at-1 3 r)]
        (cond
          (= :regular type) [(ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 12 r) (ec.core.collections.tuple/element-at-1 6 r) (ec.core.collections.tuple/element-at-1 7 r)
                             (ec.core.collections.tuple/element-at-1 10 r)]
          (= :directory type) :directory
          :else nil)))))

(defn- walk-sources
  "{rel stamp} for every regular file under `dir` (root-relative `rel`) whose
   name ends with one of `extensions`, skipping dot entries as `Path/wildcard`
   does."
  [root rel extensions depth out]
  (let [listed (file/list_dir (Path/join root rel))]
    (if (or (> depth 32) (not= :ok (ec.core.collections.tuple/element-at-1 1 listed)))
      out
      (reduce
        (fn [out entry]
          (let [name (unicode/characters_to_binary entry)
                child (str rel "/" name)]
            (if (String/starts_with? name ".")
              out
              (let [s (stamp (Path/join root child))]
                (cond
                  (= :directory s) (walk-sources root child extensions (inc depth) out)
                  (and s (some (fn [ext] (String/ends_with? name ext)) extensions)) (assoc out child s)
                  :else out)))))
        out (ec.core.collections.tuple/element-at-1 2 listed)))))

(defn- same-bytes? [a b]
  (let [sa (File/stat a) sb (File/stat b)]
    (and (= :ok (ec.core.collections.tuple/element-at-1 1 sa)) (= :ok (ec.core.collections.tuple/element-at-1 1 sb))
         (= (:size (ec.core.collections.tuple/element-at-1 2 sa)) (:size (ec.core.collections.tuple/element-at-1 2 sb)))
         (= (File/read! a) (File/read! b)))))

(defn- digest [path] (crypto/hash :sha256 (File/read! path)))

(defn- verdict
  "How the checkout file `rel` compares with the SDK: :same, :differs or
   :absent (no SDK file)."
  [root sdk-priv rel]
  (let [mine (Path/join root rel)
        theirs (Path/join sdk-priv (subs rel (count "priv/")))]
    (cond
      (not (File/regular? theirs)) :absent
      (same-bytes? mine theirs) :same
      :else :differs)))

(defn scan-with
  "`scan`, reusing `seen` ({:sdk sdk-priv :rows {rel [stamp verdict]}}, from
   an earlier call) for files whose settled stamp has not moved. Returns
   [found seen']."
  [root sdk-priv policy seen]
  (let [now (ec.core.time/system-time :second)
        prior (if (= sdk-priv (:sdk seen)) (:rows seen) {})
        files (reduce (fn [out dir] (walk-sources root dir (:extensions policy) 0 out))
                      {} (:roots policy))
        judged (reduce
                 (fn [acc [rel s]]
                   (let [known (get prior rel)
                         v (if (and known (= s (first known))) (second known) (verdict root sdk-priv rel))
                         settled (< (+ (max (nth s 2) (nth s 3)) (racy-seconds)) now)]
                     (-> acc
                         (assoc-in [:verdicts rel] v)
                         (update :rows (fn [rows] (if settled (assoc rows rel [s v]) rows))))))
                 {:verdicts {} :rows {}} files)
        found (reduce
                (fn [out rel]
                  (let [v (get-in judged [:verdicts rel])]
                    (cond
                      (= :absent v) (if (held policy rel) out (update out :new conj rel))
                      (= :same v) out
                      (held policy rel) (assoc-in out [:held rel] (held policy rel))
                      :else (update out :changed conj rel))))
                {:changed [] :held {} :new []}
                (sort (keys files)))]
    [found {:sdk sdk-priv :rows (:rows judged)}]))

(defn scan
  "Compare the checkout's library sources with the running SDK's. Returns
   {:changed [rel] :held {rel reason} :new [rel]}: `changed` differ from an SDK
   file and reload; `held` differ but are not reloadable; `new` have no SDK file."
  [root sdk-priv policy]
  (first (scan-with root sdk-priv policy nil)))

(defn- note-once! [key message]
  (let [s (state)]
    (when-not (contains? (:noted s) key)
      (put-state! (update s :noted conj key))
      (IO/puts :stderr message))))

(defn- install! [root rel]
  ;; The compile reads a private copy at the same root-relative place, so a
  ;; sibling the tree has NOT changed is never picked up from the checkout.
  (let [dev-priv (Path/join root ".bl/dev-overlay/priv")
        copy (Path/join dev-priv (subs rel (count "priv/")))
        source (Path/join root rel)]
    (File/mkdir_p! (Path/dirname copy))
    (File/cp! source copy)
    (BeamLisp.Env/install_dev_sdk_unit!
      (BeamLisp.Loader/declared_ns (BeamLisp.Loader/read_source copy)) copy dev-priv)))

(defn- apply-all!
  "Install each file; a unit that needs another unit's new code is retried
   after the rest. Returns {:failed {rel error} :held {rel module}}: `held` are
   units running code that cannot be replaced in place (nothing was loaded)."
  [root rels]
  (loop [pending rels pass 0 held {}]
    (let [round (reduce (fn [out rel]
                          (try (let [r (install! root rel)]
                                 (if (:held r) (assoc-in out [:held rel] (:held r)) out))
                               (catch e (assoc-in out [:failed rel] e))))
                        {:failed {} :held held} pending)
          failed (:failed round)]
      (if (or (empty? failed) (= pass 1) (= (count failed) (count pending)))
        round
        (recur (vec (keys failed)) (inc pass) (:held round))))))

(defn- blocking-error [failed]
  (ex-info (str "library sources did not compile in the warm VM:\n"
                (apply str (map (fn [[rel f]] (str "  " rel ": " (:message f) "\n")) (sort failed))))
           {:kind :dev-overlay-failed :files (vec (sort (keys failed)))}))

(defn sync!
  "Bring the VM's SDK units in line with the checkout's library sources, once
   per request generation. A file that failed to compile is not compiled again
   until its bytes change; while it stays broken every command fails with its
   error, re-raised from state (one persistent_term read). A unit whose server
   is running is held: a note once per digest, the SDK's code keeps running."
  [generation]
  (let [s (state)]
    (if (= generation (:generation s))
      ;; The common case: one persistent_term read.
      (when (seq (:failed s)) (throw (blocking-error (:failed s))))
      (when-let [root (and generation
                           (ec.core.functions/exported? :Elixir.BeamLisp.Env :dev_sdk_overlay_root 0)
                           (BeamLisp.Env/dev_sdk_overlay_root))]
        (ec.core.functions/apply :global :trans
          (list (tuple :bl_dev_overlay (ec.system.process/self))
            (fn []
              (let [s (state)]
                (if (= generation (:generation s))
                  (when (seq (:failed s)) (throw (blocking-error (:failed s))))
                  (let [p (policy root)
                        sdk-priv (BeamLisp.AOT/physical_sdk_path (BeamLisp.Tiers/priv_root))
                        [found seen] (scan-with root sdk-priv p (:seen s))
                        digests (into {} (map (fn [rel] [rel (digest (Path/join root rel))]) (:changed found)))
                        applied (:applied s)
                        ;; a failure stands while its bytes do; a new edit retries
                        failed (into {} (filter (fn [[rel f]] (= (:digest f) (get digests rel))) (:failed s)))
                        due (vec (filter (fn [rel] (and (not= (get digests rel) (get applied rel))
                                                        (not (contains? failed rel))))
                                         (:changed found)))
                        reverted (vec (remove (fn [rel] (contains? digests rel)) (keys applied)))
                        work (into due reverted)]
                    (doseq [[rel why] (:held found)]
                      (note-once! [rel (digest (Path/join root rel))]
                        (str "bl: " rel (if (= why :compiler)
                                          " feeds the compiler key (nix/producer-sources.nix)"
                                          " serves the request itself")
                             " and differs from the running SDK; it is NOT reloaded."
                             " Run scripts/prepare-checkout-sdk (or stop BL_SDK_REUSE_CURRENT) for it.")))
                    (doseq [rel (:new found)]
                      (note-once! [rel :new]
                        (str "bl: " rel " is not in the running SDK; a new library file needs scripts/prepare-checkout-sdk.")))
                    (let [result (apply-all! root work)
                          errors (:failed result)
                          held (:held result)
                          applied (reduce (fn [m rel]
                                            (cond
                                              (or (contains? errors rel) (contains? held rel)) m
                                              (contains? digests rel) (assoc m rel (get digests rel))
                                              :else (dissoc m rel)))
                                          applied work)
                          failed (reduce (fn [m [rel e]]
                                           (assoc m rel {:digest (get digests rel) :message (ex-message e)}))
                                         failed errors)]
                      (doseq [[rel module] held]
                        (note-once! [rel (get digests rel) :held]
                          (str "bl: " rel ": " (pr-str module) " is a server owner or code a live process"
                               " runs, and cannot be replaced in the warm VM; commands keep the SDK's code"
                               " for this unit. Run scripts/prepare-checkout-sdk to build the edit in.")))
                      ;; Every outcome advances the generation; only a compile
                      ;; error blocks, and it is re-raised from state.
                      (put-state! (assoc (state) :applied applied :failed failed :generation generation :seen seen))
                      (when (seq failed) (throw (blocking-error failed)))
                      (when (seq work)
                        {:applied (count (filter (fn [rel] (contains? applied rel)) due))
                         :reverted (count reverted) :held (vec (keys held))}))))))))))))

(defn status
  "What this VM runs from the checkout instead of the SDK: rel => digest."
  []
  (:applied (state)))
