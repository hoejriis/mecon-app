#!/bin/bash
# Writes Sources/MECONReaderClient/Generated and ../MECONReaderAPI/REFERENCE.md from the vendored reader-api contract, and
# Sources/MECONCoverageClient/Generated from the coverage-ingestion one.
# With --check it writes nothing and fails when the committed files are not what the contracts give.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in "" | --check) ;; *) echo "usage: generate.sh [--check]" >&2; exit 2 ;; esac
generated=Sources/MECONReaderClient/Generated
reference=../MECONReaderAPI/REFERENCE.md
contract=../MECONReaderAPI/Contract/reader-api-v1/openapi.yaml
coverage_generated=Sources/MECONCoverageClient/Generated
coverage_contract=../MECONReaderAPI/Contract/coverage-ingestion-v1/openapi.yaml
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Only the versions in Generator/Package.resolved: another version writes other code.
for product in PrepareContract WriteReference swift-openapi-generator; do
  swift build --package-path Generator --only-use-versions-from-resolved-file --product "$product"
done
bin=$(swift build --package-path Generator --show-bin-path)

"$bin/WriteReference" "$contract" "$work/REFERENCE.md"

# generate <contract> <generator configuration> <name> [PrepareContract's last argument]: writes $work/<name>/out.
generate() {
  mkdir "$work/$3"
  "$bin/PrepareContract" "$1" "Generator/$2" "$work/$3" "${@:4}"
  "$bin/swift-openapi-generator" generate --config "$work/$3/config.yaml" --output-directory "$work/$3/out" "$work/$3/openapi.yaml" \
    2>&1 | tee "$work/log"
  # A warning is a part of the contract the generator left out: it needs a rule in Generator/Sources/Adaptation.
  if grep -q "warning:" "$work/log"; then
    echo "error: the generator left out a part of $1 (the warnings above)" >&2
    exit 1
  fi
}
generate "$contract" openapi-generator-config.yaml reader
generate "$coverage_contract" coverage-config.yaml coverage coverage

if [ "${1:-}" = --check ]; then
  if ! { diff -r "$generated" "$work/reader/out" && diff -r "$coverage_generated" "$work/coverage/out" &&
    diff "$reference" "$work/REFERENCE.md"; } >"$work/diff"; then
    head -40 "$work/diff"
    echo "error: $generated, $coverage_generated or $reference is not what its contract gives; run MECONReaderClient/generate.sh and commit the result" >&2
    exit 1
  fi
  echo "$generated, $coverage_generated and $reference are what their contracts give"
else
  rm -rf "$generated" "$coverage_generated"
  mkdir -p "$generated" "$coverage_generated"
  cp "$work"/reader/out/* "$generated/"
  cp "$work"/coverage/out/* "$coverage_generated/"
  cp "$work/REFERENCE.md" "$reference"
fi
