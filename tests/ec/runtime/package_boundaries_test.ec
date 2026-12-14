(ns package-boundaries-test
  (:require [browser.kernel :as kernel]
            [browser.page] [browser.film]
            [scenario :as story] [scenario.certificate] [scenario.demo]
            [gen.chat :as chat] [gen.code]
            [gen.harness :as harness] [gen.harness.mcp] [gen.harness.repl]
            [dev.repair] [dev.build.jobs]
            [ui.input.text] [workbench.editor] [apis.broker.wire]))

;; Loading the libraries must not start a browser, a provider or a session.
(assert (= "https://example.test"
           (kernel/api-base (kernel/client {:base-url "https://example.test/"}))))
(assert (= [[:act :one [:save]]]
           (:steps (story/scenario "edit" {} [(story/does :one [:save])]))))
(assert (= {"ok" true} (harness/parse-json-from-text "{\"ok\":true}")))
(assert (= {:ok "ready"}
           (chat/content-of "{\"choices\":[{\"message\":{\"content\":\"ready\"}}]}")))
(assert (empty? (harness/pending-fds)))

(require '[compiler.targets.android :as android]
         '[dev.build.jobs.process :as jobs]
         '[live.edit.document :as document] '[live.edit.model :as model]
         'ecvm.hypervisor.kvm 'ecvm.device.virtio 'ecvm.control.client
         'ecvm.guest.profile 'auth.policy.authorizer 'datom.store.fjall
         'apis.provider.http 'workbench.editor.analysis 'workbench.editor.screen)
(assert (= "aarch64-linux-android" (:triple (android/target "arm64-v8a"))))
(assert (= "x86_64-linux-android" (:triple (android/target "x86_64"))))
(assert (try (android/target "unknown") false (catch _ true)))
(assert (= :spawn-failed
           (:status (jobs/run-with-tools (fn [_] nil) (fn [] "") "/bin/true" [] {}))))
(let [p {:block "a" :offset 1}
      mapping [{:kind "delete" :ids ["a"]}]]
  (assert (= p (model/map-point p mapping)))
  (assert (= (assoc p :deleted true) (document/map-point p mapping))))
