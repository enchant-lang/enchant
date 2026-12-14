(ns portable-appearance-test
  (:require [clojure.string :as str]
            [ui.style :as look]
            [ui.components :as parts]
            [ui.render.appearance :as appearance]
            [ui.render.session :as live]
            [ui.render.desktop.gpu :as gui]
            [ui.render.terminal :as tui]
            [ui.render.portable :as portable]
            [ui.style.theme :as theme]
            [ui.style.systems :as systems]))

;; Exercise the platform adapters without changing the test machine's settings.
(doseq [[value expected] [["Dark" :dark] [nil :light]]]
  (assert (= expected (appearance/detect "aarch64-macos"
                        (fn [program args]
                          (assert (= ["/usr/bin/defaults" ["read" "-g" "AppleInterfaceStyle"]] [program args]))
                          value)))))
(doseq [[portal legacy gnome expected] [["(<uint32 1>,)" nil "'prefer-light'" :dark]
                                        ["(<uint32 2>,)" nil "'prefer-dark'" :light]
                                        [nil "(<<uint32 1>>,)" nil :dark]
                                        ["(<uint32 0>,)" nil "'prefer-dark'" :dark]
                                        [nil nil "'prefer-light'" :light]
                                        [nil nil nil nil]]]
  (assert (= expected
             (appearance/detect "x86_64-linux"
               (fn [program args]
                 (case program
                   "gdbus" (if (some #(= "org.freedesktop.portal.Settings.ReadOne" %) args) portal legacy)
                   "busctl" nil
                   "gsettings" gnome))))))
(assert (= :light (appearance/detect "aarch64-linux"
                   (fn [program _] (when (= program "busctl") "v u 2")))))
(assert (nil? (appearance/detect "unknown" (fn [_ _] (throw "unexpected desktop query")))))

(defn view [state]
  [:stack {:surface :base :ink :text}
   [:span (name (:ui/color-mode state))]
   [:code-surface {:rows [{:runs [["abc" :keyword :sel]]}]}]])

(def media "@media (prefers-color-scheme:dark)")
(def session (live/create-session {:id :appearance :view view :state {:mode :preview} :theme :ledger}))
(let [frame (portable/render-web-frame session)]
  (assert (nil? @(:appearance session)) "a web render must not read the server's desktop")
  (assert (str/includes? (:css frame) media))
  (assert (str/includes? (:html frame) ">system</span>"))
  (assert (str/includes? (:html frame) "background:light-dark("))
  (assert (str/includes? (:html frame) "color:light-dark(")))

(reset! (:appearance session) {:mode nil :checked 0})
(assert (= :light (appearance/native-mode session)) "no desktop preference falls back to the design system")

(let [s (live/create-session {:private-view true :view view})
      rev @(:rev s) queries (atom 0)]
  (reset! (:appearance s) {:mode :dark :checked (- (ec.core.time/monotonic) 5001)})
  (with-redefs [appearance/detect (fn [] (swap! queries inc) :light)]
    (appearance/poll! s)
    (loop [tries 100]
      (when (and (pos? tries) (= rev @(:rev s)))
        (ec.system.process/sleep 5)
        (recur (dec tries))))
    (appearance/poll! s)
    (assert (= 1 @queries) "multiple surfaces share one refresh")
    (assert (= :light (appearance/native-mode s)))
    (assert (= (inc rev) @(:rev s)) "a desktop change schedules a repaint")
    (assert (= [{}] (:stack @(:history s))))))

;; Change the system while holding app state, theme id and layout size constant.
(doseq [mode [:dark :light]]
  (reset! (:appearance session) {:mode mode :checked 0})
  (let [base (get-in (theme/get-theme :ledger mode) [:surfaces :base])
        terminal (tui/render-headless session 24 4)
        frame (gui/render-headless session {:width 240 :height 64})]
    (assert (= base (get-in terminal [:grid 0 0 2])))
    (assert (= (theme/rgb->argb base) (ec.gfx/read-pixel (:fb frame) 230 4)))
    (assert (str/starts-with? (:text terminal) (name mode)))
    (assert (= (name mode) (get-in frame [:scene :texts 0 :text])) "invalidate the GUI view cache on change")
    (assert (= :ledger @(:theme session)))
    (assert (= {:mode :preview} @(:state session)))
    (assert (= [{:mode :preview}] (:stack @(:history session))))
    (assert (str/includes? (:css (portable/render-web-frame session)) media))))

(let [s (live/create-session {:view view :color-mode :dark :private-view true})]
  (assert (= :dark (appearance/native-mode s)))
  (assert (nil? @(:appearance s)) "a forced color does not call platform tools")
  (doseq [mode [:light :dark]]
    (swap! (:state s) assoc :color-mode mode)
    (let [css (:css (portable/render-web-frame s))]
      (assert (str/includes? css (str ":root{color-scheme:" (name mode))))
      (assert (not (str/includes? css media)))
      (assert (= mode (appearance/native-mode s)))))
  (swap! (:state s) assoc :color-mode :system)
  (assert (str/includes? (:css (portable/render-web-frame s)) media)))

(assert (= "system" (:mode (systems/appearance {} {}))))
(assert (= "dark" (:mode (systems/appearance {} {:theme "ledger" :mode "dark"}))))
(assert (= "light" (:mode (systems/appearance {:mode "light"} {:theme "ledger" :mode "dark"}))))

(look/deflook :test-variant :tag :button
  {:ink :text :line-b :normal :type :label
   [:variant :primary] {:surface :brand :ink :on-brand}
   [:variant :primary :on :focus] {:ring true}})
(let [system (-> systems/loom
                 (assoc :id :sample)
                 (assoc-in [:type :label] [600 16 1.5 "0" "none" :ui])
                 (assoc-in [:modes :light :surfaces :brand] "#183264")
                 (assoc-in [:modes :light :inks :on-brand] [1 0 0])
                 (assoc-in [:modes :light :lines :normal] "#603018"))
      s (live/create-session {:theme system :private-view true :color-mode :light :initial-focus :save
                              :view (fn [_] [:stack
                                             (parts/element :test-variant {:key :save :data-variant "primary"} "Save")
                                             (parts/element :test-variant {:key :exit :data-variant "plain"} "Exit")])})
      f (gui/render-headless s {:width 180 :height 82})
      [root save exit] (:nodes f)
      screen (tui/render-headless s 24 6)
      css (:css (portable/render-web-frame s))]
  (assert (get-in save [:ir :focus-ring?]))
  (assert (= 24 (:line-h save)) "the app's typography is used at measure and paint time")
  (assert (nil? (get-in exit [:ir :surface])) "variants of one part have separate cache entries")
  (assert (= (theme/rgb->argb [24 50 100]) (ec.gfx/read-pixel (:fb f) 12 3)))
  (assert (= (theme/rgb->argb [96 48 24]) (ec.gfx/read-pixel (:fb f) 12 24)))
  (assert (= [24 50 100] (get-in screen [:grid 0 0 2])))
  (assert (str/includes? (:text screen) "────"))
  (assert (str/includes? css "--s-brand:#183264"))
  (assert (str/includes? css "[data-variant=\"primary\"]")))
:ok
