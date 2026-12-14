{:name "logic"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["logic"
                      "logic.ec"
                      "oracle.ec"
                      "smt.ec"
                      "veritas"
                      "veritas.ec"
                      "z3.ec"
                      "z3corpus.ec"
                      "z3pool.ec"
                      "system/core.ec"
                      "system/decide.ec"
                      "system/evidence.ec"
                      "system/formal.ec"
                      "system/gfp.ec"
                      "system/model.ec"
                      "system/prove.ec"
                      "system/smt.ec"
                      "system/step.ec"]}}
