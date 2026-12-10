"""Exercise the live reviewer in both directions in a disposable repository."""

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
    for documented, implemented in [(30, 30), (90, 30), (90, 90), (90, 15)]:
        guide.write_text(f"# 同期の設定\n\n配布時の既定値は `interval_seconds = {documented}` です。\n")
        code.write_text(f"[sync]\ninterval_seconds = {implemented}\n")
        git("commit", "-qam", f"Documented {documented}, implemented {implemented}")
        expected_exit = int(documented != implemented)
        summary = repo / f"summary-{documented}-{implemented}.md"
        result = subprocess.run([sys.executable, reviewer, "HEAD^"], cwd=repo,
                                env={**os.environ, "GITHUB_STEP_SUMMARY": str(summary)})
        if result.returncode != expected_exit or not summary.exists():
            sys.exit(f"Expected exit {expected_exit} for {documented}/{implemented}; got {result.returncode}")
        evidence = ("README.md", "config.toml", str(documented), str(implemented))
        if expected_exit and any(value not in summary.read_text() for value in evidence):
            sys.exit("The inconsistent result did not identify the conflicting document and implementation values")
        print(f"Documented {documented}, implemented {implemented}: expected review result verified", flush=True)
