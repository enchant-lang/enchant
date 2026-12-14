{:name "ui"
 :paths ["src" "lib"]
 :deps {auth {:local/root "../auth"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        datom {:local/root "../datom"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["lib/live/diff.ec"
                      "lib/scene"
                      "src"
                      "lib/wry.ec"]}}
