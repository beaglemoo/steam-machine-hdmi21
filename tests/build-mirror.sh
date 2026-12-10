#!/usr/bin/env bash
# Tests the source tarball selection in build.sh against a fake mirror.
#
#   bash tests/build-mirror.sh
#
# Extracts the wanted_pkgver and mirror_candidates functions from build.sh and
# runs them with stub curl and pacman, so no network, root or SteamOS is needed.
# Checks that the exact package for the running kernel wins over newer-looking
# names in other repos, that the version comes from the kernel release when
# pacman is missing, and that the fallback lists every repo, deduplicated.
# shellcheck disable=SC2034  # KPKG, KREL and MIRROR_* are read by the sourced functions
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BUILD=$HERE/../build.sh

fail=0
pass=0
ok() { pass=$((pass + 1)); printf 'ok      %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAILED  %s\n' "$1"; }
expect() { # name, want, got
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}

log() { :; }
sed -n '/^# BEGIN mirror-select/,/^# END mirror-select/p' "$BUILD" > "${TMPDIR:-/tmp}/build-mirror.$$"
# shellcheck disable=SC1090
source "${TMPDIR:-/tmp}/build-mirror.$$"
rm -f "${TMPDIR:-/tmp}/build-mirror.$$"
[ "$(type -t mirror_candidates)" = function ] || { echo "mirror-select block not found in build.sh"; exit 1; }

# shellcheck disable=SC2034  # read by the sourced build.sh functions
MIRROR_BASE=https://mirror.test/sources
MIRROR_REPOS="jupiter-3.9 jupiter-3.10 jupiter-main"
KPKG=linux-neptune-72
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed

listing() { # names...
	printf '<html><body>\n'
	for n in "$@"; do printf '<a href="%s">%s</a>\n' "$n" "$n"; done
	printf '</body></html>\n'
}
P=linux-neptune-72
# shellcheck disable=SC2329  # called by mirror_candidates
curl() {
	local url=${*: -1}
	case "$url" in
		*/jupiter-3.9/) listing "$P-7.2.15.valve1-1.src.tar.gz" "$P-7.2.15.valve1nofrl-1.src.tar.gz" \
			"$P-7.2.15.valve1nofrl-1.src.tar.gz.sig" "$P-devel-7.2.15.valve1nofrl-1.src.tar.gz" ;;
		*/jupiter-3.10/|*/jupiter-main/) listing "$P-7.2.15.valve1-2.src.tar.gz" "$P-7.2.10.valve1-3.src.tar.gz" ;;
		*) return 22 ;;
	esac
}
B=$MIRROR_BASE
# pacman is a function so command -v finds it; PACMAN_OUT empty means it fails.
PACMAN_OUT=""
pacman() { [ -n "$PACMAN_OUT" ] || return 1; printf '%s %s\n' "$2" "$PACMAN_OUT"; }

# exact match from jupiter-3.9 beats the newer jupiter-main name
PACMAN_OUT=7.2.15.valve1nofrl-1
got=$(mirror_candidates)
expect "pacman: exact package is first" "$B/jupiter-3.9/$P-7.2.15.valve1nofrl-1.src.tar.gz" "$(printf '%s\n' "$got" | head -1)"
expect "pacman: devel and .sig entries are dropped" 0 "$(printf '%s\n' "$got" | grep -c -e '-devel-' -e '\.sig' || true)"
expect "pacman: every repo is searched, duplicates listed once" 4 "$(printf '%s\n' "$got" | wc -l | tr -d ' ')"
expect "pacman: a name in two repos comes from the first" 1 "$(printf '%s\n' "$got" | grep -c "jupiter-3.10/$P-7.2.15.valve1-2")"

# the exact package living in a later repo still wins
PACMAN_OUT=7.2.15.valve1-2
got=$(mirror_candidates)
expect "exact package found in a later repo" "$B/jupiter-3.10/$P-7.2.15.valve1-2.src.tar.gz" "$(printf '%s\n' "$got" | head -1)"

# no pacman: the version is rebuilt from the kernel release
PACMAN_OUT=""
expect "no pacman: version from nofrl kernel release" 7.2.15.valve1nofrl-1 "$(wanted_pkgver)"
KREL=7.2.7-valve2-2-neptune-72-gabcdef012345
expect "no pacman: version from plain kernel release" 7.2.7.valve2-2 "$(wanted_pkgver)"
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed
got=$(mirror_candidates)
expect "no pacman: exact package is first" "$B/jupiter-3.9/$P-7.2.15.valve1nofrl-1.src.tar.gz" "$(printf '%s\n' "$got" | head -1)"

# nothing matches: all repos still listed, in repo order, newest first per repo
PACMAN_OUT=9.9.9.valve9-9
got=$(mirror_candidates)
expect "no match: falls back to all repos" 4 "$(printf '%s\n' "$got" | wc -l | tr -d ' ')"
expect "no match: first repo comes first" "jupiter-3.9" "$(printf '%s\n' "$got" | head -1 | sed 's|.*/\(jupiter-[^/]*\)/.*|\1|')"

# an unparsable release gives no version, and a repo that fails is skipped
PACMAN_OUT=""
KREL=weird
expect "unparsable release gives no version" "" "$(wanted_pkgver)"
curl() { case "${*: -1}" in */jupiter-main/) listing "$P-7.2.15.valve1-2.src.tar.gz" ;; *) return 22 ;; esac; }
got=$(mirror_candidates)
expect "failing repos are skipped" "$B/jupiter-main/$P-7.2.15.valve1-2.src.tar.gz" "$got"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
