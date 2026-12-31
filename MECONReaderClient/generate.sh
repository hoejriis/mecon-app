#!/bin/bash
# Writes Sources/MECONReaderClient/Generated from the vendored reader-api contract.
# With --check it writes nothing and fails when the committed files are not what the contract gives.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in "" | --check) ;; *) echo "usage: generate.sh [--check]" >&2; exit 2 ;; esac
generated=Sources/MECONReaderClient/Generated
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Only the versions in Generator/Package.resolved: another version writes other code.
swift build --package-path Generator --only-use-versions-from-resolved-file --product PrepareContract
swift build --package-path Generator --only-use-versions-from-resolved-file --product swift-openapi-generator
bin=$(swift build --package-path Generator --show-bin-path)

"$bin/PrepareContract" ../MECONReaderAPI/Contract/reader-api-v1/openapi.yaml "$work/openapi.yaml"
"$bin/swift-openapi-generator" generate --config Generator/openapi-generator-config.yaml --output-directory "$work/out" "$work/openapi.yaml" \
  2>&1 | tee "$work/log"
# A warning is a part of the contract the generator left out: it needs a rule in Generator/Sources/Adaptation.
if grep -q "warning:" "$work/log"; then
  echo "error: the generator left out a part of the contract (the warnings above)" >&2
  exit 1
fi

if [ "${1:-}" = --check ]; then
  diff -r "$generated" "$work/out" >"$work/diff" || {
    head -40 "$work/diff"
    echo "error: $generated is not what the contract gives; run MECONReaderClient/generate.sh and commit the result" >&2
    exit 1
  }
  echo "$generated is what the contract gives"
else
  rm -rf "$generated"
  mkdir -p "$generated"
  cp "$work"/out/* "$generated/"
fi
