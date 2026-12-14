(ns narrate (:require [clojure.string :as str] [scenario.film.shots :as film]))

(defn setting [k fallback]
  (let [v (ec.sys/env k)] (if (str/blank? v) fallback v)))

(def voice (setting "ELEVENLABS_VOICE_ID" "onwK4e9ZLuTAKqWW03F9"))
(def model (setting "ELEVENLABS_MODEL" "eleven_multilingual_v2"))
(def base (setting "ELEVENLABS_BASE_URL" (str (ec.sys/env "SERVICE_GATEWAY") "/elevenlabs")))

(defn synthesize! [text wav]
  (let [key (ec.sys/env "ELEVENLABS_API_KEY")
        headers {"content-type" "application/json" "accept" "audio/pcm"}
        response (ec.http/request
          {:method "POST" :timeout-ms 120000
           :url (str base "/v1/text-to-speech/" voice "?output_format=pcm_24000")
           :headers (if (str/blank? key) headers (assoc headers "xi-api-key" key))
           :body (ec.data.json/encode {:text text :model_id model :language_code "en"})})
        pcm (str wav ".pcm") tmp (str wav ".tmp.wav")]
    (when-not (= 200 (:status response)) (throw (str "Narration HTTP " (:status response))))
    (try
      (ec.io.files/write pcm (:body response))
      (film/command "ffmpeg" ["-v" "error" "-y" "-f" "s16le" "-ar" "24000" "-ac" "1" "-i" pcm tmp])
      (film/command "mv" [tmp wav])
      (finally (film/command "rm" ["-f" pcm tmp])))))

(ec.io.files/mkdir-p "recordings/voice")
(doseq [[id title text] (ec.data.json/decode (ec.io.files/read "scenes.json"))]
  (let [digest (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str voice "\n" model "\n" text)))
        wav (str "recordings/voice/" (subs digest 0 24) ".wav")]
    (when-not (ec.io.files/exists? wav)
      (if (some #{"--cached"} *command-line-args*)
        (throw (str "Missing narration for " id))
        (synthesize! text wav)))
    (ec.io.files/write (str "recordings/" id ".path") wav)))
