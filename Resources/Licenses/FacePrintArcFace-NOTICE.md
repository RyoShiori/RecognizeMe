# FacePrintArcFace Model Notice (`AdaFace IR-50` / `WebFace4M`)

This directory contains `FacePrintArcFace.mlmodelc` (and its similarity calibration lookup table `calibration_lut.json`), converted to CoreML MLProgram from the upstream pretrained model [`minchul/cvlface_adaface_ir50_webface4m`](https://huggingface.co/minchul/cvlface_adaface_ir50_webface4m).

**Important: `FacePrintArcFace.mlmodelc` is NOT licensed under GPL-3.0.**

---

## 1. Model Weights — Non-Commercial Academic Research Restriction (`WebFace4M`)

- **Upstream Model Card**: <https://huggingface.co/minchul/cvlface_adaface_ir50_webface4m>
- **Training Dataset**: **WebFace4M** (a 4M-image subset of **WebFace260M**, Zhu et al., CVPR 2021; <https://www.face-benchmark.org/>).
- **Restriction**: Per the upstream CVLFace Model Card (*"Please cite the original paper and follow the license of the training dataset"*) and the WebFace260M / WebFace4M Dataset Agreement, the training dataset and derived pretrained weights are restricted strictly to **non-commercial academic and educational research**.
- **Commercial Prohibition**: You may **not** use, deploy, or redistribute `FacePrintArcFace.mlmodelc` (or its `weight.bin` parameters) in any commercial product or service. Commercial forks of RecognizeMe must replace this model with weights trained on commercially licensed data.

### Citation

```bibtex
@inproceedings{kim2022adaface,
  title={AdaFace: Quality Adaptive Margin for Face Recognition},
  author={Kim, Minchul and Jain, Anil K and Liu, Xiaoming},
  booktitle={Proceedings of the IEEE/CVF Conference on Computer Vision and Pattern Recognition (CVPR)},
  year={2022}
}
```

---

## 2. Model Architecture & Conversion Code — MIT License (`CVLFace` / `AdaFace`)

Upstream repositories: <https://github.com/mk-minchul/CVLface> and <https://github.com/mk-minchul/AdaFace>

```text
MIT License

Copyright (c) 2022 Minchul Kim

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
