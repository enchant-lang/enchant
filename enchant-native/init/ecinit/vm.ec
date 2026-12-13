;; ecinit/vm.ec — `ecctl vm`: ecinit's view of the ecvm control plane.
;;
;;   ecctl vm ls
;;   ecctl vm run [--template T] [--allow HOST]... -- CMD...   (prints output, exits with its code)
;;   ecctl vm fork ID [N] | kill ID | keep ID
;;   ecctl vm templates
;;   ecctl vm build-template NAME [--warm CMD] STORE-PATH...
;;   ecctl vm journal [SINCE] [--follow]
;;
;; ecvmd's journal uses ecinit's fact schema {:tx :ts :e :a :v}, so VM
;; lifecycles read like service lifecycles. The address and key come from
;; ECVM_URL / ECVM_KEY_FILE, or ~/.config/ecvm/{url,key}.
(ns ecinit.vm
  (:require [clojure.string :as str]))

(defn- home [] (or (ec.sys/env "HOME") ""))
(defn- conf [env file]
  (or (ec.sys/env env)
      (let [p (str (home) "/.config/ecvm/" file)]
        (when (ec.io.fs/exists? p) (str/trim (ec.io.fs/read p))))))

(defn url [] (or (conf "ECVM_URL" "url") "http://100.66.112.86:8790"))
(defn the-key []
  (or (when-let [f (ec.sys/env "ECVM_KEY_FILE")] (when (ec.io.fs/exists? f) (str/trim (ec.io.fs/read f))))
      (conf "ECVM_KEY" "key")))

(defn call [method path & [body]]
  (let [r (ec.http/request {:method method :url (str (url) path) :timeout-ms 30000
                            :headers {"x-ecvm-key" (or (the-key) "") "content-type" "application/json"}
                            :body (if body (ec.data.codec.json/encode body) "")})]
    (when-not (= 200 (:status r))
      (println (str "ecctl vm: " (:status r) " " (:body r)))
      (ec.sys/exit 1))
    (ec.data.codec.json/decode (:body r))))

(defn- ms [phases label]
  (some (fn [[l t]] (when (= l label) t)) phases))

(defn cmd-ls []
  (let [v (call "GET" "/api/fleet")]
    (println (format "template %s · warm pool %s · %d VMs" (get v "template-name") (get v "pool") (count (get v "vms"))))
    (doseq [vm (get v "vms")]
      (let [p (get vm "phases")]
        (println (format "%-8s %-9s %-7s %8s %8s  %s"
                         (get vm "id") (get vm "state") (or (get vm "status") "")
                         (if-let [r (ms p "restored")] (format "%.1fms" r) "-")
                         (if-let [r (ms p "result")] (format "%.1fms" r) "-")
                         (let [c (or (get vm "cmd") "")] (subs c 0 (min 60 (count c))))))))))

(defn- split-flags [args]
  (loop [args args opts {:allow []}]
    (cond
      (empty? args) [opts []]
      (= (first args) "--") [opts (vec (rest args))]
      (= (first args) "--template") (recur (drop 2 args) (assoc opts :template (second args)))
      (= (first args) "--allow") (recur (drop 2 args) (update opts :allow conj (second args)))
      (= (first args) "--warm") (recur (drop 2 args) (assoc opts :warm (second args)))
      (= (first args) "--follow") (recur (rest args) (assoc opts :follow true))
      :else [opts (vec args)])))

(defn cmd-run [args]
  (let [[opts cmd] (split-flags args)]
    (when (empty? cmd) (println "usage: ecctl vm run [--template T] [--allow HOST] -- CMD...") (ec.sys/exit 2))
    (let [job (cond-> {"cmd" (str/join " " cmd)}
                (:template opts) (assoc "template" (:template opts))
                (seq (:allow opts)) (assoc "allow" (:allow opts)))
          jid (get (call "POST" "/api/jobs" job) "id")]
      (loop [i 0]
        (let [j (call "GET" (str "/api/jobs/" jid))]
          (cond
            (= "done" (get j "state")) (do (print (or (get j "output") ""))
                                           (ec.sys/exit (or (get j "exit") 1)))
            (= "failed" (get j "state")) (do (println "ecctl vm: job failed:" (get j "error")) (ec.sys/exit 1))
            (> i 12000) (do (println "ecctl vm: timed out") (ec.sys/exit 124))
            :else (do (ec.os/poll [] 25) (recur (inc i)))))))))

(defn- print-fact [f]
  (println (format "%6d %-14s %-18s %s" (get f "tx") (get f "e") (get f "a")
                   (let [s (pr-str (get f "v"))] (subs s 0 (min 100 (count s)))))))

(defn cmd-journal [args]
  (let [[opts more] (split-flags args)
        since (if (first more) (read-string (first more)) 0)]
    (loop [since since]
      (let [facts (call "GET" (str "/api/journal?since=" since))]
        (doseq [f facts] (print-fact f))
        (when (:follow opts)
          (ec.os/poll [] 500)
          (recur (if (seq facts) (get (last facts) "tx") since)))))))

(defn cmd-vm [args]
  (let [[sub & more] args]
    (case sub
      "ls" (cmd-ls)
      "run" (cmd-run more)
      "fork" (do (call "POST" "/api/fork" {"id" (first more) "n" (if (second more) (read-string (second more)) 1)})
                 (println "forking" (first more)))
      "kill" (do (call "POST" "/api/kill" {"id" (first more)}) (println "killed" (first more)))
      "keep" (do (call "POST" "/api/keep" {"id" (first more)}) (println (first more) "becomes the template"))
      "templates" (doseq [t (get (call "GET" "/api/fleet") "templates")]
                    (println (format "%-12s %d paths  %s" (get t "name") (count (get t "paths")) (get t "snap"))))
      "build-template" (let [[opts paths] (split-flags (rest more))]
                         (call "POST" "/api/template-build" (cond-> {"name" (first more) "paths" paths}
                                                              (:warm opts) (assoc "warm" (:warm opts))))
                         (println "building template" (first more) "— follow with: ecctl vm journal --follow"))
      "journal" (cmd-journal more)
      (do (println "usage: ecctl vm <ls|run|fork|kill|keep|templates|build-template|journal>")
          (ec.sys/exit 2)))))
