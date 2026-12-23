# 뽀또포토 (PhotoFlip)

PhotoFlip uses PhotoKit to mirror selected photos in the iPhone photo library. The app targets iOS 17 and later. Image processing runs on the device.

## Memories

"♡ 추억" keeps copies of chosen photos inside the app (`Application Support/Memories`, part of the iCloud device backup) and plays them as a slideshow per year. Removing a memory never touches the photo library. Import from the Files app (ordered by the number in the file name) or the photo picker. Over USB, copy files into the 뽀또포토 folder with file sharing, then import them in the app. Personal photos must never be committed; CI refuses any image other than the app icon.

## Build and verify

Run **Actions → iOS verification → Run workflow**. The manual workflow uses one standard GitHub-hosted macOS runner and has a 40-minute timeout. It compiles and runs the EXIF orientation, settings UI, and PhotoKit integration tests. The integration test uses a synthetic image in an isolated simulator.

If packaging is enabled and verification passes, download the **PhotoFlip-iOS** artifact within one day. It contains `PhotoFlip-unsigned.ipa`, `PhotoFlip-unsigned.ipa.sha256`, and `test-results.json`. The production IPA targets arm64 iPhones. Compare the SHA-256 value using `Get-FileHash .\PhotoFlip-unsigned.ipa -Algorithm SHA256` in Windows PowerShell.

## Updates through a SideStore source

Source URL: `https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/latest/download/apps.json`

Open this on the iPhone to add it: `sidestore://source?url=https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/latest/download/apps.json`

A copy installed from an IPA file is not linked to the source, so SideStore shows no Update button for it. Install PhotoFlip once from the source page with the same Apple Account and an unchanged bundle ID. SideStore should then replace the installed app in place (read from SideStore source code, not yet confirmed on a device). Do not delete the old app first.

To publish a version: raise `MARKETING_VERSION` (x.y.z) and `CURRENT_PROJECT_VERSION`, then run the workflow with `release` enabled and `notes` filled in. Only a run whose tests pass publishes.

## Install and refresh on an iPhone

1. On Windows, follow the official requirements for iTunes and iLoader. Connect the iPhone by USB, trust the computer, and use iLoader to install SideStore with your free Apple Account.
2. On the iPhone, trust your developer app and enable Developer Mode. Connect to Wi-Fi and LocalDevVPN, sign in to SideStore with the same account, and refresh SideStore once before adding an IPA.
3. Save the verified IPA in Files and select it through **SideStore → My Apps → +**. SideStore applies the required development signature. Use Wi-Fi and LocalDevVPN for later refreshes from the iPhone. With a free account, check expiry in My Apps and refresh before seven days elapse.

Enter Apple Account credentials on your own devices. Keep pairing files and signing materials out of GitHub.

[SideStore prerequisites](https://docs.sidestore.io/docs/installation/prerequisites.html) · [Initial installation](https://docs.sidestore.io/docs/installation/install) · [SideStore FAQ](https://docs.sidestore.io/docs/faq.html)
