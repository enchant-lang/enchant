(ns integrations.domains.schema
  "Shared result contracts for list operations. Entity keys are scoped to a source."
  (:require [ec.core.time] [integrations.provider :as provider]))

(defn entity? [k]
  (and (vector? k) (= 3 (count k)) (keyword? (first k)) (every? some? k)))

(defn file? [row]
  (and (map? row) (entity? (:key row)) (string? (:name row))
       (or (true? (:folder? row)) (false? (:folder? row)))))

(defn message? [row]
  (and (vector? row) (= 4 (count row)) (entity? (first row))
       (every? #(or (nil? %) (string? %)) [(nth row 1) (nth row 2)])
       (or (nil? (nth row 3)) (integer? (nth row 3)))))

(def files
  (provider/operation :files 1 :list [{:key :entity :name :string :folder? :boolean}]
                      #(and (vector? %) (every? file? %))))

(def messages
  (provider/operation :mail 1 :list [[:entity :subject? :from? :epoch-ms?]]
                      #(and (vector? %) (every? message? %))))

(defn millis [s]
  (when (string? s) (ec.core.time/parse-iso8601 s)))
