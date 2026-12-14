;; ecvm/device/serial.ec — a 16550A UART at 0x3f8 (COM1), IRQ 4.
;;
;; Enough for the Linux 8250 driver: divisor latch, THR-empty interrupts so
;; tty writes drain, and an input FIFO for host -> guest bytes.
(ns ecvm.device.serial)

(def BASE 0x3f8)
(def IRQ 4)

(def IER-RDI 0x01)
(def IER-THRI 0x02)
(def LCR-DLAB 0x80)
(def LSR-DR 0x01)
(def LSR-THRE 0x20)
(def LSR-TEMT 0x40)
(def IIR-NONE 0x01)
(def IIR-THRI 0x02)
(def IIR-RDI 0x04)
(def IIR-FIFO 0xc0)

(defn new-uart [] {:ier 0 :lcr 0 :mcr 0 :scr 0 :dll 0 :dlh 0
              :thri-pending false :in [] :out []})

(defn irq-wanted? [s]
  (or (and (pos? (bit-and (:ier s) IER-THRI)) (:thri-pending s))
      (and (pos? (bit-and (:ier s) IER-RDI)) (seq (:in s)))))

;; Returns [state' response-byte-or-nil irq?] for an I/O access at offset 0..7.
(defn uart-write [s off v]
  (let [dlab (pos? (bit-and (:lcr s) LCR-DLAB))
        s (case off
            0 (if dlab (assoc s :dll v) (-> s (update :out conj v) (assoc :thri-pending true)))
            1 (if dlab
                (assoc s :dlh v)
                (cond-> (assoc s :ier (bit-and v 0x0f))
                  ;; Enabling THRI while the holding register is empty raises it.
                  (pos? (bit-and v IER-THRI)) (assoc :thri-pending true)))
            3 (assoc s :lcr v)
            4 (assoc s :mcr v)
            7 (assoc s :scr v)
            s)]
    [s (irq-wanted? s)]))

(defn uart-read [s off]
  (let [dlab (pos? (bit-and (:lcr s) LCR-DLAB))]
    (case off
      0 (if dlab
          [s (:dll s) false]
          (let [b (first (:in s))
                s (update s :in (fn [q] (vec (rest q))))]
            [s (or b 0) (irq-wanted? s)]))
      1 [s (if dlab (:dlh s) (:ier s)) false]
      2 (cond
          (and (pos? (bit-and (:ier s) IER-RDI)) (seq (:in s))) [s (bit-or IIR-FIFO IIR-RDI) true]
          (and (pos? (bit-and (:ier s) IER-THRI)) (:thri-pending s))
          (let [s (assoc s :thri-pending false)] [s (bit-or IIR-FIFO IIR-THRI) (irq-wanted? s)])
          :else [s (bit-or IIR-FIFO IIR-NONE) false])
      3 [s (:lcr s) false]
      4 [s (:mcr s) false]
      5 [s (bit-or LSR-THRE LSR-TEMT (if (seq (:in s)) LSR-DR 0)) false]
      6 [s 0xb0 false]  ; DCD | DSR | CTS
      7 [s (:scr s) false]
      [s 0 false])))

(defn drain-out [s] [(assoc s :out []) (:out s)])
