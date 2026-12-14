;; apps/editor/src/editor/main.ec — a structural, modal editor for Enchant.
;;
;;   ./bin/ec run apps/editor/src/editor/main.ec -- --file src/my/code.ec
;;   ./bin/ec run apps/editor/src/editor/main.ec                       (opens a sample)
;;   ./bin/ec run apps/editor/src/editor/main.ec -- --target gui --file x.ec
;;   ./bin/ec run apps/editor/src/editor/main.ec -- --target web --port 4040
;;
;; Web opens the editor workspace. ENCHANT_EDIT_CLASSIC=1 retains the portable
;; host for disk writes and evaluation. Login-gated and combined targets
;; always use that host. The browser node has no file-write or eval route.
;;
;; In the modal host the selection is always a whole form. Normal mode moves through the tree
;; (h j k l, arrows, Alt-o/i/n/p) and reshapes it (> < r W T m s …); insert
;; mode types text with every delimiter kept in pairs. Every edit is a
;; transaction in a durable bitemporal history (`space h`), and the outline,
;; the "changed since save" marks and "used by" lists are kept by deltas.
;; Press `?` for every key.
(ns editor.main
  (:require [clojure.string] [editor.internal.paths :as paths]
            [ui.render.session :as live]
            [ui.render.portable :as portable]
            [editor :as ed]
            [editor.view :as view]))

(def sample-path (paths/resolve-file "examples/pricing.ec"))

(defn on-event [st ev]
  ;; an event that fails leaves the state as it was, and says why
  (try (do (when (ec.sys/env "ENCHANT_EDIT_TRACE") (binding [*out* *err*] (println "ev" (pr-str ev) (:mode st)))) (ed/handle-event st ev))
       (catch e (binding [*out* *err*] (println "enchant-edit: event" (pr-str ev) "failed:" (str e))) st)))

(defn open-state [path]
  (let [src (if (and path (ec.io.files/exists? path)) (ec.io.files/read path) "")]
    (ed/init src path)))

(def STATE
  (or (when-let [s (live/current-session)] (when (= (:id s) :enchant-edit) (:state s)))
      (atom nil)))

(defn app-spec []
  {:id :enchant-edit
   :ns 'editor.main
   :title "Enchant Edit"
   :state-atom STATE
   :initial-focus :code
   :view (fn [s] (view/screen s (or (:ui/target s) :tui)))
   :on-event (fn [s ev] (on-event s ev))})

(defn start!
  "Open the file and run. On the Web, ENCHANT_EDIT_ALLOW_LOGIN (comma-separated
   Tailscale logins) names who may use the page: it can save files and run code."
  [opts]
  (let [allow (ec.sys/env "ENCHANT_EDIT_ALLOW_LOGIN")
        path (or (:file opts) sample-path)]
    (if (and (= [:web] (:targets opts)) (not allow) (not (:repl-port opts))
             (not (:repl-socket opts)) (not (ec.sys/env "ENCHANT_EDIT_CLASSIC"))
             (not (ec.sys/env "ENCHANT_EDIT_LIBRARY"))
             (not (clojure.string/ends-with? path ".org")) (ec.io.files/exists? path))
      (do (require 'editor.web) (editor.web/file! path (:port opts)))
      (do (reset! STATE (open-state path))
          (portable/run! (app-spec) (cond-> opts allow (assoc :allow-logins (clojure.string/split allow #","))))))))

(when-not (or (= "1" (ec.sys/env "ENCHANT_EDIT_LIBRARY")) (some? (live/current-session)))
  (start! (portable/parse-cli-args (or (ec.sys/argv) []))))
