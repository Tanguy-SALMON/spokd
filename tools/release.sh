#!/bin/sh
# Publishes the files install.sh downloads: builds spokd (tools/build.sh) into a temporary folder, then puts spokd,
# LICENSE-libgc.txt (the garbage collector is linked into spokd) and SHA256SUMS as ONE fresh commit on the branch `dist`
# of origin, force-pushed. The commit is made in a temporary git repository: the working tree, the index and the
# branches of this repository are never touched.
#
#   tools/release.sh             build, check, commit, push
#   tools/release.sh --dry-run   the same without the push (or SPOKD_RELEASE_DRY=1)
#   SPOKD_RELEASE_OUT=dir        also copies the published files to dir (to test install.sh with SPOKD_DIST_URL=file://dir)
#   SPOKD_RELEASE_DIRTY=1        publish even when src has uncommitted changes (refused otherwise, except in a dry run)

set -eu

DRY=${SPOKD_RELEASE_DRY:-0}
DIRTY_OK=${SPOKD_RELEASE_DIRTY:-0} # 1: publish even when src has uncommitted changes (they would ship)
case "${1:-}" in
--dry-run) DRY=1 ;;
'') ;;
*) echo "usage: tools/release.sh [--dry-run]" >&2; exit 2 ;;
esac

ROOT=$(cd "$(dirname "$0")/.." && pwd)
GC_H=$HOME/v/thirdparty/libgc/include/gc/gc.h # its first comment is the BDWGC licence

say() { printf '>>> %s\n' "$*"; }
die() { printf 'release: %s\n' "$*" >&2; exit 1; }

# minos FILE: the major macOS version FILE is built for (LC_BUILD_VERSION).
minos() { otool -l "$1" | awk '$1 == "minos" { split($2, v, "."); print v[1]; exit }'; }

main() {
    [ -f "$GC_H" ] || die "no $GC_H (the libgc licence)"
    remote=$(git -C "$ROOT" remote get-url origin)
    src=$(git -C "$ROOT" rev-parse --short HEAD)
    branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
    dirty=
    [ -z "$(git -C "$ROOT" status --porcelain -- src v.mod)" ] || dirty=' (src has uncommitted changes)'
    # The build reads the working tree: uncommitted (perhaps unfinished) edits would be published under the HEAD commit.
    [ -z "$dirty" ] || [ "$DRY" = 1 ] || [ "$DIRTY_OK" = 1 ] ||
        die "src has uncommitted changes: commit them first (or SPOKD_RELEASE_DIRTY=1 to publish them anyway)"

    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    trap 'exit 1' INT TERM
    out=$TMP/repo
    mkdir "$out"

    say "building spokd from $src$dirty"
    SPOKD_OUT="$out/spokd" "$ROOT/tools/build.sh"
    awk 'NR == 1 && $0 != "/*" { exit 1 } { print } $0 == " */" { exit }' "$GC_H" >"$out/LICENSE-libgc.txt" ||
        die "$GC_H does not start with its licence comment"
    printf '\nspokd contains BDWGC (https://github.com/ivmai/bdwgc) as shipped by V in thirdparty, not modified.\n' \
        >>"$out/LICENSE-libgc.txt"

    # install.sh checks one macOS version, and a spoke has no other library than the system's.
    min=$(sed -n 's/^MIN_MACOS=\([0-9]*\).*/\1/p' "$ROOT/install.sh")
    others=$(otool -L "$out/spokd" | tail -n +2 | awk '$1 !~ /^\/(usr\/lib|System)\// { print $1 }')
    [ -z "$others" ] || die "spokd needs a library a spoke does not have: $others"
    lipo -archs "$out/spokd" | grep -qx arm64 || die 'spokd is not arm64 only'
    [ "$(minos "$out/spokd")" -le "$min" ] || die "spokd needs macOS $(minos "$out/spokd"), install.sh checks $min"
    # Nothing private: no address other than loopback and broadcast, no key file content.
    ips=$(strings -n 7 "$out/spokd" | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' |
        grep -vxE '127\.0\.0\.1|0\.0\.0\.0|255\.255\.255\.255' | sort -u || true)
    [ -z "$ips" ] || die "the binaries contain addresses: $ips"

    (cd "$out" && shasum -a 256 spokd LICENSE-libgc.txt >SHA256SUMS)
    say 'SHA256SUMS:'
    cat "$out/SHA256SUMS"

    git -C "$out" init -q -b dist
    git -C "$out" add spokd LICENSE-libgc.txt SHA256SUMS
    git -C "$out" -c user.name="$(git -C "$ROOT" config user.name)" -c user.email="$(git -C "$ROOT" config user.email)" \
        commit -q -m "spokd built from $branch $src$dirty, for install.sh"
    git -C "$out" log --stat --format='commit %h %s' | cat

    if [ -n "${SPOKD_RELEASE_OUT:-}" ]; then
        mkdir -p "$SPOKD_RELEASE_OUT"
        cp "$out/spokd" "$out/LICENSE-libgc.txt" "$out/SHA256SUMS" "$SPOKD_RELEASE_OUT/"
        say "copied to $SPOKD_RELEASE_OUT"
    fi
    if [ "$DRY" = 1 ]; then
        say "dry run: not pushed (would run: git push --force $remote dist:dist)"
        return
    fi
    say "pushing the branch dist to $remote (force: it holds only the last release)"
    git -C "$out" push --force "$remote" dist:dist
}

main "$@"
