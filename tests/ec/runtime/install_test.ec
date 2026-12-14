(ns install-test (:require [dev.install :as install]))

(def homes {:home "/home/test" :xdg-bin "/x/bin" :xdg-data "/data"})
(assert (= {:bin "/x/bin" :share "/data" :man "/data/man/man1/ec.1"} (install/plan homes)))
(assert (= "/override" (:bin (install/plan (assoc homes :install-dir "/override")))))
(assert (= "/opt/ec/share" (:share (install/plan (assoc homes :prefix "/opt/ec")))))
(assert (= "/tmp/stage/share" (:share (install/plan (assoc homes :dir "/tmp/stage/bin")))))
(assert (nil? (:share (install/plan (assoc homes :dir "/tmp/flat-dir")))))
(assert (= "/home/test/.local/bin" (:bin (install/plan {:home "/home/test"}))))
