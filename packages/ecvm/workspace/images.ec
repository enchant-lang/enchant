(ns images (:require [clojure.string :as str] [ecvm.guest.profile :as p]))

(def release (ec.sys/env "ECVM_RELEASE"))
(def pin (p/registry))
(def base (str/trim (ec.io.files/read "base")))
(def environment {"PATH" "/pkg/profile/bin:/store/profile/bin:/bin" "HOME" "/tmp"
                  "XDG_RUNTIME_DIR" "/run" "WAYLAND_DISPLAY" "wayland-1"
                  "ECWM_WIDTH" "1000" "ECWM_HEIGHT" "600" "ECWM_VNC_PORT" "0"})

(defn unit [cmd] {:cwd "/work" :env environment :argv ["/bin/sh" "-c" cmd]})

(defn service [[name spec]]
  (let [port (get spec "port" 0)]
    (when-not (and (re-matches #"[a-z][a-z0-9_-]{0,39}" name)
                   (not (#{"early" "relay" "console" "ecwm" "note" "labwc" "wayvnc"} name))
                   (string? (get spec "command")) (integer? port) (<= 0 port 65535)
                   (every? #{"command" "port" "path"} (keys spec))
                   (re-matches #"/[^\s]*" (get spec "path" "/")))
      (throw (str "Invalid service " name)))
    [name (unit (get spec "command"))]))

(defn worktree [services]
  (let [base-units (read-string (ec.io.files/read (str base "/guest/base.edn")))
        units (into (:services base-units) (map service services))
        desktop {"ecwm" (unit "exec ec exec-image /store/guest/ecwm.img '(ecwm/main)'")
                 "note" (unit "until [ -S /run/wayland-1 ]; do sleep .05; done; exec ec exec-image /store/guest/note.img '(note/main)'")}
        labwc {"labwc" (unit "exec sh .ecvm/wayland.sh compositor")
               "wayvnc" (unit "exec sh .ecvm/wayland.sh stream")}
        path (str (ec.sys/cwd) "/tree")]
    (ec.io.files/mkdir-p "project/.ecvm")
    (p/command "cp" ["wayland.sh" "changes.sh" "project/.ecvm/"])
    (doseq [[name extra] [["services" {}] ["desktop" desktop] ["labwc" labwc]]]
      (ec.io.files/write (str "project/.ecvm/" name ".edn") (pr-str {:services (merge units extra)})))
    (p/build release path ["image-dir" ":src" (str (ec.sys/cwd) "/project")])
    path))

(defn viewer []
  (let [path (str (ec.sys/env "HOME") "/.cache/ecvm/disks/viewer-" (p/digest [pin "novnc" "esbuild"]) ".js")]
    (when-not (ec.io.files/exists? path)
      (p/command "flock" [(str path ".lock") "bash" "viewer" path pin]))
    (ec.io.files/read path)))
