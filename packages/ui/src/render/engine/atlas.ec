(ns ui.render.engine.atlas
  "Pure-Enchant 2D shelf texture atlas packer shared across FreeType glyph atlases,
   UI icons, and HD-2D normal-mapped sprite sheets.")

(defn create-atlas
  "Create an empty `[w h]` texture atlas allocator with `pad` pixels between rects."
  ([w h] (create-atlas w h 1))
  ([w h pad]
   {:w (int w) :h (int h) :pad (int pad)
    :cursor-x (int pad) :cursor-y (int pad) :shelf-h 0
    :entries {}}))

(defn pack
  "Allocate `[rw rh]` for `key` in `atlas`. Returns `[atlas' entry]` where `entry`
   is `{:x :y :w :h :uv [u0 v0 u1 v1]}` or `nil` if the atlas is full."
  [atlas key rw rh]
  (if-let [existing (get-in atlas [:entries key])]
    [atlas existing]
    (let [rw (max 1 (int rw))
          rh (max 1 (int rh))
          pad (:pad atlas)
          aw (:w atlas)
          ah (:h atlas)
          cx (:cursor-x atlas)
          cy (:cursor-y atlas)
          sh (:shelf-h atlas)
          [nx ny nsh] (if (<= (+ cx rw pad) aw)
                        [cx cy (max sh rh)]
                        [pad (+ cy sh pad) rh])]
      (if (or (> (+ nx rw pad) aw) (> (+ ny rh pad) ah))
        [atlas nil]
        (let [entry {:x nx :y ny :w rw :h rh
                     :uv [(/ (double nx) (double aw))
                          (/ (double ny) (double ah))
                          (/ (double (+ nx rw)) (double aw))
                          (/ (double (+ ny rh)) (double ah))]}
              next-atlas (-> atlas
                             (assoc :cursor-x (+ nx rw pad)
                                    :cursor-y ny
                                    :shelf-h nsh)
                             (assoc-in [:entries key] entry))]
          [next-atlas entry])))))

(defn lookup
  "Look up an already packed entry by `key`."
  [atlas key]
  (get-in atlas [:entries key]))
