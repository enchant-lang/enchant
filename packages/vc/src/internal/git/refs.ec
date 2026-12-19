(ns vc.internal.git.refs
  "Colocated Git ref reading/writing (HEAD, refs/heads/*, refs/remotes/*, refs/tags/*,
   packed-refs) and remote transport helpers."
  (:require [clojure.string :as str]))

(defn- read-text [path]
  (when (ec.io.files/file? path)
    (try
      (str/trim (ec.data.bytes/to-string (ec.io.files/read path)))
      (catch _ nil))))

(defn- write-text! [path s]
  (let [idx (str/last-index-of path "/")]
    (when idx
      (ec.io.files/mkdir-p (subs path 0 idx))))
  (let [tmp (str path ".tmp." (ec.sys/pid) "." (ec.sys/unique-id))]
    (ec.io.files/write tmp (str s "\n"))
    (ec.io.files/rename tmp path)))

(defn read-packed-refs
  "Return `{ref-name oid}` parsed from `.git/packed-refs`."
  [git-dir]
  (if-let [txt (read-text (str git-dir "/packed-refs"))]
    (reduce
      (fn [acc ln]
        (let [t (str/trim ln)]
          (if (or (empty? t) (str/starts-with? t "#") (str/starts-with? t "^"))
            acc
            (let [sp (str/index-of t " ")]
              (if sp
                (assoc acc (subs t (inc sp)) (subs t 0 sp))
                acc)))))
      {}
      (str/split txt "\n"))
    {}))

(defn- walk-refs-dir [base-dir prefix]
  (let [res (ec.io.files/ls-stat base-dir)]
    (if (and (vector? res) (= :ok (first res)))
      (reduce
        (fn [acc e]
          (let [nm (:name e)
                full (str base-dir "/" nm)
                ref-name (str prefix "/" nm)]
            (cond
              (= :directory (:type e))
                (merge acc (walk-refs-dir full ref-name))
              (= :regular (:type e))
                (if-let [v (read-text full)]
                  (if (= 40 (count v)) (assoc acc ref-name v) acc)
                  acc)
              :else acc)))
        {}
        (second res))
      {})))

(defn read-all-refs
  "Return `{full-ref-name oid}` merging packed-refs with loose `.git/refs/*` (loose wins)."
  [git-dir]
  (merge (read-packed-refs git-dir)
         (walk-refs-dir (str git-dir "/refs") "refs")))

(defn read-head
  "Return `{:symbolic \"refs/heads/main\" :oid hex-or-nil}` or `{:detached true :oid hex}`."
  [git-dir]
  (let [raw (read-text (str git-dir "/HEAD"))]
    (cond
      (nil? raw) nil
      (str/starts-with? raw "ref: ")
        (let [target (subs raw 5)
              refs (read-all-refs git-dir)]
          {:symbolic target :oid (get refs target)})
      (= 40 (count raw))
        {:detached true :oid raw}
      :else nil)))

(defn update-ref!
  "Write a loose Git ref (`refs/heads/main`, etc.) to `oid`."
  [git-dir ref-name oid]
  (write-text! (str git-dir "/" ref-name) oid)
  oid)

(defn delete-ref! [git-dir ref-name]
  (let [p (str git-dir "/" ref-name)]
    (when (ec.io.files/file? p)
      (ec.io.files/rm p)))
  true)

(defn set-head-detached! [git-dir oid]
  (write-text! (str git-dir "/HEAD") oid)
  oid)

(defn set-head-symbolic! [git-dir ref-name]
  (write-text! (str git-dir "/HEAD") (str "ref: " ref-name))
  ref-name)

(def ^:private CLEAN-GIT-ENV-ARGS
  ["-u" "GIT_DIR" "-u" "GIT_WORK_TREE" "-u" "GIT_INDEX_FILE"
   "-u" "GIT_COMMON_DIR" "-u" "GIT_OBJECT_DIRECTORY" "-u" "GIT_ALTERNATE_OBJECT_DIRECTORIES"
   "git"])

(defn- run-git-clean [args]
  (ec.sys/cmd "env" (into CLEAN-GIT-ENV-ARGS args) {}))

(defn git-config-identity
  "Read user.name and user.email from git config if available, else defaults."
  [repo-root]
  (let [run (fn [key]
              (try
                (let [[out code] (run-git-clean ["-C" repo-root "config" "--get" key])]
                  (when (zero? code)
                    (let [s (str/trim (str out))]
                      (when-not (empty? s) s))))
                (catch _ nil)))
        nm (or (run "user.name") (ec.sys/env "GIT_AUTHOR_NAME") (ec.sys/env "USER") "evc")
        em (or (run "user.email") (ec.sys/env "GIT_AUTHOR_EMAIL") (str nm "@local"))]
    {:name nm :email em}))

(defn git-transport!
  "Run a Git network transport command (`fetch` or `push`) against `repo-root` so
   existing SSH keys, HTTPS tokens, and credential helpers work out of the box."
  [repo-root subcmd args]
  (let [cmd-args (into ["-C" repo-root subcmd] args)
        [out code] (run-git-clean cmd-args)]
    {:ok (zero? code)
     :exit code
     :stdout (or out "")
     :stderr (if (zero? code) "" (or out ""))}))
