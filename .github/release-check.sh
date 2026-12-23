#!/bin/bash
# Says whether this commit can be released as version $1, and writes its changelog text to
# the file $2. Used by the Release workflow.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$1"
NOTES="$2"
fail() { echo "Not released: $1"; exit 1; }

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "the version must look like 2.5.0"
grep -q "static let current = \"$VERSION\"" Sources/DatalyrSDK/DatalyrVersion.swift || fail "DatalyrVersion.swift has another version"
grep -Eq "s\.version +=+ +'$VERSION'" DatalyrSDK.podspec || fail "DatalyrSDK.podspec has another version"

NEWEST=$(git tag --list | sed 's/^v//' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
[ "$NEWEST" != "$VERSION" ] || fail "the tag $VERSION exists"
[ "$(printf '%s\n' "$NEWEST" "$VERSION" | sort -V | tail -1)" = "$VERSION" ] || fail "$NEWEST is newer"

grep -Eq "^## \[$VERSION\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$" CHANGELOG.md || fail "CHANGELOG.md needs the heading: ## [$VERSION] - date"
awk -v head="## [$VERSION]" 'index($0, "## ") == 1 { on = index($0, head) == 1; next } on' CHANGELOG.md > "$NOTES"
grep -q '[^[:space:]]' "$NOTES" || fail "the changelog has no text for $VERSION"
echo "$VERSION can be released (newest so far: $NEWEST)"
