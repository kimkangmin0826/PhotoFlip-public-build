"""Build the SideStore source (apps.json) from a verified IPA.

usage: source.py IPA OWNER/REPO PREVIOUS_APPS_JSON OUT_DIR   (notes come from $NOTES)
"""
import datetime
import hashlib
import json
import os
import plistlib
import shutil
import sys
import zipfile
from pathlib import Path

BUNDLE = "com.photoflip.princess"


def build(ipa, repo, previous, out, notes):
    with zipfile.ZipFile(ipa) as archive:
        info = plistlib.loads(archive.read("Payload/PhotoFlip.app/Info.plist"))
    if info["CFBundleIdentifier"] != BUNDLE:
        sys.exit(f"Unexpected bundle id: {info['CFBundleIdentifier']}")
    version, build_number = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    versions = json.loads(previous.read_text())["apps"][0]["versions"] if previous.exists() else []
    parts = tuple(map(int, version.split(".")))
    if len(parts) != 3 or any(parts <= tuple(map(int, old["version"].split("."))) for old in versions):
        sys.exit(f"Version {version} must be x.y.z and newer than every published version")

    out.mkdir(parents=True, exist_ok=True)
    name = f"PhotoFlip-{version}.ipa"
    shutil.copyfile(ipa, out / name)
    digest = hashlib.sha256((out / name).read_bytes()).hexdigest()
    (out / f"{name}.sha256").write_text(f"{digest}  {name}\\n")
    latest = {
        "version": version,
        "buildVersion": build_number,
        "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "localizedDescription": notes,
        "downloadURL": f"https://github.com/{repo}/releases/download/v{version}/{name}",
        "size": (out / name).stat().st_size,
        "sha256": digest,
        "minOSVersion": info.get("MinimumOSVersion", "17.0"),
    }
    source = {
        "name": "PhotoFlip",
        "identifier": "com.photoflip.princess.source",
        "apps": [{
            "name": "PhotoFlip",
            "bundleIdentifier": BUNDLE,
            "developerName": "PhotoFlip",
            "localizedDescription": "사진 보관함의 기존 사진을 좌우반전하는 PhotoFlip · Princess Edition",
            "iconURL": f"https://raw.githubusercontent.com/{repo}/build/public/PhotoFlip/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png",
            "appPermissions": {
                "entitlements": [],
                "privacy": {key: info[key] for key in info if key.endswith("UsageDescription")},
            },
            "versions": [latest, *versions],
        }],
        "news": [],
    }
    (out / "apps.json").write_text(json.dumps(source, ensure_ascii=False, indent=2))
    return version


if __name__ == "__main__":
    ipa, repo, previous, out = sys.argv[1:]
    print(build(Path(ipa), repo, Path(previous), Path(out), os.environ["NOTES"]))
