# Akaar Cam: handover for coding agents

Own iPhone camera app of Devansh, a video editor. Main phone: iPhone 14 Pro Max, iOS 27. SwiftUI + AVFoundation + Metal + Core ML, Swift 5 mode, iOS 17 or later.
README.md explains the features (Hinglish). CREDITS.md has the licences and must stay complete.

## How to work with him

- Reply in simple Hinglish. App UI text stays in simple English, few options, no clutter.
- He works on Windows and has no Mac. Give one PowerShell block instead of many small commands.
- Be honest about limits: no app creates real 16K detail or equals a newer iPhone.
- Never ask for or type his passwords, Apple ID or 2FA codes. Never add his personal photos to this repo: it is or may become public.

## State on 1 Jan 2027

- Version 2.1 (AI Enhance) was installed on 31 Dec 2026.
- Version 2.2 is release `v2.2-build27` (fast AI: detail on at most 12 important tiles, `AI steps:` timing line; HDR+ style sun processing: `backlight()` detects sun, tone cube lowers exposure/raises shadow floor, guided-filter `LocalTone` opens deep shadows, per-pixel highlight LUT darkens sky and keeps the sun white; summary tag `"sun light"`). He installs it himself. Do not use `v2.2-build19`, it crashes when a LUT is chosen. In 2.2 the AI goes on when the app is closed or the phone is locked. Tests passed. The part that only a real iPhone can show is open: whether iOS gives the long background time to a sideloaded app (`AKLongWork`) and whether the Neural Engine works in the background. Without it there are about 30 seconds after closing, then the photo waits for the next start. The problem report says what happened ("no long time", "closed with", "Neural Engine refused").
- Version 2.3 is release `v2.3-build29` (portrait-mode merged): **Portrait** mode with blur slider f/16 to f/1.4, tap what stays sharp, uses iPhone depth picture when the photo has one (else person/object subject mask), portrait screen shows `PORTRAIT`, `Blur` slider, `Tap what should stay sharp`; photos saved as normal (AI + portrait blur in `App/AI/AIFinisher.swift` / `PhotoGrader`), `PortraitBlur.note` in problem report. **Auto Macro** (Settings, on by default): 1x photos take the 0.5x lens when something is too near. **No Spot Fix in Portrait** (button says "Not in Portrait"; close-up photos have moved pixels because depth, so Spot Fix is also skipped for macro). Natural AI colour guard runs after sun tone in the colour cube (`natural(..., sun:)`) so white stays white, sky not pale, shadows not purple and skin warm. Simulator tests passed (`ai_1` to `ai_9`, portrait screen alive).
- Before each install run `tools/patch_ipa.py`, or the long background time is refused. Sideloadly changes the bundle ID.
- The repo is public now, so builds are free. The Apple silicon Macs of GitHub can be busy for a long time ("job was not acquired by Runner"), so the IPA is built on `macos-15-intel`. The tests need Apple silicon: push to `simulator-check` uses `macos-15`, or start the workflow by hand with the runner `macos-26`.

### Next steps

1. For a new version: download `AkaarCam.ipa` from the newest release and run `tools/patch_ipa.py` on it.
2. Install with Sideloadly on his PC: iPhone on cable, choose the new IPA, he signs in, Start. Free Apple ID: the app runs 7 days, then install again.
3. Ask him to test build 29 (2.3): try Portrait (blur slider, tap what stays sharp, 1x/2x/3x), Auto Macro close-up, and retake the terrace sun/backlit photo and compare with the normal camera; take 2 or 3 photos, lock the phone at once, look into Photos after 2 minutes. Then ask him to send Settings > Send problem report. Lines starting with `AI` show the time per photo and what was recognised; `AI steps:` shows look/fix/colour/detail/write time and how many tiles ran. Time and memory on the phone are not known yet. On the build Mac (CPU only) one 12 MP photo took about 63 s before fast mode; with 12 tiles it takes about a third. Fast mode still cannot finish 48 MP full detail in 1-2 s; help him see the real time from the report.
4. 2.0 was never confirmed by him either: colour of Simple video (was yellow in 1.9) and brightness of Log photos.

### Ideas he has not approved yet

- Questions still open: was the 1x lens glass changed before or after his hazy photos, is the crash with 0.5x in PHOTO gone, keep RAW in video or not.

## Build and test

- There is no local build on Windows. Everything runs on GitHub's Macs.
- Push to `main`: Build IPA (device build and release).
- Push to `simulator-check`: all tests in `tools/tests`, app start in the simulator, screenshots printed as base64 between `SHOT name BEGIN` and `SHOT name END` in the log. Takes 5 to 8 minutes. Count `ALIVE` in the log (7 expected) and look for `error:`.
- If the repo becomes private again, macOS minutes count 10x (about 200 real minutes a month). Collect changes before you push. Use `[skip ci]` for text changes.
- **Look at the pictures** (`p_ai_1` to `p_ai_6`, `p_fix_*`), not only at the test results. Wrong AI tiles once passed almost all tests.
- New version: change `MARKETING_VERSION` in `project.yml` and the release name in `.github/workflows/build.yml`.
- A new Swift file that the tests use must be in the source lists of both workflows.

## Where things are

- `App/Camera/CameraEngine.swift`: session, modes, capture, saving. `photoTaken` decides between log, AI and normal finishing.
- `App/Fix`: Spot Fix (gain map per lens), measured haze (`hazePart`), Enhance (`PhotoFixer`, works in strips).
- `App/Render`: Metal frames, LUT, `PhotoGrader` (LUT, edits, HEIC with HDR layer), `LogPhoto`, `PortraitBlur` (Portrait depth map, subject mask, f-stop blur).
- `App/AI/PhotoBrain.swift`: Apple Vision, subject, faces, text.
- `App/AI/AIFinisher.swift`: order is look, spots and haze, colour cube, then detail in tiles of 512 with margin 16 (step 480), blended and coloured per tile. Fast mode runs the detail model on at most 12 important tiles (`tileLimit`); the rest gets a fast upscale. Problem report has an `AI steps:` line with time per step.
- `App/AI/AIQueue.swift`: photos are stored in Application Support first, one at a time, goes on in the background while iOS gives time, after three crashes the original is saved.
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
- `withUnsafeBufferPointer` of an empty array still has a base address. Check the optional itself.
- The AI never uses the graphics chip (`usesProcessor`, software `CIContext`, Vision without GPU), because iOS takes it away when the app is closed.
- No AI detail on text, it makes up letters.
- Close every `beginConfiguration`, also after an error. An open one crashed 0.5x PHOTO.
- Do not lock white balance and exposure when Simple recording starts, the video turns yellow.
- Stabilization is off on a lens whose spots are being fixed, because the spots would move.
- Log stays flat: Enhance only adds detail there.

## Version 2.4 (1 January 2027)

- `App/AI/Retouch.swift`: the last touch on the finished pixels. `sun`: finds the sun and the sky on a 256 px copy, takes glare off the walls, opens them, deepens the sky, gold only as far as the light is already golden. `bloom`: texture in pale petals and a soft vignette for flowers and food. Tried on the user's own four photos; a fog colour taken from the sky made real walls green, so each colour is measured alone.
- `AIFinisher.closer`: brings shadows, greens and pale tones back to the camera's photo. Measured against iPhone photos of the same scene. Do not remove it: without it shadows turn black and leaves too green.
- Focus: a tap focuses once and holds until the scene changes. A long press locks after focus and exposure have really finished (`holdWhenSharp`), and also stops lens switching.
- Live picture: photo modes drop late frames and use screen-size frames, the preview draws each new frame once at up to 60 checks a second, status values publish only real changes.
- Background: AIQueue reports progress every second (`startPulse`), waits for the open app when under 500 MB are free, and Portrait blurs in place. The problem report shows MB free, live fps and how the long time ended.
- Not proven on the iPhone yet: focus lock, live picture speed, the long background task.

## Version 2.5 (1 January 2027): Night mode

- iOS gives its own Night mode to no other app, so the app makes one. `App/Night/NightStack.swift` (plain Swift): `NightPlan` picks times and ISO, `NightStack.merge` puts 6 to 9 long photos and 2 or 3 dark ones together. It lines up small tiles, leaves out what moved (by light and by colour), and takes lamps from the dark photos.
- `App/Night/NightCamera.swift`: takes the series with bracketed captures. Any problem ends in a normal single photo.
- `CameraEngine.updateNight`: dark means ISO times seconds above 28 (18 on 0.5x, 3x and front) for about a second. Then 1x leaves the double camera, because that one has no manual exposure. Only PHOTO, not with flash, RAW, log or manual exposure.
- `AIFinisher`: `isNight` (ISO times seconds of the file at least 25) switches off the sun steps, which took lamps for a sun and opened the dark, and lowers AI detail to 0.3 at most. Do not add AI detail because of grain: it paints things that are not there.
- Test: `tools/tests/night_test.swift`, quick run by a push to the branch `night-check`.
- Not proven on the iPhone yet: the whole series (times, alignment, how long it takes) and the change of camera in the dark.

## Version 2.6 (2 January 2027): Lush Green and the new log photo

- He showed a log picture and its finished edit that he likes very much ("same log, same colours"). Both were measured against the normal photo of the same scene.
- Log photo: `LogPhoto.flat` writes the finished photo as Apple Log in Rec. 2020, white at 69 %. It is no longer made from ProRAW (`LogPhoto.make` stays for RAW data only). The live picture uses `LogPhoto.preview`, so it looks like the file. "Also save log" saves both.
- Look `akaar.lush-green`: `tools/green_look.py` holds the formula and puts it at the end of `looks.bin`. Run it again after `make_luts.py`. It belongs together with vignette 0.7 (`LUTStore.greenVignette`) and `PhotoEffects.adapts`, which makes dark photos brighter first. Brightness is changed with one factor for all colours, else flowers turn pale.
- `AIFinisher.isGreen`: plants without a sky get the look by themselves. Switch: Settings > Green look for plants.
- Test: `tools/tests/look_test.swift`. His own photos are not in the repo, because it is public.

## Version 2.7 (2 January 2027): balance and "Task failed"

- "Task failed" in the closed app: iOS ends continued work when its progress does not move for about 30 seconds (Apple engineers in the developer forums). The progress ran to 97 % with the speed of the open app and then stood still, because a closed app may not use the graphics chip and is much slower. It also went back when photos were added. `SteadyProgress` moves with every call and never goes back. Each photo is stored first, so none was lost.
- iOS still writes "Task failed" when the app is swiped away or killed for memory. Nothing can be done about that from inside.
- Green look: as strong as there is green in the photo (`PhotoGrader.measure`), 55 % at least. With little green, whites stay white and the vignette is weaker.
- Against the sun: the darkest walls open a little more, without extra contrast or strong colours. AI detail fades out in the dark (it made bricks look like wood).
- Test: `tools/tests/progress_test.swift`, `look_test.swift` (floor).

## Version 2.8 (2 January 2027): selfies

- Front photos were saved unmirrored, while the live picture is mirrored. His iPhone saves them mirrored, so he saw his face turned around. `CameraEngine.turn` sets mirroring on the photo connection, switch: Settings > Mirror selfies (on). iOS writes it into the orientation of the file (5, 7, 2, 4). Videos stay unmirrored.
- Skin: `toneCube` takes the skin colour from the camera photo and not from the one after haze removal. Measured on his selfies: red to green was 1.23 in the app and 1.28 in the iPhone photo.
- Test: `look_test.swift` (mirrored), `ai_test.swift` (ai_mirror).
