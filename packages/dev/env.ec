{:name "dev"
 :paths ["src"]
 :deps {auth {:local/root "../auth"}
        apis {:local/root "../apis"}
        ec {:local/root "../ec"}
        compute {:local/root "../compute"}
        compiler {:local/root "../compiler"}
        datom {:local/root "../datom"}
        logic {:local/root "../logic"}
        ui {:local/root "../ui"}}
 :install {:standard ["bl/ask.ec.org"
                      "bl/oracle.ec.org"
                      "bl/source_imports.ec"
                      "code"
                      "dev"
                      "mcp"
                      "sci"
                      "vm/core.ec"
                      "vm/index.ec"
                      "vm/osenv.ec"
                      "vm/paths.ec"
                      "vm/ports.ec"]}}
