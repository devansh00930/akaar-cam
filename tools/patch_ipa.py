"""Adds the background work names for the bundle ID that Sideloadly makes: python tools/patch_ipa.py AkaarCam.ipa TEAMID out.ipa

iOS only lets the AI go on in a closed app when Info.plist lists a name that starts with the real bundle ID.
With a free Apple ID Sideloadly changes com.devansh.akaarcam to com.devansh.akaarcam.TEAMID. The team ID is in its log.
"""
import plistlib, sys, zipfile

source, team, target = sys.argv[1:4]
with zipfile.ZipFile(source) as old, zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as new:
    for item in old.infolist():
        data = old.read(item)
        if item.filename == "Payload/AkaarCam.app/Info.plist":
            info = plistlib.loads(data)
            names = info["BGTaskSchedulerPermittedIdentifiers"]
            base = f"{info['CFBundleIdentifier']}.{team}"
            info["BGTaskSchedulerPermittedIdentifiers"] = names + [n for n in (f"{base}.*", f"{base}.ai.*") if n not in names]
            data = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)
        new.writestr(item, data)
