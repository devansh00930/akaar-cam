Makes `App/Models/*.mlpackage` and `App/Resources/tone.bin`. Only needed to change the AI models.

1. Python 3.11 with `torch==2.5.1`, `numpy<2`, `coremltools==8.3.0` (newer torch has no `torch.jit.trace`). Linux or macOS.
2. Put these into `tools/ai/w/`: `realesr-general-x4v3.pth` and `realesr-general-wdn-x4v3.pth` (Real-ESRGAN release v0.2.5.0, saved with the prefix `v0.2.5.0_`), `sRGB_LUTs.pth` and `sRGB_classifier.pth` (HuiZeng/Image-Adaptive-3DLUT).
3. `cd tools/ai && python conv.py`

The last line must print the tone reference `1.3106 0.8493 -1.2105`.
