{:name "apis"
 :paths ["src"]
 :deps {compiler {:local/root "../compiler"}
        ec {:local/root "../ec"}
        auth {:local/root "../auth"}
        datom {:local/root "../datom"}
        logic {:local/root "../logic"}}
 :install {:standard ["files.ec"
                      "msg.ec"
                      "apis"
                      "apis.ec"]}}
