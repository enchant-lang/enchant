"""Exercise the native API entry point with no credentials or live providers."""
import json
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def main():
    with tempfile.TemporaryDirectory() as tmp:
        project = Path(tmp)
        (project / "env.ec").write_text('{:paths ["examples"]}')
        (project / "examples").mkdir()
        (project / "examples/errors.ec").write_text('(println "PROJECT EXAMPLE")')
        env = dict(os.environ, ENCHANT_CORE_BL=str(ROOT / "runtime/bootstrap/core.ec"),
                   ENCHANT_API_HOME=str(project / "state"))
        env.pop("ENCHANT_API_POLICY", None)

        def api(*args, success=True):
            result = subprocess.run(
                [ROOT / "bin/ec", "api", *args], cwd=project, env=env,
                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20,
            )
            assert (result.returncode == 0) == success, result
            return result.stdout

        assert "grant" in api("--help")
        assert json.loads(api("--help", "--json"))["command"]["name"] == "api"
        demo = api("settings", "--demo")
        assert "Offline demo" in demo and "PROJECT EXAMPLE" not in demo, demo
        api("services", "--policy", success=False)
        api("serve", "--policy", "missing.edn", success=False)


if __name__ == "__main__":
    main()
