(ns ui.edit
  "Create a document and begin a synchronized editing session."
  (:require [ui.edit.document :as doc]
            [ui.edit.protocol :as protocol]))

(defn document
  "Create a document with one paragraph. Supply stable document and block IDs."
  [document-id block-id text]
  (doc/document document-id [(doc/block block-id text)]))

(defn session
  "Initialize authoritative state for a document and its editing extensions."
  [registry document]
  (protocol/authority registry document))
