#!/bin/zsh
# Baut "Render Butler.app" und installiert sie in /Applications
set -e
cd "$(dirname "$0")"
NAME="Render Butler"
APP="$NAME.app"
VERSION=$(grep -m1 'let appVersion' main.swift | sed -E 's/.*"(.*)".*/\1/')
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Startbild.png "$APP/Contents/Resources/Startbild.png"
cp Demo.renderbutler "$APP/Contents/Resources/Demo.renderbutler"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp render_server.py thumbs.py online_materials.py step_import.py "$APP/Contents/Resources/"
# Die Lichter liegen nicht im Quelltext: aus der fertigen App übernehmen
[ -f lichter/liste.json ] || ditto "/Applications/$APP/Contents/Resources/Lichter" lichter 2>/dev/null || true
[ -f lichter/liste.json ] || { echo "Ordner lichter fehlt: Contents/Resources/Lichter aus der fertigen App hierher kopieren / copy it here from the released app"; exit 1; }
ditto lichter "$APP/Contents/Resources/Lichter"
mkdir -p "$APP/Contents/Resources/de.lproj" "$APP/Contents/Resources/en.lproj"
printf '"CFBundleName" = "%s";\n' "$NAME" > "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
printf '"CFBundleName" = "%s";\n"CFBundleDisplayName" = "%s";\n' "$NAME" "$NAME" > "$APP/Contents/Resources/de.lproj/InfoPlist.strings"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 main.swift -o "$APP/Contents/MacOS/RenderButler"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>de</string></array>
  <key>CFBundleIdentifier</key><string>local.renderbutler</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleExecutable</key><string>RenderButler</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>3D Model</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleTypeExtensions</key><array><string>obj</string><string>glb</string><string>gltf</string><string>stl</string><string>3mf</string></array>
  </dict><dict>
    <key>CFBundleTypeName</key><string>Render Butler Project</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>CFBundleTypeExtensions</key><array><string>renderbutler</string></array>
  </dict></array>
</dict>
</plist>
PL
codesign --force --sign - "$APP"
echo "Fertig: $(pwd)/$APP (Version $VERSION)"
if [ -z "$NOINSTALL" ] && [ -w /Applications ]; then
  pkill -x RenderButler 2>/dev/null || true
  rm -rf "/Applications/$APP"
  ditto "$APP" "/Applications/$APP"
  echo "Installiert: /Applications/$APP"
fi
