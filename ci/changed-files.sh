#!/usr/bin/env bash
# Decide whether a CI job has anything to do, from the files the change touches.
#
# Usage: changed-files.sh only   <ERE>...   # run when a changed file matches any pattern
#        changed-files.sh ignore <ERE>...   # run when a changed file matches none of them
#
# Reads BASE_SHA (the pull request's base commit, or the commit before a push) and compares
# it with HEAD. Writes `changed=true` or `changed=false` to $GITHUB_OUTPUT (stdout when unset).
# Anything it cannot establish (no base, a failed fetch, an empty diff) answers `true`: a job
# runs when in doubt, so a skipped job is never a guess.
set -u

mode=${1:-}
shift || true
case "$mode" in only | ignore) ;; *) echo "usage: $0 only|ignore PATTERN..." >&2; exit 2 ;; esac
[ "$#" -gt 0 ] || { echo "usage: $0 only|ignore PATTERN..." >&2; exit 2; }

emit() {
  echo "changed=$1" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "changed files filter ($mode): changed=$1 ($2)"
  exit 0
}

base=${BASE_SHA:-}
case "$base" in '' | 0000000000000000000000000000000000000000) emit true "no base commit" ;; esac

git fetch -q --no-tags --depth=200 origin "$base" 2> /dev/null || true
# --no-renames lists both sides of a move; quotepath off and -z keep non-ASCII names and
# names with newlines intact, so every pattern sees the real path.
if git -c core.quotepath=false diff --no-renames --quiet "$base...HEAD" 2> /dev/null || [ $? -eq 1 ]; then
  files=$(git -c core.quotepath=false diff --no-renames --name-only -z "$base...HEAD" 2> /dev/null | tr '\0' '\n')
elif git -c core.quotepath=false diff --no-renames --quiet "$base" HEAD 2> /dev/null || [ $? -eq 1 ]; then
  files=$(git -c core.quotepath=false diff --no-renames --name-only -z "$base" HEAD 2> /dev/null | tr '\0' '\n')
else
  emit true "diff failed"
fi
[ -n "$files" ] || emit true "empty diff"

while IFS= read -r file; do
  matched=false
  for pattern in "$@"; do
    if printf '%s\n' "$file" | grep -Eq -- "$pattern"; then matched=true; break; fi
  done
  if [ "$mode" = only ] && [ "$matched" = true ]; then emit true "$file"; fi
  if [ "$mode" = ignore ] && [ "$matched" = false ]; then emit true "$file"; fi
done <<< "$files"
emit false "$(printf '%s\n' "$files" | wc -l | tr -d ' ') files, none relevant"
