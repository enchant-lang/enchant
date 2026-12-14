(ns ui
  "Compose a portable view and run it on a desktop, terminal, browser or Android."
  (:require [ui.internal.split]
            [ui.components :as components]
            [ui.components.controls :as controls]
            [ui.catalog :as catalog]
            [ui.style :as styles]))

(styles/deflook :component "A user-defined component." :tag :div {})

(defmacro defcomponent
  "Define a view function and register its documentation in ui.catalog."
  [component doc params & body]
  `(ui.catalog/defpart ~component ~doc {:kind :component :family "Application"} ~params ~@body))

(defn element "Construct an element of a declared kind." [kind & args]
  (apply catalog/part kind args))
(defn column "Arrange children vertically." [& args] (apply element :stack args))
(defn row "Arrange children horizontally." [& args] (apply element :cluster args))
(defn card "Group related content on a panel." [& args] (apply element :card args))
(defn heading "Display a heading, optionally with a level."
  ([label] (heading 1 label))
  ([level label] (components/heading-text level label)))
(defn text "Display text." [value] (element :prose (str value)))
(defn button "Create a button with an optional event and label." [& args]
  (apply controls/styled-button args))
(defn field "Create a labeled input." [opts] (controls/styled-field opts))
(defn run!
  "Launch an application with :view, :state and :on-event. Defaults to :tui
   and :color-mode :system. Use :theme for a design system or its name."
  ([spec] (run! spec (select-keys spec [:target :targets :theme :color-mode :repl-port])))
  ([spec options]
   (require 'ui.render.portable)
   (ui.render.portable/run! spec options)))

(defmacro defapp
  "Declare one UI application. UI derives the shared contract and binds both sides."
  [app-name declaration]
  `(ui.internal.split/defapp ~app-name ~declaration))
