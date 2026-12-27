#!/bin/sh
# Re-vendor the Reader API v1 contract at a given mecon-backend commit and
# rewrite Contract/PIN.md with the commit and sha256 checksums.
#
# usage: scripts/sync-contract.sh <full-40-hex-commit>
# SOURCE_REPO may point at another clone or URL (default: the public repo).
set -eu

commit="${1:-}"
case "$commit" in
  *[!0-9a-f]*|"") echo "usage: $0 <40-hex commit>" >&2; exit 2 ;;
esac
[ "${#commit}" -eq 40 ] || { echo "commit must be 40 hex digits" >&2; exit 2; }

source_repo="${SOURCE_REPO:-https://git.deimos.dk/hoejriis/mecon-backend.git}"
src_path="contracts/reader-api/v1"
here="$(cd "$(dirname "$0")/.." && pwd)"
dest="$here/Contract/reader-api-v1"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git -C "$work" init -q
git -C "$work" fetch -q --depth 1 "$source_repo" "$commit"
got="$(git -C "$work" rev-parse FETCH_HEAD)"
[ "$got" = "$commit" ] || { echo "fetched $got, expected $commit" >&2; exit 1; }
# Of the replayable cases the lease and native-coverage groups are vendored (replayed by the lease verifier and the coverage sources client).
git -C "$work" checkout -q FETCH_HEAD -- "$src_path/openapi.yaml" "$src_path/fixtures" "$src_path/cases/leases.json" "$src_path/cases/native.json" "$src_path/packet-hash-vectors.json"

rm -rf "$dest"
mkdir -p "$dest"
cp "$work/$src_path/openapi.yaml" "$dest/openapi.yaml"
cp -R "$work/$src_path/fixtures" "$dest/fixtures"
mkdir -p "$dest/cases"
cp "$work/$src_path/cases/leases.json" "$dest/cases/leases.json"
cp "$work/$src_path/cases/native.json" "$dest/cases/native.json"
cp "$work/$src_path/packet-hash-vectors.json" "$dest/packet-hash-vectors.json"

version="$(sed -n '/^info:/,/^[a-z]/{s/^  version: *//p;}' "$dest/openapi.yaml" | head -n 1)"

{
  echo "# Pinned Reader API contract"
  echo
  echo "Vendored copy of the public Reader API v1 contract. Do not edit these files by hand;"
  echo "the test suite fails when a vendored file no longer matches its checksum below."
  echo
  echo "- Source repository: https://github.com/hoejriis/mecon-backend"
  echo "- Source path: \`$src_path/\` (\`openapi.yaml\`, \`fixtures/\`, \`cases/leases.json\`, \`cases/native.json\` and \`packet-hash-vectors.json\`)"
  echo "- Commit: \`$commit\`"
  echo "- Contract version (\`info.version\`): \`$version\`"
  echo
  echo "## Updating"
  echo
  echo "Run \`MECONReaderAPI/scripts/sync-contract.sh <new-40-hex-commit>\` from a checkout of this"
  echo "repository. It fetches that commit, replaces \`Contract/reader-api-v1/\` and rewrites this file."
  echo "Then run \`swift test --package-path MECONReaderAPI\`, review the diff and record any"
  echo "new compatibility gaps in the README."
  echo
  echo "## Checksums (sha256)"
  echo
  echo '```'
  (cd "$here/Contract" && find reader-api-v1 -type f | LC_ALL=C sort) | while read -r f; do
    echo "$(sha256 "$here/Contract/$f")  $f"
  done
  echo '```'
} > "$here/Contract/PIN.md"
echo "pinned $commit ($version)"
