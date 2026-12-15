{:name "gen"
 :paths ["src" "lib"]
 :deps {gateway {:local/root "../gateway"}
        auth {:local/root "../auth"}
        datom {:local/root "../datom"}
        logic {:local/root "../logic"}
        ui {:local/root "../ui"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        dev {:local/root "../dev"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["src"]}}
