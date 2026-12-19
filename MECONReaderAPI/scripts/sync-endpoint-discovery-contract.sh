#!/bin/sh
# Re-vendor the endpoint-discovery v1 contract at a given mecon-backend commit and
# rewrite Contract/PIN-endpoint-discovery.md with the commit and sha256 checksums.
#
# usage: scripts/sync-endpoint-discovery-contract.sh <full-40-hex-commit>
# SOURCE_REPO may point at another clone or URL (default: the public repo).
set -eu

commit="${1:-}"
case "$commit" in
  *[!0-9a-f]*|"") echo "usage: $0 <40-hex commit>" >&2; exit 2 ;;
esac
[ "${#commit}" -eq 40 ] || { echo "commit must be 40 hex digits" >&2; exit 2; }

source_repo="${SOURCE_REPO:-https://git.deimos.dk/hoejriis/mecon-backend.git}"
src_path="contracts/endpoint-discovery/v1"
here="$(cd "$(dirname "$0")/.." && pwd)"
dest="$here/Contract/endpoint-discovery-v1"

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
git -C "$work" checkout -q FETCH_HEAD -- "$src_path"

rm -rf "$dest"
mkdir -p "$dest"
cp -R "$work/$src_path/." "$dest/"

version="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$dest/profile.json" | head -n 1)"

{
  echo "# Pinned endpoint discovery contract"
  echo
  echo "Vendored copy of mecon-backend's endpoint-discovery v1 contract. Do not edit these files by hand;"
  echo "the test suite fails when a vendored file no longer matches its checksum below."
  echo
  echo "- Source repository: https://git.deimos.dk/hoejriis/mecon-backend"
  echo "- Source path: \`$src_path/\` (the whole directory: profile, schemas, fixtures and cases)"
  echo "- Commit: \`$commit\`"
  echo "- Contract version (\`profile.json\` \`version\`): \`$version\`"
  echo
  echo "## Updating"
  echo
  echo "Run \`MECONReaderAPI/scripts/sync-endpoint-discovery-contract.sh <new-40-hex-commit>\` from a checkout of this"
  echo "repository. It fetches that commit, replaces \`Contract/endpoint-discovery-v1/\` and rewrites this file."
  echo "Then run \`swift test --package-path MECONReaderAPI\` and review the diff."
  echo
  echo "## Checksums (sha256)"
  echo
  echo '```'
  (cd "$here/Contract" && find endpoint-discovery-v1 -type f | LC_ALL=C sort) | while read -r f; do
    echo "$(sha256 "$here/Contract/$f")  $f"
  done
  echo '```'
} > "$here/Contract/PIN-endpoint-discovery.md"
echo "pinned $commit ($version)"
