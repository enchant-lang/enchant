; ui/internal/live.bl — UI parts under live.app: the sheet, the theme, the page host.
;
; ── What this adds, and what it does not ──────────────────────────────
;
; A part is already a live view's citizen: it is hiccup, and its events are
; the terms the view gave it. live.socket renders, diffs and patches it like
; anything else. So this namespace changes nothing in live. It supplies the
; things a page of parts needs around the socket:
;
;   the SHEET    static, once in <head>: every look of every part in every
;                state. Parts hash no class, so a patch can never name a
;                style the page does not hold.
;   the THEME    ui.style.tokens's colours regenerated from the same system, so
;                sx-based components on the page sit on the same grounds.
;   the HOST     ui/fold.js, 5 KB gzipped, behavior the wire does not carry:
;                cursor, typeahead, an open layer, a drag in progress.
;   the READER   ui.patterns.input.read compiled to JavaScript (bl.js), so
;                quick add reads its line in the page: a Live region the
;                server never patches inside, sent once (see `reader!`).
;   the CLIENT   an optional app-owned ^:js namespace compiled with bl.js
;                (:client {:ns "my.client" :entry "boot" :global "MyClient"}),
;                content-addressed, cached and served as ES modules.
;
;   (live.app/serve (ui.internal.live/with-loom my-app {}) {:port 4040})
;
; ── Where each fact lives ─────────────────────────────────────────────
;
;   ephemeral   the cursor, an open popup, a drag    the page (fold.js)
;   chosen      a selected item, a committed value   the server, via the
;               part's own term → a commit → a patch to every viewer
;
; The page host keeps no state: it reads the cursor and the selection from
; the witnesses in the DOM, so a server patch can never leave it stale.

(ns ui.internal.live
  (:require [ui.style :as look]
            [ui.style.color :as paint]
            [ui.style.tokens :as t]
            [bl.js :as js]
            [web]))

(defn page-host
  "The page host's source. LOOM_PAGE_HOST names another file, for working on
   the host itself. Falls back to fold.js beside ui/internal/live.bl when loaded from
   a source tree outside the installed SDK."
  []
  (let [override (System/get_env "LOOM_PAGE_HOST")]
    (if (and (some? override) (not (= "" override)))
      (File/read! override)
      (or (try (web/asset "lib/ui/fold.js") (catch _ nil))
          (let [src (try (BeamLisp.Loader/source_path "ui.internal.live") (catch _ nil))
                beside (when (some? src) (Path/join (Path/dirname src) "fold.js"))]
            (when (and (some? beside) (File/regular? beside)) (File/read! beside)))
          (throw "ui.internal.live: could not locate ui/fold.js")))))

(def host-path "/ui/fold.js")

;; ── the reader, compiled for the page ───────────────────────────────
;;
;; Typing into quick add used to be a server render per keystroke (the whole
;; screen, ~140 ms) whose patches then raced the caret. The reader is pure,
;; so the page runs it: built once per source and compiler, under
;; ~/.cache/loom-page/<fingerprint>, in the background so no page waits for it.
;; Until it exists, quick add is served as before (the server reads each
;; keystroke); once it does, ui.patterns.input/page-reads? is true and every
;; page renders quick add as a region. LOOM_PAGE_READER=0 turns it off.

(def ^:private reader-ns "ui.patterns.input.read")
(def page-prefix "/ui/page")
(def client-prefix "/ui/client")
(def ^:private bundle-key :loom.page/bundle)

(defn- sha [body] (Base/encode16 (crypto/hash :sha256 body) (list (tuple :case :lower))))

(def ^:private boot-source
  (str "import './out/ns/" reader-ns ".mjs';\n"
       "import {requireNamespace} from './out/interop.mjs';\n"
       "globalThis.LoomRead = requireNamespace('" reader-ns "');\n"
       "document.dispatchEvent(new CustomEvent('loom:read'));\n"))

(defn- cache-root
  "Where built page bundles live: content-addressed, so every service and
   every VM shares them, and absolute, so a VM shared between checkouts
   (bl's --share-vm) finds the same files whatever its working directory."
  []
  (let [x (System/get_env "XDG_CACHE_HOME")
        base (if (or (nil? x) (= "" x)) (str (System/get_env "HOME") "/.cache") x)]
    (str base "/loom-page")))

(defn- bundle-of
  "The reader this source and compiler build: {:short :out :boot}."
  []
  (let [src (BeamLisp.Loader/source_path reader-ns)
        fp (sha (str (BeamLisp.AOTCache/compiler_key) "\n" (File/read! src) "\n" boot-source))
        short (subs fp 0 16)
        out (str (cache-root) "/" short)]
    {:short short :out out :boot (str out "/boot.mjs")}))

(defn- publish! [b]
  (persistent_term/put bundle-key (select-keys b [:short :out]))
  (persistent_term/put :loom.page/reader true)
  b)

(defn reader!
  "Build the page's reader if this source has not been built, and publish it:
   {:short fingerprint :out dir}. Raises if the build fails."
  []
  (let [b (bundle-of)]
    (when-not (File/regular? (:boot b))
      (File/mkdir_p! (:out b))
      (js/build! reader-ns {:out (str (:out b) "/out")
                            :paths (to-list (distinct (vec (BeamLisp.Loader/search_dirs))))
                            :entry-vars {reader-ns #{"understand-page"}}})
      (File/write! (:boot b) boot-source))
    (publish! b)))

(defn- say! [msg]
  (try (io/format :standard_error "~ts~n" (to-list [msg])) (catch _ nil)))

(defn- start-reader!
  "Publish the reader now when it is built; otherwise build it in the
   background, once per fingerprint, and publish it when done. Until then
   quick add is served as before. Nothing here outlives its fingerprint: a
   VM that serves again (or another checkout) decides afresh."
  []
  (when-not (= "0" (System/get_env "LOOM_PAGE_READER"))
    (let [b (try (bundle-of) (catch _ nil))
          building (tuple :loom.page/building (:short b))]
      (cond (nil? b) nil
            (File/regular? (:boot b)) (publish! b)
            (= true (persistent_term/get building false)) nil
            :else
            (do (persistent_term/put building true)
                (spawn (fn []
                         (try (reader!)
                              (say! (str "ui.internal.live: the page reader is built (" (:short b) "); quick add reads its line in the page"))
                           (catch e (say! (str "ui.internal.live: the page reader was not built; quick add stays on the server ("
                                               (try (ex-message e) (catch _ "error")) ")"))))
                         (persistent_term/put building false))))))))

;; ── app-owned BLJS client bundle ────────────────────────────────────
;;
;; Any UI app may ship a ^:js namespace of its own (motion, Web Audio, Web
;; Speech, local ergonomics) by passing :client {:ns "my.client" :entry "boot"
;; :global "MyClient" :sync? true} to `with-loom`. Compiled once per source +
;; compiler fingerprint into ~/.cache/loom-page/c-<short> and served as ES
;; modules under /ui/client/<short>/.

(defn- client-boot-source [spec]
  (let [ns-name (:ns spec)
        global-name (or (:global spec) "LoomClient")
        entry (:entry spec)
        bundled? (not= false (:bundle? spec))]
    (str (if bundled?
           "import {requireNamespace} from './out/bundle.mjs';\n"
           (str "import './out/ns/" ns-name ".mjs';\n"
                "import {requireNamespace} from './out/interop.mjs';\n"))
         "const api = requireNamespace('" ns-name "');\n"
         "globalThis." global-name " = api;\n"
         (if (some? entry)
           (str "if (api && typeof api['" entry "'] === 'function') { api['" entry "'](); }\n")
           "")
         "document.dispatchEvent(new CustomEvent('loom:client', {detail: {ns: '" ns-name "'}}));\n")))

(defn- client-bundle-of [spec]
  (let [ns-name (:ns spec)
        src (BeamLisp.Loader/source_path ns-name)
        boot (client-boot-source spec)
        fp (sha (str (BeamLisp.AOTCache/compiler_key) "\n" (File/read! src) "\n" boot))
        short (subs fp 0 16)
        out (str (cache-root) "/c-" short)]
    {:ns ns-name :short short :out out :boot (str out "/boot.mjs") :boot-source boot}))

(defn- client-key [ns-name] (tuple :loom.page/client ns-name))

(defn client!
  "Build an app's ^:js BLJS client bundle if not cached, and publish it."
  [spec]
  (let [b (client-bundle-of spec)
        paths (or (:paths spec) (to-list (distinct (vec (BeamLisp.Loader/search_dirs)))))
        opts (merge {:out (str (:out b) "/out") :paths paths
                     :tree-shake? (not= false (:tree-shake? spec))
                     :minimal-base? (not= false (:minimal-base? spec))
                     :bundle? (not= false (:bundle? spec))}
                    (if (some? (:entry-vars spec)) {:entry-vars (:entry-vars spec)} {})
                    (if (some? (:with spec)) {:with (:with spec)} {}))]
    (when-not (File/regular? (:boot b))
      (File/mkdir_p! (:out b))
      (js/build! (:ns spec) opts)
      (File/write! (:boot b) (:boot-source b)))
    (persistent_term/put (client-key (:ns spec)) (select-keys b [:ns :short :out]))
    b))

(defn- prebuilt-client [spec]
  (when-let [dir (:dir spec)]
    (let [abs (Path/expand dir)
          bundle-file (str abs "/bundle.mjs")
          has-bundle? (and (not= false (:bundle? spec)) (File/regular? bundle-file))
          ns-file (str abs "/ns/" (:ns spec) ".mjs")
          fingerprint-file (if has-bundle? bundle-file ns-file)]
      (when (File/regular? fingerprint-file)
        (let [boot-src (str (if has-bundle?
                              "import {requireNamespace} from './bundle.mjs';\n"
                              (str "import './ns/" (:ns spec) ".mjs';\n"
                                   "import {requireNamespace} from './interop.mjs';\n"))
                            "const api = requireNamespace('" (:ns spec) "');\n"
                            "globalThis." (or (:global spec) "LoomClient") " = api;\n"
                            (if (some? (:entry spec))
                              (str "if (api && typeof api['" (:entry spec) "'] === 'function') { api['" (:entry spec) "'](); }\n")
                              "")
                            "document.dispatchEvent(new CustomEvent('loom:client', {detail: {ns: '" (:ns spec) "'}}));\n")
              boot-path (str abs "/boot.mjs")
              fp (subs (sha (str (File/read! fingerprint-file) "\n" boot-src)) 0 16)]
          (when (or (not (File/regular? boot-path)) (not (= (File/read! boot-path) boot-src)))
            (File/write! boot-path boot-src))
          {:ns (:ns spec) :short fp :out abs})))))

(defn- start-client! [spec]
  (when (and (map? spec) (some? (:ns spec)))
    (if-let [pre (prebuilt-client spec)]
      (persistent_term/put (client-key (:ns spec)) pre)
      (let [b (try (client-bundle-of spec) (catch _ nil))
          building (tuple :loom.page/client-building (:ns spec) (:short b))]
      (cond (nil? b) nil
            (File/regular? (:boot b))
            (persistent_term/put (client-key (:ns spec)) (select-keys b [:ns :short :out]))
            (:sync? spec)
            (try (client! spec)
                 (say! (str "ui.internal.live: client bundle " (:ns spec) " built (" (:short b) ")"))
              (catch e (say! (str "ui.internal.live: client bundle " (:ns spec) " failed (" (try (ex-message e) (catch _ (pr-str e))) ")"))))
            (= true (persistent_term/get building false)) nil
            :else
            (do (persistent_term/put building true)
                (spawn (fn []
                         (try (client! spec)
                              (say! (str "ui.internal.live: client bundle " (:ns spec) " built (" (:short b) ")"))
                           (catch e (say! (str "ui.internal.live: client bundle " (:ns spec) " failed (" (try (ex-message e) (catch _ (pr-str e))) ")"))))
                         (persistent_term/put building false)))))))))

(def ^:private asset-cache (atom {}))

(defn- read-cached-asset [short file]
  (let [k [short file]]
    (if-let [entry (get @asset-cache k)]
      entry
      (let [raw (File/read! file)
            gz (when (>= (ec.str/byte-size raw) 1024) (ec.core.functions/apply :zlib :gzip (list raw)))
            entry {:raw raw :gz gz}]
        (swap! asset-cache assoc k entry)
        entry))))

(defn- serve-bundle-asset [conn path prefix b]
  (let [full-prefix (when (some? b) (str prefix "/" (:short b) "/"))]
    (when (and (some? full-prefix) (String/starts_with? path full-prefix))
      (let [rel (subs path (count full-prefix))
            file (Path/expand (str (:out b) "/" rel))]
        (if (and (String/ends_with? rel ".mjs") (String/starts_with? file (str (:out b) "/")) (File/regular? file))
          (let [{:keys [raw gz]} (read-cached-asset (:short b) file)]
            (web/bytes-cached conn "application/javascript" raw gz))
          (web/text conn 404 "Not found"))))))

(defn- reader-asset
  "A file of the built reader, if `path` names one."
  [conn path]
  (serve-bundle-asset conn path page-prefix (persistent_term/get bundle-key nil)))

(defn- client-asset
  "A file of an app's built BLJS client bundle, if `path` names one."
  [conn path client-ns]
  (when (some? client-ns)
    (serve-bundle-asset conn path client-prefix (persistent_term/get (client-key client-ns) nil))))

(defn- reader-tag []
  (let [b (persistent_term/get bundle-key nil)]
    (if (nil? b) ""
      (str "<script type=\"module\" src=\"" page-prefix "/" (:short b) "/boot.mjs\"></script>"))))

(defn- client-tag [client-ns]
  (let [b (when (some? client-ns) (persistent_term/get (client-key client-ns) nil))]
    (if (nil? b) ""
      (str "<script type=\"module\" src=\"" client-prefix "/" (:short b) "/boot.mjs\"></script>"))))

(defn sheet-tag
  "The static stylesheet of the page's systems as a <style> element's text:
   each system scoped to the subtree that names it (ui.style/scoped-sheet)."
  [systems]
  (str "<style id=\"loom-sheet\">" (look/scoped-sheet systems) "</style>"))

(defn shell
  "A page document for live.app: the UI sheet, then live's own request
   sheet, the SSR body, live's client, the page host, and any app BLJS client.

   The sheet is made when a page is served, not when the app is defined: a
   required namespace loads when one of its vars is first used, so kinds a
   screen declares (ui.internal.projection's, an app's own) may only exist once the
   first body has rendered. It is kept until the set of looks changes.

   Every system the page offers is in the sheet; <html> names the first, and
   any subtree may name another with data-theme, so switching is an attribute."
  ([systems] (shell systems {}))
  ([systems opts]
   (let [cache (atom {:key nil :tag ""})
         sheet (fn []
                 (let [k (ec.io.crypto/term-hash (look/looks))]
                   (if (= k (:key @cache)) (:tag @cache)
                     (let [tag (sheet-tag systems)] (reset! cache {:key k :tag tag}) tag))))
         sys (first systems)
         mode (case (:color-mode opts) :light "light" :dark "dark" "system")
         theme (name (get sys :id :loom))
         head-extra (:head opts)
         client-ns (get-in opts [:client :ns])
         fold-host? (not= false (:fold-host? opts))
         reader? (not= false (:reader? opts))]
     (fn [title body-html style-html]
       (let [extra (cond (fn? head-extra) (head-extra)
                         (string? head-extra) head-extra
                         :else "")]
         (str "<!doctype html><html lang=\"en\" data-theme=\"" theme "\" data-mode=\"" mode "\"><head>"
              "<meta charset=\"utf-8\">"
              "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1, viewport-fit=cover\">"
              "<title>" title "</title>"
              extra
              (sheet)
              style-html
              "</head><body>"
              "<div id=\"live-root\">" body-html "</div>"
              "<script src=\"/client.js\"></script>"
              (if fold-host? (str "<script src=\"" host-path "\"></script>") "")
              (if reader? (reader-tag) "")
              (client-tag client-ns)
              "<script>Live.connect({url:(location.protocol==='https:'?'wss://':'ws://')"
              "+location.host+'/ws'+location.pathname+location.search,"
              "root:document.getElementById('live-root')})</script>"
              "</body></html>"))))))

(defn with-loom
  "An app value, made a page of UI parts. opts:
     :system   design system (default ui.style.color/loom)
     :skin     partial looks merged over the system's own
     :systems  more systems the page may switch to with data-theme
     :head     extra HTML string (or 0-arity fn) placed in <head> (fonts, meta, manifest)
     :client   app-owned ^:js BLJS bundle {:ns :entry :global :sync? :paths}
   Sets :shell and :theme, and serves the page host and BLJS bundles ahead of
   the app's own :assets."
  [app opts]
  (let [sys0 (get opts :system paint/loom)
        sys (assoc sys0 :skin (look/merge-looks (get sys0 :skin {}) (get opts :skin {})))
        systems (vec (cons sys (filter (fn [s] (not (= (get s :id) (get sys :id)))) (get opts :systems []))))
        mode (get sys :mode :dark)
        theme (paint/token-theme sys mode)
        own-assets (get app :assets)
        own-theme (get app :theme)
        client-spec (get opts :client)
        client-ns (get client-spec :ns)
        fold-host? (not= false (:fold-host? opts))
        reader? (not= false (:reader? opts))
        js (when fold-host? (page-host))]
    (when reader? (start-reader!))
    (start-client! client-spec)
    (assoc app
           :shell (shell systems opts)
           :theme (fn [] (t/install-theme! theme) (when (some? own-theme) (own-theme)))
           :assets (fn [conn path]
                     (cond (and fold-host? (= path host-path)) (web/js conn js)
                           (and reader? (String/starts_with? path page-prefix)) (reader-asset conn path)
                           (and (some? client-ns) (String/starts_with? path client-prefix))
                           (client-asset conn path client-ns)
                           (some? own-assets) (own-assets conn path)
                           :else nil)))))
