{:name "auth"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        datom {:local/root "../datom"}
        compiler {:local/root "../compiler"}
        logic {:local/root "../logic"}}
 :install {:standard ["auth"
                      "auth.ec"
                      "credential"
                      "credential.ec"]}}
