"""Exercise the live reviewer against a docs-only regression in a disposable repository."""

import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory


reviewer = Path(__file__).with_name("review-docs.py").resolve()
with TemporaryDirectory() as folder:
    repo = Path(folder)

    def git(*args):
        subprocess.run(["git", *args], cwd=repo, check=True, stdout=subprocess.DEVNULL)

    git("init", "-q")
    git("config", "user.name", "Test")
    git("config", "user.email", "test@example.invalid")
    code = repo / "Sources/Dimhop/Resources/config.toml"
    code.parent.mkdir(parents=True)
    code.write_text("[sync]\ninterval_seconds = 30\n")
    guide = repo / "README.md"
    guide.write_text("# 同期の設定\n")
    git("add", ".")
    git("commit", "-qm", "Fixture")
    for seconds, expected_exit in [(30, 0), (90, 1)]:
        guide.write_text(f"# 同期の設定\n\n配布時の既定値は `interval_seconds = {seconds}` です。\n")
        git("commit", "-qam", f"Document {seconds}")
        summary = repo / f"summary-{seconds}.md"
        result = subprocess.run([sys.executable, reviewer, "HEAD^"], cwd=repo,
                                env={**os.environ, "GITHUB_STEP_SUMMARY": str(summary)})
        if result.returncode != expected_exit or not summary.exists():
            sys.exit(f"Expected exit {expected_exit} for documented value {seconds}; got {result.returncode}")
        if expected_exit and any(value not in summary.read_text() for value in ("README.md", "config.toml", "90", "30")):
            sys.exit("The inconsistent result did not identify the conflicting document and implementation values")
        print(f"Documented {seconds}, implemented 30: expected review result verified", flush=True)
