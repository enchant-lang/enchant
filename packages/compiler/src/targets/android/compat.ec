;; The Android image uses a keyword for legacy module references.
(ns compiler.targets.android.compat)

(ns BeamLisp.Emit)
(defn module_for [ns-str] (keyword (str ns-str)))
