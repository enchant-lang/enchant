; ui/layout/space.bl — closeness as a value, and a rendered tree checked against it.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; A screen is read before it is used, and it is read through a few laws of
; perception: things near each other belong together; things that look alike
; are alike; one thing stands out or nothing does. A design system usually
; leaves those to taste: a view picks `gap 12` here and `gap 16` there.
;
; In UI a look never states a distance. It states a RELATIONSHIP
; (ui.style.color/gap-order):
;
;   :tight     parts of one thing            a label and its control
;   :related   siblings in a group           the fields of one form
;   :group     groups in a section           a list and what follows it
;   :section   sections of a page
;
; and the system turns each into a size. Because closeness is data, a
; rendered tree can be CHECKED the way a contrast pair is checked:
;
;   :proximity  a container never spaces its children wider than the
;               container it sits in spaces its own. If it did, the eye would
;               group across the boundary: the inner things would read as
;               less related than the outer ones. What separates two
;               siblings is the gap AND their own padding along the flow,
;               when they have no ground: rows in a menu sit 0.5 apart, but
;               their words sit 4.5 apart. A sibling with a ground (a surface
;               or a line) encloses what it holds, and enclosure groups more
;               strongly than distance, so inside it the count starts again.
;   :emphasis   a region carries at most one loud paint (accent, solid). Two
;               loud things are zero loud things.
;
; `check` walks hiccup, so it runs on what a view actually returned: in a
; test, in a build, or on the page that is being looked at.
;
; Host-neutral.

(ns ui.layout.space
  (:require [ui.style :as look]
            [ui.style.color :as paint]))

(defn units
  "A gap as a number of units under `sys`: a relationship is looked up, a
   number is itself, anything else (raw CSS, nil) is unknown."
  [sys g]
  (cond (number? g) g
        (keyword? g) (get (:gaps sys) g)
        :else nil))

(defn- element? [x] (and (vector? x) (keyword? (first x))))
(defn- attrs-of [el] (if (and (> (count el) 1) (map? (nth el 1))) (nth el 1) {}))

(defn- children-of
  "An element's child elements, with child groups (a `for`, a `map`) spliced in."
  [el]
  (loop [cs (if (and (> (count el) 1) (map? (nth el 1))) (drop 2 el) (drop 1 el)) acc []]
    (if (empty? cs)
      acc
      (let [c (first cs)]
        (cond (element? c) (recur (rest cs) (conj acc c))
              (or (nil? c) (string? c) (number? c) (map? c)) (recur (rest cs) acc)
              :else (recur (concat c (rest cs)) acc))))))

(defn- kind-of [el]
  (let [p (get (attrs-of el) :data-part)] (if (nil? p) nil (keyword p))))

(defn- region? [kind] (= true (:region (look/meta-of kind))))

(defn- loud? [el] (= "accent-solid" (get (attrs-of el) :data-paint)))

(defn- along
  "A kind's padding along a flow, in units: top and bottom for a stack,
   left and right for a row. Unknown values count as nothing."
  [sys kind flow]
  (let [p (look/value kind #{} :pad)
        u (fn [x] (or (units sys x) 0))
        [t r b l] (cond (nil? p) [0 0 0 0]
                        (not (vector? p)) [p p p p]
                        (= 2 (count p)) [(nth p 0) (nth p 1) (nth p 0) (nth p 1)]
                        (= 3 (count p)) [(nth p 0) (nth p 1) (nth p 2) (nth p 1)]
                        :else [(nth p 0) (nth p 1) (nth p 2) (nth p 3)])]
    (if (contains? #{:row :wrap :inline} flow) (+ (u l) (u r)) (+ (u t) (u b)))))

(defn- ground? [kind]
  (let [s (look/value kind #{} :surface) l (look/value kind #{} :line)]
    (or (and (some? s) (not (= :none s))) (and (some? l) (not (= :none l))))))

(defn- walk
  "Depth-first over a tree. `outer` is {:kind :units} of the nearest ancestor
   that spaces two or more children; `region` is the nearest region, as
   {:path [kind …] :at [child-index …]}: two panels side by side have the same
   path and are still two regions, so a region is known by where it is.
   Returns {:findings [...] :loud {region count}}."
  [sys el path at outer region acc]
  (let [kind (kind-of el)
        ;; a ground encloses what it holds, wherever it sits: inside it the
        ;; count starts again, even when a wrapper of no kind stands between
        outer (if (and (some? kind) (look/kind? kind) (ground? kind)) nil outer)
        kids (children-of el)
        here (if (nil? kind) path (conj path kind))
        g (if (and (some? kind) (look/kind? kind)) (units sys (look/gap-of kind)) nil)
        ;; a gap of 0 separates by a rule or a ground, not by distance
        spaces (and (some? g) (> g 0) (> (count kids) 1))
        acc (if (and spaces (some? outer) (> g (:units outer)))
              (assoc acc :findings
                     (conj (:findings acc)
                           {:check :proximity :where here
                            :why (str (name kind) " spaces its children " g " units apart, inside "
                                      (name (:kind outer)) ", which spaces its own " (:units outer)
                                      ": the inner things read as less related than the outer ones")}))
              acc)
        region (if (and (some? kind) (region? kind)) {:path here :at at} region)
        acc (if (loud? el)
              (assoc acc :loud (assoc (:loud acc) region (inc (get (:loud acc) region 0))))
              acc)
        flow (if (some? kind) (look/value kind #{} :flow) nil)]
    (loop [i 0 ks kids a acc]
      (if (empty? ks)
        a
        (let [c (first ks)
              ck (kind-of c)
              ;; what this child is separated from its siblings by
              outer-c (cond (not spaces) outer
                            (and (some? ck) (look/kind? ck) (ground? ck)) nil
                            (and (some? ck) (look/kind? ck)) {:kind kind :units (+ g (along sys ck flow))}
                            :else {:kind kind :units g})]
          (recur (inc i) (rest ks) (walk sys c here (conj at i) outer-c region a)))))))

(defn check
  "The findings for a rendered tree under a system (default ui.style.color/loom):
   [{:check :proximity|:emphasis :where [kind …] :why \"…\"}], empty when the
   tree keeps both laws."
  ([tree] (check paint/loom tree))
  ([sys tree]
   (let [r (walk sys tree [] [] nil {:path [] :at []} {:findings [] :loud {}})]
     (vec (concat
            (:findings r)
            (map (fn [kv]
                   {:check :emphasis :where (:path (first kv))
                    :why (str (second kv) " accent-solid parts in one region: when everything is loud, nothing is")})
                 (filter (fn [kv] (> (second kv) 1)) (seq (:loud r)))))))))

(defn scale
  "The system's distances, nearest first: [{:name :units :px}]."
  ([] (scale paint/loom))
  ([sys]
   (mapv (fn [k] {:name k :units (get (:gaps sys) k) :px (* (:unit sys) (get (:gaps sys) k))})
         paint/gap-order)))
