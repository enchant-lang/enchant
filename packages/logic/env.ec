{:name "logic"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["logic"
                      "logic.ec"
                      "oracle.ec"
                      "smt.ec"
                      "system"
                      "termination.ec"
                      "veritas"
                      "veritas.ec"
                      "z3.ec"
                      "z3corpus.ec"
                      "z3pool.ec"]}}
