#!/usr/bin/env bash
# Tests the source tarball selection in build.sh against a fake mirror.
#
#   bash tests/build-mirror.sh
#
# Runs the block between the "BEGIN mirror-select" and "END mirror-select"
# markers of build.sh (version derivation, candidate listing and the download
# loop) with stub curl, pacman, df and try_tarball, so no network, root or
# SteamOS is needed. Checks that the exact package for the running kernel wins
# over newer-looking names in other repos, that the fallback is round-robin
# across repos, that .sig entries never yield a name, and that the download loop
# cleans up its own misses, survives a remote 404, dies on a local failure or a
# full disk, and leaves pre-existing cache files alone.
# shellcheck disable=SC2034  # KPKG, KREL, MIRROR_* etc. are read by the sourced functions
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BUILD=$HERE/../build.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

fail=0
pass=0
ok() { pass=$((pass + 1)); printf 'ok      %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAILED  %s\n' "$1"; }
expect() { # name, want, got
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}
expect_in() { # name, needle, haystack
	case "$3" in
		*"$2"*) ok "$1" ;;
		*) bad "$1 (no '$2' in: $3)" ;;
	esac
}

log() { printf '%s\n' "$*" >&2; }
die() { printf 'DIE: %s\n' "$*" >&2; exit 1; }
# shellcheck disable=SC1090
source <(sed -n '/^# BEGIN mirror-select/,/^# END mirror-select/p' "$BUILD")
[ "$(type -t download_and_try)" = function ] || { echo "mirror-select block not found in build.sh"; exit 1; }

MIRROR_BASE=https://mirror.test/sources
MIRROR_REPOS="jupiter-3.9 jupiter-3.10 jupiter-main"
KPKG=linux-neptune-72
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed
P=$KPKG
B=$MIRROR_BASE

listing() { # names...
	printf '<html><body>\n'
	for n in "$@"; do printf '<a href="%s">%s</a>\n' "$n" "$n"; done
	printf '</body></html>\n'
}
# Fake mirror: what each repo lists, and how downloads behave.
mirror_curl() {
	local url=${*: -1} out="" head=0 a
	for a in "$@"; do case "$a" in -fsIL) head=1 ;; esac; done
	while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
	if [ "$head" = 1 ]; then
		[ -z "${CONTENT_LENGTH:-}" ] || printf 'HTTP/2 200\r\nContent-Length: %s\r\n\r\n' "$CONTENT_LENGTH"
		return 0
	fi
	if [ -n "$out" ]; then
		printf '%s\n' "${url##*/}" >> "$T/downloads"
		printf 'partial' > "$out"
		case "${url##*/}" in
			"${FAIL404:-}") return 22 ;;
			"${FAIL23:-}") return 23 ;;
		esac
		printf 'data' > "$out"
		return 0
	fi
	case "$url" in
		*/jupiter-3.9/) listing "$P-7.2.15.valve1-1.src.tar.gz" "$P-7.2.15.valve1nofrl-1.src.tar.gz" \
			"$P-7.2.15.valve1nofrl-1.src.tar.gz.sig" "$P-devel-7.2.15.valve1nofrl-1.src.tar.gz" ;;
		*/jupiter-3.10/) listing "$P-7.2.15.valve1-2.src.tar.gz" "$P-7.2.10.valve1-3.src.tar.gz" ;;
		*/jupiter-main/) listing "$P-7.2.15.valve1-2.src.tar.gz" "$P-7.2.10.valve1-3.src.tar.gz" "$P-7.2.9.valve1-1.src.tar.gz" ;;
		*) return 22 ;;
	esac
}
# shellcheck disable=SC2329  # called by the sourced functions
curl() { mirror_curl "$@"; }
# pacman is a function so command -v finds it; PACMAN_OUT empty means it fails.
PACMAN_OUT=""
# shellcheck disable=SC2329  # called by the sourced functions
pacman() { [ -n "$PACMAN_OUT" ] || return 1; printf '%s %s\n' "$2" "$PACMAN_OUT"; }
names() { sed 's|.*/jupiter-\([^/]*\)/linux-neptune-72-|\1 |; s|\.src\.tar\.gz||'; }

# --- kernel and package versions ---------------------------------------------
lines() { tr '\n' ' ' | sed 's/ $//'; }
expect "version from nofrl kernel release" "7.2.15.valve1nofrl-1 7.2.15.valve1.nofrl-1" "$(kernel_pkgver | lines)"
KREL=7.2.7-valve2-2-neptune-72-gabcdef012345
expect "version from plain kernel release" 7.2.7.valve2-2 "$(kernel_pkgver)"
KREL=7.3.9-valve1-1-neptune-73-gfffd8382c37b
expect "single middle field gives exactly one version" 7.3.9.valve1-1 "$(kernel_pkgver)"
KREL=7.2.15-valve-stable3.9-3-1-neptune-72-g113d0e79f3b2
expect "dot-joined stable naming gives both forms" "7.2.15.valvestable3.93-1 7.2.15.valve.stable3.9.3-1" "$(kernel_pkgver | lines)"
KREL=weird
expect "unparsable release gives no version" "" "$(kernel_pkgver)"
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed
PACMAN_OUT=7.2.15.valve1nofrl-1
expect "pacman agreeing with the kernel adds nothing" 2 "$(wanted_pkgvers | wc -l | tr -d ' ')"
PACMAN_OUT=7.2.15.valve1-2
expect "differing pacman version comes last" "7.2.15.valve1nofrl-1 7.2.15.valve1.nofrl-1 7.2.15.valve1-2" "$(wanted_pkgvers | lines)"
PACMAN_OUT=""
expect "no pacman: only the kernel versions" "7.2.15.valve1nofrl-1 7.2.15.valve1.nofrl-1" "$(wanted_pkgvers | lines)"
KREL=weird
PACMAN_OUT=7.2.15.valve1-2
expect "unparsable release: the pacman version alone" 7.2.15.valve1-2 "$(wanted_pkgvers)"
PACMAN_OUT=""
expect "unparsable release and no pacman: nothing" "" "$(wanted_pkgvers)"
KREL=7.2.15-valve-stable3.9-3-1-neptune-72-g113d0e79f3b2
PACMAN_OUT=7.2.15.valve.stable3.9.3-1
expect "pacman equal to the second derived form is not repeated" "7.2.15.valvestable3.93-1 7.2.15.valve.stable3.9.3-1" "$(wanted_pkgvers | lines)"
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed

# --- candidate order ---------------------------------------------------------
PACMAN_OUT=7.2.15.valve1nofrl-1
got=$(mirror_candidates)
expect "exact package from jupiter-3.9 is first" "$B/jupiter-3.9/$P-7.2.15.valve1nofrl-1.src.tar.gz" "$(printf '%s\n' "$got" | head -1)"
expect "devel and .sig entries are dropped" 0 "$(printf '%s\n' "$got" | grep -c -e '-devel-' -e '\.sig' || true)"
expect "duplicates are listed once" 5 "$(printf '%s\n' "$got" | wc -l | tr -d ' ')"
expect "a name in two repos comes from the first" 1 "$(printf '%s\n' "$got" | grep -c "jupiter-3.10/$P-7.2.15.valve1-2")"
expect "the other repos' newest follow the exact package" "3.9 7.2.15.valve1nofrl-1 3.10 7.2.15.valve1-2" \
	"$(printf '%s\n' "$got" | names | sed -n '1p;3p' | paste -sd' ' -)"

# the booted kernel and the installed package differ: both exact names lead
PACMAN_OUT=7.2.15.valve1-2
got=$(mirror_candidates)
expect "kernel-derived exact name first, pacman second" \
	"3.9 7.2.15.valve1nofrl-1,3.10 7.2.15.valve1-2" \
	"$(printf '%s\n' "$got" | names | head -2 | paste -sd, -)"

# dot-joined stable naming: the stable3.9.3 tarball leads without pacman
KREL=7.2.15-valve-stable3.9-3-1-neptune-72-g113d0e79f3b2
PACMAN_OUT=""
# shellcheck disable=SC2329
curl() { case "${*: -1}" in
	*/jupiter-3.9/) listing "$P-7.2.15.valve1nofrl2-1.src.tar.gz" "$P-7.2.15.valve1-1.src.tar.gz" \
		"$P-7.2.15.valve.stable3.9.3-1.src.tar.gz" "$P-7.2.15.valve.stable3.9.3-1.src.tar.gz.sig" \
		"$P-devel-7.2.15.valve.stable3.9.3-1.src.tar.gz" ;;
	*) return 22 ;; esac; }
got=$(mirror_candidates)
expect "stable3.9.3 tarball is first without pacman" "$B/jupiter-3.9/$P-7.2.15.valve.stable3.9.3-1.src.tar.gz" "$(printf '%s\n' "$got" | head -1)"
expect "stable3.9.3 listing keeps the other names, no .sig or devel" 3 "$(printf '%s\n' "$got" | wc -l | tr -d ' ')"
# shellcheck disable=SC2329
curl() { mirror_curl "$@"; }
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed

# the exact package living only in a later repo still wins
KREL=7.2.9-valve1-1-neptune-72-gdead
PACMAN_OUT=""
expect "exact package from the last repo is first" "$B/jupiter-main/$P-7.2.9.valve1-1.src.tar.gz" "$(mirror_candidates | head -1)"

# nothing matches: round-robin, newest distinct name of each repo per round
KREL=weird
# shellcheck disable=SC2329
curl() { case "${*: -1}" in
	*/jupiter-3.9/) listing "$P-7.2.9.valve1-1.src.tar.gz" "$P-7.2.8.valve1-1.src.tar.gz" ;;
	*/jupiter-3.10/) listing "$P-7.2.9.valve1-1.src.tar.gz" "$P-7.2.6.valve1-1.src.tar.gz" ;;
	*/jupiter-main/) listing "$P-7.2.9.valve1-1.src.tar.gz" "$P-7.2.5.valve1-1.src.tar.gz" "$P-7.2.4.valve1-1.src.tar.gz" ;;
	*) return 22 ;; esac; }
expect "no match: round-robin across repos" \
	"3.9 7.2.9.valve1-1,3.10 7.2.6.valve1-1,main 7.2.5.valve1-1,3.9 7.2.8.valve1-1,main 7.2.4.valve1-1" \
	"$(mirror_candidates | names | paste -sd, -)"

# a .sig is not an archive: the first repo lists only the signature
# shellcheck disable=SC2329
curl() { case "${*: -1}" in
	*/jupiter-3.9/) listing "$P-7.2.15.valve1nofrl-1.src.tar.gz.sig" ;;
	*/jupiter-3.10/) listing "$P-7.2.15.valve1nofrl-1.src.tar.gz" ;;
	*) return 22 ;; esac; }
expect ".sig-only listing does not shadow a later real archive" "$B/jupiter-3.10/$P-7.2.15.valve1nofrl-1.src.tar.gz" "$(mirror_candidates 2>/dev/null)"
# a repo that fails is skipped
# shellcheck disable=SC2329
curl() { case "${*: -1}" in */jupiter-main/) listing "$P-7.2.15.valve1-2.src.tar.gz" ;; *) return 22 ;; esac; }
expect "failing repos are skipped" "$B/jupiter-main/$P-7.2.15.valve1-2.src.tar.gz" "$(mirror_candidates 2>/dev/null)"

# --- download loop -----------------------------------------------------------
curl() { mirror_curl "$@"; }
KREL=7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed
PACMAN_OUT=""
KHASH=904927b2f2ed
# shellcheck disable=SC2329
stat() { echo 4; }
# shellcheck disable=SC2329
free_kib() { echo "$FREE_KIB"; }
GOOD=""
# try_tarball stand-in: records the call, fakes an extracted repo, accepts $GOOD.
# shellcheck disable=SC2329
try_tarball() {
	TRIED+="$1"$'\n'
	mkdir -p "$CACHE_DIR/extract/$(basename "$1" .src.tar.gz)"
	case "$1" in *"$GOOD"*) [ -z "$GOOD" ] || return 0 ;; esac
	WHY="$(basename "$1") does not contain commit $KHASH"
	return 1
}
fresh() {
	CACHE_DIR=$(mktemp -d "$T/cache.XXXXXX")
	TRIED=$'\n'; MAX_DOWNLOADS=3; FAIL404=""; FAIL23=""; FREE_KIB=100000000
	CONTENT_LENGTH=""; GOOD=""; WHY=""; BARE=""
	: > "$T/downloads"
}
dl() { # sets OUT (stderr) and RC
	RC=0
	OUT=$(download_and_try 2>&1 > /dev/null) || RC=$?
}
nfiles() { find "$1" -maxdepth 1 -mindepth 1 -name "${2:-*}" | wc -l | tr -d ' '; }
downloaded() { paste -sd, - < "$T/downloads"; }
EXACT=$P-7.2.15.valve1nofrl-1.src.tar.gz

fresh; GOOD=nofrl
dl
expect "exact package downloaded first and accepted" "$EXACT" "$(downloaded)"
expect "accepted tarball is kept" 1 "$([ -s "$CACHE_DIR/$EXACT" ] && echo 1 || echo 0)"
expect "no .part left behind" 0 "$(nfiles "$CACHE_DIR" "*.part")"

fresh; GOOD=7.2.10.valve1-3
dl
expect "a miss moves on to the next candidates, up to the cap" "$EXACT 3" \
	"$(downloaded | cut -d, -f1) $(downloaded | tr ',' '\n' | wc -l | tr -d ' ')"
expect "download cap stops the search" 1 "$RC"
expect_in "cap message names the setting" HDMI21_MAX_DOWNLOADS "$OUT"
expect "missed tarballs are deleted" 0 "$(nfiles "$CACHE_DIR" "*.src.tar.gz")"
expect "their extracted repos are deleted" 0 "$(nfiles "$CACHE_DIR/extract")"

fresh; GOOD=7.2.10.valve1-3; MAX_DOWNLOADS=4
dl
expect "a later candidate can be accepted" 0 "$RC"
expect "the accepted one is kept, its extract too" "$P-7.2.10.valve1-3.src.tar.gz" "$(find "$CACHE_DIR" -maxdepth 1 -name '*.src.tar.gz' -exec basename {} \;)"

# pre-existing cache files are never deleted, and one that was tried is not downloaded again
fresh; GOOD=never
printf x > "$CACHE_DIR/$P-7.2.15.valve1-2.src.tar.gz"
TRIED+="$CACHE_DIR/$P-7.2.15.valve1-2.src.tar.gz"$'\n'
dl
expect_in "a tried cached tarball is skipped" "valve1-2.src.tar.gz is cached and was already tried" "$OUT"
case "$(downloaded)" in *valve1-2*) bad "a tried cached tarball was downloaded again" ;; *) ok "a tried cached tarball is not downloaded again" ;; esac
expect "pre-existing cache file survives the misses" 1 "$([ -s "$CACHE_DIR/$P-7.2.15.valve1-2.src.tar.gz" ] && echo 1 || echo 0)"

# a cached file that was never tried is tried instead of downloaded
fresh; GOOD=valve1-2
printf x > "$CACHE_DIR/$P-7.2.15.valve1-2.src.tar.gz"
dl
expect "an untried cached candidate is accepted" 0 "$RC"
case "$(downloaded)" in *valve1-2*) bad "an untried cached candidate was downloaded" ;; *) ok "an untried cached candidate is not downloaded" ;; esac

# remote 404 is a miss that still counts toward the cap; the .part is removed
fresh; GOOD=valve1-2; FAIL404=$EXACT
dl
expect "404 is skipped and the search continues" 0 "$RC"
expect "404 counts as an attempt" "$EXACT" "$(downloaded | cut -d, -f1)"
case "$(downloaded)" in *"$P-7.2.15.valve1-2.src.tar.gz") ok "the search reached the next candidate" ;; *) bad "the search did not continue after the 404" ;; esac
expect "404 leaves no .part" 0 "$(nfiles "$CACHE_DIR" "*.part")"
expect_in "404 is logged" "remote error" "$OUT"

# a local write failure or other curl error is fatal
fresh; GOOD=valve1-2; FAIL23=$EXACT
dl
expect "curl exit 23 dies" 1 "$RC"
expect_in "the failure is reported" "download failed (curl exit 23)" "$OUT"
expect "fatal failure leaves no .part" 0 "$(nfiles "$CACHE_DIR" "*.part")"

# free space check
fresh; GOOD=nofrl; FREE_KIB=1000
dl
expect "low disk dies before downloading" 1 "$RC"
expect "nothing was downloaded" "" "$(downloaded)"
expect_in "low disk message" "not enough space" "$OUT"
fresh; GOOD=nofrl; CONTENT_LENGTH=3500000000; FREE_KIB=$((3500000000 / 1024 + 100))
dl
expect "Content-Length drives the space estimate" 1 "$RC"
fresh; GOOD=nofrl; CONTENT_LENGTH=3500000000; FREE_KIB=$((3500000000 / 512 + 1024 * 1024 + 1))
dl
expect "enough space for the tarball and its extract passes" 0 "$RC"

# --- HDMI21_MAX_DOWNLOADS validation (top of build.sh) ------------------------
for v in abc -1 1.5; do
	RC=0; OUT=$(HDMI21_MAX_DOWNLOADS=$v bash "$BUILD" --help 2>&1) || RC=$?
	expect "HDMI21_MAX_DOWNLOADS=$v is rejected" 1 "$RC"
	expect_in "  with a clear message" "non-negative integer" "$OUT"
done
RC=0; HDMI21_MAX_DOWNLOADS=0 bash "$BUILD" --help >/dev/null 2>&1 || RC=$?
expect "HDMI21_MAX_DOWNLOADS=0 is accepted" 0 "$RC"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
