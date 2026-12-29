#!/bin/sh
# Points the Homebrew formula at a release: sets the version in each tarball's
# url, and the sha256 after it from the release's checksums.txt.
#   .github/update-homebrew-formula.sh v0.3.4 checksums.txt Formula/neorex.rb
set -eu

tag=$1
checksums=$2
formula=$3

new=$(mktemp)
trap 'rm -f "$new"' EXIT

# Fails unless it sets four urls and their checksums, so a reshaped formula or
# a missing tarball can't leave a half-updated one behind.
awk -v tag="$tag" '
  FNR == NR { sums[$2] = $1; next }
  /^ *url "/ {
    urls += sub(/\/releases\/download\/[^\/]*\//, "/releases/download/" tag "/")
    name = $2
    gsub(/.*\/|"/, "", name)
  }
  /^ *sha256 "/ {
    if (sums[name] !~ /^[0-9a-f]+$/ || length(sums[name]) != 64) {
      print "no checksum for \"" name "\"" > "/dev/stderr"
      failed = 1
      exit 1
    }
    shas += sub(/"[^"]*"/, "\"" sums[name] "\"")
    name = ""
  }
  { print }
  END {
    if (failed) exit 1
    if (urls != 4 || shas != 4) {
      print "expected 4 urls and 4 checksums, found " urls + 0 " and " shas + 0 > "/dev/stderr"
      exit 1
    }
  }
' "$checksums" "$formula" > "$new"
cat "$new" > "$formula"
