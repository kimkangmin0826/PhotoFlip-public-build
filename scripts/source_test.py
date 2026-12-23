import hashlib
import json
import plistlib
import tempfile
import zipfile
from pathlib import Path

from source import BUNDLE, build


def ipa(path, version, bundle=BUNDLE):
    info = {"CFBundleIdentifier": bundle, "CFBundleShortVersionString": version, "CFBundleVersion": "2",
            "NSPhotoLibraryUsageDescription": "why"}
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr("Payload/PhotoFlip.app/Info.plist", plistlib.dumps(info))
    return path


def refused(*args):
    try:
        build(*args)
    except SystemExit:
        return True
    return False


with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    build(ipa(root / "a.ipa", "1.1.0"), "o/r", root / "none.json", root / "one", "first")
    build(ipa(root / "b.ipa", "1.1.1"), "o/r", root / "one/apps.json", root / "two", "second")
    versions = json.loads((root / "two/apps.json").read_text())["apps"][0]["versions"]
    assert [v["version"] for v in versions] == ["1.1.1", "1.1.0"]
    first = json.loads((root / "one/apps.json").read_text())["apps"][0]["versions"][0]
    assert versions[1] == first, "a published version must be kept unchanged"
    # versions compare as numbers, not as text
    build(ipa(root / "e.ipa", "1.10.0"), "o/r", root / "two/apps.json", root / "three", "ten")
    assert refused(ipa(root / "f.ipa", "1.9.0"), "o/r", root / "three/apps.json", root / "x", "older than 1.10")
    # a broken previous source stops the publish instead of dropping the history
    (root / "broken.json").write_text("{")
    try:
        build(root / "e.ipa", "o/r", root / "broken.json", root / "y", "broken")
        raise AssertionError("broken source was accepted")
    except json.JSONDecodeError:
        assert not (root / "y/apps.json").exists()
    assert versions[0]["size"] == (root / "two/PhotoFlip-1.1.1.ipa").stat().st_size
    assert versions[0]["downloadURL"].endswith("/v1.1.1/PhotoFlip-1.1.1.ipa")
    digest = hashlib.sha256((root / "two/PhotoFlip-1.1.1.ipa").read_bytes()).hexdigest()
    assert (root / "two/PhotoFlip-1.1.1.ipa.sha256").read_text() == f"{digest}  PhotoFlip-1.1.1.ipa\n"
    assert refused(root / "a.ipa", "o/r", root / "two/apps.json", root / "x", "old")
    assert refused(ipa(root / "c.ipa", "1.2"), "o/r", root / "none.json", root / "x", "two parts")
    assert refused(ipa(root / "d.ipa", "1.2.0", "other"), "o/r", root / "none.json", root / "x", "bundle")
print("ok")
