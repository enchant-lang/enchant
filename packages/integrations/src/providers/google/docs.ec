(ns integrations.providers.google.docs
  "Google Docs API v1 connector: read, create, and placeholder-fill documents.
   Every descriptor is pure data; network calls go through `integrations`."
  (:require [integrations :as conn]))

(def descriptor
  {:service :google
   :id :gdocs
   :base-url "https://docs.googleapis.com/v1"
   :scopes ["https://www.googleapis.com/auth/documents"]
   :resources
   {:documents
    {:get         {:path "/documents/{id}" :method :get}
     :create      {:path "/documents" :method :post}
     :batchUpdate {:path "/documents/{id}:batchUpdate" :method :post}}}})

(defn document-url [doc-id]
  (str (:base-url descriptor) "/documents/" doc-id))

(defn batch-update-url [doc-id]
  (str (:base-url descriptor) "/documents/" doc-id ":batchUpdate"))

(defn placeholder-requests
  "Turn `{key value}` into Google Docs `replaceAllText` batchUpdate requests.
   Keys like `\"funder_name\"` or `:funder_name` match `{{funder_name}}`."
  [replacements]
  (mapv (fn [[k v]]
          (let [token (str "{{" (if (keyword? k) (name k) (str k)) "}}")]
            {"replaceAllText"
             {"containsText" {"text" token "matchCase" true}
              "replaceText"  (str (or v ""))}}))
        (sort-by (fn [[k _]] (str k)) replacements)))

(defn read-document
  "Fetch a Google Doc JSON representation. → {:ok doc} | {:error …}."
  [c doc-id]
  (conn/get! c (document-url doc-id)))

(defn create-document!
  "Create a new Google Doc with `title`. → {:ok doc} | {:error …}."
  [c title]
  (conn/post! c (str (:base-url descriptor) "/documents") {"title" (str title)}))

(defn replace-placeholders!
  "Apply `{{key}}` -> `value` replacements across an existing Google Doc.
   → {:ok response} | {:error …}."
  [c doc-id replacements]
  (let [reqs (placeholder-requests replacements)]
    (if (empty? reqs)
      {:ok {"documentId" doc-id "replies" []}}
      (conn/post! c (batch-update-url doc-id) {"requests" reqs}))))
