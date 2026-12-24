#!/bin/sh
# Installs Spokd on a spoke Mac (Apple chip, macOS 11 or later), like Ollama:
#
#   curl -fsSL https://raw.githubusercontent.com/Tanguy-SALMON/spokd/main/install.sh | sh
#
# It downloads spokd and SHA256SUMS from the `dist` branch (written by tools/release.sh), checks the checksum, then runs
# `spokd install`, which asks the join code (from `spokd code` on the hub) and, through sudo, your password. Extra arguments go to `spokd install`:
#   curl -fsSL .../install.sh | sh -s -- --name m1
#
# Tests only: SPOKD_DIST_URL replaces the download address.

set -eu
# sysctl is in /usr/sbin, which some shells leave out of PATH (appended: a test can still put its fake sudo first).
PATH=$PATH:/usr/bin:/bin:/usr/sbin:/sbin

DIST_URL=${SPOKD_DIST_URL:-https://raw.githubusercontent.com/Tanguy-SALMON/spokd/dist}
MIN_MACOS=11 # what spokd is built for (otool: LC_BUILD_VERSION minos); checked by tools/release.sh

say() { printf '>>> %s\n' "$*"; }
die() { printf 'spokd install: %s\n' "$*" >&2; exit 1; }

# sum_of FILE: the sha256 of FILE in SHA256SUMS ('' when it is not listed).
sum_of() { awk -v f="$1" '$2 == f || $2 == "*" f { print $1 }' "$TMP/SHA256SUMS"; }

main() {
    [ "$(uname -s)" = Darwin ] || die 'this installer is for macOS'
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] || die 'this Mac has no Apple chip (arm64)'
    major=$(sw_vers -productVersion | cut -d. -f1)
    [ "$major" -ge "$MIN_MACOS" ] || die "macOS $MIN_MACOS or later is needed (this Mac: $(sw_vers -productVersion))"
    [ "$(id -u)" != 0 ] || die 'run it as the normal user of this Mac, not as root (sudo asks the password when needed)'
    (: </dev/tty) 2>/dev/null || die 'run it in a terminal: it asks the join code and your password'

    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    trap 'exit 1' INT TERM

    # Only https, unless a test gives its own address.
    proto='=https'
    [ -z "${SPOKD_DIST_URL:-}" ] || proto=all
    for f in SHA256SUMS spokd; do
        say "downloading $f"
        curl -fsSL --proto "$proto" --proto-redir "$proto" -o "$TMP/$f" "$DIST_URL/$f" || die "cannot download $DIST_URL/$f"
    done

    want=$(sum_of spokd)
    got=$(shasum -a 256 "$TMP/spokd" | cut -d' ' -f1)
    [ -n "$want" ] || die 'spokd is not in SHA256SUMS'
    [ "$want" = "$got" ] || die "checksum mismatch for spokd (expected $want, got $got): nothing installed"
    say 'checksum OK'
    chmod 755 "$TMP/spokd"

    # spokd with no command prints its usage: it proves the program loads on this Mac.
    out=$("$TMP/spokd" 2>&1 || true)
    case $out in
    *usage:*) ;;
    *) die "spokd does not start on this Mac: $out" ;;
    esac

    say 'running spokd install (it copies itself to ~/.spokd/bin and starts the spoke with the Mac)'
    "$TMP/spokd" install "$@" </dev/tty
}

main "$@"
