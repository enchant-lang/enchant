(ns render (:require [clojure.string :as str] [scenario.film.shots :as film]))
(def shots (ec.data.json/decode (ec.io.files/read "recordings/shots/shots.json")))
(def script (ec.data.json/decode (ec.io.files/read "scenes.json")))
(def silent (some #{"--silent"} *command-line-args*))

(defn audio [id text]
  (if silent
    (let [path (str "recordings/" id ".silent.wav")]
      (film/command "ffmpeg" ["-v" "error" "-y" "-f" "lavfi" "-i" "anullsrc"
                              "-t" (str (max 4 (/ (count (str/split text #"\s+")) 2.45))) path])
      path)
    (str/trim (ec.io.files/read (str "recordings/" id ".path")))))

(when-not (= (set (keys shots)) (set (map first script))) (throw "Capture and scene list differ"))
(let [scenes (mapv (fn [i [id title text]]
                     {:id id :title (str (format "%02d" (inc i)) "    " title)
                      :audio (audio id text) :say text :shots (get shots id)})
                   (range (count script)) script)]
  (film/render! scenes "ECVM    /    WORKSPACES")
  (doseq [ext ["srt" "vtt"]]
    (film/command "cp" [(str "recordings/edit/subtitles." ext) (str "recordings/ecvm." ext)]))
  (film/command "mv" ["recordings/edit/demo.mp4" "recordings/ecvm.mp4"]))
