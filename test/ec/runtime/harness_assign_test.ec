(ns ec.runtime.harness-assign-test
  (:require [ec.dev.tools.agent.harness :as harness]))

;; assign-thread-async! reports through on-done, never throws, and honours an
;; injected provider (an unreachable one here, so the test needs no network).

(let [got (atom nil)
      dead {:base-url "http://127.0.0.1:1/none" :api-key "x" :model "m" :temperature 0 :max-tokens 8}]
  (harness/assign-thread-async!
    {:title "Deploy beta" :topic "beta-svc/deploy" :body "ship it" :projects-hint "alpha, beta-svc"
     :provider dead}
    (fn [res] (reset! got res)))
  (assert (map? @got))
  (assert (some? (:error @got)))
  (assert (empty? (harness/pending-fds))))

;; A model reply wrapped in prose or a code fence still yields the assignment map.
(let [m (harness/parse-json-from-text
          "Sure:\n```json\n{\"project\":\"beta-svc\",\"brief\":\"Ship beta.\",\"draft_prompt\":\"Deploy beta-svc.\"}\n```")]
  (assert (= "beta-svc" (get m "project")))
  (assert (= "Deploy beta-svc." (get m "draft_prompt"))))

(println "harness-assign: ok")
