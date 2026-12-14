# Check the actual sandbox that will run the bounded host-tool build.
let
  flake = builtins.getFlake (toString ../..);
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
in pkgs.runCommandLocal "enchant-kvm-probe" {
  nativeBuildInputs = [ pkgs.python3 ];
  allowSubstitutes = false;
} ''
  python3 - <<'PY' > "$out"
  import fcntl, os
  try:
      with open('/dev/kvm', 'r+b', buffering=0) as kvm:
          if fcntl.ioctl(kvm, 0xAE00) != 12:  # KVM_GET_API_VERSION
              raise OSError("unsupported API version")
          os.close(fcntl.ioctl(kvm, 0xAE01, 0))  # KVM_CREATE_VM
      print("available")
  except OSError as error:
      print(error)
  PY
''
