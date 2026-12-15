(ns gen.harness.review
  "Ask for an editor command. The host supplies the menu and owns the review.")

(defn propose!
  "Pass ask-json! (or a provider closure), a goal and the editor's commands
   reply. Resolve the answer against that menu. Only the operation name is input."
  [ask goal {:keys [basis options error]}]
  (if-not (and basis (seq options))
    {:error (or error :no-commands)}
    (let [choices (mapv (fn [opt] [(name (:op opt)) (:after opt)]) options)
          answer (ask (str "Choose one offered edit. Reply with JSON {\"operation\":\"name\"}.\n"
                           "Goal: " goal "\nBefore: " (:before (first options))
                           "\nChoices [name, after]: " (pr-str choices)))
          op (get-in answer [:ok "operation"])
          choice (some #(when (= op (name (:op %))) %) options)]
      (if (and choice (not (:error answer)))
        {:basis basis :edits [(select-keys choice [:address :op])]}
        {:error (or (:error answer) :invalid-choice)}))))
