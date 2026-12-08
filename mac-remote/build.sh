#!/bin/bash
# Builds Provider Hub Remote as one universal app for macOS 11 Big Sur and later:
#
#   bash mac-remote/build.sh
#
# Both slices are compiled for the macOS 11 triple, so the compiler refuses any
# API Big Sur lacks. The logos go in as an asset catalogue made from the files
# Source/provider_branding.json names; that file and the icon are copied from
# Source/ too, so the repository keeps one copy of each. Signing is ad hoc unless
# REMOTE_SIGN_IDENTITY names an identity; notarising is the release's job.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SOURCE="$(dirname "$HERE")/Source"
APP="$HERE/Provider Hub Remote.app"
STAGE="$HERE/.build/bundle"
EXECUTABLE=ProviderHubRemote
BACK_DEPLOYED="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-5.5/macosx"

fail() { printf 'build.sh: %s\n' "$*" >&2; exit 1; }

# The run paths a binary carries, one per line (a path may hold spaces), in
# order, slice after slice.
rpaths() { otool -arch all -l "$1" | awk '/cmd LC_RPATH/ { getline; getline; sub(/^[ \t]*path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print }'; }
# The libraries a binary loads through its run paths, from every slice.
rpath_libraries() { otool -arch all -L "$1" | awk '$1 ~ /^@rpath\// { print $1 }' | sort -u; }

rm -rf "${STAGE:?}" "${APP:?}"
mkdir -p "$STAGE" "$APP/Contents/MacOS" "$APP/Contents/Resources"

slices=()
for arch in x86_64 arm64; do
  build=(swift build -c release --package-path "$HERE" --triple "$arch-apple-macosx11.0" --scratch-path "$HERE/.build/$arch")
  "${build[@]}" --product ProviderHubRemoteApp
  slice="$STAGE/$EXECUTABLE-$arch"
  cp "$("${build[@]}" --show-bin-path)/ProviderHubRemoteApp" "$slice"
  # Big Sur's Swift runtime first, then the bundle's own Frameworks. The
  # linker's own entries point into this Mac's Xcode and build folder and go.
  while IFS= read -r path; do
    install_name_tool -delete_rpath "$path" "$slice" 2>/dev/null
  done < <(rpaths "$slice")
  install_name_tool -add_rpath /usr/lib/swift "$slice" 2>/dev/null
  install_name_tool -add_rpath @executable_path/../Frameworks "$slice" 2>/dev/null
  slices+=("$slice")
done
BINARY="$APP/Contents/MacOS/$EXECUTABLE"
lipo -create "${slices[@]}" -output "$BINARY"
# Keep the dSYMs in the per-architecture build directories. SwiftPM also
# puts debug-map entries naming local source directories into the executable.
# Remove those entries before the Developer ID signature seals the bundle.
xcrun strip -S "$BINARY"

# macOS 11 has no Swift concurrency runtime. Nothing here uses it, but should
# the compiler ever link it, the toolchain's back-deployed copy goes in the
# bundle; from macOS 12 the system's own copy in /usr/lib/swift wins.
if rpath_libraries "$BINARY" | grep -qx "@rpath/libswift_Concurrency.dylib"; then
  mkdir -p "$APP/Contents/Frameworks"
  cp "$BACK_DEPLOYED/libswift_Concurrency.dylib" "$APP/Contents/Frameworks/"
fi

# Every library a run path must find is in the bundle, except the Swift core
# that the embedded runtime needs and every macOS since 10.14.4 has. No load
# command may name this Mac's toolchain or build folder.
for image in "$BINARY" "$APP/Contents/Frameworks/"*.dylib; do
  [ -f "$image" ] || continue
  while IFS= read -r library; do
    name="${library#@rpath/}"
    [ "$name" = "$(basename "$image")" ] && continue
    if [ "$image" != "$BINARY" ] && [ "$name" = libswiftCore.dylib ]; then continue; fi
    [ -f "$APP/Contents/Frameworks/$name" ] || fail "$(basename "$image") loads $library, which is not in Contents/Frameworks"
  done < <(rpath_libraries "$image")
  names="$(rpaths "$image"; otool -arch all -L "$image")"
  if grep -qE 'Xcode[^/]*\.app|\.xctoolchain|CommandLineTools' <<< "$names" || grep -qF "$HERE/.build" <<< "$names"; then
    fail "$(basename "$image") still names a toolchain or build path"
  fi
done

# The logos the branding catalogue names, and no others: the retired
# app-icon-like files in Source/provider-logos never reach the bundle.
CATALOG="$STAGE/Assets.xcassets"
mkdir -p "$CATALOG"
printf '{"info":{"author":"xcode","version":1}}\n' > "$CATALOG/Contents.json"
logos="$(/usr/bin/python3 -c '
import json, sys
providers = json.load(open(sys.argv[1]))["providers"].values()
print("\n".join(sorted({p["logo"][v] for p in providers for v in ("light", "dark") if v in p.get("logo", {})})))
' "$SOURCE/provider_branding.json")"
while IFS= read -r file; do
  case "$file" in provider-logos/provider-logo-*.png) ;; *) fail "unexpected logo path: $file" ;; esac
  [ -f "$SOURCE/$file" ] || fail "provider_branding.json names $file, which is not in Source/"
  name="$(basename "$file" .png)"
  mkdir -p "$CATALOG/$name.imageset"
  cp "$SOURCE/$file" "$CATALOG/$name.imageset/"
  printf '{"images":[{"idiom":"universal","filename":"%s.png"}],"info":{"author":"xcode","version":1}}\n' "$name" \
    > "$CATALOG/$name.imageset/Contents.json"
done <<< "$logos"
xcrun actool "$CATALOG" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 11.0 \
  --output-partial-info-plist "$STAGE/assets.plist" --output-format human-readable-text > "$STAGE/actool.log"
[ -f "$APP/Contents/Resources/Assets.car" ] || fail "actool made no Assets.car; see $STAGE/actool.log"
cp "$SOURCE/provider_branding.json" "$SOURCE/AppIcon.icns" "$APP/Contents/Resources/"
# The open reading fonts Settings offers (Appearance.swift), each with its
# licence and the manifest that says where it came from.
cp -R "$SOURCE/fonts" "$APP/Contents/Resources/"
[ -f "$APP/Contents/Resources/fonts/inter/OFL.txt" ] || fail "the reading fonts were not copied"

# UIDesignRequiresCompatibility keeps macOS 26 from restyling the window's
# controls in its own Liquid Glass, so a new Mac shows the window Big Sur
# does, with the app's own glass (GlassSurface.swift) or none.
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Provider Hub Remote</string>
  <key>CFBundleDisplayName</key><string>Provider Hub Remote</string>
  <key>CFBundleIdentifier</key><string>com.mistralbridge.providerhub.remote</string>
  <key>CFBundleExecutable</key><string>ProviderHubRemote</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleShortVersionString</key><string>0.1.17</string>
  <key>CFBundleVersion</key><string>19</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>UIDesignRequiresCompatibility</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Provider Hub Remote connects to Provider Hub on your other Mac over your local network or tailnet.</string>
</dict></plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

# The embedded library first, then the app around it.
identity="${REMOTE_SIGN_IDENTITY:--}"
sign=(codesign --force --sign "$identity")
[ "$identity" = "-" ] || sign+=(--options runtime --timestamp)
for library in "$APP/Contents/Frameworks/"*.dylib; do
  [ -f "$library" ] && "${sign[@]}" "$library"
done
"${sign[@]}" "$APP"
codesign --verify --strict --deep "$APP"

printf 'Built %s\n' "$APP"
printf '  architectures: %s\n' "$(lipo -archs "$BINARY")"
for arch in x86_64 arm64; do
  printf '  %s: macOS %s minimum; run paths %s\n' "$arch" \
    "$(vtool -arch "$arch" -show-build "$BINARY" | awk '/minos/ { print $2; exit }')" \
    "$(otool -arch "$arch" -l "$BINARY" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }' | paste -sd ' ' -)"
done
embedded="$(ls "$APP/Contents/Frameworks" 2>/dev/null | paste -sd ' ' - || true)"
printf '  embedded libraries: %s\n' "${embedded:-none (nothing is loaded through a run path)}"
printf '  signed: %s\n' "$([ "$identity" = "-" ] && echo "ad hoc" || echo "$identity, hardened runtime")"
