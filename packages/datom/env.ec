{:name "datom"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        logic {:local/root "../logic"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["datahike"
                      "datalog"
                      "datom"
                      "datom.ec"
                      "logic/proof/request_record.ec"
                      "veritas/fault.ec"
                      "veritas/ledger.ec"]}}
