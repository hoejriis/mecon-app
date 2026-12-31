#!/bin/bash
# Writes Sources/MECONReaderClient/Generated and ../MECONReaderAPI/REFERENCE.md from the vendored reader-api contract.
# With --check it writes nothing and fails when the committed files are not what the contract gives.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in "" | --check) ;; *) echo "usage: generate.sh [--check]" >&2; exit 2 ;; esac
generated=Sources/MECONReaderClient/Generated
reference=../MECONReaderAPI/REFERENCE.md
contract=../MECONReaderAPI/Contract/reader-api-v1/openapi.yaml
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Only the versions in Generator/Package.resolved: another version writes other code.
for product in PrepareContract WriteReference swift-openapi-generator; do
  swift build --package-path Generator --only-use-versions-from-resolved-file --product "$product"
done
bin=$(swift build --package-path Generator --show-bin-path)

"$bin/WriteReference" "$contract" "$work/REFERENCE.md"
"$bin/PrepareContract" "$contract" Generator/openapi-generator-config.yaml "$work"
"$bin/swift-openapi-generator" generate --config "$work/config.yaml" --output-directory "$work/out" "$work/openapi.yaml" \
  2>&1 | tee "$work/log"
# A warning is a part of the contract the generator left out: it needs a rule in Generator/Sources/Adaptation.
if grep -q "warning:" "$work/log"; then
  echo "error: the generator left out a part of the contract (the warnings above)" >&2
  exit 1
fi

if [ "${1:-}" = --check ]; then
  if ! { diff -r "$generated" "$work/out" && diff "$reference" "$work/REFERENCE.md"; } >"$work/diff"; then
    head -40 "$work/diff"
    echo "error: $generated or $reference is not what the contract gives; run MECONReaderClient/generate.sh and commit the result" >&2
    exit 1
  fi
  echo "$generated and $reference are what the contract gives"
else
  rm -rf "$generated"
  mkdir -p "$generated"
  cp "$work"/out/* "$generated/"
  cp "$work/REFERENCE.md" "$reference"
fi
