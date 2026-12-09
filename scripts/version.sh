#!/bin/bash
# Bump the version and cut a release: patch, minor or major.
#
# The version lives in two places (xmonad-macos.cabal and native/Info.plist),
# and scripts/package.sh refuses to build unless both agree. This script edits
# both in one step, inserts the new section at the top of CHANGELOG.md and,
# unless SKIP_TAG is set, commits the result and tags it.
#
# Usage: scripts/version.sh patch|minor|major
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CABAL="$ROOT/xmonad-macos.cabal"
PLIST="$ROOT/native/Info.plist"
CHANGELOG="$ROOT/CHANGELOG.md"

usage() {
  echo "usage: $0 patch|minor|major" >&2
  exit 2
}

bump_kind="${1:-}"
case "$bump_kind" in
  patch|minor|major) ;;
  *) usage ;;
esac

current="$(sed -n 's/^version:[[:space:]]*//p' "$CABAL" | head -n 1)"
[ -n "$current" ] || { echo "No version in $CABAL." >&2; exit 1; }
[[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "The current version '$current' is not X.Y.Z." >&2; exit 1; }

if /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST" >/dev/null 2>&1; then
  plist_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
  [ "$plist_version" = "$current" ] || {
    echo "Info.plist says $plist_version but xmonad-macos.cabal says $current." >&2; exit 1; }
fi

major="${current%%.*}"
rest="${current#*.}"
minor="${rest%%.*}"
patch="${rest##*.}"
case "$bump_kind" in
  patch) patch=$((patch + 1)) ;;
  minor) minor=$((minor + 1)); patch=0 ;;
  major) major=$((major + 1)); minor=0; patch=0 ;;
esac
new="$major.$minor.$patch"

sed -i '' "s/^version:[[:space:]]*.*/version: $new/" "$CABAL"
sed -i '' "s|<string>$current</string>|<string>$new</string>|" "$PLIST"

today="$(date +%Y-%m-%d)"
if grep -q "^## $new" "$CHANGELOG" 2>/dev/null; then
  echo "CHANGELOG already has a '$new' section; leave its entries to you." >&2
  exit 1
fi

awk -v version="$new" -v date="$today" '
  BEGIN { inserted = 0 }
  /^## / && !inserted {
    print "## " version " - " date
    print ""
    inserted = 1
  }
  { print }
  END {
    if (!inserted)
      print "## " version " - " date "\n"
  }
' "$CHANGELOG" > "$CHANGELOG.new"
mv "$CHANGELOG.new" "$CHANGELOG"

if [ "${SKIP_TAG:-}" = 1 ]; then
  echo "Bumped $current -> $new (no tag; SKIP_TAG=1)."
  exit 0
fi

git -C "$ROOT" add "$CABAL" "$PLIST" "$CHANGELOG"
git -C "$ROOT" commit -m "Release $new" >/dev/null
git -C "$ROOT" tag "v$new"
echo "Bumped $current -> $new and tagged v$new. Push with:"
echo "  git push origin master --tags"
