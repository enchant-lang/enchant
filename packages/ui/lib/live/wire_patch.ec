(ns live.wire-patch
  "Layer 2: Wire-Compiled Reactive Slot Patching (Frontier 1).
   Bypasses both HTML serialization and Virtual DOM diffing on live updates.

   A compiled view template sends its static skeleton ONCE to the client.
   Subsequent ΔDB transactions stream escaped, compact slot patches
   `(op, row-id, hole-idx, val)` straight from `datom.change.dbsp` deltas to a
   ~45-line zero-dependency browser slot-array updater."
  (:require [clojure.string :as str]))

(defn- escape-wire-val
  "Escape wire delimiters (`\\`, `|`, `\\n`) so arbitrary text never corrupts frames."
  [s]
  (let [n (count s)]
    (loop [i 0 dirty? false]
      (if (>= i n)
        (if (not dirty?)
          s
          (loop [j 0 acc []]
            (if (>= j n)
              (apply str acc)
              (let [ch (subs s j (+ j 1))]
                (cond
                  (= ch "\\") (recur (+ j 1) (conj acc "\\\\"))
                  (= ch "|")  (recur (+ j 1) (conj acc "\\p"))
                  (= ch "\n") (recur (+ j 1) (conj acc "\\n"))
                  :else       (recur (+ j 1) (conj acc ch)))))))
        (let [ch (subs s i (+ i 1))]
          (if (or (= ch "\\") (= ch "|") (= ch "\n"))
            (recur n true)
            (recur (+ i 1) false)))))))

(defn compile-wire-template
  "Compile a row view spec `{:id name :tag :tr :holes [{:attr :title :class ...} ...]}`
   into a wire-patch descriptor with:
     - `:template-id` — stable string id
     - `:skeleton-html` — sent once per client session
     - `:attr->hole` — O(1) map from Datom attribute kw to integer hole index
     - `:read-set` — set of observed Datom attributes (integrates with `live.socket`)
     - `:hole-count` — number of dynamic slots per row."
  [{:keys [id tag holes] :or {tag :div}}]
  (let [tag-s (name tag)
        nh (count holes)
        attr->hole
        (loop [i 0 acc {}]
          (if (>= i nh)
            acc
            (recur (+ i 1) (assoc acc (:attr (nth holes i)) i))))
        read-set (set (keys attr->hole))
        skeleton-parts
        (loop [i 0 acc [(str "<" tag-s " data-ec-row=\"\">")]]
          (if (>= i nh)
            (conj acc (str "</" tag-s ">"))
            (let [h (nth holes i)
                  cls (or (:class h) "ec-slot")]
              (recur (+ i 1)
                     (conj acc (str "<span class=\"" cls "\" data-ec-slot=\"" i "\"></span>"))))))]
    {:wire/template true
     :template-id (str (or id "tpl") "-v1")
     :skeleton-html (apply str skeleton-parts)
     :attr->hole attr->hole
     :read-set read-set
     :hole-count nh}))

(defn compile-from-dual-view
  "Derive a Frontier 1 wire template automatically from a `defview` / `dual-view`
   descriptor's statically inferred `:read-set`."
  [dual-view id]
  (let [attrs (vec (or (:read-set dual-view) []))
        holes (loop [i 0 n (count attrs) acc []]
                (if (>= i n)
                  acc
                  (let [a (nth attrs i)]
                    (recur (+ i 1) n (conj acc {:attr a :class (str "ec-" (name a))})))))]
    (compile-wire-template {:id (or id "dual-wire") :tag :div :holes holes})))

(defn wire-view-result?
  "True iff `v` is a `{:live/wire-view tpl :items [...]}` route return map."
  [v]
  (and (map? v) (some? (:live/wire-view v))))

(defn encode-slot-patches
  "Encode a batch of Datom deltas `[[eid attr val added?] ...]` into escaped
   compact wire slot-patch frames. Only deltas touching an attribute in
   `:attr->hole` emit a patch; irrelevant attributes produce 0 bytes.

   Wire format (newline-delimited compact opcodes):
     `S|<eid>|<hole-idx>|<escaped-val>`   — set slot text
     `R|<eid>`                            — retract/remove row"
  [wire-tpl deltas]
  (let [attr->hole (:attr->hole wire-tpl)
        n (count deltas)
        buf
        (loop [i 0 acc []]
          (if (>= i n)
            acc
            (let [d (nth deltas i)
                  eid (nth d 0)
                  attr (nth d 1)
                  val (nth d 2)
                  added? (nth d 3)]
              (if (not added?)
                (if (nil? val)
                  (recur (+ i 1) (conj acc (str "R|" eid "\n")))
                  (let [hole (get attr->hole attr)]
                    (if (nil? hole)
                      (recur (+ i 1) acc)
                      (recur (+ i 1) (conj acc (str "S|" eid "|" hole "|\n"))))))
                (let [hole (get attr->hole attr)]
                  (if (nil? hole)
                    (recur (+ i 1) acc)
                    (let [raw-s (if (keyword? val) (name val) (str val))
                          esc-s (escape-wire-val raw-s)]
                      (recur (+ i 1)
                             (conj acc (str "S|" eid "|" hole "|" esc-s "\n"))))))))))]
    (apply str buf)))

(defn encode-slot-patches-batch
  "Encode deltas and return `{:frame str :bytes n :ops k}` for telemetry."
  [wire-tpl deltas]
  (let [frame (encode-slot-patches wire-tpl deltas)
        ops (loop [i 0 n (count frame) c 0]
              (if (>= i n)
                c
                (recur (+ i 1) n (if (= (subs frame i (+ i 1)) "\n") (+ c 1) c))))]
    {:frame frame
     :bytes (count frame)
     :ops ops}))

(defn items->initial-deltas
  "Convert initial entity maps into assert deltas for wire-mount hydration."
  [wire-tpl items id-kw]
  (let [attrs (vec (keys (:attr->hole wire-tpl)))
        na (count attrs)
        ni (count items)]
    (loop [i 0 acc []]
      (if (>= i ni)
        acc
        (let [item (nth items i)
              eid (get item (or id-kw :id))
              next-acc
              (loop [j 0 out acc]
                (if (>= j na)
                  out
                  (let [a (nth attrs j)
                        v (get item a)]
                    (if (nil? v)
                      (recur (+ j 1) out)
                      (recur (+ j 1) (conj out [eid a v true]))))))]
          (recur (+ i 1) next-acc))))))

(def browser-runtime-js
  "Minimal zero-dependency browser slot-array runtime (~45 lines).
   Hydrates a template skeleton once, then applies incoming escaped wire frames
   directly to DOM textContent without HTML parsing or VDOM diffing."
  "(() => {
  if (window.__ecWirePatch) return;
  const rows = new Map();
  let tplEl = null;
  const unesc = (s) => s.indexOf('\\\\') === -1 ? s : s.replace(/\\\\([\\\\pn])/g, (_, c) => c === 'p' ? '|' : c === 'n' ? '\\n' : '\\\\');
  window.__ecWireMount = (root, skeletonHtml) => {
    const t = document.createElement('template');
    t.innerHTML = skeletonHtml;
    tplEl = t.content.firstElementChild;
    root.__ecRows = rows;
  };
  window.__ecWirePatch = (root, frame) => {
    const lines = frame.split('\\n');
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (!line) continue;
      const p1 = line.indexOf('|');
      const op = line.slice(0, p1);
      if (op === 'R') {
        const eid = line.slice(p1 + 1);
        const rec = rows.get(eid);
        if (rec) { rec.el.remove(); rows.delete(eid); }
      } else if (op === 'S') {
        const p2 = line.indexOf('|', p1 + 1);
        const p3 = line.indexOf('|', p2 + 1);
        const eid = line.slice(p1 + 1, p2);
        const hole = line.slice(p2 + 1, p3) | 0;
        const val = unesc(line.slice(p3 + 1));
        let rec = rows.get(eid);
        if (!rec) {
          const el = tplEl.cloneNode(true);
          el.dataset.ecRow = eid;
          const slots = Array.from(el.querySelectorAll('[data-ec-slot]'));
          rec = { el, slots };
          rows.set(eid, rec);
          root.appendChild(el);
        }
        const slot = rec.slots[hole];
        if (slot && slot.textContent !== val) slot.textContent = val;
      }
    }
  };
})();")

(defn render-wire-mount-html
  "Render initial SSR container + embedded wire-patch runtime + skeleton for a
   `{:live/wire-view tpl :items [...] :id-kw :id}` route result."
  [wire-tpl items id-kw]
  (let [tid (:template-id wire-tpl)
        init-frame (encode-slot-patches wire-tpl (items->initial-deltas wire-tpl items id-kw))]
    (str "<div class=\"ec-wire-root\" data-ec-wire-tpl=\"" tid "\"></div>"
         "<script>" browser-runtime-js "</script>"
         "<script>(function(){var r=document.querySelector('[data-ec-wire-tpl=\"" tid "\"]');"
         "if(r&&window.__ecWireMount){window.__ecWireMount(r," (pr-str (:skeleton-html wire-tpl)) ");"
         "window.__ecWirePatch(r," (pr-str init-frame) ");}})();</script>")))

;; ---------------------------------------------------------------------------
;; Frontier 1 Deep: Bi-Directional Wire Decoding & Offline Slot CRDTs
;; ---------------------------------------------------------------------------

(defn- unescape-wire-val
  "Reverse `escape-wire-val` (`\\` -> `\`, `\p` -> `|`, `\n` -> newline)."
  [s]
  (let [n (count s)]
    (loop [i 0 acc []]
      (if (>= i n)
        (apply str acc)
        (let [ch (subs s i (+ i 1))]
          (if (and (= ch "\\") (< (+ i 1) n))
            (let [nxt (subs s (+ i 1) (+ i 2))]
              (cond
                (= nxt "p")  (recur (+ i 2) (conj acc "|"))
                (= nxt "n")  (recur (+ i 2) (conj acc "\n"))
                (= nxt "\\") (recur (+ i 2) (conj acc "\\"))
                :else        (recur (+ i 2) (conj acc nxt))))
            (recur (+ i 1) (conj acc ch))))))))

(defn- parse-int-str [s]
  (let [n (count s)]
    (if (= n 0)
      0
      (loop [i 0 acc 0]
        (if (>= i n)
          acc
          (let [d (get {"0" 0 "1" 1 "2" 2 "3" 3 "4" 4 "5" 5 "6" 6 "7" 7 "8" 8 "9" 9}
                       (subs s i (+ i 1)))]
            (if (nil? d) acc (recur (+ i 1) (+ (* acc 10) d)))))))))

(defn decode-slot-patches
  "Decode an escaped wire-patch frame back into canonical Datom deltas
   `[[eid attr val added?] ...]`. Enables bi-directional client -> server
   slot edits and offline-first sync without JSON or a client framework."
  [wire-tpl frame]
  (let [hole->attr (reduce (fn [m [a h]] (assoc m h a)) {} (:attr->hole wire-tpl))
        lines (str/split frame "\n")
        nl (count lines)]
    (loop [i 0 out []]
      (if (>= i nl)
        out
        (let [line (nth lines i)]
          (if (or (nil? line) (= (count line) 0))
            (recur (+ i 1) out)
            (let [parts (str/split line "\\|")
                  op (nth parts 0)]
              (cond
                (and (= op "R") (>= (count parts) 2))
                (recur (+ i 1) (conj out [(parse-int-str (nth parts 1)) :db/retract nil false]))

                (and (= op "S") (>= (count parts) 4))
                (let [eid (parse-int-str (nth parts 1))
                      hole (parse-int-str (nth parts 2))
                      attr (get hole->attr hole)
                      val (unescape-wire-val (nth parts 3))]
                  (if attr
                    (recur (+ i 1) (conj out [eid attr val true]))
                    (recur (+ i 1) out)))

                :else
                (recur (+ i 1) out)))))))))

(defn merge-offline-slot-crdt
  "Attribute-level LWW CRDT merge of offline client slot deltas against
   concurrent server deltas. Disjoint `(eid, attr)` edits preserve both;
   same `(eid, attr)` resolves by `:client-wins` or `:server-wins`."
  ([server-deltas client-deltas] (merge-offline-slot-crdt server-deltas client-deltas :client-wins))
  ([server-deltas client-deltas policy]
   (let [idx (fn [ds]
               (loop [i 0 n (count ds) m {}]
                 (if (>= i n) m
                   (let [d (nth ds i)]
                     (recur (+ i 1) n (assoc m [(nth d 0) (nth d 1)] d))))))
         sm (idx server-deltas)
         cm (idx client-deltas)
         merged (if (= policy :server-wins) (merge cm sm) (merge sm cm))]
     (vec (vals merged)))))
