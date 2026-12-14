{ pkgs }:
pkgs.writeShellScriptBin "datom-relay" ''
  exec ${pkgs.python3}/bin/python3 -I ${../scripts/datom-relay} "$@"
''
