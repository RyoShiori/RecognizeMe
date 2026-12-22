#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Generate channel-specific GitHub Release & Sparkle release notes for RecognizeMe."""

from __future__ import annotations

import argparse
from pathlib import Path

PRERELEASE_MARKER = "<!-- recognizeme-prerelease-notice -->"


def build_beta_header(version: str) -> str:
    return f"""{PRERELEASE_MARKER}
> **Prerelease (Beta) — RecognizeMe `{version}`**
>
> This is a **prerelease test build** (blue grid beta icon, version `{version}`).
>
> **How to receive beta updates via Sparkle (no app restart required):**
> 1. Open `~/Library/Application Support/RecognizeMe/settings.json`.
> 2. Change `"receivePrereleaseUpdates"` from `false` to `true` (or add `"receivePrereleaseUpdates": true` inside the JSON object) and save the file.
> 3. Click **Check for Updates…** in RecognizeMe Settings (or wait for the next automatic check).
>
> You can also download and install a `.pkg` from this page directly: `-universal.pkg` (all Macs), `-arm64.pkg` (Apple Silicon), or `-x86_64.pkg` (Intel). Sparkle updates automatically install the package matching your Mac's architecture.
>
> **How to return to the stable channel:**
> Set `"receivePrereleaseUpdates"` back to `false` in `~/Library/Application Support/RecognizeMe/settings.json`. RecognizeMe will **not** downgrade — you stay on the current beta build and will automatically upgrade back to the stable release (with the standard icon restored) as soon as the next stable version is published.

---

> **预发布测试版（Beta）— RecognizeMe `{version}`**
>
> 本版本为 **预发布测试版**（采用蓝色网格 Beta 图标，版本号标明 `{version}`）。
>
> **如何通过 Sparkle 自动接收预发布更新（修改后无需重启 App）：**
> 1. 打开设置文件 `~/Library/Application Support/RecognizeMe/settings.json`。
> 2. 将其中的 `"receivePrereleaseUpdates"` 从 `false` 改为 `true`（如文件里尚无该键，可在 JSON 对象中新增 `"receivePrereleaseUpdates": true`）并保存。
> 3. 在 RecognizeMe 设置中点击 **检查更新…**（或等待下一次自动检查）即可通过 Sparkle 更新。
>
> 也可以直接下载下方 `.pkg` 安装包手动安装：`-universal.pkg`（通用，适用于所有 Mac）、`-arm64.pkg`（Apple Silicon）或 `-x86_64.pkg`（Intel）；通过 Sparkle 自动更新时会自动安装与本机架构匹配的安装包。
>
> **如何切回正式版渠道：**
> 将 `~/Library/Application Support/RecognizeMe/settings.json` 中的 `"receivePrereleaseUpdates"` 改回 `false`。应用**不会降级**，将继续停留在当前 beta 版本，并在下一个正式版发布后自动升级回正式版（图标同步自动恢复为正式版）。

---
"""


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate RecognizeMe release notes from template + body.")
    parser.add_argument("--channel", required=True, choices=["stable", "beta"])
    parser.add_argument("--version", required=True, help="Marketing version (e.g. 1.6.0 or 1.6.0-beta.1)")
    parser.add_argument("--body-file", default="", help="Optional markdown file containing release changelog body")
    parser.add_argument("--output", required=True, help="Output markdown file path")
    args = parser.parse_args()

    body = ""
    if args.body_file:
        body_path = Path(args.body_file)
        if body_path.is_file():
            body = body_path.read_text(encoding="utf-8").strip()

    if not body:
        if args.channel == "beta":
            body = f"### Changes\n\n- Prerelease build `{args.version}`."
        else:
            body = f"### Changes\n\n- RecognizeMe `{args.version}` release."

    if args.channel == "beta":
        if PRERELEASE_MARKER in body:
            rendered = body + "\n"
        else:
            rendered = build_beta_header(args.version) + "\n" + body + "\n"
    else:
        rendered = body + "\n"

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(rendered, encoding="utf-8")


if __name__ == "__main__":
    main()
