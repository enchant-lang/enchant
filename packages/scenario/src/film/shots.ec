;; Render a sequence of browser stills against measured local narration.
;; All times are integer frames until the final FFmpeg and subtitle exports.
(ns scenario.film.shots (:require [clojure.string :as str]))

(def fps 25)
(defn command [program args]
  (let [[out rc] (ec.sys/cmd program args {:stderr_to_stdout true})]
    (when-not (zero? rc) (throw (str program " failed " out)))
    (str/trim out)))

(defn duration [path]
  (read-string (command "ffprobe" ["-v" "error" "-show_entries" "format=duration"
                                    "-of" "default=nw=1:nk=1" path])))

(defn seconds [frame] (format "%.3f" (/ frame 25.0)))
(defn timestamp [frame dot]
  (let [ms (* frame 40)]
    (format "%02d:%02d:%02d%s%03d" (quot ms 3600000) (mod (quot ms 60000) 60)
            (mod (quot ms 1000) 60) dot (mod ms 1000))))

(defn schedule [offset scene]
  (let [duration (duration (:audio scene))
        exact (* fps (+ duration 0.83))
        length (if (= (int exact) exact) (int exact) (inc (int exact)))
        frames (reduce (fn [frames shot]
                         (let [at (get shot "at") src (get shot "source")]
                           (when-not (and (<= 0 at) (< at 1) (re-matches #"[a-zA-Z0-9_./-]+" src)
                                          (ec.io.files/exists? src)) (throw "Invalid capture"))
                           (assoc frames (min (dec length) (int (+ 0.5 (* at length)))) src)))
                       {} (:shots scene))
        ticks (sort (keys frames))]
    (when-not (= 0 (first ticks)) (throw (str "Missing first shot " (:id scene))))
    (assoc scene :start offset :end (+ offset length) :audio-duration duration
           :frames (mapv (fn [tick stop] [(get frames tick) (- stop tick)])
                         ticks (concat (rest ticks) [length])))))

(defn timeline [scenes]
  (reduce (fn [rows scene] (conj rows (schedule (get (last rows) :end 0) scene))) [] scenes))

(defn subtitles [rows dot]
  (str/join "\n"
    (mapv (fn [i r] (str (inc i) "\n" (timestamp (:start r) dot) " --> " (timestamp (:end r) dot)
                         "\n" (:say r) "\n")) (range (count rows)) rows)))

(defn playlist [rows]
  (let [frames (mapcat :frames rows)]
    (str "ffconcat version 1.0\n"
         (apply str (map (fn [[src n]] (str "file '../../" src "'\nduration " (seconds n) "\n")) frames))
         "file '../../" (first (last frames)) "'\n")))

(defn render! [scenes label]
  (let [rows (timeline scenes)
        n (count rows)
        total (:end (last rows))
        dir "recordings/edit/"
        path (fn [file] (str dir file))
        indices (range n)
        args (mapcat (fn [row] ["-i" (:audio row)]) rows)
        audio (apply str (map (fn [i row]
          (str "[" (inc i) ":a]aresample=48000,adelay=230:all=1,apad,atrim=duration="
               (seconds (- (:end row) (:start row))) ",asetpts=PTS-STARTPTS[a" i "];")) indices rows))
        mix (str (apply str (map #(str "[a" % "]") indices)) "concat=n=" n ":v=0:a=1[a];")
        titles (apply str (map (fn [i row]
          (str "drawtext=textfile=" (path (str i ".title")) ":expansion=none:fontcolor=#2b2824:fontsize=36:x=48:y=25"
               ":enable='between(n," (:start row) "," (dec (:end row)) ")',")) indices rows))
        video (str "[0:v]fps=25,scale=2560:1144:force_original_aspect_ratio=decrease,"
                   "pad=2560:1440:(ow-iw)/2:106:color=#faf7f4,setsar=1," titles
                   "drawtext=textfile=" (path "label") ":expansion=none:fontcolor=#635b51:fontsize=23:x=w-tw-48:y=30,"
                   "subtitles=" (path "subtitles.srt")
                   ":force_style='Fontname=DejaVu Sans,Fontsize=9,PrimaryColour=&H0024282B,Outline=0,Shadow=0,MarginV=9,MarginL=36,MarginR=36',format=yuv420p[v]")
        movie (path "demo.mp4")]
    (ec.io.files/mkdir-p dir)
    (doseq [i indices] (ec.io.files/write (path (str i ".title")) (:title (nth rows i))))
    (ec.io.files/write (path "label") label)
    (ec.io.files/write (path "shots.ffconcat") (playlist rows))
    (ec.io.files/write (path "subtitles.srt") (subtitles rows ","))
    (ec.io.files/write (path "subtitles.vtt") (str "WEBVTT\n\n" (subtitles rows ".")))
    (command "ffmpeg" (vec (concat ["-v" "error" "-y" "-f" "concat" "-safe" "0" "-i" (path "shots.ffconcat")] args
      ["-i" (path "subtitles.srt") "-filter_complex_threads" "2" "-filter_complex" (str audio mix video)
       "-map" "[v]" "-map" "[a]" "-map" (str (inc n) ":s") "-t" (seconds total)
       "-c:v" "libx264" "-threads" "4" "-preset" "veryfast" "-crf" "18" "-c:a" "aac"
       "-c:s" "mov_text" "-metadata:s:s:0" "language=eng" "-movflags" "+faststart" movie])))
    (let [streams (str/split-lines (command "ffprobe" ["-v" "error" "-show_entries" "stream=codec_type" "-of" "csv=p=0" movie]))]
      (when-not (and (every? (set streams) ["audio" "video" "subtitle"])
                     (>= (+ (duration movie) 0.04) (/ total 25.0))) (throw "Incomplete movie")))
    (ec.io.files/write (path "manifest.json") (ec.data.json/encode {:fps fps :frames total :scenes rows}))
    (println "Rendered" n "scenes," (seconds total) "seconds")))
