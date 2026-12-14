//! Regressions found while building ecvm (the Enchant hypervisor). Each test
//! runs a small Enchant program through the real binary and checks stdout.

use std::process::Command;

fn run(src: &str) -> String {
    let dir = std::env::temp_dir().join(format!("ec-lang-reg-{}-{}", std::process::id(), src.len()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("t.ec");
    std::fs::write(&file, src).unwrap();
    let out = Command::new(env!("CARGO_BIN_EXE_enchant-native"))
        .env("ENCHANT_CORE", concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/bootstrap/core.ec"))
        .args(["run", file.to_str().unwrap()])
        .output()
        .expect("run enchant-native");
    let _ = std::fs::remove_dir_all(&dir);
    assert!(out.status.success(), "program failed: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap()
}

#[test]
fn bit_ops_fold_every_argument() {
    let out = run("(defn f [a b c d] (bit-or a b c d))\n\
                   (println (bit-or 1 2 4 8) (f 1 2 4 8) (bit-and 0xff 0xf0 0x30) (bit-xor 1 2 4))");
    assert_eq!(out.trim(), "15 15 48 7");
}

#[test]
fn format_honours_width_flags_and_precision() {
    let out = run(r#"(println (format "[%08x] [%-4s] [%4s] [%+d] [%5.2f] [%#x] [%03d]" 255 "ab" "ab" 5 3.14159 255 7))"#);
    assert_eq!(out.trim(), "[000000ff] [ab  ] [  ab] [+5] [ 3.14] [0xff] [007]");
}

#[test]
fn count_of_bytes_is_their_length_and_strings_count_characters() {
    let out = run(r#"(println (count (ec.data.bytes/pack [:u8 1 :u8 2 :u32 3])) (count "héllo"))"#);
    assert_eq!(out.trim(), "6 5");
}

#[test]
fn from_iolist_realizes_lazy_sequences() {
    let out = run("(println (ec.data.bytes/size (ec.data.bytes/from-iolist (map (fn [i] (ec.data.bytes/pack [:u64 i])) (range 4)))))");
    assert_eq!(out.trim(), "32");
}

#[test]
fn threading_inside_map_and_set_literals_survives_promotion() {
    // The bytecode tier expands macros before compiling; map and set literals
    // used to keep a raw `->>`, which then ran as a function call.
    let out = run("(defn f [m] (let [st m] {:v (->> (vals st) (sort-by :id) (mapv :id)) :s #{(-> 1 inc)}}))\n\
                   (dotimes [_ 6] (println (f {:a {:id 2} :b {:id 1}})))");
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines.len(), 6);
    assert!(lines.iter().all(|l| l.contains(":v [1 2]") && l.contains("#{2}")), "{}", out);
}

#[test]
fn struct_pack_round_trips() {
    let out = run("(let [b (ec.data.bytes/pack [:u32 7 :u64 -1 :u16 513 :pad-to 16])]\n\
                   (println (ec.data.bytes/size b) (ec.data.bytes/unpack b 0 [:u32 :u64 :u16]) (ec.data.bytes/i32 b 4)))");
    assert_eq!(out.trim(), "16 [7 -1 513] -1");
}

#[test]
#[cfg(target_os = "linux")]
fn guest_memory_is_bounds_checked() {
    let out = run("(let [m (ec.kvm/mem-new 4096)]\n\
                   (ec.kvm/mem-put-u32! m 8 0xdeadbeef)\n\
                   (println (ec.kvm/mem-u32 m 8))\n\
                   (println (try (ec.kvm/mem-u32 m 4094) :read (catch e :refused))))");
    assert_eq!(out.trim(), "3735928559\n:refused");
}

#[test]
fn regex_split_keeps_its_result_after_the_bytecode_tier_compiles_it() {
    // The tier compiled String/split as a text split, so the fourth call of
    // a function splitting on a regex returned the input unsplit.
    let out = run(r#"(defn words [s] (String/split s (Regex/compile! "\\s+")))
(defn literal [s] (String/split s #"\s+"))
(println (pr-str (mapv (fn [_] [(words "a  b c") (literal "x  y")]) (range 6))))"#);
    let call = r#"[["a" "b" "c"] ["x" "y"]]"#;
    assert_eq!(out.trim(), format!("[{}]", vec![call; 6].join(" ")));
}

#[test]
fn table_keys_holding_maps_or_sets_stay_distinct() {
    // Term order compared maps by size alone, so ETS treated every
    // same-sized map as one key and returned the first row stored.
    let out = run(r#"(ets/new :keys (to-list [:set :public :named_table]))
(defn row [k v] (ets/insert :keys (ec.core.collections.tuple/from-list (to-list [k v]))))
(row ["pk" {:a 1}] 1) (row ["pk" {:a 2}] 2) (row ["pk" {:b 1}] 3)
(row #{1} 4) (row #{2} 5)
(println (pr-str [(ets/info :keys :size) (count (ets/lookup :keys ["pk" {:a 2}])) (count (ets/lookup :keys ["pk" {:a 3}])) (count (ets/lookup :keys #{3}))]))"#);
    assert_eq!(out.trim(), "[5 1 0 0]");
}
