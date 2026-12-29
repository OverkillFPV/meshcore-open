# Updates

GitHub releases are built by the [Build workflow](../.github/workflows/build.yml),
which runs on tag pushes and when a release is published, and attaches every
built platform (Android APK, Windows zip, macOS zip, Linux x86_64 and aarch64
AppImages, web zip) plus `SHA256SUMS.txt` to the release.

The app checks the latest release of the GitHub repo through its API
(`api.github.com`) and compares the release tag's version with the installed
one. The checked repo defaults to `OverkillFPV/meshcore-open` and can be
pointed elsewhere with `--dart-define=MESHCORE_UPDATE_REPO=owner/repo`.

- **Android**: the update prompt downloads the release APK and opens the
  system installer (the app asks for the "install unknown apps" permission
  when Android requires it). A startup check runs at most once a day and
  prompts each new release once; a dismissed prompt is not repeated.
- **Other platforms**: the prompt links to the release page, where the
  downloads and checksums live. The iOS CI job is a compile check, so iOS
  updates ship through the App Store, and the hosted web app already tracks
  the newest release.

**About → Check for updates** runs the same check on demand and reports the
result, up to date included.
