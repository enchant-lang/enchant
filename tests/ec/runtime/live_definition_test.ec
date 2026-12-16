(ns test.ec.runtime.live-definition)

(defn restore [xs] (reverse (reverse xs)))
(defn guarded [x] :when (list? x) x)
(defn spread [x & more] x)
(defn either ([x] x) ([x y] y))
(def clos (let [x 7] (fn clos [y] (+ x y))))

(let [d (ec.fn/definition restore '[reverse])
      clause (first (:clauses d))]
  (assert (= "test.ec.runtime.live-definition" (:ns d)))
  (assert (= "restore" (:name d)))
  (assert (false? (:captured? d)))
  (assert (false? (:macro? d)))
  (assert (= [] (:bound d)))
  (assert (= '[xs] (:params clause)))
  (assert (= '[(reverse (reverse xs))] (:body clause))))
(assert (nil? (ec.fn/definition "(defn fake [x] x)")))
(assert (:captured? (ec.fn/definition clos)))
(assert (get-in (ec.fn/definition guarded) [:clauses 0 :guarded?]))
(assert (get-in (ec.fn/definition spread) [:clauses 0 :variadic?]))
(assert (= 2 (count (:clauses (ec.fn/definition either)))))

;; Promotion can advance the world counter. A temporary replacement
;; must advance the binding counter even if the old value is restored.
(defn warm [xs] (reverse (reverse xs)))
(def original warm)
(let [epoch (ec.env/binding-generation)]
  (doseq [i (range 12)] (assert (= (list i) (warm (list i)))))
  (assert (= epoch (ec.env/binding-generation))))
(let [epoch (ec.env/binding-generation)]
  (def warm identity)
  (def warm original)
  (assert (identical? original warm))
  (assert (< epoch (ec.env/binding-generation))))
(def reverse nil)
(assert (= '[reverse] (:bound (ec.fn/definition restore '[reverse]))))
