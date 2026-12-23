#!/bin/bash
# Builds, signs and (with --install) installs Screendive.
# Signed with the same certificate every time, so macOS keeps its permissions across rebuilds.
set -euo pipefail
cd "$(dirname "$0")"
pick() { security find-identity -v -p codesigning | awk -F'"' -v kind="$1" 'index($2, kind) {print $2; exit}'; }
id=${SIGN_ID:-$(pick "Developer ID Application")}
id=${id:-$(pick "Apple Development")}
if [[ -z $id ]]; then
  cat >&2 <<'MSG'
No signing certificate found.
Add a free Apple ID in Xcode > Settings > Accounts > Manage Certificates, then run this again.
To build anyway, use SIGN_ID=- ./build.sh. macOS will then forget its permissions after every build.
MSG
  exit 1
fi
swift build -c release --product Screendive
app=dist/Screendive.app
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/Screendive "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"; cp Resources/Screendive.icns NOTICES.md "$app/Contents/Resources/"
for b in .build/release/*.bundle; do [[ -e $b ]] && cp -R "$b" "$app/Contents/Resources/"; done
codesign --force --options runtime --timestamp=none --entitlements Resources/Screendive.entitlements -s "$id" "$app"
codesign --verify --strict --deep "$app"
codesign -d -r- "$app" 2>&1 | grep designated
if [[ ${1:-} == --install ]]; then
  pkill -x Screendive || true
  dest="$HOME/Applications/Screendive.app"; mkdir -p "$HOME/Applications"
  # Replace the contents in place of the old copy, only once the new one is complete.
  rm -rf "$dest.new"; ditto "$app" "$dest.new"
  if [[ -e $dest ]]; then /usr/bin/trash "$dest"; fi
  mv "$dest.new" "$dest"; echo "Installed $dest"; open "$dest"
fi
