# ecvm guest assets: a small Linux kernel with every device ecvm emulates
# built in (no modules, no initrd module loading), and a static busybox for
# the M0 boot probe.
#
#   nix-build packages/ecvm/guest -A kernel   # -> $out/vmlinux
#   nix-build packages/ecvm/guest -A busybox
#
# nixpkgs follows the repository's flake.lock pin without evaluating the
# whole checkout as a flake (that copies the tree into the store).
let
  lock = (builtins.fromJSON (builtins.readFile ../../../flake.lock)).nodes.nixpkgs.locked;
  nixpkgs = builtins.fetchTree { inherit (lock) type owner repo rev narHash; };
  pkgs = import nixpkgs { system = "x86_64-linux"; };
  inherit (pkgs) lib;

  # tinyconfig plus exactly what ecvm needs. Everything is =y: the guest has
  # no module loader, and nothing probes hardware ecvm does not emulate.
  enable = [
    "64BIT" "SMP" "X86_MPPARSE" "PRINTK" "PRINTK_TIME" "TTY" "BINFMT_ELF" "BINFMT_SCRIPT"
    "SERIAL_8250" "SERIAL_8250_CONSOLE"
    "BLK_DEV_INITRD" "BLOCK" "DEVTMPFS" "DEVTMPFS_MOUNT" "PROC_FS" "SYSFS" "TMPFS" "SHMEM"
    "HYPERVISOR_GUEST" "PARAVIRT" "KVM_GUEST"
    "VIRTIO_MENU" "VIRTIO" "VIRTIO_MMIO" "VIRTIO_MMIO_CMDLINE_DEVICES"
    "VIRTIO_BLK" "VIRTIO_CONSOLE" "VIRTIO_NET"
    "MISC_FILESYSTEMS" "EROFS_FS" "OVERLAY_FS"
    "MULTIUSER" "FUTEX" "EPOLL" "EVENTFD" "SIGNALFD" "TIMERFD" "INOTIFY_USER"
    "POSIX_TIMERS" "FILE_LOCKING" "FHANDLE" "AIO" "ADVISE_SYSCALLS" "MEMBARRIER"
    "CGROUPS" "CGROUP_PIDS" "MEMCG" "CGROUP_FREEZER" "CGROUP_SCHED"
    "NET" "UNIX" "INET" "NETDEVICES" "NET_CORE" "VSOCKETS" "VIRTIO_VSOCKETS"
    "RSEQ" "PROC_SYSCTL" "UNIX98_PTYS" "MAGIC_SYSRQ"
  ];
  disable = [ "RANDOMIZE_BASE" "MODULES" "PCI" "ACPI" "SUSPEND" "HIBERNATION" "SOUND" "DRM" "USB_SUPPORT" ];

  kernel = pkgs.stdenv.mkDerivation {
    pname = "ecvm-guest-kernel";
    inherit (pkgs.linux) version src;
    nativeBuildInputs = with pkgs; [ bc bison flex perl python3 elfutils openssl ];
    enableParallelBuilding = true;
    dontStrip = true;
    postPatch = "patchShebangs scripts";
    configurePhase = ''
      runHook preConfigure
      make tinyconfig
      ${lib.concatMapStringsSep "\n" (o: "scripts/config --enable ${o}") enable}
      ${lib.concatMapStringsSep "\n" (o: "scripts/config --disable ${o}") disable}
      scripts/config --set-val SERIAL_8250_NR_UARTS 1
      scripts/config --set-val SERIAL_8250_RUNTIME_UARTS 1
      make olddefconfig
      for o in ${toString enable}; do
        grep -q "^CONFIG_$o=y" .config || echo "warning: CONFIG_$o not enabled"
      done
      runHook postConfigure
    '';
    buildPhase = ''
      make -j$NIX_BUILD_CORES vmlinux
    '';
    installPhase = ''
      mkdir -p $out
      cp vmlinux .config System.map $out/
    '';
  };
in {
  inherit pkgs kernel;
  busybox = pkgs.pkgsStatic.busybox;
  # Packages in the showcase template's image.
  showcase = with pkgs; [ bashInteractive coreutils git ripgrep python3Minimal curl cacert ];
}
