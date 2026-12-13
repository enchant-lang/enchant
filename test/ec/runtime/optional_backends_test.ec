(ns ec.runtime.optional-backends-test
  (:require [wry] [code.embed :as embed] [nix.native :as nix] [ec.compute.ml.onnx]))

;; The native distribution has no Rustler loader. Probes must be safe to
;; call even when no optional SDK or model directory has been installed.
(assert (false? (wry/available?)))
(assert (false? (embed/available?)))
(assert (false? (nix/loaded?)))
(assert (= "bl_nix" (try (nix/missing!) nil (catch e (:crate (ex-data e))))))
(assert (contains? #{:worker :none} (ec.compute.ml.onnx/backend)))
(assert (= 42 (bl.json/decode "42")))
