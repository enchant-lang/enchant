(ns ^:native integrations.providers.google.workspace
  "Small reviewed projections over existing Google connector resources."
  (:require [integrations.providers.google.drive :as drive] [integrations.providers.google.gmail :as gmail]
            [veritas :as v] [clojure.string :as str]))

(defn- picker [ids]
  (when-not (and (vector? ids) (<= 1 (count ids) 64)
                 (every? #(and (string? %) (re-matches #"[A-Za-z0-9_-]{1,256}" %)) ids))
    (throw (ex-info "Invalid Workspace resource set" {})))
  (apply v/one-of ids))

(defn- resource [template id]
  (str/replace template "{id}" id))

(defn file-kind
  "Read only identity, MIME type and trash status. Missing files remain unknown."
  [ids]
  (let [path (get-in drive/spec [:resources :files :get :path])]
    {:provider "google-drive" :revision "1" :effect :read
     :resource (picker ids) :result (v/one-of :folder :file :trashed)
     :read {:id :drive/file-kind :revision 1
            :request (fn [id] {:method :get :path (str "/drive/v3" (resource path id))
                               :query {"fields" "id,mimeType,trashed"}})
            :project (fn [id body]
                       (let [mime (get body "mimeType") trash (get body "trashed")]
                         (when (and (= id (get body "id")) (boolean? trash)
                                    (string? mime) (seq mime))
                           (cond trash :trashed (= mime "application/vnd.google-apps.folder") :folder
                                 :else :file))))}}))

(defn message-label
  "Resolve exactly one reviewed Gmail label to a public resource name.
   An absent or ambiguous label cannot select a downstream resource."
  [ids labels]
  (when-not (and (map? labels) (<= 1 (count labels) 64)
                 (every? #(and (string? %) (seq %)) (keys labels)))
    (throw (ex-info "Invalid Gmail labels" {})))
  (let [path (get-in gmail/spec [:resources :messages :get :path])]
    {:provider "gmail" :revision "1" :effect :read
     :resource (picker ids) :result (picker (vec (distinct (vals labels))))
     :read {:id :gmail/message-label :revision 1 :partition (vec (sort-by first labels))
            :request (fn [id] {:method :get :path (resource path id)
                               :query {"format" "metadata" "fields" "id,labelIds"}})
            :project (fn [id body]
                       (let [xs (get body "labelIds")]
                         (when (and (= id (get body "id")) (vector? xs) (every? string? xs))
                           (let [hits (filter #(contains? labels %) xs)]
                             (when (= 1 (count hits)) (get labels (first hits)))))))}}))
