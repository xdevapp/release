#!/bin/sh
# The App Store Connect channel: archives an app and, with an App Store Connect
# key, uploads it to TestFlight. One copy for every app in the organisation:
# this was two near-identical scripts in kinobox and filmslot until 2026-12-03,
# and the two drifted in both directions. Its sibling, release-github.sh, is
# the other channel: a Developer ID build attached to a GitHub release.
#
# Run it from the directory that holds project.yml. Everything that differs
# between apps arrives in the environment:
#
#   APP_SCHEME          required. The xcodebuild scheme. The .app need not be
#                       called the same: the one app in the archive is taken,
#                       whatever its name.
#   APP_PLATFORM        ios (the default) or macos. It picks the archive
#                       destination, what the export is called and altool's -t,
#                       which is all that differs. Only ios has been exercised:
#                       the first macOS app here will find whatever this got
#                       wrong, and that is a better place to find it than in a
#                       second copy of the script.
#   APP_PROJECT         the .xcodeproj. Defaults to "$APP_SCHEME.xcodeproj".
#   APP_CONFIGURATION   the build configuration, Release by default. An app
#                       that ships two ways keeps the store build as its own
#                       configuration (dps-150: AppStore, sandboxed).
#   APP_VERSION         the marketing version, when a tag decides it. Without
#                       it the version is MARKETING_VERSION from project.yml.
#   APP_BUILD_SETTINGS  extra settings for the archive, word-split on purpose
#                       (kinobox passes KINOBOX_DEVICE_TOKEN= to keep the
#                       owner's token out of a tester's build).
#   APP_FORBID_INFO_KEY an Info.plist key that must NOT reach the bundle. One
#                       name, checked after the archive in the app and in
#                       every extension it carries.
#   APP_REQUIRE_EXTENSIONS
#                       extensions that must be in the archive, by name without
#                       ".appex", space-separated (apdx passes ApdxShare).
#   APP_TESTFLIGHT_NOTES
#                       a text file, relative to this directory, that becomes
#                       the build's "What to Test" in TestFlight. Written after
#                       the upload by testflight-notes.py. A failure there is a
#                       warning and not a failed release: the build is already
#                       with Apple by then, and its number is spent.
#   ASC_KEY_ID          with ASC_ISSUER_ID and the .p8 in place, this uploads.
#   ASC_ISSUER_ID       without them it archives and stops, which is what a
#                       laptop wants.
#
# The build number is the commit count: App Store Connect refuses a build
# number it has already accepted, and a counter that only goes up needs
# nothing stored.
set -eu

: "${APP_SCHEME:?set APP_SCHEME to the xcodebuild scheme}"
project=${APP_PROJECT:-"$APP_SCHEME.xcodeproj"}
platform=${APP_PLATFORM:-ios}
case $platform in
  ios)   destination='generic/platform=iOS';   altool_type=ios   ;;
  macos) destination='generic/platform=macOS'; altool_type=macos ;;
  *) echo "APP_PLATFORM must be ios or macos, not $platform" >&2; exit 1 ;;
esac
out=${1:-"$HOME/Library/Developer/Xcode/Archives/$(date +%Y-%m-%d)"}
build=$(git rev-list --count HEAD)

# Tight patterns, and checked below. A loose `.*: \(.*\)` picks up the trailing
# comment on these lines as part of the value, which would name the archive
# after half a sentence and write a nonsense teamID into the export options.
version=${APP_VERSION:-$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' project.yml | head -1)}
team=$(sed -n 's/^ *DEVELOPMENT_TEAM: *\([A-Za-z0-9]*\).*/\1/p' project.yml | head -1)
[ -n "$version" ] || { echo "no MARKETING_VERSION in project.yml" >&2; exit 1; }
configuration=${APP_CONFIGURATION:-Release}
[ -n "$team" ] || { echo "no DEVELOPMENT_TEAM in project.yml" >&2; exit 1; }

archive="$out/$APP_SCHEME $version ($build).xcarchive"
xcodegen generate
rm -rf "$archive"
mkdir -p "$out"

# On a laptop, -allowProvisioningUpdates signs in as whoever is signed in to
# Xcode. On a build runner nobody is, so the App Store Connect key has to
# authorise the profile as well as the upload — without these three flags the
# archive fails there with no profile rather than with a useful sentence.
auth=""
key_file="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID:-}.p8"
if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -f "$key_file" ]; then
  auth="-authenticationKeyPath $key_file -authenticationKeyID $ASC_KEY_ID -authenticationKeyIssuerID $ASC_ISSUER_ID"
fi

# CURRENT_PROJECT_VERSION on the command line applies to every target in the
# build, which is what we want: an app extension ships inside the app and App
# Store Connect rejects the pair when their CFBundleVersions differ.
#
# A Mac app here is signed to run locally in its project.yml — the Developer ID
# channel re-signs the finished bundle by hand — and an archive signed that way
# has no team in it, which the export below refuses. So for macOS the signing
# style is turned back to automatic on the command line, for this archive only.
# An iOS project says automatic itself, and is left alone.
set --
if [ "$platform" = macos ]; then
  set -- CODE_SIGN_STYLE=Automatic "CODE_SIGN_IDENTITY=Apple Development" "DEVELOPMENT_TEAM=$team"
fi
# shellcheck disable=SC2086 # $auth and $APP_BUILD_SETTINGS are flags or nothing, deliberately split
xcodebuild -project "$project" -scheme "$APP_SCHEME" -configuration "$configuration" \
  -destination "$destination" -archivePath "$archive" \
  -allowProvisioningUpdates $auth \
  ${APP_BUILD_SETTINGS:-} "$@" MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" archive

# The build settings only reach the bundle through the Info.plist keys declared
# in project.yml; a build that quietly says 1.0 (1) is one App Store Connect has
# already seen, and the upload is refused at the end of the slow part. Both apps
# have shipped that mistake, so check rather than trust — and check the
# extensions too, because the pair is rejected when their versions differ.
# The one app in the archive, whatever it is called: "DPS-150 Control.app" is
# not the name of its scheme and need not be. On macOS the bundle keeps its
# Info.plist and its extensions under Contents/.
app=""
for candidate in "$archive"/Products/Applications/*.app; do
  [ -d "$candidate" ] || continue
  [ -z "$app" ] || { echo "more than one app in $archive" >&2; exit 1; }
  app=$candidate
done
[ -n "$app" ] || { echo "no app in $archive" >&2; exit 1; }
case $platform in
  ios)   contents=$app ;;
  macos) contents=$app/Contents ;;
esac
for plist in "$contents/Info.plist" "$contents"/PlugIns/*.appex/Info.plist "$contents"/PlugIns/*.appex/Contents/Info.plist; do
  [ -f "$plist" ] || continue
  got=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
  [ "$got" = "$build" ] || { echo "$plist says build $got, wanted $build" >&2; exit 1; }
done

# An extension the app is pointless without. An archive that quietly dropped
# one would still validate, upload and install — apdx's share sheet is the whole
# app, and its own release script refused such an archive until this one took
# over. Named by the caller, because nothing in an archive says what is missing
# from it.
for name in ${APP_REQUIRE_EXTENSIONS:-}; do
  [ -d "$contents/PlugIns/$name.appex" ] || { echo "the $name extension is not in the archive" >&2; exit 1; }
done

# A key that must not be in a build handed to anybody else — kinobox's device
# token is baked in for the owner's own phone by its bake.sh and forced empty
# here, and this is what proves the forcing worked. The extensions are read as
# well as the app: apdx's share extension carries the same baked token, so that
# a link can be shared before the app has ever been opened, and a token left in
# there is the owner's account just the same. A plist without the key is fine,
# which is what PlistBuddy failing means here.
if [ -n "${APP_FORBID_INFO_KEY:-}" ]; then
  for plist in "$contents/Info.plist" "$contents"/PlugIns/*.appex/Info.plist "$contents"/PlugIns/*.appex/Contents/Info.plist; do
    [ -f "$plist" ] || continue
    if /usr/libexec/PlistBuddy -c "Print :$APP_FORBID_INFO_KEY" "$plist" 2>/dev/null | grep -q '[^[:space:]]'; then
      echo "$APP_FORBID_INFO_KEY is baked into a TestFlight build: $plist" >&2
      exit 1
    fi
  done
fi

# The archive is signed for development, and that is correct: Xcode archives
# with a development identity and the export below re-signs for the App Store,
# exactly as Organizer does. Measured: the archive says "Apple Development",
# the exported ipa says "Apple Distribution" and carries a store profile with
# no provisioned devices. It is also where aps-environment turns from
# development into production, so the archive's own entitlements are not
# evidence of anything. A check here that demanded a distribution identity was
# added and taken back out again — it refused a working pipeline.
identity=$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:SigningIdentity' "$archive/Info.plist" 2>/dev/null || echo "unknown")
echo "archived $version ($build), signed by $identity"

# Uploading needs an App Store Connect API key. Neither the key id nor the
# issuer id is committed: export both and this uploads, otherwise it stops here
# and Xcode's Organizer can do it.
if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
  export_dir=$(mktemp -d)
  trap 'rm -rf "$export_dir"' EXIT
  cat > "$export_dir/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>$team</string>
  <key>uploadSymbols</key><true/>
  <key>signingStyle</key><string>automatic</string>
  <key>destination</key><string>export</string>
</dict>
</plist>
PLIST
  # This is the step that signs for the App Store, so this is the step that
  # needs an Apple Distribution certificate. Without one it fails in
  # xcodebuild's own wording, which does not mention certificates at all —
  # hence the hint below. $auth here as well as on the archive: on a runner the
  # key is the only account there is, and an archive that signs but cannot be
  # exported is worse than one that fails early.
  # shellcheck disable=SC2086 # $auth is three flags or nothing, deliberately split
  if ! xcodebuild -exportArchive -archivePath "$archive" \
    -exportPath "$export_dir/out" \
    -exportOptionsPlist "$export_dir/ExportOptions.plist" \
    -allowProvisioningUpdates $auth; then
    echo >&2
    echo "Export failed. Both of these have to be true:" >&2
    echo "  - an Apple Distribution line appears below" >&2
    security find-identity -v -p codesigning >&2
    echo "  - ASC_KEY_ID and ASC_ISSUER_ID are set, with the key at" >&2
    echo "    ~/.appstoreconnect/private_keys/AuthKey_\$ASC_KEY_ID.p8" >&2
    echo "Without the second, this step has no account to ask for a profile." >&2
    exit 1
  fi
  # macOS exports a .pkg where iOS exports an .ipa, and altool takes either.
  # Found rather than named, for the same reason the app is.
  case $platform in
    ios)   extension=ipa ;;
    macos) extension=pkg ;;
  esac
  upload=""
  for candidate in "$export_dir"/out/*."$extension"; do
    [ -f "$candidate" ] && upload=$candidate
  done
  [ -n "$upload" ] || { echo "export wrote no .$extension to $export_dir/out" >&2; ls -l "$export_dir/out" >&2; exit 1; }
  # Validate first: a refusal here costs nothing, while a refused upload burns
  # the build number, and App Store Connect never accepts one twice. No
  # signature check of our own — codesign cannot read an ipa, which is a zip,
  # and unzipping one to look would duplicate --validate-app with less
  # authority.
  xcrun altool --validate-app -f "$upload" -t "$altool_type" \
    --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  xcrun altool --upload-app -f "$upload" -t "$altool_type" \
    --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "uploaded $version ($build) to TestFlight"
  if [ -n "${APP_TESTFLIGHT_NOTES:-}" ]; then
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleIdentifier' "$archive/Info.plist")
    python3 "$(dirname "$0")/testflight-notes.py" "$bundle_id" "$version" "$build" "$APP_TESTFLIGHT_NOTES" ||
      echo "::warning::$version ($build) is uploaded, but its TestFlight notes were not written: see above"
  fi
else
  echo "set ASC_KEY_ID and ASC_ISSUER_ID to upload, or use Xcode:"
  echo "  Window -> Organizer -> $APP_SCHEME -> Distribute App"
fi
