#!/bin/zsh
# Sign the bundled app with Developer ID, notarize it, staple the ticket and package it in dist/release/.
#
#   Tools/release.sh                 sign, notarize, staple, check with Gatekeeper, package
#   Tools/release.sh --no-notarize   sign and package only
#
# Signs a copy of dist/Browser.app as built by Tools/Bundle.swift; it does not build.
#
# Identity: $APPLE_APPLICATION_SIGNING_IDENTITY, else the only "Developer ID Application" identity found.
# Notary:   $APPLE_NOTARY_PROFILE, a `notarytool store-credentials` profile, else "notaryProfile" in
#           ~/.config/terminal/release.json (shared with the other apps).
# Keychain: $APPLE_SIGNING_KEYCHAIN, for the identity and the profile (CI uses a temporary one).
set -euo pipefail
cd "${0:A:h}/.."

IDENTIFIER=no.helgesverre.browser
TEAM=9Z2L5FBZS3
SOURCE=dist/Browser.app
OUT=dist/release
APP=$OUT/Browser.app

fail() { print -u2 "error: $*"; exit 1 }
value() { /usr/bin/plutil -extract "$1" raw -o - "$2" }

notarize=1
case "${1:-}" in
  "") ;;
  --no-notarize) notarize=0 ;;
  *) print -u2 "Usage: Tools/release.sh [--no-notarize]"; exit 2 ;;
esac

[[ -d $SOURCE ]] || fail "$SOURCE is missing; run: swift build -c release --product Browser && swift Tools/Bundle.swift release"
[[ "$(value CFBundleIdentifier $SOURCE/Contents/Info.plist)" == $IDENTIFIER ]] || fail "$SOURCE is not $IDENTIFIER"
version=$(value CFBundleShortVersionString $SOURCE/Contents/Info.plist)
archs=$(lipo -archs $SOURCE/Contents/MacOS/Browser)
[[ $archs == *" "* ]] && archs=universal
zip=$OUT/Browser-v$version-$archs.zip

keychain=()
[[ -n "${APPLE_SIGNING_KEYCHAIN:-}" ]] && keychain=(--keychain "$APPLE_SIGNING_KEYCHAIN")

identity=${APPLE_APPLICATION_SIGNING_IDENTITY:-}
if [[ -z $identity ]]; then
  found=("${(@f)$(security find-identity -v -p codesigning ${APPLE_SIGNING_KEYCHAIN:-} \
    | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | sort -u)}")
  [[ ${#found} -eq 1 && -n ${found[1]} ]] \
    || fail "set APPLE_APPLICATION_SIGNING_IDENTITY (found ${#found} Developer ID Application identities)"
  identity=${found[1]}
fi

if (( notarize )); then
  profile=${APPLE_NOTARY_PROFILE:-}
  if [[ -z $profile && -f ~/.config/terminal/release.json ]]; then
    profile=$(value notaryProfile ~/.config/terminal/release.json 2>/dev/null || true)
  fi
  [[ -n $profile ]] || fail "no notary profile; set APPLE_NOTARY_PROFILE"
fi

rm -rf $OUT
mkdir -p $OUT
ditto $SOURCE $APP

print "==> Signing $version ($archs) as $identity"
codesign --force --timestamp --options runtime --entitlements Tools/Browser.entitlements --sign "$identity" "${keychain[@]}" --identifier $IDENTIFIER $APP
codesign --verify --strict --deep --verbose=2 $APP
details=$(codesign --display --verbose=2 $APP 2>&1)
[[ $details == *"TeamIdentifier=$TEAM"* ]] || fail "signed by another team than $TEAM"
[[ $details == *"(runtime)"* ]] || fail "the hardened runtime is off"

if (( notarize )); then
  print "==> Notarizing with profile $profile"
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  ditto -c -k --keepParent $APP "$work/submit.zip"
  xcrun notarytool submit "$work/submit.zip" --keychain-profile "$profile" "${keychain[@]}" \
    --wait --timeout 30m --output-format json | tee $OUT/notarization.json
  print
  if [[ "$(value status $OUT/notarization.json)" != Accepted ]]; then
    xcrun notarytool log "$(value id $OUT/notarization.json)" --keychain-profile "$profile" "${keychain[@]}" >&2 || true
    fail "notarization was not accepted"
  fi
  xcrun stapler staple $APP
  xcrun stapler validate $APP
  spctl --assess --type execute --verbose=2 $APP
fi

ditto -c -k --keepParent $APP $zip
(cd $OUT && shasum -a 256 ${zip:t} > SHA256SUMS)
print "==> $zip"
cat $OUT/SHA256SUMS
