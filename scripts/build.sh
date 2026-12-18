#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build
if [[ -n "${APPROVER_ENDPOINT:-}" ]]; then
  [[ "${APPROVER_BUNDLE_ID:-}" =~ '^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z0-9-]+)+$' ]] || { echo "Set APPROVER_BUNDLE_ID to your registered app ID" >&2; exit 1; }
  endpoint="$(/usr/bin/python3 -I -B scripts/configure.py "$APPROVER_ENDPOINT")"
fi
# Check the signing identity before
# compiling or replacing a bundle; never fall back to ad hoc on signing failure.
signing_config="$(/usr/bin/python3 scripts/signing-config.py build/entitlements.plist)"
signing_identity="$(print -r -- "$signing_config" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["identity"] or "")')"
if [[ -n "$signing_identity" && -z "${APPROVER_ENDPOINT:-}" ]] || [[ -z "$signing_identity" && -n "${APPROVER_ENDPOINT:-}" ]]; then
  echo "Live builds require both signing and an endpoint" >&2
  exit 1
fi
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-cache"
swift_build_args=(-c release --disable-sandbox --cache-path "$PWD/.build/cache" --config-path "$PWD/.build/config" --security-path "$PWD/.build/security" --manifest-cache local)
swift build "${swift_build_args[@]}"
# Build-product locations differ between SwiftPM build engines.
binary_dir="$(swift build "${swift_build_args[@]}" --show-bin-path)"
app="$PWD/build/OpenBao Approver.app"
mkdir -p "$PWD/build/demo-inbox"
chmod 700 "$PWD/build/demo-inbox"
mkdir -p "$PWD/build/demo-requests"
chmod 700 "$PWD/build/demo-requests"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_dir/OpenBaoApprover" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp Resources/transport.py "$app/Contents/Resources/"
if [[ -n "${APPROVER_ENDPOINT:-}" ]]; then
  /usr/bin/plutil -replace CFBundleIdentifier -string "$APPROVER_BUNDLE_ID" "$app/Contents/Info.plist"
  print -r -- "$endpoint" > "$app/Contents/Resources/endpoint.json"
else
  rm -f "$app/Contents/Resources/endpoint.json"
  /usr/bin/plutil -replace CFBundleIdentifier -string org.openbaoapprover.Demo "$app/Contents/Info.plist"
  /usr/bin/plutil -remove CFBundleURLTypes "$app/Contents/Info.plist"
fi
rm -f "$app/Contents/embedded.provisionprofile"
if [[ -n "${EMBEDDED_PROFILE:-}" ]]; then
  signing_profile="$(print -r -- "$signing_config" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["profile"])')"
  cp "$signing_profile" "$app/Contents/embedded.provisionprofile"
fi
if [[ -n "$signing_identity" ]]; then
  codesign --force --options runtime --timestamp --entitlements build/entitlements.plist --sign "$signing_identity" "$app"
else
  codesign --force --sign - "$app"
fi
codesign --verify --strict "$app"
printf '%s\n' "$app"
