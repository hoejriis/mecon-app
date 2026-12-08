#!/bin/sh
# Local convenience for machines that have only the Command Line Tools (no Xcode):
# points the build at the Swift Testing framework shipped with them. CI does not need this.
set -eu
here="$(cd "$(dirname "$0")/.." && pwd)"
f=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
if [ -d "$f/Testing.framework" ]; then
  exec swift test --package-path "$here" -Xswiftc -F -Xswiftc "$f" -Xlinker -F -Xlinker "$f" -Xlinker -rpath -Xlinker "$f" -Xlinker -rpath -Xlinker "$f/../usr/lib" "$@"
fi
exec swift test --package-path "$here" "$@"
