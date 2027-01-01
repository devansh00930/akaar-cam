# Akaar Cam

iPhone camera app: RAW se bana flat log, 106 LUTs, live LUT previews, manual controls.
Banaya gaya hai iPhone 14 Pro Max ke liye (iOS 17 ya usse naya).

## Build kaise hoti hai

`main` branch par push hote hi GitHub Actions **Build IPA** chalata hai.
Build ke baad repo ke **Releases** page se `AkaarCam.ipa` download karo.

Build fail ho to run ke Summary page par "Build errors" wala box copy karke bhejo.

## iPhone mein install (Windows)

1. PC par Sideloadly install karo aur iPhone ko cable se connect karo.
2. `AkaarCam.ipa` Sideloadly mein daalo, apni Apple ID likho, Start dabao.
3. iPhone par: Settings > General > VPN & Device Management > apni Apple ID > Trust.
4. iPhone par: Settings > Privacy & Security > Developer Mode on karo, phone restart hoga.

Free Apple ID par app 7 din chalti hai. Uske baad step 2 dobara karo.

## Video ka format

- 10-bit HEVC .mov, 4K ya 1080p, 24/25/30/60 fps
- Curve: Apple Log wala, colour primaries: BT.2020
- File par Rec.709 tag hai, taaki editor colours ko apne aap na badle
- **RAW mode:** camera se 14-bit sensor frames leta hai aur app unhe khud log mein develop karti hai. 30 fps tak. Phone zyada garam hoga, stabilization nahi hai.
- **Flip camera:** gol camera button front aur back ke beech badalta hai. App hamesha back camera par khulti hai.
- **Noise reduction:** Settings mein, pehle se on. Kam light ka grain kam karta hai. Slo-mo aur photo mein nahi lagta.
- **Edit:** Exposure, Contrast, Highlights, Shadows, Warmth, Tint, Saturation, Vibrance, Sharpness, Blur (person ke peeche), Vignette. "Save in video" off ho to video flat log hi rehta hai.
- **Log photo:** PHOTO mode mein LUT panel ka "Log". ProRAW se bani flat 10-bit photo, video wale log jaisi.
- **Send problem report:** Settings mein. Dikkat ho to yeh file bhejo.
- **Simple:** ek tap mein normal video. Log, LUT, edits aur RAW band, dobara tap par sab wapas.
- **Zoom:** preview par pinch karo. Lens button dobara dabane se zoom hat jata hai. RAW mein zoom nahi hai.
- **AE/AF lock:** preview par der tak dabao, focus aur exposure lock. Ek tap se khul jata hai.
- **Favorites:** chuni hui LUT ke dil par tap karo, Favorites sabse pehle dikhega.
- **Last shot:** neeche left ka chhota photo dabao, clip ya photo app mein hi khulegi.
- **Reels safe area** aur **Timer:** Settings mein.
- **Lens Fix (patti wala button):** Spot Fix lens ke andar ke dhabbe hatata hai, log aur LUT se pehle. Calibrate se 0.5x, 1x aur 3x ka alag map banta hai (2x wahi 1x wala use karta hai). Jis lens par dhabbe fix ho rahe hain wahan stabilization band rehti hai. ProRAW file waisi hi rehti hai.
- **Dehaze:** photo aur video mein dhundhlapan naap ke utna hi hatata hai. 1x par pehle se 25.
- **Light aur colour:** record karte waqt bhi camera light ke hisaab se badalta hai. Settings ka "Lock light and color while recording" sirf Log ke liye hai aur pehle se band hai.
- **Enhance:** photo mein asli texture aur halka natural grain. Photo aur video dono mein, Simple aur Log mein bhi. Log flat hi rehta hai, sirf detail badhti hai. ProRAW file waisi hi rehti hai.
- **AI Enhance:** photo ko samajhta hai (chehra, phool, khana, bahar, text), dhundh aur noise hatata hai, colour theek karta hai aur 12 MP photo ko 48 MP bana deta hai. Dhoop/sun wali photo mein sky ko dabata hai, shadows kholta hai aur dhundh kam karta hai (Pixel HDR+ jaisa local tone map), sun safed rehta hai. Fast mode: AI detail sirf 12 important tiles par (chehra/cheez), baaki fast upscale. Sab phone ke andar hota hai, internet nahi chahiye. Text par AI detail nahi lagti, warna akshar badal sakte hain. App band ya phone lock hone par bhi AI chalta rehta hai (iOS 26 ya naya). Lens Fix panel mein "Old photo" se purani photo bhi sudhar sakti hai.
- **Sound:** 48 kHz, 24-bit, phone allow kare to stereo.
- **Standard mode:** Apple ka 10-bit HDR (HLG) video log curve mein badalta hai. 60 fps tak, smooth.

Editing: `Akaar_LUTs_cube` pack ki koi bhi .cube LUT clip par lagao
(After Effects: Lumetri Color > Input LUT). Apple Log to Rec.709 wali LUTs bhi kaam karengi.

## Modes

- **PHOTO:** 12 MP ya 48 MP (sirf 1x camera), HEIC ya ProRAW, timer, flash. HEIC photo mein screen wali LUT lag jati hai. ProRAW bina LUT ke save hoti hai.
- **VIDEO:** Standard (4K, 1080p, 60 fps tak) ya RAW (12 MP poora sensor 4:3, 4K, 1080p, 30 fps tak)
- **SLO-MO:** 1080p, 120 ya 240 fps, bina awaaz
- **TIME-LAPSE:** har 0.5 se 10 second mein ek frame

## Folder

- `App/Camera`: camera aur recording
- `App/Render`, `App/Resources/Shaders.txt`: RAW develop, log curve aur LUT (GPU)
- `App/Fix`: Spot Fix, Dehaze, Enhance
- `App/AI`, `App/Models`: photo AI (Core ML)
- `App/LUT`: LUT library aur .cube import
- `App/UI`: screens
- `tools/make_luts.py`: Akaar LUTs yahin se banti hain
- `tools/import_packs.py`: downloaded LUTs ko log ke liye convert karta hai
- `tools/keep.json`: sirf wo LUTs jo ek dusre se saaf alag hain
- `CREDITS.md`: downloaded LUTs ke credits. App mein bhi Settings > LUT credits mein hain, inhe mat hatana.
