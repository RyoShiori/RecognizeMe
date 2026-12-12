# SPDX-License-Identifier: GPL-3.0-only
"""Print the latest installed Xcode with a runnable build tool."""

import glob
import os
import plistlib
import re

def ver_key(v: str):
    parts = [int(x) for x in re.findall(r"\d+", v)]
    return tuple((parts + [0, 0, 0])[:3])

candidates = {}
for path in glob.glob("/Applications/Xcode*.app"):
    real = os.path.realpath(path)
    plist_path = os.path.join(real, "Contents", "Info.plist")
    xcodebuild = os.path.join(real, "Contents", "Developer", "usr", "bin", "xcodebuild")
    if not (os.path.isfile(plist_path) and os.path.isfile(xcodebuild)):
        continue
    with open(plist_path, "rb") as f:
        info = plistlib.load(f)
    short_ver = str(info.get("CFBundleShortVersionString", "0"))
    build_ver = str(info.get("CFBundleVersion", "0"))
    candidates[real] = (ver_key(short_ver), ver_key(build_ver), short_ver, real)

if not candidates:
    raise SystemExit("No Xcode installation found under /Applications/Xcode*.app")

best = max(candidates.values(), key=lambda x: (x[0], x[1]))
print(best[3])
