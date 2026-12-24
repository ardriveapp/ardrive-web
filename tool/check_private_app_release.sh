#!/usr/bin/env bash
# Checks that a release carries the private app loader it claims to carry.
#
#   bash tool/check_private_app_release.sh build [build/web]
#     Before an upload: the built folder has every loader file, each one
#     byte-identical to web/, and publication-capabilities.json says
#     "privateApps" >= 1.
#
#   bash tool/check_private_app_release.sh manifest <manifest-id> [gateway]
#     After an upload: the uploaded manifest lists every loader file and the
#     capabilities file, each loader file it serves is byte-identical to web/,
#     and the capabilities it serves say "privateApps" >= 1.
#
# The app offers private apps only when the pinned release lists the
# capability (docs/PUBLICATIONS.md, "The release gate"), so a release that
# claims it without the files, or with other files, must not ship.
set -euo pipefail

LOADER_FILES=(
  private-app/sw.js
  private-app/core.js
  private-app/loader.js
  private-app/kdf-worker.js
  private-app/unlock.css
  private-app/unlock.html
  js/hash-wasm/argon2.umd.min.js
  assets/packages/ardrive_ui/assets/fonts/Wavehaus-66Book.otf
  assets/packages/ardrive_ui/assets/fonts/Wavehaus-95SemiBold.otf
  assets/packages/ardrive_ui/assets/fonts/Wavehaus-128Bold.otf
)
CAPS=publication-capabilities.json
# Written by the Flutter build, not a file in web/: the publisher reads its
# "version" to name the release in an app's publication.json, and refuses a
# release without one.
VERSION=version.json

# The checkout this script is in, whatever directory it is run from.
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel) \
  || { echo "::error::could not find the checkout" >&2; exit 1; }

fail() { echo "::error::$*" >&2; exit 1; }

# Where a loader file of the release comes from in the checkout: the web app's own files are in web/, the unlock
# page's Wavehaus (a package asset the build bundles as assets/packages/ardrive_ui/...) in packages/ardrive_ui/.
source_of() {
  case "$1" in
    assets/packages/ardrive_ui/*) echo "$root/packages/ardrive_ui/${1#assets/packages/ardrive_ui/}" ;;
    *) echo "$root/web/$1" ;;
  esac
}

has_version() {
  node -e 'const v = JSON.parse(require("fs").readFileSync(0, "utf8")).version; process.exit(typeof v === "string" && v.length > 0 ? 0 : 1)'
}

private_apps_level() {
  node -e 'const c = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write(String(Number.isInteger(c.privateApps) ? c.privateApps : 0))'
}

case "${1:-}" in
  build)
    dir="${2:-build/web}"
    [ -f "$dir/$CAPS" ] || fail "$dir/$CAPS is missing"
    level=$(private_apps_level < "$dir/$CAPS")
    [ "$level" -ge 1 ] || fail "$dir/$CAPS does not list privateApps"
    [ -f "$dir/$VERSION" ] && has_version < "$dir/$VERSION" || fail "$dir/$VERSION has no version"
    for f in "${LOADER_FILES[@]}"; do
      [ -f "$dir/$f" ] || fail "$dir/$f is missing"
      cmp -s "$dir/$f" "$(source_of "$f")" || fail "$dir/$f differs from $(source_of "$f")"
    done
    echo "The build carries the private app loader (privateApps $level, ${#LOADER_FILES[@]} files)."
    ;;
  manifest)
    id="${2:?manifest id}"
    gw="${3:-https://turbo-gateway.com}"
    manifest=$(curl -fsSL --compressed --retry 5 --retry-delay 10 --retry-all-errors -m 60 "$gw/raw/$id") \
      || fail "could not read manifest $id from $gw"
    for f in "${LOADER_FILES[@]}" "$CAPS" "$VERSION"; do
      printf '%s' "$manifest" | node -e '
        const m = JSON.parse(require("fs").readFileSync(0, "utf8"));
        const p = process.argv[1];
        if (!m.paths || !m.paths[p] || !/^[A-Za-z0-9_-]{43}$/.test(m.paths[p].id)) process.exit(1);
      ' "$f" || fail "manifest $id does not list $f"
    done
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    for f in "${LOADER_FILES[@]}"; do
      curl -fsSL --compressed --retry 5 --retry-delay 10 --retry-all-errors -m 60 -o "$tmp" "$gw/$id/$f" \
        || fail "could not read $f from manifest $id"
      cmp -s "$tmp" "$(source_of "$f")" || fail "manifest $id serves a $f that differs from $(source_of "$f")"
    done
    curl -fsSL --compressed --retry 5 --retry-delay 10 --retry-all-errors -m 60 "$gw/$id/$VERSION" | has_version \
      || fail "manifest $id: $VERSION has no version"
    caps=$(curl -fsSL --compressed --retry 5 --retry-delay 10 --retry-all-errors -m 60 "$gw/$id/$CAPS") \
      || fail "could not read $CAPS from manifest $id"
    level=$(printf '%s' "$caps" | private_apps_level)
    [ "$level" -ge 1 ] || fail "manifest $id: $CAPS does not list privateApps"
    echo "Manifest $id carries the private app loader (privateApps $level)."
    ;;
  *)
    echo "usage: $0 build [dir] | manifest <id> [gateway]" >&2
    exit 2
    ;;
esac
