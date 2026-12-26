# SPDX-License-Identifier: MPL-2.0
"""Run with python3 scripts/test-local-build.py. Never build into the checkout's dist."""
from pathlib import Path
import shutil
import subprocess
import tempfile


def build(root, *args):
    result = subprocess.run(["./scripts/build-app.sh", *args], cwd=root,
                            capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(result.stderr)
    app = Path(result.stdout.splitlines()[-1])
    assert app.resolve().is_relative_to(root.resolve()) and (app / "Contents/MacOS/PinLink").is_file()
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    return app / "Contents/Resources"


def check(root):
    src = Path(__file__).resolve().parents[1]
    files = subprocess.check_output(["git", "ls-files", "-z", "--", "Package.swift",
        "Resources/Info.plist", "Sources", "Tests", "scripts/build-app.sh", "scripts/icon.swift",
        "speech-worker/src", "speech-worker/scripts/run_worker.sh"], cwd=src)
    for f in files.decode().strip("\0").split("\0"):
        dest = root / f
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src / f, dest)

    config = root / "Resources/.local-transport/primary"
    for args in [(), ("--preview",), ("--voice-preview",)]:
        resources = build(root, *args)
        assert not (resources / "transport.txt").exists()
        assert (resources / "speech-worker/scripts/run_worker.sh").exists() == ("--voice-preview" in args)
        config.parent.mkdir(exist_ok=True)
        # Inert, non-secret marker for the optional copy path. Never run this bundle.
        config.write_text("packaging-test-marker")
        assert (build(root, *args) / "transport.txt").read_bytes() == config.read_bytes()
        config.unlink()
        assert not (build(root, *args) / "transport.txt").exists()
        print("PASS", args or "standard", "absent, present, removed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="plaud-build-") as directory:
        check(Path(directory))
