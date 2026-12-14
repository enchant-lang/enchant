(ns package-boundaries-test
  (:require [browser.kernel :as kernel]
            [browser.page] [browser.film]
            [scenario :as story] [scenario.certificate] [scenario.demo]
            [gen.chat :as chat] [gen.code]
            [gen.harness :as harness] [gen.harness.mcp] [gen.harness.repl]
            [dev.repair] [dev.build.jobs]
            [ui.input.text] [workbench.editor] [apis.wire]))

;; Loading the libraries must not start a browser, a provider or a session.
(assert (= "https://example.test"
           (kernel/api-base (kernel/client {:base-url "https://example.test/"}))))
(assert (= [[:act :one [:save]]]
           (:steps (story/scenario "edit" {} [(story/does :one [:save])]))))
(assert (= {"ok" true} (harness/parse-json-from-text "{\"ok\":true}")))
(assert (= {:ok "ready"}
           (chat/content-of "{\"choices\":[{\"message\":{\"content\":\"ready\"}}]}")))
(assert (empty? (harness/pending-fds)))
