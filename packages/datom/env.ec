{:name "datom"
 :paths ["src" "lib"]
 :deps {ec {:local/root "../ec"}
        logic {:local/root "../logic"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["lib/datahike"
                      "lib/datalog"
                      "src"
                      "lib/logic/proof/request_record.ec"
                      "lib/veritas/fault.ec"
                      "lib/veritas/ledger.ec"]}}
