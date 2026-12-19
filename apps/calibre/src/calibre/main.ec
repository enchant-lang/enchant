(ns calibre.main
  "Enchant Calibre — Native 1:1 E-Book & PDF Suite Launcher.

   Usage:
     ./bin/ec run apps/calibre/src/calibre/main.ec -- --target web --port 8088
     ./bin/ec run apps/calibre/src/calibre/main.ec -- --target gui --library ~/CalibreEnchant
     ./bin/ec run apps/calibre/src/calibre/main.ec -- --tool calibredb list
     ./bin/ec run apps/calibre/src/calibre/main.ec -- --tool ebook-convert in.md out.epub
     ./bin/ec run apps/calibre/src/calibre/main.ec -- --serve --port 8080 --library ~/CalibreEnchant"
  (:require [clojure.string :as str]
            [ui.render.session :as live]
            [ui.render.portable :as portable]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.formats.plumber :as plumber]
            [calibre.formats.oeb :as oeb]
            [calibre.ui.state :as ui-state]
            [calibre.ui.views :as ui-views]
            [calibre.server.http :as srv]
            [calibre.cli.tools :as cli-tools]
            [calibre.demo :as demo]))

(def STATE
  (or (when-let [s (live/current-session)] (when (= (:id s) :enchant-calibre) (:state s)))
      (atom nil)))

(defn seed-quickstart-library!
  "Populate a brand-new empty library with the Enchant Calibre Quick Start Guide
   (mirroring Calibre's `add_quick_start_guide`)."
  [library]
  (when (empty? (lib/all-book-ids library))
    (let [md "# Enchant Calibre Quick Start Guide\n\n## Welcome\n\nWelcome to Enchant Calibre -- a native Enchant e-book and PDF suite built on Datom, DBSP, Multiverse, and Portable UI.\n\n## Shortcuts\n\nPress V to view, E to edit metadata, C to convert, P to polish, T to edit EPUB, Q for Quickview, and Ctrl+Shift+F for full-text search.\n"
          ep (plumber/convert-bytes :md :epub md {:smarten-punctuation? true})
          pf (plumber/convert-bytes :epub :pdf (:bytes ep))
          b  (lib/add-book! library
                            {:title "Enchant Calibre Quick Start Guide"
                             :authors ["Enchant Calibre"]
                             :tags ["Guide" "QuickStart"]
                             :publisher "Enchant"
                             :rating 10
                             :pages 2
                             :comments "<p>Interactive guide covering Library Management, E-Book &amp; PDF Reading, Conversion, Editing, and Content Server sync.</p>"}
                            {:formats {"EPUB" (:bytes ep) "PDF" (:bytes pf)}})]
      (lib/index-book-text! library (:id b) "EPUB" md)))
  library)

(defn app-spec []
  {:id :enchant-calibre
   :ns 'calibre.main
   :title "Enchant Calibre"
   :state-atom STATE
   :view (fn [s] (ui-views/screen s (or (:ui/target s) :gui)))
   :on-event (fn [s ev] (ui-state/handle-event s ev))})

(defn start-ui!
  [opts]
  (let [library (seed-quickstart-library! (store/open-library! (:library-dir opts) {:name "Enchant Calibre Library"}))]
    (reset! STATE (ui-state/init-state library opts))
    (portable/run! (app-spec) opts)))

(defn- find-flag [argv flag]
  (loop [i 0]
    (when (< i (dec (count argv)))
      (if (= (nth argv i) flag)
        (nth argv (inc i))
        (recur (inc i))))))

(defn- has-flag? [argv flag]
  (boolean (some #{flag} argv)))

(defn- find-index [v target]
  (loop [i 0]
    (when (< i (count v))
      (if (= (nth v i) target) i (recur (inc i))))))

(defn main [argv]
  (let [args (vec (or argv []))
        lib-dir (find-flag args "--library")]
    (cond
      (has-flag? args "--tool")
      (let [idx (find-index args "--tool")
            tool-name (nth args (inc idx) "calibre-complete")
            tool-args (vec (subvec args (+ idx 2)))
            res (cli-tools/run-tool! tool-name tool-args {:library-dir lib-dir})]
        (println (ec.data.json/encode res))
        res)

      (has-flag? args "--serve")
      (let [port (let [p (or (find-flag args "--port") (ec.sys/env "PORT"))]
                   (if (and p (seq p)) (long (clojure.edn/read-string p)) 8080))
            host (or (find-flag args "--host") (ec.sys/env "HOST") "127.0.0.1")
            tailnet-host (or (find-flag args "--tailnet-host") (ec.sys/env "TAILNET_HOST"))
            raw-lib (store/open-library! lib-dir {:name "Enchant Calibre Library"})
            library (if (has-flag? args "--seed-synthetic")
                      (demo/seed-synthetic-library! raw-lib)
                      (seed-quickstart-library! raw-lib))
            h (srv/start-server! library {:host host :port port})
            h-tn (when (and (string? tailnet-host) (not (str/blank? tailnet-host)) (not= tailnet-host host))
                   (srv/start-server! library {:host tailnet-host :port (:port h) :auth (:auth h)}))]
        (println (str "Enchant Calibre Content Server listening at http://" host ":" (:port h)))
        (when h-tn
          (println (str "Enchant Calibre Tailnet URL: http://" tailnet-host ":" (:port h-tn))))
        (loop [] (ec.system.process/sleep 60000) (recur)))

      :else
      (let [opts (assoc (portable/parse-cli-args args) :library-dir lib-dir)]
        (start-ui! opts)))))

(when-not (or (= "1" (ec.sys/env "ENCHANT_CALIBRE_LIBRARY")) (some? (live/current-session)))
  (main (or (ec.sys/argv) [])))
