# 뽀또포토 (PhotoFlip)

PhotoFlip uses PhotoKit to mirror selected photos in the iPhone photo library. The app targets iOS 17 and later. Image processing runs on the device. The one exception to staying on the device is couple sharing (below): once connected, the memories are uploaded.

## Memories

"♡ 추억" keeps copies of chosen photos inside the app (`Application Support/Memories`, part of the iCloud device backup) and plays them as a slideshow per year. Removing a memory never touches the photo library. Import from the Files app (ordered by the number in the file name) or the photo picker. Over USB, copy files into the 뽀또포토 folder with file sharing, then import them in the app. Personal photos must never be committed; CI refuses any image other than the app icon.

## Couple sharing

Two devices connect once with a one-time code and then share the memories through a private Supabase project (see [supabase/README.md](supabase/README.md)). The other device receives a copy resized to 2048 px on the long side; the original stays where it was added. A photo removed by one side is removed for both; the other device keeps the file in `Memories/Removed` for 30 days.

## Build and verify

Run **Actions → iOS verification → Run workflow**. The manual workflow uses one free standard GitHub-hosted macOS runner and has a 90-minute timeout. It runs the unit, UI and PhotoKit integration tests in a fresh simulator, using synthetic images only.

A passed run keeps the **PhotoFlip-iOS** artifact for 30 days: `PhotoFlip-unsigned.ipa`, `PhotoFlip-unsigned.ipa.sha256` and `test-results.json`. The production IPA targets arm64 iPhones. See [DISTRIBUTION.md](DISTRIBUTION.md) for publishing and [INSTALL.md](INSTALL.md) for installing.

## Updates through a SideStore source

Source URL: `https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/latest/download/apps.json`

Open this on the iPhone to add it: `sidestore://source?url=https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/latest/download/apps.json`

A copy installed from an IPA file is not linked to the source, so SideStore shows no Update button for it. Install PhotoFlip once from the source page with the same Apple Account and an unchanged bundle ID. SideStore should then replace the installed app in place (read from SideStore source code, not yet confirmed on a device). Do not delete the old app first.

To publish a version, follow [DISTRIBUTION.md](DISTRIBUTION.md).
