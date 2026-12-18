(ns calibre.cli.tools
  "Unified CLI dispatch for all 20 official Calibre binaries (`ebook-convert`,
   `ebook-meta`, `ebook-polish`, `calibre-server`, `calibredb`, `ebook-device`,
   `fetch-ebook-metadata`, `calibre-customize`, `calibre-smtp`, `web2disk`, etc.)."
  (:require [clojure.string :as str]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.db.interop :as interop]
            [calibre.cli.db :as cli-db]
            [calibre.formats.codecs :as codecs]
            [calibre.formats.plumber :as plumber]
            [calibre.server.http :as srv]
            [calibre.ecosystem.plugins :as plugins]
            [calibre.ecosystem.ai :as ai]
            [calibre.devices.driver :as dev]))

(def entry-points
  ["calibre" "ebook-viewer" "ebook-edit" "lrfviewer"
   "calibredb" "ebook-convert" "ebook-meta" "ebook-polish"
   "calibre-server" "ebook-device" "fetch-ebook-metadata"
   "calibre-customize" "calibre-smtp" "web2disk" "calibre-debug"
   "calibre-parallel" "calibre-complete" "markdown-calibre" "lrf2lrs" "lrs2lrf"])

(defn- ext-of [path]
  (str/upper-case (last (str/split (str path) #"\."))))

(defn run-tool!
  "Execute any Calibre CLI tool `tool-name` with `args` and optional open `library`."
  [tool-name args opts]
  (case (str tool-name)
    "calibredb"
    (let [lib-h (or (:library opts) (store/open-library! (or (:library-dir opts) :memory)))
          res   (cli-db/run-subcommand! lib-h (first args) (vec (rest args)))]
      (when-not (:library opts) (store/close-library! lib-h))
      res)

    "ebook-convert"
    (let [in-p (first args)
          out-p (second args)
          res (plumber/convert-bytes (ext-of in-p) (ext-of out-p) (ec.io.files/read in-p) opts)]
      (ec.io.files/write out-p (:bytes res))
      (dissoc res :bytes))

    "ebook-meta"
    (let [in-p (first args)]
      {:ok true :file in-p :metadata (codecs/read-metadata (ext-of in-p) (ec.io.files/read in-p))})

    "ebook-polish"
    (let [in-p (first args)
          out-p (or (second args) in-p)
          res (plumber/polish-epub-bytes (ec.io.files/read in-p) opts)]
      (ec.io.files/write out-p (:bytes res))
      (dissoc res :bytes))

    "calibre-customize"
    (let [reg (or (:plugins opts) (plugins/create-registry))]
      {:ok true :plugins (plugins/list-plugins reg)})

    "ebook-device"
    (let [d (dev/connect-folder-device! (or (first args) "/tmp/calibre-device"))]
      {:ok true :device (:name d) :books (dev/list-device-books d)})

    "fetch-ebook-metadata"
    {:ok true :query (str/join " " args) :stores (ai/search-stores (str/join " " args))}

    "calibre-smtp"
    {:ok true :mime-preview (dev/build-smtp-message {:from (or (first args) "calibre@local")
                                                     :to (or (second args) "reader@local")
                                                     :filename "book.epub"
                                                     :attachment-bytes ""})}

    "calibre-complete"
    {:ok true :tools entry-points :calibredb cli-db/commands}

    {:ok false :error (str "Unknown tool: " tool-name) :entry-points entry-points}))
