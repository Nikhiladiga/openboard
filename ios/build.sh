#!/bin/zsh
# Builds the iPhone app: the Rust core for iOS, its Swift bindings, the Xcode project (XcodeGen),
# and the app. Writes dist/OpenBoard.ipa, unsigned, for Sideloadly or AltStore to sign and install.
#
# Needs: Xcode (the app, not only the Command Line Tools), Rust (rustup), and XcodeGen
#        (`brew install xcodegen`).
#
# Usage: ios/build.sh           dist/OpenBoard.ipa for an iPhone or iPad
#        ios/build.sh --xcode   set everything up for device and Simulator, then open the project
#                               in Xcode (run it in the Simulator, or on a device with your team)
#        ios/build.sh --clean   remove what this script made
#        VERSION=1.2.0 ios/build.sh   the version to stamp
set -euo pipefail
here=${0:A:h}
root=${here:h}
cd "$root"

version=${VERSION:-0.1.0}
ios_target=17.0
generated=ios/Generated
project=ios/OpenBoardMobile.xcodeproj
derived="$HOME/Library/Developer/OpenBoard/ios"

if [[ " $* " == *" --clean "* ]]; then
  rm -rf "$generated" "$project" "$derived" dist/OpenBoard.ipa
  echo "cleaned"
  exit 0
fi

# Homebrew's rustup is keg-only, so cargo is not on PATH by default.
[[ -d /opt/homebrew/opt/rustup/bin ]] && path=(/opt/homebrew/opt/rustup/bin $path)
for tool in cargo rustup xcodegen; do
  command -v $tool > /dev/null || { echo "$tool is missing. Install Rust from https://rustup.rs and XcodeGen with: brew install xcodegen"; exit 1; }
done
xcodebuild -version > /dev/null 2>&1 || {
  echo "xcodebuild needs Xcode itself. Install Xcode, open it once, then: sudo xcode-select -s /Applications/Xcode.app"
  exit 1
}

# The Rust targets to build: the device, and for --xcode the Simulator on this Mac too.
typeset -A platforms
platforms=(aarch64-apple-ios iphoneos)
if [[ " $* " == *" --xcode "* ]]; then
  if [[ $(uname -m) == arm64 ]]; then
    platforms+=(aarch64-apple-ios-sim iphonesimulator)
  else
    platforms+=(x86_64-apple-ios iphonesimulator)
  fi
fi

echo "rust core (this Mac, for the Swift bindings)"
bindings=$(mktemp -d)
# Cargo finds core/.cargo/config.toml and uniffi-bindgen finds core/uniffi.toml only from inside core/.
(
  cd core
  cargo build --release --lib --quiet
  cargo run --release --quiet --bin uniffi-bindgen -- \
    generate --library "$root/core/target/release/libopenboard_core.dylib" --language swift --out-dir "$bindings" > /dev/null
)
mkdir -p "$generated/ffi"
cp "$bindings/OpenBoardCore.swift" "$generated/OpenBoardCore.swift"
cp "$bindings/OpenBoardCoreFFI.h" "$generated/ffi/OpenBoardCoreFFI.h"
# Swift looks for a file with this name in the include path.
cp "$bindings/OpenBoardCoreFFI.modulemap" "$generated/ffi/module.modulemap"
rm -rf "$bindings"

for target platform in ${(kv)platforms}; do
  echo "rust core ($target)"
  rustup target add "$target" > /dev/null
  # Only the static library: the app links it whole, and an iOS dylib would need signing.
  (cd core && IPHONEOS_DEPLOYMENT_TARGET=$ios_target cargo rustc --release --lib --quiet --target "$target" --crate-type staticlib)
  mkdir -p "$generated/lib/$platform"
  cp "core/target/$target/release/libopenboard_core.a" "$generated/lib/$platform/libopenboard_core.a"
done

echo "xcode project"
xcodegen generate --quiet --spec ios/project.yml --project ios

if [[ " $* " == *" --xcode "* ]]; then
  open "$project"
  echo "opened $project: pick a Simulator and press Run"
  exit 0
fi

echo "app"
# Kept in the repository folder so a failed build can be read there.
log="$root/$generated/build.log"
if ! xcodebuild -project "$project" -scheme OpenBoard -configuration Release -sdk iphoneos \
    -destination "generic/platform=iOS" -derivedDataPath "$derived" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$(date +%Y%m%d%H%M)" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    build > "$log" 2>&1; then
  grep -E "error:|error :" "$log" | sort -u | head -60 || true
  echo "build failed; the whole log is $log"
  exit 1
fi

app="$derived/Build/Products/Release-iphoneos/OpenBoard.app"
[[ -d "$app" ]] || { echo "build failed: $app is missing"; exit 1; }
stage=$(mktemp -d)
mkdir -p "$stage/Payload" dist
cp -R "$app" "$stage/Payload/"
rm -f dist/OpenBoard.ipa
(cd "$stage" && zip -qry "$root/dist/OpenBoard.ipa" Payload)
rm -rf "$stage"
echo "wrote dist/OpenBoard.ipa ($(du -h dist/OpenBoard.ipa | cut -f1)), unsigned: open it with Sideloadly"
