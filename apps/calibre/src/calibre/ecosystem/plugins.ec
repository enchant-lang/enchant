(ns calibre.ecosystem.plugins
  "Capability-sandboxed Enchant Calibre Plugin Registry (`calibre/customize/` parity).
   Supports all 14 Calibre plugin families and executes untrusted third-party plugin
   code inside isolated `ec.realm/run-isolated` realms with fail-closed TenantCaps."
  (:require [clojure.string :as str]))

(def plugin-categories
  #{:file-type :metadata-reader :metadata-writer :input-format :output-format
    :catalog :device :metadata-source :interface-action :preferences
    :store :edit-book-tool :library-closed :ai-provider})

(defn create-registry
  "Create a plugin registry pre-populated with Enchant Calibre's core built-in plugins."
  []
  (atom
   {"EPUB Metadata Reader"  {:name "EPUB Metadata Reader"  :category :metadata-reader :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "PDF Metadata Reader"   {:name "PDF Metadata Reader"   :category :metadata-reader :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "EPUB Input/Output"     {:name "EPUB Input/Output"     :category :output-format   :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "PDF Input/Output"      {:name "PDF Input/Output"      :category :output-format   :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "KEPUB Output"          {:name "KEPUB Output"          :category :output-format   :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "Folder / USBMS Device" {:name "Folder / USBMS Device" :category :device          :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "Kobo Touch Driver"     {:name "Kobo Touch Driver"     :category :device          :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "Kindle Driver"         {:name "Kindle Driver"         :category :device          :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net false :cmd false}}
    "OpenLibrary Metadata"  {:name "OpenLibrary Metadata"  :category :metadata-source :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net true  :cmd false}}
    "Google Books Metadata" {:name "Google Books Metadata" :category :metadata-source :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net true  :cmd false}}
    "Crossref DOI Metadata" {:name "Crossref DOI Metadata" :category :metadata-source :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net true  :cmd false}}
    "Enchant Gen AI"        {:name "Enchant Gen AI"        :category :ai-provider     :builtin? true :enabled? true :version "1.0.0" :caps {:fs-roots [] :net true  :cmd false}}}))

(defn register-plugin!
  "Install/register a plugin descriptor `{:name :category :version :author :description :code :caps}`."
  [reg spec]
  (let [cat (keyword (or (:category spec) :interface-action))
        _   (when-not (contains? plugin-categories cat)
              (throw (str "Unknown plugin category: " cat)))
        rec (merge {:enabled? true
                    :builtin? false
                    :version "0.1.0"
                    :author "Community"
                    :description ""
                    :caps {:fs-roots [] :net false :cmd false :env-write false}}
                   spec
                   {:category cat})]
    (swap! reg assoc (:name rec) rec)
    {:ok true :plugin (dissoc rec :code)}))

(defn set-enabled! [reg plugin-name enabled?]
  (if (contains? @reg plugin-name)
    (do (swap! reg assoc-in [plugin-name :enabled?] (boolean enabled?))
        {:ok true :name plugin-name :enabled? (boolean enabled?)})
    {:ok false :error (str "Plugin not found: " plugin-name)}))

(defn list-plugins
  ([reg] (list-plugins reg nil))
  ([reg category]
   (->> (vals @reg)
        (filter #(or (nil? category) (= (keyword category) (:category %))))
        (map #(dissoc % :code))
        (sort-by :name)
        vec)))

(defn run-sandboxed-plugin!
  "Execute a registered plugin's Enchant `:code` inside a fail-closed isolated
   child realm (`ec.realm/run-isolated`), enforcing its declared `:caps`
   (denies unauthorized shell commands, disk writes, or network access!)."
  [reg plugin-name input-map]
  (let [p (get @reg plugin-name)]
    (cond
      (nil? p) {:ok false :error (str "Plugin not found: " plugin-name)}
      (not (:enabled? p)) {:ok false :error (str "Plugin disabled: " plugin-name)}
      (str/blank? (str (:code p))) {:ok true :plugin plugin-name :value input-map}
      :else
      (let [caps (merge {:fs-roots [] :net false :cmd false :env-write false} (or (:caps p) {}))
            wrapped (str "(let [input " (pr-str input-map) "] " (:code p) ")")
            res (ec.realm/run-isolated
                 {:reap? true :caps caps}
                 (fn [] (ec.eval/eval-captured "user" wrapped)))
            inner (if (and (map? res) (map? (:value res)) (contains? (:value res) :ok))
                    (:value res)
                    res)]
        (if (:ok inner)
          {:ok true :plugin plugin-name :value (:value inner)}
          {:ok false :plugin plugin-name :error (str (or (:error inner) (:error res) res))})))))
