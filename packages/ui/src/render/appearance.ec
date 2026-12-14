;; A desktop preference belongs to the viewer, independent of the design system.
(ns ^:native ui.render.appearance
  (:require [clojure.string :as str]
            [ui.style.systems :as systems]))

(defn- command [program args]
  (try (let [[out status] (ec.sys/cmd program args)]
         (when (zero? status) (str/trim out)))
       (catch _ nil)))

(defn- portal [run method]
  (let [service "org.freedesktop.portal.Desktop"
        path "/org/freedesktop/portal/desktop"
        interface "org.freedesktop.portal.Settings"
        group "org.freedesktop.appearance"
        key "color-scheme"
        ;; ReadOne returns one variant, older portals wrap Read in a second one.
        value (or (when-let [out (run "gdbus" ["call" "--session" "--timeout" "1"
                                                "--dest" service "--object-path" path
                                                "--method" (str interface "." method) group key])]
                    (second (re-find #"uint32 ([012])>" out)))
                  (when-let [out (run "busctl" ["--user" "--timeout=1s" "call" service path
                                                 interface method "ss" group key])]
                    (second (re-find #"u ([012])$" out))))]
    (case value "1" :dark "2" :light "0" :default nil)))

(defn detect
  "Read the native desktop preference. No preference on a headless host
   leaves the choice to the design system. The browser never calls this."
  ([] (detect (ec.system/info :system_architecture) command))
  ([arch run]
   (cond
     (str/ends-with? arch "-macos")
     ;; The global key is absent in light mode.
     (if (= "Dark" (run "/usr/bin/defaults" ["read" "-g" "AppleInterfaceStyle"])) :dark :light)
     (str/ends-with? arch "-linux")
     (let [choice (or (portal run "ReadOne") (portal run "Read"))]
       (if (contains? #{:dark :light} choice) choice
         (case (run "gsettings" ["get" "org.gnome.desktop.interface" "color-scheme"])
           "'prefer-dark'" :dark
           "'prefer-light'" :light
           "'default'" :light
           nil))))))

(defn preference [session]
  (let [mode (or (:color-mode @(:state session)) (:color-mode session))]
    (if (contains? #{:light :dark} mode) mode :system)))

(defn native-mode
  "The first native frame reads once. All subsequent frames share the result."
  [session]
  (let [mode (preference session)]
    (if (not= :system mode) mode
      (let [cache (:appearance session)
            current (or @cache (reset! cache {:mode (detect) :checked (ec.core.time/monotonic)}))]
        (or (:mode current) (:mode (systems/by-id @(:theme session))) :dark)))))

(defn poll!
  "Called by the native event loop. Keep slow desktop queries off the input
   path, and invalidate attached surfaces only when the preference changes."
  [session]
  (let [cache (:appearance session)
        previous @cache
        now (ec.core.time/monotonic)]
    (when (and (:checked previous) (>= (- now (:checked previous)) 5000))
      (if (= :system (preference session))
        (do (reset! cache (dissoc previous :checked))
            (ec.system.process/spawn
              (fn []
                (let [mode (detect)]
                  (reset! cache {:mode mode :checked (ec.core.time/monotonic)})
                  (when (not= mode (:mode previous)) ((:notify! session)))))))
        (reset! cache nil)))))
