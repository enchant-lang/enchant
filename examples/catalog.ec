; examples/catalog.ec — the runnable entrypoint for the code explorer.
;
; Run:  bl serve examples/catalog.ec
;       BL_CATALOG_DIR=some/dir bl serve examples/catalog.ec
;       (BL_CATALOG_DIR defaults to examples/loom)
; Open: http://127.0.0.1:4050
;
; The engine is packages/dev/lib/tooling/catalog.ec: it indexes a directory of source,
; builds the fact database, answers every query, and renders the live view. This
; file requires it and calls `main`.

(ns tooling.catalog-app
  (:require [tooling.catalog :as catalog]))

(catalog/main)
