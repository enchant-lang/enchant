{:name "logic"
 :paths ["src" "lib"]
 :deps {ec {:local/root "../ec"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["src"
                      "lib/oracle.ec"
                      "lib/smt.ec"
                      "lib/veritas"
                      "lib/veritas.ec"
                      "lib/z3.ec"
                      "lib/z3corpus.ec"
                      "lib/z3pool.ec"
                      "lib/system/core.ec"
                      "lib/system/decide.ec"
                      "lib/system/evidence.ec"
                      "lib/system/formal.ec"
                      "lib/system/gfp.ec"
                      "lib/system/model.ec"
                      "lib/system/prove.ec"
                      "lib/system/smt.ec"
                      "lib/system/step.ec"]}}
