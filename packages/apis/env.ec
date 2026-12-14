{:name "apis"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        auth {:local/root "../auth"}
        datom {:local/root "../datom"}
        logic {:local/root "../logic"}}
 :install {:standard ["files.ec" "msg.ec" "apis"
                      "apis.ec"]}}
