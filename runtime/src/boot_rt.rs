//! Track 2 + Production-Parity Verification Driver (`enchant-native boot-core <runtime/bootstrap/core.ec>`):
//!
//! Boots REAL `runtime/bootstrap/core.ec` (103 KB, 206 real Enchant definitions & macros!)
//! inside `enchant-native` and verifies **20 Semantic & Compiler Parity Gates**:
//!   1–14: Core language parity + native execution
//!   15:   `defprotocol` + `defrecord` + inline impl + `extend-type`
//!   16:   Full transducers (`transduce` + `comp` + `filter` + `map` + `take` + `reduced`)
//!   17:   3-arity `(into [] xform coll)` via booted `core.bl`
//!   18:   Cross-file `(require '[demo.ext :as ext :refer [triple]])` loading a real `.ec` file
//!   19:   Option C x86_64 Dynamic NaN-Boxed Copy-and-Patch stencils (vec, CHAMP map, closure, div0)
//!   20:   Real `aarch64` (ARM64) Copy-and-Patch stencil codegen & `BL rel26` verification

use crate::literate::load_source_bytes;
use crate::macro_eval::EvalRuntime;
use crate::mem::MemStats;
use crate::reader::{Reader, ReaderArena};
use std::fs;
use std::path::Path;
use std::time::Instant;

pub fn cmd_boot_core(core_bl_path: &Path) -> Result<(), String> {
    println!("=============================================================================");
    println!("  TRACK 2+: BOOTING REAL `runtime/bootstrap/core.ec` + 20 SEMANTIC PARITY GATES");
    println!("=============================================================================\n");

    let src = load_source_bytes(core_bl_path)?;
    let t0 = Instant::now();
    let mut r_arena = ReaderArena::new();
    let forms = Reader::read_all(&src, &mut r_arena).map_err(|e| e.msg)?;

    let mut rt = EvalRuntime::new(true);
    let env = crate::macro_eval::EnvFrame::default();
    let mut loaded_ok = 0usize;
    let mut skipped = 0usize;
    let mut skip_reasons: Vec<String> = Vec::new();

    for fid in &forms {
        let v = EvalRuntime::form_to_value(&src, &r_arena, *fid);
        match rt.eval_val(&v, &env) {
            Ok(_) => loaded_ok += 1,
            Err(e) => {
                skipped += 1;
                if skip_reasons.len() < 5 {
                    skip_reasons.push(e);
                }
            }
        }
    }
    let boot_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem_boot = MemStats::read_self();

    println!(
        "Booted {} ({} bytes): {}/{} top-level forms loaded ({} globals, {} live macros) in {:.2} ms | VmHWM={:.2} MB",
        core_bl_path.display(),
        src.len(),
        loaded_ok,
        forms.len(),
        rt.globals_len(),
        rt.macros_len(),
        boot_ms,
        mem_boot.hwm_mb()
    );
    if skipped > 0 {
        println!("  Note: {} forms skipped ({:?})", skipped, skip_reasons);
    }

    // Exercise the same macro environment as run, eval and installed images.
    let mut rt = EvalRuntime::new(true);
    rt.boot_standard_env(core_bl_path)?;

    fn run_gate(rt: &mut EvalRuntime, name: &str, code: &str, expected: &str) -> Result<(), String> {
        let val = rt.eval_source(code.as_bytes())?;
        let got = format!("{}", val);
        if got != expected {
            return Err(format!("GATE FAILED [{}]: got `{}`, expected `{}`", name, got, expected));
        }
        println!("  [PASS] {:<48} => {}", name, got);
        Ok(())
    }

    println!("\nRunning 20 Production Semantic & Compiler Parity Gates on booted `core.bl`:");
    run_gate(
        &mut rt,
        "1. Booted core.bl fns (pos-int?/not=/identity)",
        "[(identity 42) (pos-int? 5) (pos-int? -3) (neg-int? -7) (not= 1 2) (boolean? true)]",
        "[42 true false true true true]",
    )?;
    run_gate(
        &mut rt,
        "2. Booted core.bl macros (when/cond/if-let)",
        "(let [a (when true 10) b (when-not false 20) c (if-let [x 12] (+ x 3) 0)] (+ a b c))",
        "45",
    )?;
    run_gate(
        &mut rt,
        "3. Exact 30+ digit BigInt (+ / *)",
        "(+ (* 123456789012345678901234567890 2) 10)",
        "246913578024691357802469135790",
    )?;
    run_gate(
        &mut rt,
        "4. Clojure Numeric Tower (Ratio, Decimal, = vs ==)",
        "[(= 1 1.0) (== 1 1.0 1N 1M 2/2) (= 5/6 (+ 1/2 1/3)) (+ 0.10M 0.20M)]",
        "[false true true 0.30M]",
    )?;
    run_gate(
        &mut rt,
        "5. Infinite LazySeq (take 6 (drop 10 iterate))",
        "(vec (take 6 (drop 10 (iterate inc 0))))",
        "[10 11 12 13 14 15]",
    )?;
    run_gate(
        &mut rt,
        "6. Multi-arity defn + :when guards",
        "(defn classify ([n] :when (> n 0) :pos) ([n] :when (< n 0) :neg) ([_] :zero) ([a b] (+ a b)))
         [(classify 5) (classify -2) (classify 0) (classify 10 32)]",
        "[:pos :neg :zero 42]",
    )?;
    run_gate(
        &mut rt,
        "7. Map (:keys/:or/:as) + nested vec destruct",
        "(let [{:keys [x y] :or {y 10} :as m} {:x 5} [a [b c] & rest] [1 [2 3] 4 5]]
           [x y (get m :x) a b c (count rest)])",
        "[5 10 5 1 2 3 2]",
    )?;
    run_gate(
        &mut rt,
        "8. Callability-based local/global dispatch",
        "(defn choose [x] [:global x])
         [(let [choose (fn [x] [:local x])] (choose 1))
          (let [choose 7] (choose 1))
          (let [choose (fn [x y] [:local x y])] (choose 1))]",
        "[[:local 1] [:global 1] [:global 1]]",
    )?;
    run_gate(
        &mut rt,
        "9. try/catch/finally + ex-info/ex-data",
        "(let [log (atom 0)
               res (try (throw (ex-info \"boom\" {:code 42}))
                     (catch e [(ex-message e) (:code (ex-data e))])
                     (finally (swap! log inc)))]
           [res @log])",
        "[[boom 42] 1]",
    )?;
    run_gate(
        &mut rt,
        "10. Booted core.bl nested map (assoc-in/get-in)",
        "(let [m (assoc-in {:a {:b 1}} [:a :c] 41)] (+ (get-in m [:a :b]) (get-in m [:a :c])))",
        "42",
    )?;
    run_gate(
        &mut rt,
        "11. Early-exit reduce with (reduced x)",
        "(reduce (fn [acc x] (if (> acc 10) (reduced acc) (+ acc x))) 0 [2 4 6 8 100])",
        "12",
    )?;
    run_gate(
        &mut rt,
        "12. Multimethods (defmulti / defmethod)",
        "(defmulti area :shape)
         (defmethod area :square [s] (* (:side s) (:side s)))
         (defmethod area :rect [r] (* (:w r) (:h r)))
         (defmethod area :default [_] 0)
         [(area {:shape :square :side 6}) (area {:shape :rect :w 4 :h 5}) (area {:shape :other})]",
        "[36 20 0]",
    )?;
    run_gate(
        &mut rt,
        "13. Threading (-> / ->>) with booted core fns",
        "[(-> 10 (+ 5) (* 2) (- 3)) (->> [1 2 3 4 5] (filter (fn [x] (> x 2))) (map (fn [x] (* x 10))) (reduce + 0))]",
        "[27 120]",
    )?;

    run_gate(
        &mut rt,
        "14. Native macro expansion and branch execution",
        "(let [score (fn [x] (when (> x 0) (cond (< x 10) (+ x 100) :else (* x 2))))]
           [(score 5) (score 25) (score -1)])",
        "[105 50 nil]",
    )?;

    // 15. Protocols & Records (`defprotocol` + `defrecord` inline impl + `extend-type`)
    run_gate(
        &mut rt,
        "15. Protocols & Records (defprotocol/defrecord)",
        "(defprotocol Describable (describe [this prefix]))
         (defrecord Point [x y]
           Describable
           (describe [this prefix] (str prefix \":(\" (:x this) \",\" (:y this) \")\")))
         (extend-type :int Describable (describe [this prefix] (str prefix \"#\" this)))
         [(describe (->Point 3 4) \"pt\") (describe (map->Point {:x 7 :y 9}) \"m\") (describe 42 \"n\")]",
        "[pt:(3,4) m:(7,9) n#42]",
    )?;

    // 16. Full Transducers (`transduce` + `comp` + `filter` + `map` + `take` with early `reduced`)
    run_gate(
        &mut rt,
        "16. Transducers (transduce + comp + take)",
        "(transduce (comp (filter odd?) (map (fn [x] (* x 10))) (take 3)) + 0 [1 2 3 4 5 6 7 8 9])",
        "90",
    )?;

    // 17. 3-arity `(into [] xform coll)` through booted `core.bl`
    run_gate(
        &mut rt,
        "17. 3-arity (into [] xform coll) via core.bl",
        "(into [] (comp (map inc) (filter even?)) [1 2 3 4 5])",
        "[2 4 6]",
    )?;

    // 18. Cross-file `(require '[demo.ext :as ext :refer [triple]])` from a real `.ec` module on disk
    let tmp_ns_root = std::env::temp_dir().join(format!("enchant-require-{}-{}", std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    fs::create_dir(&tmp_ns_root).map_err(|e| e.to_string())?;
    let demo_dir = tmp_ns_root.join("demo");
    fs::create_dir(&demo_dir).map_err(|e| e.to_string())?;
    fs::write(
        demo_dir.join("ext.ec"),
        "(ns demo.ext)\n(defn add10 [x] (+ x 10))\n(defn triple [x] (* x 3))\n",
    )
    .map_err(|e| e.to_string())?;
    rt.add_load_path(tmp_ns_root.to_path_buf());
    run_gate(
        &mut rt,
        "18. Cross-file (require '[demo.ext :as :refer])",
        "(require '[demo.ext :as ext :refer [triple]])
         [(ext/add10 5) (triple 14)]",
        "[15 42]",
    )?;
    let _ = fs::remove_dir_all(tmp_ns_root);

    // 19. Option C x86_64 Dynamic NaN-Boxed Copy-and-Patch Stencils (vec, CHAMP map, closure, div0)
    let dyn_msg = crate::jit_cnp::verify_cnp_dynamic_stencils()?;
    println!("  [PASS] {:<48} => {}", "19. Option C x86_64 Dynamic C&P Stencils", dyn_msg);

    // 20. Real `aarch64` (ARM64) Copy-and-Patch Stencil Backend & `BL rel26` Verification
    let arm_msg = crate::jit_cnp_arm64::verify_arm64_stencils()?;
    println!("  [PASS] {:<48} => {}", "20. ARM64 (aarch64) Copy-and-Patch Backend", arm_msg);

    let mem_final = MemStats::read_self();
    println!(
        "\nALL 20 PRODUCTION SEMANTIC & COMPILER PARITY GATES PASSED! | Final VmHWM={:.2} MB | VmRSS={:.2} MB",
        mem_final.hwm_mb(),
        mem_final.rss_mb()
    );
    Ok(())
}
