#!/usr/bin/env bash
# Writes the version semantic-release chose into build.zig.zon, the one place the build reads it from.
set -euo pipefail

version=${1:?usage: set-version.sh <version>}
sed -i "s/^    \.version = \".*\",\$/    .version = \"$version\",/" build.zig.zon

written=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
if [[ "$written" != "$version" ]]; then
  echo "build.zig.zon has no version line to rewrite" >&2
  exit 1
fi
