# Karim's Tracker — iPhone app

A native iOS shell (Capacitor) around the live web app at https://karim4547.github.io/tracker/.
The app loads the live site, so web updates show up without rebuilding. Data syncs through
Settings → Cloud sync. Progress photos stay on each device.

Builds run on GitHub Actions (`.github/workflows/ios.yml`) and produce an unsigned `.ipa`
that SideStore signs with a free Apple ID. The SideStore source is `sidestore.json` in the repo root.
