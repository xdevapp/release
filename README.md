# xdevapp/release

The build-and-publish process, once, for every app in the organisation — iOS or
macOS, private or public.

Every app is built the same way: a `project.yml` that
[XcodeGen](https://github.com/yonaskolb/XcodeGen) turns into an Xcode project,
then `xcodebuild`. What differs is where the build goes, and there are two
places:

| Channel | What it does | For |
|---|---|---|
| `testflight` | archives with Xcode, signs for the App Store, validates and uploads to App Store Connect | iOS and macOS |
| `github` | builds a universal app, signs it with Developer ID, has Apple notarize it, and attaches a `.dmg`, a `.zip` and their checksums to a GitHub release | macOS, for an app that is public |

A project names the channels it wants. The default is `testflight`.

This repository is public so that a public project can call it: a private
repository's actions reach only other private repositories. Nothing here names
a secret's value, a cluster or a registry. The signing material itself, the
script that hands it to each project, and the server half of the process
(cluster access, deploys) stay in the private `xdevapp/ci`.

## Attaching an app

An iOS app that goes to TestFlight on every push that changes it:

```yaml
# .github/workflows/release-app.yml in the app's repository
name: Release App
on:
  push:
    branches: [master]
    paths:                       # only what the bundle is built from
      - "ios/Kinobox/**"
      - "ios/project.yml"
  workflow_dispatch:
permissions:
  contents: read
concurrency:                     # the build number is the commit count, and
  group: release-app             # App Store Connect never accepts one twice
  cancel-in-progress: false
jobs:
  release:
    uses: xdevapp/release/.github/workflows/release-app.yml@v1
    with:
      scheme: Kinobox
      app-dir: ios
      run-tests: true
    secrets: inherit
```

A public Mac app, released by every push to `master` that changes it:

```yaml
# .github/workflows/release.yml in the app's repository
name: Release
on:
  push:
    branches: [master]
    paths:                       # only what the bundle is built from
      - "Sources/**"
      - "Resources/**"
      - "project.yml"
      - "Package.swift"
  workflow_dispatch:             # the button makes a draft release
permissions:
  contents: write                # create the release, and its tag
concurrency:
  group: release
  cancel-in-progress: false
jobs:
  release:
    uses: xdevapp/release/.github/workflows/release-app.yml@v1
    with:
      scheme: nanoDLA
      platform: macos
      channels: github           # or "github testflight" for the Mac App Store too
      auto-version: true         # the next patch version, by itself
    secrets: inherit
```

`secrets: inherit` is the point of the reusable workflow: the signing secrets
stay out of every caller. `.github/workflows/release-app.yml` lists every
input, and `actions/release-app/action.yml` says what each one does.

Three things a caller has to get right, none of which fails with a useful
sentence:

- **`permissions`.** The shared workflow declares none, so the job runs with
  what the caller grants. The `github` channel needs `contents: write`; without
  it the release cannot be created, and the build has already been notarized
  by then.
- **Inputs a button fills.** `inputs` is empty on every event but
  `workflow_dispatch`, so `with: require-upload: ${{ inputs.require_upload }}`
  hands a boolean-typed input an empty string on a push, and GitHub refuses the
  whole run at validation — no job, no log. Give it an answer for the event
  that has no button:
  `${{ github.event_name != 'workflow_dispatch' || inputs.require_upload }}`.
  A dispatch is therefore not a test of the push.
- **`testflight-notes` is a file, and it is optional.** `with: testflight-notes:
  TESTFLIGHT.txt` names a text file in `app-dir`; after the upload its text
  becomes the build's "What to Test" (`actions/release-app/testflight-notes.py`,
  which waits up to twenty minutes for App Store Connect to list the build).
  Failing to write it is a warning, not a failed release: the build is already
  uploaded and its number spent. The project rewrites the file for each
  release; nothing here composes it.
- **`@v1` moves.** A change here reaches every project at once, which is the
  intent and also the risk: run one project's button before moving the tag.

## Checking an app on every push

`release-app.yml` runs when something is published. Its other half,
`check-app.yml`, is what a project runs on every push and pull request: the
tests, then a build of each configuration, signing nothing and needing no
secret.

```yaml
# .github/workflows/ci.yml in the app's repository
name: CI
on:
  push:
    branches: ['**']
  pull_request:
permissions:
  contents: read
jobs:
  check:
    uses: xdevapp/release/.github/workflows/check-app.yml@v1
    with:
      scheme: nanoDLA
      platform: macos
      configurations: Release AppStore
      check-command: test -f build/Build/Products/Release/nanoDLA.app/Contents/Resources/AppIcon.icns
```

It is here, rather than a few lines of shell in each project, for one reason:
the organisation's Mac serves only the workflows of this repository, by name,
so a project's checks reach that Mac by coming through this file.

## Version and build number

- The **build number** is the commit count (`git rev-list --count HEAD`), for
  both channels. App Store Connect refuses a number it has seen, and a counter
  that only goes up needs nothing stored. That is why the checkout is not
  shallow, and why a caller serialises its runs with `concurrency`.
- The **version** is decided once per run, for every channel of it:

  | The run | Its version |
  |---|---|
  | for a tag `vX.Y.Z` | the tag |
  | with `auto-version: true` | the newest `vX.Y.Z` tag with its patch raised by one — or `MARKETING_VERSION` from `project.yml`, when that is higher |
  | otherwise | `MARKETING_VERSION` from `project.yml` |

`auto-version` is what makes a push a release. Nobody places a tag: the
`github` channel publishes `v<version>` and creates the tag at the commit it
built, and the next push counts on from it. A minor or major version is
started in `project.yml` — write `1.1.0` there and the next release is 1.1.0,
the one after it 1.1.1. Before the first release the version is the one
written down. A run started again for a commit that already has its release
keeps that version and replaces the files.

It was added on 2026-12-10, a day on which a tag was placed by hand three
times on the wrong commit. A tag still works, for the project that wants to
decide: it is the version, and it publishes.

Whether the `github` channel publishes or leaves a **draft**:

| The run was started by | The release is |
|---|---|
| a tag | published |
| a push, with `auto-version` | published |
| the button | a draft |

A draft has its files to download and look at; nothing is announced, and the
tag does not exist until it is published — by hand, or by the next push,
which finds the draft and publishes it. It is also how the channel is
exercised without shipping anything.

## What the `github` channel leaves on the release

`<App-Name>-<version>.dmg`, `<App-Name>-<version>.zip` and
`<App-Name>-<version>.sha256`, where the name is the `.app`'s with spaces
turned to dashes: `DPS-150-Control-1.2.0.zip`.

- The app is universal (arm64 and x86_64), signed with Hardened Runtime and a
  secure timestamp, notarized, and stapled — it opens on a Mac that is offline.
- The image is signed, notarized and stapled as well: it is the file a browser
  quarantines.
- The `.zip` is the same stapled app. It is there for an app that updates
  itself by replacing its own bundle, as dps-150 does.
- An app with nested code (a framework, a helper, an extension) is refused:
  nested code has to be signed inside-out, none of the apps has any, and the
  script would rather stop than guess.

There is no `.pkg`. Outside the Mac App Store a package has to be signed with
a *Developer ID Installer* certificate, which is a different one from the
*3rd Party Mac Developer Installer* that signs a store upload, and only the
account holder can create it.

## The secrets

The same names in every project. Which of them a project needs depends on its
channels; a secret that is absent is an empty string, and each step says so in
words rather than failing on it.

| Name | What it is | Channel |
|---|---|---|
| `ASC_KEY_ID`, `ASC_ISSUER_ID` | the App Store Connect key's two identifiers — **variables**, not secrets: they open nothing without the key, and a variable can be read back | both |
| `ASC_KEY_P8` | the App Store Connect `.p8`, base64. Uploads to TestFlight, authorises the provisioning profile, and is what `notarytool` takes | both |
| `IOS_DIST_CERT_P12`, `IOS_DIST_CERT_PASSWORD` | an *Apple Distribution* certificate with its key, base64, and the password it was exported with. Signs for the App Store, iOS and Mac alike — the name is history | `testflight` |
| `IOS_DEV_CERT_P12`, `IOS_DEV_CERT_PASSWORD` | an *Apple Development* certificate. Xcode archives with a development identity and the export re-signs; without this one the archive asks Apple for another, and an individual account is allowed two | `testflight` |
| `MAC_INSTALLER_CERT_P12`, `MAC_INSTALLER_CERT_PASSWORD` | a *3rd Party Mac Developer Installer* certificate. Signs the `.pkg` a Mac App Store upload is | `testflight`, macOS |
| `MAC_DEVID_CERT_P12`, `MAC_DEVID_CERT_PASSWORD` | a *Developer ID Application* certificate. Signs what does not go through the store | `github` |

Where they come from is not this repository's business: `xdevapp/ci` holds one
sealed copy of each and writes them to the projects.

**Developer ID is the one never to re-issue lightly.** Revoking it stops every
copy already downloaded from opening, and an app that updates itself checks the
new build against the identity that signed the old one.

## Where it runs

`runs-on` is `vars.IOS_RUNS_ON_JSON` of the calling repository, and the
GitHub-hosted `xcode-27` image when that is empty.

A project sets the variable to the organisation's own Mac
(`["self-hosted","macOS","xcode-27"]`): a hosted macOS minute costs ten on a
private repository, and a hosted runner is not always there to be had.

**For a public project that takes two settings, and the second is what makes
it safe.** The organisation's runner group has to allow public repositories,
and the repository has to require approval before a workflow from an outside
contributor runs (Settings → Actions → General → *Require approval for all
external contributors*). A pull request from a fork can rewrite a workflow to
ask for that Mac; with the approval in place nothing of a stranger's runs
there until somebody has read it and pressed the button.

On a Mac of our own the process uses the Xcode that is selected, expects
`xcodegen` to be installed, puts the certificates in a keychain of the run's
own, and removes only what it wrote.

## By hand

The scripts are the ones the runner uses, so a build on a laptop is the same
process. From the directory that holds `project.yml`:

```sh
# to TestFlight (without ASC_KEY_ID and ASC_ISSUER_ID it archives and stops)
APP_SCHEME=Kinobox APP_BUILD_SETTINGS=KINOBOX_DEVICE_TOKEN= \
  ~/Code/release/actions/release-app/release-testflight.sh

# a notarized Mac build into ./dist, signed with the Developer ID in the keychain
ASC_KEY_ID=... ASC_ISSUER_ID=... APP_SCHEME=nanoDLA \
  ~/Code/release/actions/release-app/release-github.sh dist

# the same without a certificate: signed to run locally, for looking at
ALLOW_ADHOC=true APP_SCHEME=nanoDLA \
  ~/Code/release/actions/release-app/release-github.sh dist
```

The `.p8` belongs in `~/.appstoreconnect/private_keys/AuthKey_<id>.p8`, mode
600, where `altool` and these scripts look for it.

## What has been exercised

| | |
|---|---|
| `testflight`, iOS | in use: kinobox, filmslot, apdx, sol and dps-150's iOS app, on GitHub's runners and on the organisation's own |
| `testflight`, macOS | in use: dps-150 1.0.1, the sandboxed build, uploaded from the organisation's own Mac (2026-12-10) |
| `github` | in use: dps-150 1.0.1 and nanodla 0.1.0, signed, notarized and published for a tag |
| `check-app.yml` | in use: nanodla, dps-150 and SerialDeck, on the organisation's own Mac |
| `auto-version` | written, not run: no push has made a release yet |

A line moves up this table when a project has shipped through it, and not
before.
