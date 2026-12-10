#!/bin/sh
# The GitHub channel: builds a Mac app, signs it with Developer ID, has Apple
# notarize it, and leaves in a directory the files a GitHub release carries —
# a .dmg for people, the same app as a .zip for an app that updates itself, and
# their checksums. Its sibling, release-testflight.sh, is the App Store Connect
# channel. Publishing the files is not done here: this script needs no GitHub
# token, so it runs unchanged on a laptop.
#
# It was three scripts until 2026-12-10 — dps-150 and nanodla each assembled a
# bundle by hand in a build_app.sh and zipped it in their workflow, SerialDeck
# had a scripts/release.sh — and the three agreed on nothing: a .zip, a .zip,
# a .dmg and a .zip; three names for one certificate. Most of what is below is
# SerialDeck's, which was the careful one.
#
# Run it from the directory that holds project.yml, with the output directory
# as the one argument. Everything that differs between apps arrives in the
# environment:
#
#   APP_SCHEME          required. The xcodebuild scheme.
#   APP_PROJECT         the .xcodeproj. Defaults to "$APP_SCHEME.xcodeproj".
#   APP_CONFIGURATION   the build configuration, Release by default.
#   APP_BUILD_SETTINGS  extra xcodebuild settings, word-split on purpose
#                       (dps-150 passes DPS_UPDATE_REPO=owner/repository).
#   APP_VERSION         the marketing version, when a tag decides it. Without
#                       it the version is MARKETING_VERSION from project.yml.
#   APP_ENTITLEMENTS    an entitlements file to sign with. Without it the app
#                       is signed with none, which is right for an app that is
#                       not sandboxed: Hardened Runtime needs no entitlement to
#                       open a serial port or a USB device.
#   DEVID_IDENTITY      the signing identity. Without it, the one "Developer ID
#                       Application" identity in the keychains is used.
#   SIGNING_KEYCHAIN    a keychain to take the identity from (a build runner's
#                       temporary one).
#   ASC_KEY_ID          with ASC_ISSUER_ID and the .p8 in place, the app and
#   ASC_ISSUER_ID       the image are notarized. The same App Store Connect key
#                       that uploads to TestFlight: notarytool takes it as it is.
#   ALLOW_ADHOC         "true" builds without a Developer ID identity: signed
#                       to run locally, not notarized, and Gatekeeper will stop
#                       it on anybody else's Mac. For looking at the result,
#                       never for a release — which is why it has to be asked
#                       for, and a run that merely lacks the certificate fails.
#
# The build number is the commit count, as on the other channel.
set -eu

: "${APP_SCHEME:?set APP_SCHEME to the xcodebuild scheme}"
out=${1:?the output directory is the one argument}
project=${APP_PROJECT:-"$APP_SCHEME.xcodeproj"}
configuration=${APP_CONFIGURATION:-Release}
build=$(git rev-list --count HEAD)
version=${APP_VERSION:-$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' project.yml | head -1)}
[ -n "$version" ] || { echo "no MARKETING_VERSION in project.yml" >&2; exit 1; }

# Which identity signs. Looked up rather than required by name, because the
# name carries the owner's and the team's, and a caller should not have to
# spell either.
identity=${DEVID_IDENTITY:-}
if [ -z "$identity" ]; then
  # shellcheck disable=SC2086 # the keychain is one word or nothing
  identity=$(security find-identity -v -p codesigning ${SIGNING_KEYCHAIN:-} \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
fi
notarized=false
if [ -n "$identity" ]; then
  key_file="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID:-}.p8"
  if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -f "$key_file" ]; then
    notarized=true
  else
    echo "A Developer ID build that is not notarized is one Gatekeeper refuses." >&2
    echo "Set ASC_KEY_ID and ASC_ISSUER_ID, with the key at" >&2
    echo "  ~/.appstoreconnect/private_keys/AuthKey_\$ASC_KEY_ID.p8" >&2
    exit 1
  fi
  echo "==> $APP_SCHEME $version ($build): $identity, notarized"
elif [ "${ALLOW_ADHOC:-}" = true ]; then
  identity=-
  echo "==> $APP_SCHEME $version ($build): signed to run locally, NOT notarized"
else
  echo "No Developer ID Application identity in the keychain." >&2
  security find-identity -v -p codesigning >&2 || true
  echo "ALLOW_ADHOC=true builds without one, for looking at the result." >&2
  exit 1
fi

# notarytool exits 0 even when Apple answers "Invalid", so the status itself is
# what is checked.
notarize() {
  answer=$(xcrun notarytool submit "$1" --wait \
    --key "$key_file" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" | tee /dev/stderr)
  printf '%s\n' "$answer" | grep -q "status: Accepted" || {
    echo "Apple did not accept $1 for notarization. Read why with:" >&2
    echo "  xcrun notarytool log <id> --key ... --key-id ... --issuer ..." >&2
    exit 1
  }
}

# Not ./build: that is where a developer's own running app lives.
derived="build-release"
rm -rf "$derived"
xcodegen generate

# Universal, so one file serves an Intel Mac and an Apple silicon one. Signed
# to run locally here and re-signed below: the bundle is finished first and
# signed once, by hand, with exactly the options notarization asks for.
# shellcheck disable=SC2086 # $APP_BUILD_SETTINGS is settings or nothing, deliberately split
xcodebuild -project "$project" -scheme "$APP_SCHEME" -configuration "$configuration" \
  -derivedDataPath "$derived" -destination 'generic/platform=macOS' \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  ${APP_BUILD_SETTINGS:-} MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" build

app=""
for candidate in "$derived/Build/Products/$configuration"/*.app; do
  [ -d "$candidate" ] || continue
  [ -z "$app" ] || { echo "more than one app in $derived/Build/Products/$configuration" >&2; exit 1; }
  app=$candidate
done
[ -n "$app" ] || { echo "the build left no app in $derived/Build/Products/$configuration" >&2; exit 1; }

# The settings only reach the bundle through the Info.plist, so read them back.
plist="$app/Contents/Info.plist"
got=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
[ "$got" = "$version" ] || { echo "the app says version $got, wanted $version" >&2; exit 1; }
got=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
[ "$got" = "$build" ] || { echo "the app says build $got, wanted $build" >&2; exit 1; }
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")
archs=$(lipo -archs "$app/Contents/MacOS/$executable")
case $archs in
  *arm64*x86_64*|*x86_64*arm64*) ;;
  *) echo "the app is not universal: $archs" >&2; exit 1 ;;
esac

# Nested code has to be signed inside-out, each piece before what contains it.
# None of the apps here has any — their packages are linked statically — so
# this refuses rather than guesses: the day one embeds a framework or a helper,
# it is taught here, once.
nested=$(find "$app/Contents" -mindepth 1 \( -name '*.dylib' -o -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' \) -print | head -1)
[ -z "$nested" ] || { echo "nested code in the bundle: $nested — teach release-github.sh to sign it" >&2; exit 1; }

# Signed explicitly: Hardened Runtime on, a secure timestamp when the identity
# is a real one (notarization requires both), and only the entitlements the
# caller names — which drops the get-task-allow a development build carries.
set -- --force --options runtime --sign "$identity"
[ "$identity" = - ] || set -- "$@" --timestamp
[ -z "${SIGNING_KEYCHAIN:-}" ] || set -- "$@" --keychain "$SIGNING_KEYCHAIN"
[ -z "${APP_ENTITLEMENTS:-}" ] || set -- "$@" --entitlements "$APP_ENTITLEMENTS"
codesign "$@" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

if [ "$notarized" = true ]; then
  ditto -c -k --keepParent "$app" "$derived/notarize.zip"
  notarize "$derived/notarize.zip"
  # The ticket goes into the bundle, so it opens on a Mac that is offline.
  xcrun stapler staple "$app"
fi

# "DPS-150 Control.app" 1.2.0 becomes DPS-150-Control-1.2.0: the name the
# releases already carry, and the .zip is what dps-150's own updater looks for.
name=$(basename "$app" .app | tr ' ' '-')-$version
rm -rf "$out"
mkdir -p "$out"

# The .zip after stapling, so the app inside carries its ticket.
ditto -c -k --keepParent "$app" "$out/$name.zip"

stage="$derived/dmg"
rm -rf "$stage"
mkdir -p "$stage"
ditto "$app" "$stage/$(basename "$app")"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "$(basename "$app" .app) $version" -srcfolder "$stage" \
  -fs HFS+ -format UDZO -ov -quiet "$out/$name.dmg"

if [ "$notarized" = true ]; then
  # The image is signed and notarized as well as the app in it: it is the file
  # a browser quarantines, and the one Gatekeeper is asked about first.
  set -- --force --sign "$identity" --timestamp
  [ -z "${SIGNING_KEYCHAIN:-}" ] || set -- "$@" --keychain "$SIGNING_KEYCHAIN"
  codesign "$@" "$out/$name.dmg"
  notarize "$out/$name.dmg"
  xcrun stapler staple "$out/$name.dmg"
  xcrun stapler validate "$out/$name.dmg"
  # Gatekeeper's own verdict, on this machine, before anybody downloads it.
  spctl -a -vv -t open --context context:primary-signature "$out/$name.dmg"
  spctl -a -vv "$app"
fi

(cd "$out" && shasum -a 256 "$name.dmg" "$name.zip" > "$name.sha256" && cat "$name.sha256")
echo "built $version ($build): $out/$name.dmg $out/$name.zip"
