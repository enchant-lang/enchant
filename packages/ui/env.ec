{:name "ui"
 :paths ["src" "lib"]
 :deps {auth {:local/root "../auth"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        logic {:local/root "../logic"}
        datom {:local/root "../datom"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["lib/live/dev_pin_native.ec"
                      "lib/live/diff.ec"
                      "lib/live/epistemic.ec"
                      "lib/live/reactive_view.ec"
                      "lib/scene"
                      "src"
                      "lib/wry.ec"]}}
