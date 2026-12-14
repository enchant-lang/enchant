{:name "ui"
 :paths ["src"]
 :deps {auth {:local/root "../auth"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        datom {:local/root "../datom"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["live/diff.ec"
                      "live/edit"
                      "scene"
                      "ui"
                      "ui.ec"
                      "wry.ec"]}}
