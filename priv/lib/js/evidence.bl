; Conservative compiler facts, derived from checked ANF rather than annotations.
(ns js.evidence (:require [system.ir :as ir] [system.suspension :as suspension]))
(def nonblocking-bifs
  #{:+ :- :* :/ :div :rem :abs :round :trunc :float :is_atom :is_binary
    :is_boolean :is_float :is_function :is_integer :is_list :is_map :is_number
    :is_tuple :tuple_size :element :map_size :byte_size :length :hd :tl
    :== :=== :/= :=/= :< :> :=< :>= :not :and :or :xor
    :iolist_to_binary :tuple_to_list :integer_to_binary :++ :list_to_tuple :function_exported :raise})
(def nonblocking-leaves
  #{[:maps :new] [:maps :put] [:maps :remove] [:maps :get]
    [:lists :reverse]
    [:persistent_term :get]
    [:Elixir.BeamLisp.Num :add] [:Elixir.BeamLisp.Num :sub] [:Elixir.BeamLisp.Num :mul]
    [:Elixir.BeamLisp.Num :div] [:Elixir.BeamLisp.Num :neg]
    [:Elixir.BeamLisp.Num :lt] [:Elixir.BeamLisp.Num :gt] [:Elixir.BeamLisp.Num :le]
    [:Elixir.BeamLisp.Num :ge] [:Elixir.BeamLisp.Num :num_eq]
    [:Elixir.BeamLisp.Vector :count] [:Elixir.BeamLisp.Vector :nth]
    [:Elixir.BeamLisp.Vector :new] [:Elixir.BeamLisp.Vector :to_list]
    [:Elixir.BeamLisp.Vector :conj] [:Elixir.BeamLisp.Vector :assoc]
    [:Elixir.BeamLisp.Set :to_list] [:Elixir.BeamLisp.Set :new] [:Elixir.BeamLisp.Set :count]
    [:Elixir.BeamLisp.Set :member?] [:Elixir.BeamLisp.Set :conj] [:Elixir.BeamLisp.Set :disj]
    [:Elixir.BeamLisp.LazySeq :lazy?]
    [:Elixir.BeamLisp.Refs :atom]
    [:Elixir.Exception :normalize]
    [:Elixir.BeamLisp.LazySeq :chunk_size]
    [:Elixir.String :trim] [:Elixir.String :split] [:Elixir.String :downcase]
    [:Elixir.String :upcase] [:Elixir.String :starts_with?] [:Elixir.String :ends_with?]
    [:Elixir.String :contains?]})
(defn analyze
  "Infer non-suspension within one checked namespace, optionally reusing proven
   non-suspension facts from already-analyzed dependency namespaces.
   Foreign/dynamic/native calls remain unknown; proves neither purity nor termination."
  ([namespace definitions] (analyze namespace definitions {}))
  ([namespace definitions imported-proofs]
   (let [nodes (into {} (keep (fn [d] (when (= :fn (:kind d)) [(:name d) (:node d)])) definitions))]
     (suspension/analyze nodes
       (fn [proofs]
         (fn [site]
           (if (= :remote (:mode site))
             (or (and (= :erlang (:mod site)) (contains? nonblocking-bifs (:fun site)))
                 (contains? nonblocking-leaves [(:mod site) (:fun site)]))
             (let [callee (:callee site)
                   cns (:ns callee)
                   cname (:name callee)]
               (if (= namespace cns)
                 (get proofs cname false)
                 (get-in imported-proofs [cns cname] false))))))))))
(defn provenance [unit report]
  {:schema "bl.js.evidence" :version 1 :source (:path unit)
   :source-sha256 (:source-sha256 unit) :rounds (:rounds report)
   :converged (:converged report)
   :definitions (into {} (map (fn [d] [(:name d)
      {:non-suspending (get (:proofs report) (:name d) false)
       :purity "unknown" :termination "unknown" :deadline "unknown"}])
      (filter :name (:defs unit))))})
