{:name "dev"
 :paths ["src"]
 :deps {auth {:local/root "../auth"}
        integrations {:local/root "../integrations"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        compiler {:local/root "../compiler"}
        datom {:local/root "../datom"}
        logic {:local/root "../logic"}
        ui {:local/root "../ui"}}
 :install {:standard ["bl/ask.ec.org"
                      "bl/oracle.ec.org"
                      "code"
                      "dev"
                      "mcp"
                      "sci"
                      "vm/index.ec"
                      "vm/ports.ec"]}}
