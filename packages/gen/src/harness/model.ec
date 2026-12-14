; gen.harness.session/model.bl — one model step: the session document in, a reply out in
; the document's own format (.bl.org for new sessions, .bl.md for old ones).
;
; The append-only session document is the source of truth. For each model
; request, its sections become assistant/user chat messages; evaluated results
; are separate user messages, never text attributed to the assistant. Cells
; remain inline with prose in the human-readable document.
;
; The provider is DeepSeek V4.1 Flash over `gen.chat`, keyed from the project's
; `.env` (DEEPSEEK_API_KEY; DEEPSEEK_BASE_URL and HARNESS_MODEL override).

(ns gen.harness.model
  (:require [gen.chat :as llm]
            [credential.env :as cenv]
            [bl.doc :as doc]
            [gen.harness.document :as hd]))

(def MODEL "deepseek-flash")

(defn provider
  "The provider for project `root`: gen.chat's DeepSeek, keyed from `root/.env`
   (or the process environment when the file lacks the key). `fmt` is the
   session document's format; the model stops where a result would begin."
  ([root] (provider root :md))
  ([root fmt]
   (let [env (cenv/read-file (str root "/.env"))
         pick (fn [k] (or (cenv/lookup env k) (System/get_env k)))]
     (merge llm/deepseek
            {:model (or (pick "HARNESS_MODEL") MODEL)
             :key (pick "DEEPSEEK_API_KEY")
             :max-tokens 8000
             :timeout-ms 170000
             ;; A result is what evaluation says. The model stops where it would
             ;; start writing one, so it cannot invent an answer and then
             ;; reason about it — its next step reads the real one.
             :stop (if (= fmt :org) (list "#+RESULTS" "```bl-result") (list "```bl-result"))}
            (if-let [u (pick "DEEPSEEK_BASE_URL")] {:base-url u} {})))))

(defn- section-role [line]
  (if (or (starts-with? line "## model · t") (starts-with? line "* model · t")) "assistant" "user"))

(defn- finish-section [state]
  (let [section (:section state)
        text (trim (:text section))
        messages (if (blank? text)
                   (:messages state)
                   (conj (:messages state) {:role (:role section) :content text}))]
    (assoc state :messages
           (reduce (fn [ms result] (conj ms {:role "user" :content result}))
                   messages (:results section)))))

(defn messages
  "Reconstruct chat history from the append-only session document (.bl.org or
   .bl.md, read from its first line). A section's
   author owns all its prose and cells, including prose written *after* a cell
   in the same reply. Each evaluated result then follows as its own user
   message, linked to its cell by id. Nothing in the document is rewritten."
  [document]
  (let [fmt (hd/document-format document)
        sliced (doc/slice-text document fmt)]
    (if (contains? sliced :error)
      (list {:role "user" :content document})
      (let [state
            (reduce
             (fn [state span]
               (if (= :result (:kind span))
                 (let [result (join "\n" (:lines span))]
                   (update-in state [:section :results] conj result))
                 (if (= :prose (:kind span))
                   (reduce (fn [state line]
                             (if (hd/section-heading? fmt line)
                               (assoc (finish-section state) :section
                                      {:role (section-role line) :text (str line "\n") :results []})
                               (update-in state [:section :text] str line "\n")))
                           state (:lines span))
                   (update-in state [:section :text] str (join "\n" (:lines span)) "\n"))))
             {:section {:role "user" :text "" :results []} :messages []}
             (get-in sliced [:ok :spans]))]
        (to-list (:messages (finish-section state)))))))

(defn- format-rules
  "How the document is written, per format: section names, how to write a
   cell, and what a result looks like."
  [fmt]
  (if (= fmt :org)
    (str "Your conversation comes from the session document, an Org file: operator sections (* task, * steer, * eval, * note, * keep NAME, * advice) are user messages, "
         "your * model sections are assistant messages, and each evaluated #+RESULTS block is a separate user message identified by its cell id.\n\n"
         "Reply in .bl.org: short prose, plus cells when you need to act. A cell is a block whose first line is "
         "#+begin_src enchant (or #+begin_src enchant) and whose last line is #+end_src, each on its own line, lowercase. "
         "Never start a line of prose with an asterisk followed by a space — that is a heading. "
         "Never write #+RESULTS blocks yourself — results come only from evaluation. ")
    (str "Your conversation comes from the session document: operator sections (## task, ## steer, ## eval, ## note, ## keep NAME, ## advice) are user messages, "
         "your ## model sections are assistant messages, and each evaluated ```bl-result is a separate user message identified by its cell id.\n\n"
         "Reply in .bl.md: short prose, plus ```enchant (or ```beam-lisp) fenced cells when you need to act. "
         "Start every ``` fence on its own line; a fence inside a sentence is prose and does not run. "
         "Never write ```bl-result blocks yourself — results come only from evaluation. ")))

(defn system-prompt
  ([ns] (system-prompt ns :md))
  ([ns fmt]
   (str
    "You are working inside a live Enchant / beam-lisp VM (a Clojure-like Lisp on the BEAM). "
    (format-rules fmt)
    "Every cell you write is evaluated, in order, in namespace `" ns "`, and its result is appended for your next step. "
    "Prose after a cell in your reply was written before its result; wait for the next step to inspect it. "
    "Only the last top-level form's value is shown per cell; use println to show earlier values.\n\n"
    "Work in small steps: one or two cells, then read the results. "
    "To use another namespace, require it: (require '[clojure.string :as s]) — "
    "the alias then holds in every later cell. A fully qualified var works without that: (gen.harness.session/tail \"main\"). "
    "Ask the language about itself: (doc 'f), (clojure.repl/source 'ns/f), (clojure.repl/apropos \"wait\"), (ns-publics 'harness). "
    "Files: (File/read! \"path\"), (File/write! \"path\" text), (File/ls! \"dir\"); paths are relative to the project root. "
    "Use native Enchant operations such as (ec.str/split s \",\") and (ec.system.process/self). "
    "There is no `slurp` or `resolve` fn — use the forms above.\n\n"
    "When the task is done, reply with prose only (no cell): that ends the turn. "
    "An advice section lists smells the harness found in files your cells changed; address each one or say why it stands. "
    "Say what you found or changed, plainly.")))

(defn reply
  "One model reply to `document`, for project `root`, whose cells will run in
   `ns`: {:ok text} | {:error …}. The harness keeper's default model. The
   reply is asked for in the document's own format."
  [root ns document]
  (let [fmt (hd/document-format document)
        p (provider root fmt)]
    (if (nil? (:key p))
      {:error "DEEPSEEK_API_KEY is not set — put it in the project's .env"}
      (llm/chat p
                (cons {:role "system" :content (system-prompt ns fmt)}
                      (messages document))))))
