;; Unit tests for EnchantOS ecinit PID 1 primitives in os_ec.rs and ecinit.ec
(ns core.ecinit-pid1-test
  (:require [clojure.test :refer [deftest is testing]]
            [clojure.string :as str]))

(deftest dgram-recv-cred-delivers-kernel-scm-credentials
  (let [dir (str "/tmp/ecinit-test-" (ec.sys/unique-id))
        sock (str dir "/notify.sock")]
    (ec.io.files/mkdir-p dir)
    (let [nfd (ec.os/dgram-listen sock)]
      (try
        (is (true? (ec.os/dgram-send sock "READY=1\nSTATUS=healthy")))
        (let [pkt (ec.os/dgram-recv-cred nfd)]
          (is (map? pkt))
          (is (str/includes? (:msg pkt) "READY=1"))
          (is (= (:pid pkt) (ec.os/getpid)))
          (is (int? (:uid pkt)))
          (is (int? (:gid pkt))))
        (finally
          (ec.os/close-fd nfd))))))

(deftest clone-exec-listen-pid-fdnames-umask-and-nofile
  (let [dir (str "/tmp/ecinit-exec-" (ec.sys/unique-id))
        usock (str dir "/act.sock")
        outf (str dir "/child.out")]
    (ec.io.files/mkdir-p dir)
    (let [ufd (ec.unix/listen usock)]
      (try
        (let [res (ec.os/clone-exec
                   {:argv ["/bin/sh" "-c"
                           "echo PID=$$ LPID=$LISTEN_PID LFDS=$LISTEN_FDS LNAMES=$LISTEN_FDNAMES UMASK=$(umask) NOFILE=$(ulimit -n)"]
                    :inherit-fds [ufd]
                    :listen-fdnames ["dbus.socket"]
                    :limit-nofile 4096
                    :umask 63
                    :log outf})]
          (is (int? (:pid res)))
          (is (int? (:pidfd res)))
          (ec.os/poll [(:pidfd res)] 2000)
          (ec.os/waitid (:pid res))
          (ec.os/close-fd (:pidfd res))
          (let [txt (str/trim (ec.io.files/read outf))]
            (is (str/includes? txt (str "PID=" (:pid res))))
            (is (str/includes? txt (str "LPID=" (:pid res))))
            (is (str/includes? txt "LFDS=1"))
            (is (str/includes? txt "LNAMES=dbus.socket"))
            (is (str/includes? txt "UMASK=0077"))
            (is (str/includes? txt "NOFILE=4096"))))
        (finally
          (ec.os/close-fd ufd))))))
