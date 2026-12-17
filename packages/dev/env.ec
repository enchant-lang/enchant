{:name "dev"
 :paths ["src" "lib"]
 :deps {auth {:local/root "../auth"}
        gateway {:local/root "../gateway"}
        integrations {:local/root "../integrations"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        compiler {:local/root "../compiler"}
        datom {:local/root "../datom"}
        logic {:local/root "../logic"}
        rig {:local/root "../rig"}
        ui {:local/root "../ui"}}
 :install {:standard ["lib/bl/ask.ec.org"
                      "lib/bl/oracle.ec.org"
                      "lib/code"
                      "src"
                      "lib/mcp"
                      "lib/sci"
                      "lib/vm/index.ec"
                      "lib/vm/ports.ec"]}}
