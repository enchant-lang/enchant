; One ordinary BL declaration prepares its public JS graph and Live assets.
(ns ui.edit.app
  (:require [bl.js :as js] [bl.json :as json] [web]
            [source-graph :as graph]
            [ui.edit.internal.annotations :as annotations] [ui.edit.extensions :as extensions]
            [ui.edit.internal.projection :as projection]))
(def library (Path/dirname (BeamLisp.Loader/source_path "ui.edit.app")))
(defn- sha [body] (Base/encode16 (crypto/hash :sha256 body) (list (tuple :case :lower))))
(defn- files [directory]
  (vec (mapcat (fn [name]
           (let [path (str directory "/" name)] (if (File/dir? path) (files path) [path])))
         (sort (File/ls! directory)))))
(defn- package-descriptor [reference]
  (let [[namespace name] (split (str reference) "/")]
    (when-not (and namespace name) (throw (ex-info "An editor package needs a namespace/var reference." {})))
    (BeamLisp.Loader/ensure_loaded namespace)
    {:value (BeamLisp.Env/fetch_exact! namespace name) :expression (symbol (str namespace "/" name))
     :requires [namespace] :sources [namespace]}))
(defn source-inputs
 "Fingerprint declared transitive namespaces without evaluating their bodies.
  Include current origin paths: managed Source snapshots bind the whole finite
  dependency bundle, even when the package's own source bytes stay the same."
 [namespaces]
 (loop [pending (vec namespaces) seen #{} inputs []]
  (if (empty? pending) (vec (sort-by first inputs))
   (let [namespace (first pending) remaining (vec (rest pending))]
    (if (contains? seen namespace) (recur remaining seen inputs)
     (let [path (BeamLisp.Loader/source_path namespace)]
      (if (and path (File/regular? path))
       (let [source (File/read! path) dependencies (second (graph/header source))]
        (recur (into remaining dependencies) (conj seen namespace) (conj inputs [namespace path (sha source)])))
       (recur remaining (conj seen namespace) inputs))))))))
(defn- existing-prebuilt [base-dir kind pkg-names annots]
  (when (and (File/dir? base-dir) (starts-with? (str (BeamLisp.AOTCache/compiler_key)) "enchant-native"))
    (first
      (keep (fn [dir]
              (let [d (Path/expand (str base-dir "/" dir))
                    mpath (str d "/manifest.json")
                    boot (str d "/boot.mjs")]
                (when (and (File/regular? mpath) (File/regular? boot))
                  (let [m (try (json/decode (File/read! mpath) {:keys :keyword}) (catch _ nil))]
                    (when (and (= (:schema m) "enchant.editor.bundle/1")
                               (= (:kind m) kind)
                               (= (:packages m) pkg-names)
                               (= (vec (or (:annotations m) [])) annots))
                      {:out d :short dir :manifest m})))))
            (sort (File/ls! base-dir))))))

(defn prepare!
  "Prepare a reusable editor from package vars and annotated namespaces.
   No application writes a JS entrypoint, driver registration or JS root list."
  [options]
  (let [descriptors (concat (map package-descriptor (get options :packages ["ui.edit.standard/package"]))
                           (map #(annotations/descriptor (str %)) (:annotations options)))
        packages (mapv :value descriptors)
        namespaces (vec (sort (distinct (mapcat :requires descriptors))))
        sources (vec (sort (distinct (concat (mapcat :sources descriptors) ["ui.edit.internal.editor"]))))
        assets (str library "/assets")
        inputs (source-inputs sources)
        pkg-names (mapv (fn [p] (:name (:value p))) descriptors)
        annots (vec (mapcat :annotations descriptors))
        kind (str "enchanted-document/" (get options :name "document"))
        base-dir (get options :out ".bl/editors")
        prebuilt (existing-prebuilt base-dir kind pkg-names annots)]
    (if prebuilt
      {:registry (extensions/build packages) :manifest (:manifest prebuilt)
       :out (:out prebuilt) :prefix (str "/_edit/" (:short prebuilt)) :kind kind}
      (let [fingerprint (sha (pr-str [(BeamLisp.AOTCache/compiler_key) (web/runtime-dir)
              inputs
              (mapv (fn [file] [(Path/basename file) (sha (File/read! file))]) (filterv #(ends-with? % ".bl") (files library)))
              (mapv (fn [file] [(subs file (inc (count assets))) (sha (File/read! file))]) (files assets))]))
            short (subs fingerprint 0 16) namespace (str "enchanted.generated.e" short)
            out (Path/expand (str base-dir "/" short))
            source-root (str out "/source") entry (str source-root "/enchanted/generated/e" short ".bl")
            marker (str out "/manifest.json")
            manifest {:schema "enchant.editor.bundle/1" :fingerprint fingerprint :entry namespace :kind kind
                      :packages pkg-names
                      :annotations annots
                      :generated true :source-inputs inputs :compiler (BeamLisp.AOTCache/compiler_key)}]
        (when-not (and (File/regular? marker) (= fingerprint (get (json/decode (File/read! marker) {:keys :keyword}) :fingerprint)))
      (File/mkdir_p! (Path/dirname entry))
      (File/write! entry
        (str "(ns ^:js " namespace " (:require [ui.edit.internal.editor :as editor] "
             (join " " (map #(str "[" % "]") namespaces)) "))\n"
             "(defn install [host] (editor/install-with host " (pr-str (mapv :expression descriptors)) " " (pr-str kind) "))\n"
             "(defn api [] (editor/api-with " (pr-str (mapv :expression descriptors)) "))\n"))
      (js/build! namespace {:out (str out "/out")
        :paths (to-list (reverse (into [source-root] (BeamLisp.Loader/search_dirs))))
        :entry-vars {namespace #{"install" "api"}}})
      (when-not (= inputs (source-inputs sources))
       (throw (ex-info "Editor sources changed while preparing. Prepare again from the current dependency snapshot." {:kind :ui.edit/source-changed})))
      (File/cp_r! assets (str out "/assets"))
      (File/write! (str out "/boot.mjs")
        (str "import {mount,mountSourceInput,mountFormRecovery} from './assets/runtime/host.js';\nimport './out/ns/" namespace ".mjs';\n"
             "import {mountDraftInventory} from './assets/draft-inventory-view.mjs';\n"
             "import {requireNamespace} from './out/interop.mjs';\n"
             "const dispose=requireNamespace('" namespace "').install({mount,mountSourceInput,mountFormRecovery});\n"
             "const disposeInventory=Live.registerRegion('" kind "/draft-inventory',mountDraftInventory);\n"
             "window.Enchant=window.Enchant||{bundles:new Map()};window.Enchant.bundles.set('" kind "',{dispose:()=>{disposeInventory();dispose();}});\n"
             "if(!Live.root)Live.connect({url:(location.protocol==='https:'?'wss://':'ws://')+location.host+'/ws'+location.pathname+location.search,root:document.getElementById('live-root')});\n"))
      (File/write! marker (json/encode manifest)))
        {:registry (extensions/build packages) :manifest manifest :out out :prefix (str "/_edit/" short) :kind kind}))))
(defn editor [bundle snapshot event options]
  (let [tree (projection/editor (:registry bundle) snapshot event (:stamp options) (:refusal options))]
    (-> tree
      (assoc-in [1 :live/region :kind] (:kind bundle))
      (assoc-in [1 :live/region :model :resource] (:resource options))
      (assoc-in [1 :live/region :model :readonly] (boolean (:readonly options)))
      (assoc-in [1 :live/region :model :appearance] (:appearance options))
      (assoc-in [1 :live/region :model :document-actions] (:document-actions options))
      (assoc-in [1 :live/region :model :code-service] (:code-service options)))))
(defn reader
 "Render rich immutable content with the installed package registry. No region
  or authoring authority is created; the caller owns current access checks."
 [bundle document options]
 (projection/reader (:registry bundle) document options))
(defn source-input
  "Exact source input with tab-scoped recovery. Include actor and document in
   :resource. :event receives :value and its original :basis; the caller owns
   the guarded save command. :confirmed is the actual authoritative text."
  [bundle model]
  [:div {:class "ed-source-input" :data-source-input true
         :live/region {:kind (str (:kind bundle) "/source") :id (:resource model) :model model}}
   [:textarea {:aria-label (:label model "Source") :readonly (:readonly model) :rows 22} (:value model)]
   [:p {:role "status"} "Opening source…"]])
(defn recovered-form
  "Recover attempted native fields without taking their Live rendering away.
   Fields describe :key, DOM :id, changes :path and :label. The model carries
   flat :values (attempts), :confirmed, :basis/:confirmed-basis and a Live event
   receiving :changes/:basis, or :locals {:changes path :basis path} to restore
   through native leaf assignments. Scope :resource by actor/object. Optional
   :accepted {:values ... :basis ...} acknowledges canonical normalization."
  [bundle model tree]
  (conj (assoc-in tree [1 :data-recovered-form] true)
   [:div {:class "ed-form-recovery ed-source-footer"
          :live/region {:kind (str (:kind bundle) "/form-recovery") :id (:resource model) :model model}}]))
(defn draft-inventory
 "Give a client-rendered recovery inventory its own Live region. Only local
  browser storage holds the entries and their source; the model names the
  current resource family and an optional read-only location resolver."
 [bundle model tree]
 (assoc-in tree [1 :live/region]
  {:kind (str (:kind bundle) "/draft-inventory") :id (:scope model) :model model}))

(defn enhance [app bundle]
  (let [previous-assets (:assets app) previous-shell (:shell app)
        prefix (:prefix bundle) output (:out bundle)
        assets (fn [conn path]
          (if (starts-with? path (str prefix "/"))
            (let [relative (subs path (inc (count prefix))) file (Path/expand (str output "/" relative))
                  public? (or (= relative "boot.mjs") (starts-with? relative "assets/")
                              (and (starts-with? relative "out/") (ends-with? relative ".mjs")))]
              (if (and public? (starts-with? file (str output "/")) (File/regular? file))
                (web/bytes-cached conn (cond (ends-with? file ".svg") "image/svg+xml" (ends-with? file ".css") "text/css" (ends-with? file ".woff2") "font/woff2"
                                            (or (ends-with? file ".js") (ends-with? file ".mjs")) "application/javascript" :else "text/plain")
                                  (File/read! file))
                (web/text conn 404 "Asset not found")))
            (when previous-assets (previous-assets conn path))))
        shell (fn [title body style]
          (let [style (str style "<link rel=\"stylesheet\" href=\"" prefix "/assets/editor.css\">"
                           "<link rel=\"icon\" href=\"" prefix "/assets/favicon.svg\">"
                           "<script type=\"module\" src=\"" prefix "/boot.mjs\"></script>")]
            (if previous-shell (previous-shell title body style)
              (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                   "<title>" title "</title>" style "</head><body class=\"ed-app\"><div id=\"live-root\">" body
                   "</div><script src=\"/client.js\"></script></body></html>"))))]
    (assoc app :assets assets :shell shell)))
