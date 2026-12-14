(ns ^:native ec.system.realm.reload
  (:require [ec.system.realm.image :as build]))

(defn- scan [source]
  (let [info (ec.anf/inspect source)]
    (mapv (fn [f] (assoc f :source (ec.str/byte-slice source (:start f) (+ (:start f) (:len f)))))
          (:forms info))))

(defn- function? [f] (contains? #{"defn" "defn-"} (:head f)))

(defn- immutable-def? [f]
  (when (= "def" (:head f))
    (let [v (last (read-string (:source f)))]
      ;; Literal configuration may be replaced. Calls, references and mutable
      ;; state have an initializer lifecycle and require explicit migration.
      (or (nil? v) (boolean? v) (number? v) (keyword? v) (string? v)))))

(defn- editable? [form] (or (function? form) (immutable-def? form)))

(defn- binding [ns path f]
  (let [short (:name f)
        root (ec.ns/fetch ns short)
        before (ec.env/var-meta ns short)
        source (:source f)]
    (when (not= source (:source before))
      (let [[tag sym & args] (read-string source)
            doc (when (string? (first args)) (first args))
            tail (if doc (rest args) args)
            attr (when (map? (first tail)) (first tail))
            body (if attr (rest tail) tail)
            arglists (when (function? f)
                       (if (vector? (first body)) [(first body)] (mapv first body)))
            expr (if (function? f) (list* 'fn sym body) (last args))
            info (ec.anf/inspect source)
            _ (when (seq (:witnesses (:deep info))) (throw (str "verification refused " ns "/" short)))
            result (ec.eval/eval-captured ns (pr-str expr))]
        (when-not (:ok result) (throw (str "cannot prepare " ns "/" short " " (:error result))))
        {:ns ns :name short :value (:value result) :basis before :root root
         :meta (merge attr {:ns ns :name sym :doc doc :file path :line (:line f) :repl? false
                            :source source :arglists arglists :private? (= tag 'defn-)})}))))

(defn- prepare-file [path]
  (let [prior (ec.env/loaded-source path)
        source (ec.sys/source-text path)]
    (when-not prior (throw (str "load the module before reloading " path)))
    (let [old (scan prior) next (scan source)
          stable (fn [forms] (mapv :source (remove editable? forms)))
          ns-form (first (filter #(= "ns" (:head %)) next))
          ns (when ns-form (str (second (read-string (:source ns-form)))))
          originals (into {} (mapv (fn [f] [(:name f) (:source f)]) (filter editable? old)))
          names (set (mapv :name (filter editable? next)))]
      (when-not (and ns (= (stable old) (stable next))
                     (every? #(contains? names (:name %)) (filter editable? old)))
        (throw (str "declaration or state migration required in " path)))
      {:path path :basis prior :source source
       :bindings (vec (keep (fn [f]
                              (let [original (get originals (:name f))
                                    live (:source (ec.env/var-meta ns (:name f)))]
                                (when (not= original (:source f))
                                  (when-not (or (= live original) (= live (:source f)))
                                    (throw (str "live definition has diverged " ns "/" (:name f))))
                                  (binding ns path f))))
                            (filter editable? next)))})))

(defn reload-files!
  "Prepare changed functions and literal vars in loaded namespaces, then publish
   the entire set under one evaluator lock. Existing state holds its identity."
  [paths]
  (let [files (mapv prepare-file (vec (distinct paths)))
        entries (vec (mapcat :bindings files))
        revision (build/hash-source (pr-str (mapv (fn [f] [(:path f) (build/hash-source (:source f))]) files)))]
    (ec.env/publish-definitions! (mapv #(assoc-in % [:meta :revision] revision) entries)
                                 (mapv #(dissoc % :bindings) files))
    {:ok true :revision revision :reloaded (mapv :path files) :definitions (count entries)}))
