(ns gaming.music
  "Compile harmonic cycles and spatially phased voices to browser-neutral note events.")

(defn- hits [steps bar id voice phase notes pattern]
  (mapv (fn [[step degree length velocity]]
          [(+ (* bar steps) (mod (+ step phase) steps))
           id voice (nth notes degree) length velocity])
        pattern))

(defn phrase
  "Render [step site timbre MIDI duration velocity] tuples in sixteenth notes.
   Each chord contains a MIDI bass and an ordered vector of intervals above it.
   Voices supply a site, timbre, pattern, phase and octave displacement."
  [{:keys [steps chords]} voices]
  (vec
    (mapcat
      (fn [bar]
        (let [[root intervals] (nth chords bar)]
          (mapcat
            (fn [{:keys [id voice phase shift pattern pitches]}]
              (hits steps bar id voice phase
                    (or pitches (mapv #(+ root shift %) intervals)) pattern))
            voices)))
      (range (count chords)))))
