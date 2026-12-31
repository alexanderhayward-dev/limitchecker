#!/bin/zsh
set -euo pipefail

project_root=${0:A:h:h}
app_path="$project_root/dist/LimitChecker.app"
architectures=(arm64 x86_64)
signing_identity="${CODESIGN_IDENTITY:--}"
app_version="${LIMITCHECKER_VERSION:-0.1.0}"

cd "$project_root"
# Each architecture gets its own scratch directory, and Swift is asked where the products
# are. Since Swift 6.4 both would otherwise land in the same directory, and the paths used
# before still held old builds that were bundled without an error.
typeset -A products
for architecture in "${architectures[@]}"; do
  build_options=(-c release --arch "$architecture" --scratch-path "$project_root/.build/$architecture")
  swift build "${build_options[@]}" --product LimitChecker
  swift build "${build_options[@]}" --product LimitProbe
  products[$architecture]=$(swift build "${build_options[@]}" --show-bin-path)
done

rm -rf "$app_path"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
lipo -create \
  "${products[arm64]}/LimitChecker" \
  "${products[x86_64]}/LimitChecker" \
  -output "$app_path/Contents/MacOS/LimitChecker"
lipo -create \
  "${products[arm64]}/LimitProbe" \
  "${products[x86_64]}/LimitProbe" \
  -output "$app_path/Contents/Resources/LimitProbe"
cp "$project_root/App/Info.plist" "$app_path/Contents/Info.plist"
cp "$project_root/App/LimitChecker.icns" "$app_path/Contents/Resources/LimitChecker.icns"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $app_version" "$app_path/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $app_version" "$app_path/Contents/Info.plist"

sign_options=(--force --sign "$signing_identity")
if [[ "$signing_identity" != "-" ]]; then
  sign_options+=(--options runtime --timestamp)
fi
codesign "${sign_options[@]}" "$app_path/Contents/Resources/LimitProbe"
codesign "${sign_options[@]}" "$app_path"

echo "$app_path"
