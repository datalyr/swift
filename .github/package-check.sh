#!/bin/bash
# Builds the SDK as an app's dependency for iOS devices, in the Release configuration, and
# checks what the app gets. Used by CI.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "Dependencies"
swift package show-dependencies --format json | python3 -c '
import json, sys
deps = json.load(sys.stdin)["dependencies"]
sys.exit("The SDK must not depend on other packages: %s" % deps if deps else 0)'

echo "Licence"
grep -q "MIT License" LICENSE

echo "Size"
KB=$(( $(git archive --format=tar.gz HEAD Package.swift DatalyrSDK.podspec LICENSE Sources | wc -c) / 1024 ))
echo "  $KB KB, compressed"
[ "$KB" -le 300 ] || { echo "Larger than 300 KB: is a file in Sources that does not belong there?"; exit 1; }

echo "Build for iOS devices"
OUT="${RUNNER_TEMP:-$(mktemp -d)}/package-check"
LOG="$OUT.log"
build() {
  (cd .github/package-check && xcodebuild build -scheme PackageCheck -configuration Release \
    -destination "generic/platform=iOS" -derivedDataPath "$OUT" -skipPackagePluginValidation \
    CODE_SIGNING_ALLOWED=NO -quiet) > "$LOG" 2>&1
}
# On some GitHub machines Xcode does not find its iOS platform at first. Only then, try again.
for TRY in 1 2 3; do
  build && break
  if [ "$TRY" = 3 ] || ! grep -q "error:iOS .* is not installed" "$LOG"; then
    grep -E "error:" "$LOG" || tail -40 "$LOG"
    exit 1
  fi
  echo "  Xcode did not find the iOS platform, trying again"
  sleep "${RETRY_WAIT:-20}"
done

echo "Privacy manifest"
MANIFEST=$(find "$OUT/Build/Products" -path "*DatalyrSDK*.bundle/PrivacyInfo.xcprivacy" | head -1)
[ -n "$MANIFEST" ] || { echo "The built package has no privacy manifest"; exit 1; }
plutil -lint "$MANIFEST"
plutil -convert json -o - "$MANIFEST" | python3 -c '
import json, sys
m = json.load(sys.stdin)
assert m["NSPrivacyTracking"] is True and m["NSPrivacyTrackingDomains"], "tracking without a tracking domain"
assert m["NSPrivacyCollectedDataTypes"] and m["NSPrivacyAccessedAPITypes"], "an empty list"'
echo "OK"
