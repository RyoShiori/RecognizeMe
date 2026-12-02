# RecognizeMe Bundled Component Licenses & Third-Party Notices

This directory (`Contents/Resources/Licenses/`) accompanies the binary distribution of **RecognizeMe** as an aggregate of separately licensed components:

1. **RecognizeMe Application & Preference Pane Source Code (`GPL-3.0-only`)**
   - Copyright © 2026 Ryo (`RyouDYFZ`).
   - Full license text: `GPL-3.0.txt`
   - Corresponding source code: <https://github.com/RyouDYFZ/RecognizeMe>

2. **`AntiSpoofLiveness` Presentation-Attack Detection Model Weights (Non-Commercial Research Only — NOT GPL-3.0)**
   - Fine-tuned on **CelebA-Spoof** (`ZhangYuanhan-AI/CelebA-Spoof`, non-commercial research only) from **ImageNet-1K** pretrained `tf_efficientnetv2_b0.in1k` via `timm` (`Ross Wightman` / `Google LLC`, `Apache-2.0`).
   - Full license & `Apache-2.0` architecture attribution: `AntiSpoofLiveness-LICENSE.txt`
   - Upstream model repository: <https://huggingface.co/RyouDYFZ/RecognizeMe-AntiSpoofLiveness>

3. **`FacePrintArcFace` Face Recognition Model Weights (MIT Code + WebFace4M Non-Commercial Terms — NOT GPL-3.0)**
   - Converted from [`minchul/cvlface_adaface_ir50_webface4m`](https://huggingface.co/minchul/cvlface_adaface_ir50_webface4m) ([`mk-minchul/CVLface`](https://github.com/mk-minchul/CVLface), `MIT License`, Copyright © 2022 Minchul Kim; weights trained on **WebFace4M / WebFace260M** under academic non-commercial terms).
   - Full MIT notice, citation, and dataset terms: `FacePrintArcFace-NOTICE.md`

4. **Bundled UI Animations, Sound Effects, Iconography & Verbatim System UI Terms (Excluded from GPL-3.0)**
   - Bundled Core Animation packages (`faceAnimation_03.ca`, `LockScreenCA/*.ca`), sound effects (`Sounds/*.wav`, `Sounds/unlock.caf`), circular face glyph iconography, and verbatim system localization phrases are NOT licensed under GPL-3.0. All rights remain with their respective copyright holders (Apple Inc. / Alcove), and they are included solely for personal, non-commercial research and educational evaluation.
   - RecognizeMe is an independent project and is not affiliated with or endorsed by Apple Inc.

5. **`Sparkle` macOS Update Framework (`MIT License` + External Permissive Notices)**
   - Embedded via Swift Package Manager from [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle).
   - Full license and external component notices (`bsdiff`, `sais-lite`, `orlp/ed25519`, `SUSignatureVerifier`): `Sparkle-LICENSE.txt`

---

**Overall Non-Commercial Distribution Rule**: Because this application bundle includes non-commercial machine learning weights and excluded third-party reference assets, **the bundled application as a whole may NOT be used or redistributed for commercial purposes**. Anyone exercising `GPL-3.0` rights to distribute a commercial derivative of the source code must replace both model weight packages and all non-GPL assets.
