# Akaar Cam: handover for coding agents

Own iPhone camera app of Devansh, a video editor. Main phone: iPhone 14 Pro Max, iOS 27. SwiftUI + AVFoundation + Metal + Core ML, Swift 5 mode, iOS 17 or later.
README.md explains the features (Hinglish). CREDITS.md has the licences and must stay complete.

## How to work with him

- Reply in simple Hinglish. App UI text stays in simple English, few options, no clutter.
- He works on Windows and has no Mac. Give one PowerShell block instead of many small commands.
- Be honest about limits: no app creates real 16K detail or equals a newer iPhone.
- Never ask for or type his passwords, Apple ID or 2FA codes. Never add his personal photos to this repo: it is or may become public.

## State on 31 Dec 2026

- Version 2.0 is on the phone.
- Version 2.1 (AI Enhance) is finished in `main`. All tests and the simulator check passed. **No IPA exists yet**: the Build IPA run was not started because the free GitHub Actions minutes for private repos were used up, or because of a billing problem on the account.

### Next steps

1. When the repo is public or the minutes are back: `gh workflow run "Build IPA" --repo devansh00930/akaar-cam`. It takes 1 to 2 minutes and publishes `AkaarCam.ipa` under Releases (`v2.1-buildN`). If the run is refused because of billing, tell him. Do not move the repo to a second free account, GitHub allows one per person.
2. Install with Sideloadly on his PC: iPhone on cable, choose the new IPA, he signs in, Start. Free Apple ID: the app runs 7 days, then install again. The 2.0 on the phone ends about 6 Jan 2027.
3. Ask him to test 2.1 on the phone and to send Settings > Send problem report. Lines starting with `AI` show the time per photo and what was recognised. Time and memory on the phone are not known yet. On the build Mac (CPU only) one 12 MP photo took about 63 s and roughly 900 MB on top.
4. 2.0 was never confirmed by him either: colour of Simple video (was yellow in 1.9) and brightness of Log photos.

### Ideas he has not approved yet

- PORTRAIT mode with depth, f/1.4 to f/16 slider, people and objects, 3x by default.
- Questions still open: was the 1x lens glass changed before or after his hazy photos, is the crash with 0.5x in PHOTO gone, keep RAW in video or not.

## Build and test

- There is no local build on Windows. Everything runs on GitHub's Macs.
- Push to `main`: Build IPA (device build and release).
- Push to `simulator-check`: all tests in `tools/tests`, app start in the simulator, screenshots printed as base64 between `SHOT name BEGIN` and `SHOT name END` in the log. Takes 5 to 8 minutes. Count `ALIVE` in the log (7 expected) and look for `error:`.
- macOS minutes count 10x in a private repo (about 200 real minutes a month). Collect changes before you push. Use `[skip ci]` for text changes.
- **Look at the pictures** (`p_ai_1` to `p_ai_6`, `p_fix_*`), not only at the test results. Wrong AI tiles once passed almost all tests.
- New version: change `MARKETING_VERSION` in `project.yml` and the release name in `.github/workflows/build.yml`.
- A new Swift file that the tests use must be in the source lists of both workflows.

## Where things are

- `App/Camera/CameraEngine.swift`: session, modes, capture, saving. `photoTaken` decides between log, AI and normal finishing.
- `App/Fix`: Spot Fix (gain map per lens), measured haze (`hazePart`), Enhance (`PhotoFixer`, works in strips).
- `App/Render`: Metal frames, LUT, `PhotoGrader` (LUT, edits, HEIC with HDR layer), `LogPhoto`.
- `App/AI/PhotoBrain.swift`: Apple Vision, subject, faces, text.
- `App/AI/AIFinisher.swift`: order is look, spots and haze, colour cube, then detail in tiles of 512 with margin 16 (step 480), blended and coloured per tile.
- `App/AI/AIQueue.swift`: photos are stored in Application Support first, one at a time, paused in the background, after two crashes the original is saved.
- `App/Resources/Shaders.txt`: Metal code, compiled when the app starts. Uniform structs must match the Swift ones.
- `tools/ai`: scripts that made the Core ML models.

## Mistakes that must not come back

- Apple maker notes without the HDR layer make photos black in Photos. `PhotoGrader.cleaned` handles this.
- Capture photos in Display P3, sRGB cuts strong reds.
- `CIContext.render(_:to: CVPixelBuffer, bounds:)` places the picture by its own zero point. Move the image, not the bounds.
- Keep large photos in a CVPixelBuffer for tiled work. A CGImage is copied again for every tile and the run takes 20 minutes.
- Do not run a wide blur on a full-size photo, it needs hundreds of MB. Use the small copy.
- ToneBrain must stay FLOAT32, half precision changes the colours.
- Raise dark colours towards the old colour, not by multiplying: dark blue starts to glow.
- No AI detail on text, it makes up letters.
- Close every `beginConfiguration`, also after an error. An open one crashed 0.5x PHOTO.
- Do not lock white balance and exposure when Simple recording starts, the video turns yellow.
- Stabilization is off on a lens whose spots are being fixed, because the spots would move.
- Log stays flat: Enhance only adds detail there.
