(ns package-boundaries-test
  (:require [browser.kernel :as kernel]
            [browser.page] [browser.film]
            [scenario :as story] [scenario.certificate] [scenario.demo]
            [gen.chat :as chat] [gen.code]
            [gen.harness :as harness] [gen.harness.mcp] [gen.harness.repl]
            [dev.repair] [dev.build.jobs]
            [ui.input.text] [dev.notebook] [dev.workspace.document] [dev.connections] [gateway.protocol]))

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
         '[ui.edit.document :as document] '[ui.edit.model :as model]
         'ecvm.hypervisor.kvm 'ecvm.device.virtio 'ecvm.control.client
         'ecvm.guest.profile 'auth.policy.authorizer 'datom.store.fjall
         'integrations.providers.http 'dev.source.analysis 'dev.mcp.notebook)
(assert (= "aarch64-linux-android" (:triple (android/target "arm64-v8a"))))
(assert (= "x86_64-linux-android" (:triple (android/target "x86_64"))))
(assert (try (android/target "unknown") false (catch _ true)))
(assert (= :spawn-failed
           (:status (jobs/run-with-tools (fn [_] nil) (fn [] "") "/bin/true" [] {}))))
(let [p {:block "a" :offset 1}
      mapping [{:kind "delete" :ids ["a"]}]]
  (assert (= p (model/map-point p mapping)))
  (assert (= (assoc p :deleted true) (document/map-point p mapping))))

(require '[integrations.provider :as provider] '[integrations.domains.schema :as schema]
         '[integrations.providers.google.drive :as drive]
         '[integrations.providers.google.gmail :as gmail]
         '[integrations.providers.microsoft.graph :as graph]
         '[ec.io.framing.lines :as lines] '[ui])
(defn change-count [state args] (+ state (:delta args)))
(defn record-person [state args person] (assoc state :person person))
(ui/defapp portable {:intents {:count {:apply change-count :params {}}
                               :who {:apply record-person :params {}}}})
(assert (= 5 (ui.internal.split.authority/apply-intent portable :count 3 {:delta 2} "Ada")))
(assert (= {:person "Ada"} (ui.internal.split.authority/apply-intent portable :who {} {} "Ada")))
(assert (= "portable" (get-in portable [:contract :app])))
(assert (= 64 (count (:digest portable))))
(assert (= "one" (lines/read-line! -1 10 "one\ntwo")))
(assert (provider/supports? {:spec drive/spec} schema/files))
(assert (provider/supports? {:spec gmail/spec} schema/messages))
(assert (schema/message? (gmail/tuple "account" {"id" "1"})))
(assert (schema/file? (drive/file-map "account" {"id" "1" "name" "hello"})))
(assert (schema/file? (graph/item-map "drive" {"id" "2" "name" "hello"})))
(let [file {:key [:disk "local" "1"] :name "hello" :folder? false}
      c {:spec (provider/implement {:id :disk} schema/files (fn [_ opts] {:ok [(:item opts)]}))}]
  (assert (= {:ok [file]} (provider/invoke c schema/files {:item file})))
  (assert (= :invalid-result (:error (provider/invoke c schema/files {}))))
  (assert (= :unsupported-operation (:error (provider/invoke c schema/messages {}))))
  (assert (= :unsupported-operation (:error (provider/invoke c (assoc schema/files :key [:files 2 :list]) {})))))

(assert (= :write (drive/drive-role "writer")))
(assert (= :owner (graph/graph-role ["read" "Owner"])))
(assert (nil? (graph/graph-role ["unknown"])))
(let [calls (atom [])
      http (fn [url] (swap! calls conj url)
             {:ok {"value" [{"id" "1" "name" "Hello" "lastModifiedDateTime" "2023-01-01T00:00:00Z"}]
                   "@odata.nextLink" "unused"}})
      c (integrations/open graph/spec {:options {:drive-id "demo" :http-get http}})
      r (provider/invoke c schema/files {:limit 1})]
  (assert (= 1 (count @calls)))
  (assert (= 1672531200000 (get-in r [:ok 0 :modified]))))

;; These requests must work in a package-only install.
(let [source "#+begin_src enchant :id a\n(f (g x))\n#+end_src"
      outline (dev.mcp.notebook/query source {"action" "outline"})
      cell (dev.notebook/cell (dev.notebook/document source) "a")]
  (assert (= "a" (get-in outline [:cells 0 :id])))
  (assert (= "(-> x g f)" (get-in (dev.notebook/replay cell [{:command :struct/thread}])
                                   [:final :source])))
  (assert (= :refuted (:verdict (dev.notebook/replay cell [{:command :run/eval}])))))
