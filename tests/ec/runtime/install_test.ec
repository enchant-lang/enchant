(ns install-test (:require [dev.install :as install]))

(def homes {:home "/home/test" :xdg-bin "/x/bin" :xdg-data "/data"})
(assert (= {:bin "/x/bin" :share "/data" :man "/data/man/man1/ec.1"} (install/plan homes)))
(assert (= "/override" (:bin (install/plan (assoc homes :install-dir "/override")))))
(assert (= "/opt/ec/share" (:share (install/plan (assoc homes :prefix "/opt/ec")))))
(assert (= "/tmp/stage/share" (:share (install/plan (assoc homes :dir "/tmp/stage/bin")))))
(assert (nil? (:share (install/plan (assoc homes :dir "/tmp/flat-dir")))))
(assert (= "/home/test/.local/bin" (:bin (install/plan {:home "/home/test"}))))
(assert (= ["install" "--json" "--prefix" "/stage dir" "--self"]
           (install/install-args {:target :self :prefix "/stage dir"})))
(assert (= ["install" "--json" "--name" "demo" "example.ec"]
           (install/install-args {:target "example.ec" :name "demo"})))
(assert (= :invalid (try (install/install-args {:target "--self"}) (catch _ :invalid))))
(let [result (ec.data.json/decode (install/receipt true "ec" "v1" "bin/ec" nil nil 100 false 12.5))]
  (assert (= "bin/ec" (get result "bin")))
  (assert (nil? (get result "share")))
  (assert (= 12.5 (get result "build_ms"))))
