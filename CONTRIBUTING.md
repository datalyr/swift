# Contributing

Thank you for your help with the DATALYR iOS SDK.

## Run the checks

CI runs these checks on every pull request. You need macOS and Xcode.

1. Run the build check:

   ```bash
   ./scripts/validate.sh
   ```

2. Run the unit tests on an iOS Simulator:

   ```bash
   xcodebuild test -scheme DatalyrSDK -destination 'platform=iOS Simulator,name=iPhone 16' -skipPackagePluginValidation
   ```

   Replace `iPhone 16` with a simulator that is installed on your Mac.

## Pull requests

- Open an issue first for a large change.
- Keep each pull request to one change.
- Add or update tests for the change.
- Add an entry to CHANGELOG.md if users can see the change.
- Do not include secrets, API keys or personal data.

## Release

For maintainers. Swift Package Manager and CocoaPods install the SDK from its Git tag, so the tag is the release. A published tag is never moved: a mistake is fixed with a new version.

1. In one pull request, set the version in `DatalyrVersion.swift` and `DatalyrSDK.podspec`, and give the changelog text the heading `## [2.5.0] - 2026-12-31`.
2. Merge it and wait until all checks on `main` have passed.
3. Run the workflow **Release** on `main` with the version, and approve it. It makes the tag and the GitHub release. If only the GitHub release fails, make that one by hand from the tag.
4. In a second pull request, set the version in the README's install steps. Until it is merged, the version check fails on every other pull request.

If CI says that public API disappeared or changed its form, put it back. A reviewed exception goes in `.github/api-changes.txt`.

The workflow is off until the repository variable `SDK_RELEASE` is `on`. Set it up in this order:

1. Make an environment named `release`, with a required reviewer, that allows the branch `main` only.
2. Set the variable `SDK_RELEASE` to `on`.
