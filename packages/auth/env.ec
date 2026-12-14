{:name "auth"
 :paths ["src" "lib"]
 :deps {ec {:local/root "../ec"}
        datom {:local/root "../datom"}
        compiler {:local/root "../compiler"}
        logic {:local/root "../logic"}}
 :install {:standard ["src"
                      "lib/credential"
                      "lib/credential.ec"]}}
