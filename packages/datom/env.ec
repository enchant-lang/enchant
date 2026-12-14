{:name "datom"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        logic {:local/root "../logic"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["datahike"
                      "datalog"
                      "datalog-shape.ec"
                      "datom"
                      "datom.ec"]}}
