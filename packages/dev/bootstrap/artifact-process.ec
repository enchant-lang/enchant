; Shared bounded process adapter, adapted from Foundry deployment-exec.
; Source pin: 1e945f2aedcef4c26ccada8d8208bd76aecec4a7.
; Artifact jobs add an OS service boundary; process groups alone do not contain setsid.
; Bounded argv execution and separate machine stdout. The process-group guard
; cleans up ordinary children; the artifact caller supplies a systemd service
; for descendants that create new sessions. Result fields match Foundry's
; status/exit/out/truncated/pid/error contract.

(ns artifact-process (:require [build-environment :as environment]
                               [dev.build.jobs.process :as jobs]))

(def env-bin "/usr/bin/env")

(defn operator-environment
  "Closed operator configuration shared with the independent coordinator."
  [] (environment/operator-environment))

;; Where system tools live: FHS hosts (/usr/bin, /bin) and NixOS (only
;; /usr/bin/env and /bin/sh are FHS there; everything else is under the
;; system profile). First existing wins; nil when the tool is absent.
(def tool-dirs ["/run/current-system/sw/bin" "/usr/bin" "/bin"])

(defn explicit-tool-dirs
  "Absolute directories named by FOUNDRY_TOOL_PATH, in order (the operator's
   pinned secret-tools package). Empty/unset → []. A malformed entry is refused
   fail-closed rather than silently skipped: a bad entry must not fall through
   to a system tool of the same name.

   This is the ONE list every consumer resolves against — `tool`, `tool-path`
   and the child PATH built by `dev.build.jobs.runtime/step-path` — so a tool that
   resolves is also a tool that runs."
  []
  (let [v (or (ec.core.functions/apply :Elixir.System :get_env (list "BL_ARTIFACT_TOOL_PATH"))
              (ec.core.functions/apply :Elixir.System :get_env (list "FOUNDRY_TOOL_PATH")))]
    (if (or (nil? v) (= "" v))
      []
      (let [parts (String/split v ":")]
        (doseq [p parts]
          (when-not (and (String/starts_with? p "/")
                         (not (some (fn [c] (or (= c 10) (= c 13) (= c 9) (= c 0)))
                                    (ec.data.bytes/to-list (str p)))))
            (throw (ex-info (str "Artifact tool path entry is not an absolute directory path: " (pr-str p))
                            {"kind" "artifact-process"}))))
        parts))))

(defn tool-dirs-all
  "Pinned startup platform, explicit operator tools, then system tools. Project
   command overlays do not select framework executables."
  []
  (let [selected (ec.core.functions/apply :Elixir.System :get_env (list "BL_ARTIFACT_PLATFORM"))
        link (when selected (File/read_link selected))
        platform (if (and link (= :ok (elem link 0))) (elem link 1) selected)
        pinned (when (and (string? platform)
                          (Regex/match? #"^/nix/store/[0-9a-z]{32}-[^/]+$" platform))
                 (list (Path/join platform "bin")))]
    (vec (concat pinned (explicit-tool-dirs) tool-dirs))))

(defn tool
  "Absolute path of system tool `name`, or nil."
  [name]
  (some (fn [d] (let [p (str d "/" name)] (when (File/regular? p) p))) (tool-dirs-all)))

(defn tool-path
  "The PATH a child gets by default: the same dirs `tool` searches."
  []
  (join ":" (tool-dirs-all)))

;; Keep the pinned platform policy even for cancellation and guardian cleanup.
(defn run
  ([exe args] (run exe args {}))
  ([exe args opts] (jobs/run-with-tools tool tool-path exe args opts)))

(defn ok? [result] (jobs/ok? result))
