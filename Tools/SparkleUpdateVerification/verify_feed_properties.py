# SPDX-License-Identifier: GPL-3.0-only
"""Check the feed verifier across history failures and channel/version combinations."""

import subprocess
import sys
from pathlib import Path

template_path, directory = map(Path, sys.argv[1:])
template = template_path.read_text()
verifier = Path(__file__).resolve().parents[2] / "Packaging/verify_sparkle_appcast.py"
feed = directory / "property-test.xml"
missing = directory / "absent.xml"


def verify(path, version, channel, previous=None):
    args = [sys.executable, "-B", str(verifier), "--appcast", str(path), "--expected-version", "202612090754",
            "--expected-short-version", version, "--expected-channel", channel]
    if previous is not None:
        args.extend(["--previous-appcast", str(previous)])
    return subprocess.run(args, capture_output=True, text=True)


def expect(result, valid):
    if (result.returncode == 0) != valid:
        raise AssertionError(f"{result.args}: status {result.returncode}, {result.stderr}")


for base in ["0.9", "1.5.0", "10.12.16"]:
    for suffix in ["", "-beta.1", "-beta.12", "-rc.1"]:
        version = base + suffix
        for channel in ["stable", "beta"]:
            tag = f"<sparkle:shortVersionString>{version}</sparkle:shortVersionString>"
            if channel == "beta":
                tag += "<sparkle:channel>beta</sparkle:channel>"
            feed.write_text(template.replace("<sparkle:shortVersionString>1.5.0</sparkle:shortVersionString>", tag))
            expect(verify(feed, version, channel), (not suffix and channel == "stable")
                   or (suffix.startswith("-beta.") and channel == "beta"))

for previous in [missing, directory / "invalid-history.xml"]:
    if previous != missing:
        previous.write_text("<rss><channel/></rss>")
    expect(verify(template_path, "1.5.0", "stable", previous), False)
expect(verify(missing, "1.5.0", "stable"), False)
print("[PASS] 24 channel/version combinations and three missing or empty feed cases.")
