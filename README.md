# Scaduto!

Keep track of expiry dates for food, medicines, sensors, subscriptions and other items. Scaduto! offers on-device scanning, optional Open Food Facts lookup, reminders, portable backups, iCloud synchronization and invitation-based Family archives.

This repository contains the application source for **1.0 (36)**, submitted for iOS/iPadOS review. It is a separately prepared source distribution, with no private development history or user archives. Submission does not imply App Store approval. The native macOS code is available for experimentation; macOS remains in beta and is outside the initial release.

## Requirements

- A Mac with Xcode; this source snapshot was validated with **Xcode 27.2** and Swift 6.
- An installed iOS Simulator runtime, or an iPhone/iPad running **iOS/iPadOS 18 or later**.
- For device signing and cloud features: your own Apple Developer account, App ID and iCloud container.

The project uses Apple frameworks; no third-party package manager, API key or application backend is needed. The interface and bundled privacy information support English, Italian, French, German and Spanish. English is the development language.

## Build in the simulator

```sh
git clone https://github.com/eughenes/scaduto-oss.git
cd scaduto-oss
open 'Scaduto!.xcodeproj'
```

Select the **Scaduto!** scheme and an available iOS simulator. To compile without signing from Terminal:

```sh
xcodebuild -project 'Scaduto!.xcodeproj' -scheme 'Scaduto!' \
  -configuration Release -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/scaduto-build CODE_SIGNING_ALLOWED=NO build
```

The default `org.example.Scaduto` identifiers are placeholders. They do not grant access to the official app's cloud storage. Use **Local only** for runtime exploration until your own cloud setup is configured. Simulator compilation does not validate physical-camera scanning, cloud transfer, invitations or notification delivery.

## Configure your own signing and iCloud

```sh
cp Signing.example.xcconfig Signing.xcconfig
```

Edit the ignored **Signing.xcconfig**:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
SCADUTO_BUNDLE_IDENTIFIER = org.yourorganization.Scaduto
SCADUTO_ICLOUD_CONTAINER = iCloud.org.yourorganization.Scaduto
```

Use identifiers registered to your own team. `Public.xcconfig` supplies defaults and includes this optional local override. Do not commit signing keys, certificates, provisioning profiles, passwords or the local configuration file.

1. Register an explicit App ID matching `SCADUTO_BUNDLE_IDENTIFIER` with your Apple Developer team.
2. Enable iCloud capabilities for **CloudKit**, **iCloud Documents** and key-value storage. Create/select the matching iCloud container and associate it with the App ID.
3. In Xcode, verify Signing & Capabilities uses your team and the configured container. Let Xcode create suitable development provisioning profiles, or supply matching profiles yourself.
4. Build and run on your signed-in device. The build prepares a derived Info.plist whose ubiquity-container dictionary key matches `SCADUTO_ICLOUD_CONTAINER`; do not edit the generated plist.

The checked-in entitlements use the configured identifiers. The archive layout in `Info.plist` → `StorageConfiguration` is independent of your developer account. Keep bundle/container identifiers and storage paths stable after distributing an app; changing them does not migrate existing local or cloud data.

Apple references: [Configure iCloud services](https://developer.apple.com/documentation/xcode/configuring-icloud-services), [enable CloudKit](https://developer.apple.com/documentation/cloudkit/enabling-cloudkit-in-your-app).

### Family archive schema and distribution

Family archives use CloudKit private/shared databases, rather than a public database or a custom server. Set up these record types in your own container's **Development** environment:

| Record type | Field | Type |
| --- | --- | --- |
| `ScadutoFamilyArchive` | `format` | String |
| `ScadutoFamilyEntry` | `payload` | Bytes |
| `ScadutoFamilyPhoto` | `image` | Asset |
| `ScadutoFamilySelection` | `location` | Bytes |

Create a real test share from the app in Development to initialize Apple's system sharing schema (`cloudkit.share`); do not manually create a replacement type with that name. Review the resulting schema and permissions. These app records are not intended for public database access.

Deploy the reviewed schema to **Production before TestFlight/App Store distribution**. `SCADUTO_CLOUDKIT_ENVIRONMENT` defaults to `Development`; a distribution archive must use `Production` and matching distribution signing/profiles. Xcode's archive build can be configured with this build-setting override:

```sh
xcodebuild -project 'Scaduto!.xcodeproj' -scheme 'Scaduto!' \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath /tmp/Scaduto.xcarchive \
  SCADUTO_CLOUDKIT_ENVIRONMENT=Production archive
```

Archiving alone does not upload or publish an app. Development and Production do not share data. Test personal synchronization with devices signed into the same Apple Account, and invitations/permissions/revocation with two different accounts, using the same app container and environment. Scaduto!'s Family archive is invitation-based; membership in an Apple Family Sharing group is not required.

See [Deploy a CloudKit schema](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema). Plan compatible, lossless migrations before changing a distributed data model.

## Product lookup, privacy and forks

Barcode/text recognition uses Apple frameworks on the device. Optional online food lookup sends the requested barcode and language to Open Food Facts; the service also receives the connection IP. This lookup requires the user's in-app choice. There is no analytics or advertising SDK in this source distribution.

`Info.plist` → `ProductSources` configures the public endpoint and User-Agent. Open Food Facts lookup requires no private API key. Imported product data and images retain their attribution and separate licensing: see [Open Food Facts terms](https://world.openfoodfacts.org/terms-of-use). Verify package information; missing data does not establish safety or absence of allergens.

Before distributing a fork, review its name, branding, support links, privacy policies, service identification and third-party obligations. Bundled policies and the [official privacy/support website](https://eughenes.github.io/scaduto-site/) describe the original app, not automatically your fork's behavior or support commitments.

## Contents and licence

`Scaduto!/` contains the application sources, assets, translations and bundled privacy resources. `Scaduto!.xcodeproj/` contains the app-only project and shared scheme. Configuration templates and build instructions are at the repository root. Private work files, tests, fixtures, user archives, signed builds and credentials are intentionally absent.

Source code is licensed under [Apache License 2.0](LICENSE); retain [NOTICE](NOTICE) and required attribution. Developed with assistance from **OpenAI Codex**, with review contributions from **Claude**. External product data and images have their own licences. The App Store binary's end-user licence is separate from the source-code licence.
