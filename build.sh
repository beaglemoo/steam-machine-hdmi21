#!/usr/bin/env bash
# Build a patched amdgpu.ko.zst for the running SteamOS kernel so that HDMI 2.1
# FRL sinks get FreeSync/VRR. Unattended and idempotent: safe to re-run, safe to
# run from a systemd unit at boot.
#
#   ./build.sh [--src-tarball PATH] [--jobs N] [--cache-dir DIR]
#              [--work-dir DIR] [--out-dir DIR] [--check-kernel]
#
# Produces out/amdgpu-<uname -r>.ko.zst and out/amdgpu-<uname -r>.ko.zst.vermagic
#
#   --check-kernel  only check that the running kernel has the FRL code path
#                   (7.2 or later), print the result and exit
#
# Exit codes: 0 built, 1 failed, 10 the stock amdgpu of this kernel already does
# HDMI 2.1 natively, so nothing was downloaded or built (HDMI21_NATIVE=0 forces a
# build anyway).
set -euo pipefail

# The cached bare repo is extracted by whoever ran an earlier build (root from
# the selfheal rebuild, deck from setup.sh), so git would refuse it as a
# dubious ownership. Trust every directory for this process only.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PATCH_DIR="$REPO_DIR/patches"

CACHE_DIR=${CACHE_DIR:-/home/deck/.cache/steam-machine-hdmi21}
WORK_DIR=${WORK_DIR:-$REPO_DIR/work}
OUT_DIR=${OUT_DIR:-$REPO_DIR/out}
SRC_TARBALL=${SRC_TARBALL:-}
CHECK_KERNEL=0
JOBS=${JOBS:-$(nproc)}

MIRROR_BASE=https://steamdeck-packages.steamos.cloud/archlinux-mirror/sources
# Each SteamOS branch publishes its own source tarballs and a stable kernel is
# only ever published in the branch it shipped from: 3.9.7 runs
# 7.2.15.valve1nofrl-1, which exists only in jupiter-3.9, while jupiter-3.10 and
# jupiter-main carry the newer 7.2.15.valve1-2. The stable branches come first so
# that a fallback search reaches them before main. The order does not affect an
# exact-version match, which is looked up in every repo.
MIRROR_REPOS="jupiter-3.9 jupiter-3.10 jupiter-main"
# Upper bound on tarballs (about 3.5 GB each) downloaded in one run while
# searching for the one that contains the running kernel's commit.
MAX_DOWNLOADS=${HDMI21_MAX_DOWNLOADS:-3}

# Log to stderr: several helpers return values on stdout via $(...).
log() { printf '[build %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { printf '[build %s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

case "$MAX_DOWNLOADS" in
	''|*[!0-9]*) die "HDMI21_MAX_DOWNLOADS must be a non-negative integer, got '$MAX_DOWNLOADS'" ;;
esac

usage() { sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
	case "$1" in
		--src-tarball) SRC_TARBALL=${2:?--src-tarball needs a path}; shift 2 ;;
		--jobs) JOBS=${2:?--jobs needs a number}; shift 2 ;;
		--cache-dir) CACHE_DIR=${2:?--cache-dir needs a path}; shift 2 ;;
		--work-dir) WORK_DIR=${2:?--work-dir needs a path}; shift 2 ;;
		--out-dir) OUT_DIR=${2:?--out-dir needs a path}; shift 2 ;;
		--check-kernel) CHECK_KERNEL=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) die "unknown argument: $1 (see --help)" ;;
	esac
done

as_root() {
	if [ "$(id -u)" = 0 ]; then "$@"
	elif sudo -n true 2>/dev/null; then sudo -n "$@"
	else die "need root for: $*  (run build.sh as root, or pre-install ${KPKG}-headers and base-devel)"
	fi
}

# --- running kernel ------------------------------------------------------
KREL=$(uname -r)
case "$KREL" in
	*-g*) KHASH=${KREL##*-g} ;;
	*) die "kernel release '$KREL' has no -g<hash> suffix, cannot match a Valve tag" ;;
esac
NEPTUNE=$(printf '%s\n' "$KREL" | grep -o 'neptune-[0-9]\+' | head -1 || true)
[ -n "$NEPTUNE" ] || die "kernel release '$KREL' is not a linux-neptune kernel"
KPKG="linux-$NEPTUNE"
BUILD_TREE="${HDMI21_TEST_MODROOT:-/lib/modules}/$KREL/build"

# A native kernel needs none of this: the patches do not apply to it, so stop
# before anything is downloaded, installed or created. The decision comes from
# the stock module (lib/native.sh), not from the kernel version.
if [ -r "$REPO_DIR/lib/native.sh" ]; then
	# shellcheck disable=SC1091
	. "$REPO_DIR/lib/native.sh"
	native_rc=0
	hdmi21_native_detect full "$OUT_DIR" || native_rc=$?
	if [ "$native_rc" = 0 ]; then
		if [ "$CHECK_KERNEL" = 1 ]; then
			printf 'kernel native: %s (%s)\n' "$KREL" "$HDMI21_NATIVE_REASON"
		else
			log "native HDMI 2.1: kernel $KREL $HDMI21_NATIVE_REASON; this package is not needed, nothing to build"
		fi
		exit 10
	fi
fi

# The patches target the amdgpu DC FRL code path, which first appeared in 7.2.
# An older kernel has nothing to patch and a newer one may already carry the
# fix, so the former is refused and the latter has to be waved through.
check_kernel() {
	local kver major minor
	kver=${KREL%%-*}
	major=${kver%%.*}
	minor=${kver#*.}; minor=${minor%%.*}
	case "$major$minor" in
		''|*[!0-9]*) die "cannot parse a major.minor version from kernel '$KREL'" ;;
	esac
	[ -n "$major" ] && [ -n "$minor" ] || die "cannot parse a major.minor version from kernel '$KREL'"
	if [ "$major" -lt 7 ] || { [ "$major" -eq 7 ] && [ "$minor" -lt 2 ]; }; then
		die "kernel $KREL predates 7.2; the amdgpu DC FRL code path does not exist (need linux-neptune-72 or later)"
	fi
	if [ "$major" -gt 7 ]; then
		[ "${HDMI21_ALLOW_UNTESTED_KERNEL:-0}" = 1 ] \
			|| die "kernel $KREL is newer than anything these patches were written for; set HDMI21_ALLOW_UNTESTED_KERNEL=1 to try anyway"
		log "WARNING kernel $KREL is untested with these patches"
	fi
}
check_kernel
if [ "$CHECK_KERNEL" = 1 ]; then
	printf 'kernel OK: %s (%s)\n' "$KREL" "$KPKG"
	exit 0
fi

log "kernel        $KREL"
log "kernel commit $KHASH"
log "kernel package $KPKG"
log "jobs          $JOBS"

# --- directories, lock, exit handling ------------------------------------
mkdir -p "$CACHE_DIR" "$WORK_DIR" "$OUT_DIR"

# The selfheal rebuild runs this as root while setup.sh runs it as deck, so one
# build must not trample another, and root-run output goes back to the checkout
# owner instead of leaving root-owned files the next deck run cannot replace.
exec 9<"$CACHE_DIR"
flock -w 3600 9 || die "another build holds $CACHE_DIR (journalctl -u hdmi-frl-rebuild)"

OWNER=""
if [ "$(id -u)" = 0 ]; then
	OWNER=$(stat -c %u:%g "$REPO_DIR")
	[ "$OWNER" != 0:0 ] || OWNER=""
fi

# One exit handler: a failure between steamos-readonly disable and enable must
# not leave the root filesystem writable, and the build output is handed back to
# the checkout owner. It never calls exit, so the original status is kept.
READONLY_ARMED=0
on_exit() {
	set +e
	local d
	if [ "$READONLY_ARMED" = 1 ]; then
		READONLY_ARMED=0
		if [ "$(id -u)" = 0 ]; then steamos-readonly enable
		else sudo -n steamos-readonly enable; fi
	fi
	if [ -n "$OWNER" ]; then
		for d in "$WORK_DIR" "$OUT_DIR" "$CACHE_DIR"; do
			case "$d" in
				/home/*)
					# Only what is not already theirs: the cache is several GB.
					[ -d "$d" ] && find "$d" \( ! -uid "${OWNER%:*}" -o ! -gid "${OWNER#*:}" \) \
						-exec chown -h "$OWNER" {} + ;;
			esac
		done
	fi
	return 0
}
trap on_exit EXIT

# --- kernel headers and toolchain ----------------------------------------
# An atomic update leaves the keyring directory in place but the trust database
# stale, and every package then fails to verify with "signature from GitLab CI
# Package Builder ... is unknown trust", so re-populate unconditionally.
# The database lock is held by whichever other self-heal is also running pacman
# on the first boot after an update, so wait for it rather than fail.
pacman_sync() {
	local attempt out
	for attempt in $(seq 1 10); do
		if out=$(as_root pacman -Sy --needed --noconfirm "$@" 2>&1); then
			printf '%s\n' "$out" >&2
			return 0
		fi
		printf '%s\n' "$out" >&2
		case "$out" in
			*"unable to lock database"*) ;;
			*) return 1 ;;
		esac
		if [ "$attempt" = 10 ]; then return 1; fi
		log "pacman database is locked, retry $attempt/10 in 30s"
		sleep 30
	done
	return 1
}

# The headers and the compiler both live on the rootfs, which a SteamOS update
# replaces, so this runs again from the selfheal rebuild on the first boot after
# every update. The stock image ships neither gcc nor make.
ensure_build_deps() {
	local pkgs=()
	[ -d "$BUILD_TREE" ] || pkgs+=("$KPKG-headers")
	if ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
		pkgs+=(base-devel)
	fi
	if [ ${#pkgs[@]} -eq 0 ]; then
		log "toolchain     present ($BUILD_TREE, gcc, make)"
		return 0
	fi
	log "toolchain     missing, installing ${pkgs[*]}"
	df -h / /var 2>&1 | while IFS= read -r line; do log "              $line"; done
	as_root steamos-readonly disable
	READONLY_ARMED=1
	if [ ! -d /etc/pacman.d/gnupg ]; then
		log "initialising pacman keyring"
		as_root pacman-key --init
	fi
	log "refreshing pacman trust database"
	as_root pacman-key --populate archlinux holo
	pacman_sync "${pkgs[@]}" || die "pacman could not install ${pkgs[*]}"
	as_root steamos-readonly enable
	READONLY_ARMED=0
	[ -d "$BUILD_TREE" ] || die "$KPKG-headers installed but $BUILD_TREE still missing"
	command -v gcc >/dev/null 2>&1 || die "base-devel installed but gcc is still missing"
	command -v make >/dev/null 2>&1 || die "base-devel installed but make is still missing"
}
ensure_build_deps

if command -v pacman >/dev/null 2>&1; then
	kver=$(pacman -Q "$KPKG" 2>/dev/null | awk '{print $2}')
	hver=$(pacman -Q "$KPKG-headers" 2>/dev/null | awk '{print $2}')
	if [ -n "$kver" ] && [ -n "$hver" ] && [ "$kver" != "$hver" ]; then
		log "WARNING $KPKG is $kver but $KPKG-headers is $hver"
	fi
fi

# --- source tarball ------------------------------------------------------
# tar -tzf piped into an early-quitting sed makes tar die on SIGPIPE; contain
# that inside a subshell with pipefail off.
list_head() { ( set +o pipefail; tar -tzf "$1" | sed -n '1,400p;400q' ); }

# BEGIN mirror-select (tests/build-mirror.sh extracts this block)
# Package versions implied by the running kernel release, best first. Valve
# builds pkgver from the tag with every - turned into a ., but the middle fields
# of uname -r do not follow one rule, so both joins are printed (the second only
# when it differs; a name that is not on the mirror is harmless):
#   7.2.15-valve1-nofrl-1-neptune-72-g...      is 7.2.15.valve1nofrl-1 (joined)
#   7.2.15-valve-stable3.9-3-1-neptune-72-g... is 7.2.15.valve.stable3.9.3-1 (dotted)
# Prints nothing when the release does not fit.
kernel_pkgver() {
	local rel f n i joined="" dot=""
	rel=${KREL%%-neptune-*}
	IFS=- read -ra f <<< "$rel"
	n=${#f[@]}
	if [ "$n" -ge 3 ] && [ -z "${f[n-1]//[0-9]/}" ]; then
		for ((i = 1; i < n - 1; i++)); do joined+=${f[i]}; dot+=".${f[i]}"; done
		printf '%s\n' "${f[0]}.$joined-${f[n-1]}"
		[ "$dot" = ".$joined" ] || printf '%s\n' "${f[0]}$dot-${f[n-1]}"
	fi
}

# Package versions that could match the running kernel, best first: the ones
# derived from the kernel release, then the installed package when it is not
# among them (pacman -Q names the installed package, which is not necessarily
# the booted kernel, for instance before the first reboot after an update).
wanted_pkgvers() {
	local k p="" v
	local -a derived=()
	mapfile -t derived < <(kernel_pkgver)
	if command -v pacman >/dev/null 2>&1; then
		p=$(pacman -Q "$KPKG" 2>/dev/null | awk '{print $2}') || true
	fi
	for v in ${derived[@]+"${derived[@]}"}; do
		[ -n "$v" ] && printf '%s\n' "$v"
	done
	if [ -n "$p" ]; then
		for k in ${derived[@]+"${derived[@]}"}; do
			[ "$p" != "$k" ] || return 0
		done
		printf '%s\n' "$p"
	fi
	return 0
}

# Tarball names linked from one mirror listing: whole links that end exactly in
# .src.tar.gz, so a .sig next to an archive never yields the archive's name.
listing_names() {
	grep -o 'href="[^"]*"' | sed 's/^href="//; s/"$//; s|.*/||' \
		| grep -E "^$KPKG-[0-9].*\.src\.tar\.gz\$" \
		| grep -v -- "-devel-" | sort -u | sort -V -r || true
}

# Candidate tarball URLs, one per line, best first: the exact packages for the
# running kernel (wanted_pkgvers order, from whichever repo has each), then
# every other non-devel tarball taken round-robin across the repos in
# MIRROR_REPOS order (newest distinct one of each repo, then the second newest
# of each, and so on). Version order across repos is not used: sort -V cannot
# rank 7.2.15.valve1-2 against 7.2.15.valve1nofrl-1. A name that appears in
# several repos is listed once, under the first repo that has it.
mirror_candidates() {
	local repo url raw ver name i progress seen=$'\n'
	local -a urls=() lists=() want=()
	for repo in $MIRROR_REPOS; do
		url="$MIRROR_BASE/$repo/"
		raw=$(curl -fsSL --max-time 60 "$url") || { log "mirror listing $url unavailable, skipping"; continue; }
		urls+=("$url")
		lists+=("$(printf '%s\n' "$raw" | listing_names)"$'\n')
	done
	while IFS= read -r ver; do
		[ -n "$ver" ] && want+=("$KPKG-$ver.src.tar.gz")
	done < <(wanted_pkgvers)
	for name in ${want[@]+"${want[@]}"}; do
		for i in "${!urls[@]}"; do
			case "${lists[i]}" in *$'\n'"$name"$'\n'*|"$name"$'\n'*) ;; *) continue ;; esac
			case "$seen" in *$'\n'"$name"$'\n'*) break ;; esac
			seen+="$name"$'\n'
			printf '%s%s\n' "${urls[i]}" "$name"
			break
		done
	done
	progress=1
	while [ "$progress" = 1 ]; do
		progress=0
		for i in "${!urls[@]}"; do
			while [ -n "${lists[i]}" ]; do
				name=${lists[i]%%$'\n'*}
				lists[i]=${lists[i]#*$'\n'}
				[ -n "$name" ] || continue
				case "$seen" in *$'\n'"$name"$'\n'*) continue ;; esac
				seen+="$name"$'\n'
				printf '%s%s\n' "${urls[i]}" "$name"
				progress=1
				break
			done
		done
	done
}

# Tarballs already handed to try_tarball in this run (one path per line).
TRIED=$'\n'
was_tried() { case "$TRIED" in *$'\n'"$1"$'\n'*) return 0 ;; esac; return 1; }

# Free space in KiB on the filesystem holding $1.
free_kib() { df -Pk "$1" | awk 'NR==2 {print $4}'; }

# Download candidates until one holds the running kernel's commit. A tarball
# that was downloaded by this run and turns out not to hold it is deleted along
# with its extracted repo; files that were already in the cache are never
# touched. A download that fails on the remote side (404 and the like) is a
# miss and counts toward MAX_DOWNLOADS like any other attempt; a local write
# failure or a network error is fatal.
download_and_try() {
	local url name dest tries=0 rc len need have cands
	mapfile -t cands < <(mirror_candidates)
	[ "${#cands[@]}" -gt 0 ] || die "no $KPKG source tarball found on the mirror"
	for url in "${cands[@]}"; do
		name=${url##*/}
		dest="$CACHE_DIR/$name"
		if [ -s "$dest" ]; then
			if was_tried "$dest"; then log "tarball       $name is cached and was already tried"; continue; fi
			try_tarball "$dest" && return 0
			continue
		fi
		if [ "$tries" -ge "$MAX_DOWNLOADS" ]; then
			die "tried $tries source tarballs, none holds commit $KHASH (${WHY:-no usable tarball}); pass --src-tarball or raise HDMI21_MAX_DOWNLOADS"
		fi
		len=$(curl -fsIL --max-time 30 "$url" 2>/dev/null \
			| tr -d '\r' | awk 'tolower($1) == "content-length:" {v = $2} END {print v}') || true
		# The tarball plus its extracted repository, plus some headroom.
		case "$len" in
			''|*[!0-9]*) need=$((8 * 1024 * 1024)) ;;
			*) need=$((len / 512 + 1024 * 1024)) ;;
		esac
		have=$(free_kib "$CACHE_DIR")
		case "$have" in ''|*[!0-9]*) die "cannot read the free space of $CACHE_DIR" ;; esac
		if [ "$have" -lt "$need" ]; then
			die "not enough space in $CACHE_DIR for $name: $((have / 1024)) MiB free, about $((need / 1024)) MiB needed (free space or use --cache-dir)"
		fi
		tries=$((tries + 1))
		log "downloading   $url"
		rc=0
		curl -fL --retry 3 --continue-at - -o "$dest.part" "$url" || rc=$?
		case "$rc" in
			0) ;;
			22)
				rm -f "$dest.part"
				WHY="$name could not be downloaded (remote error)"
				log "              $WHY, trying the next source"
				continue ;;
			*) rm -f "$dest.part"; die "download failed (curl exit $rc): $url" ;;
		esac
		mv -f "$dest.part" "$dest"
		log "downloaded    $dest ($(stat -c %s "$dest") bytes)"
		try_tarball "$dest" && return 0
		log "              removing $name and its extracted repository"
		rm -f "$dest"
		rm -rf "$CACHE_DIR/extract/${name%.src.tar.gz}"
	done
	die "${WHY:-no $KPKG source tarball contains commit $KHASH}"
}
# END mirror-select

# Extract only the bare git repository out of a source tarball. Returns its path.
extract_repo() {
	local tarball=$1 stem dest member listing
	stem=$(basename "$tarball" .src.tar.gz)
	dest="$CACHE_DIR/extract/$stem"
	if [ -f "$dest/.bare-repo" ]; then
		local cached; cached=$(cat "$dest/.bare-repo")
		[ -d "$cached" ] && { printf '%s\n' "$cached"; return 0; }
	fi
	listing=$(list_head "$tarball") || die "cannot read $tarball"
	member=$(printf '%s\n' "$listing" | grep -m1 -E '^[^/]+/[^/]+/HEAD$' || true)
	[ -n "$member" ] || die "no bare git repository found in $tarball"
	member=${member%/HEAD}
	log "extracting    $member from $(basename "$tarball") (this takes a few minutes)"
	rm -rf "$dest"
	mkdir -p "$dest"
	tar -xzf "$tarball" -C "$dest" "$member"
	[ -d "$dest/$member" ] || die "extraction of $member failed"
	printf '%s\n' "$dest/$member" > "$dest/.bare-repo"
	log "extracted     $dest/$member"
	printf '%s\n' "$dest/$member"
}

# Resolve the tag in a bare repo whose commit matches the running kernel.
# Sets TAG_FOUND. Returns 1 if the repo does not contain the kernel commit (the
# caller tries the next source) and 2 if it does but no tag leads to it. Git
# errors are fatal and visible: an unreadable repo is not "no tag".
TAG_FOUND=""
resolve_tag() {
	local bare=$1 tag tags
	git -C "$bare" rev-parse --git-dir >/dev/null || die "cannot read bare repo $bare"
	git -C "$bare" rev-parse -q --verify "$KHASH^{commit}" >/dev/null || return 1
	tags=$(git -C "$bare" tag --points-at "$KHASH") \
		|| die "git tag --points-at $KHASH failed in $bare"
	tag=${tags%%$'\n'*}
	if [ -z "$tag" ]; then
		# Fall back to the pacman-version-to-tag rule: 7.2.0.valve1 -> 7.2.0-valve1
		local pkgver guess
		pkgver=$(pacman -Q "$KPKG" 2>/dev/null | awk '{print $2}' | sed 's/-[0-9]*$//') || true
		guess=$(printf '%s\n' "$pkgver" | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+)\.(.*)$/\1-\2/; s/(-.*)\./\1-/g')
		if [ -n "$guess" ] && git -C "$bare" rev-parse -q --verify "$guess^{commit}" >/dev/null 2>&1; then
			tag=$guess
		fi
	fi
	[ -n "$tag" ] || return 2
	local got
	got=$(git -C "$bare" rev-parse --short="${#KHASH}" "$tag^{commit}")
	[ "$got" = "$KHASH" ] || return 2
	TAG_FOUND=$tag
}

BARE=""; TAG=""; WHY=""
try_tarball() {
	local tarball=$1 bare rc=0
	TRIED+="$tarball"$'\n'
	[ -s "$tarball" ] || return 1
	bare=$(extract_repo "$tarball") || return 1
	resolve_tag "$bare" || rc=$?
	case "$rc" in
		0) BARE=$bare; TAG=$TAG_FOUND; return 0 ;;
		1) WHY="$(basename "$tarball") does not contain commit $KHASH" ;;
		*) WHY="$(basename "$tarball") contains $KHASH but no tag points at it" ;;
	esac
	log "              $WHY, trying the next source"
	return 1
}

if [ -n "$SRC_TARBALL" ]; then
	[ -s "$SRC_TARBALL" ] || die "--src-tarball $SRC_TARBALL does not exist"
	try_tarball "$SRC_TARBALL" || die "${WHY:-$SRC_TARBALL is unusable for $KHASH}"
else
	# The exact packages for the running kernel first, then whatever else is cached.
	while IFS= read -r ver; do
		[ -n "$ver" ] || continue
		try_tarball "$CACHE_DIR/$KPKG-$ver.src.tar.gz" && break
	done < <(wanted_pkgvers)
	if [ -z "$BARE" ]; then
		cached_list=()
		for cached in "$CACHE_DIR"/"$KPKG"-[0-9]*.src.tar.gz; do
			[ -e "$cached" ] || continue
			case "${cached##*/}" in *-devel-*) continue ;; esac
			was_tried "$cached" || cached_list+=("$cached")
		done
		if [ "${#cached_list[@]}" -gt 0 ]; then
			mapfile -t cached_list < <(printf '%s\n' "${cached_list[@]}" | sort -V -r)
			for cached in "${cached_list[@]}"; do
				try_tarball "$cached" && break
			done
		fi
	fi
	[ -n "$BARE" ] || download_and_try
fi

log "source repo   $BARE"
log "tag           $TAG ($KHASH)"

# --- patched checkout ----------------------------------------------------
SRC="$WORK_DIR/src"
TAG_COMMIT=$(git -C "$BARE" rev-parse "$TAG^{commit}")

shopt -s nullglob
PATCHES=( "$PATCH_DIR"/*.patch )
shopt -u nullglob
[ ${#PATCHES[@]} -gt 0 ] || die "no patches in $PATCH_DIR"

DM_C="$SRC/drivers/gpu/drm/amd/display/amdgpu_dm/amdgpu_dm.c"
LINK_DETECTION_C="$SRC/drivers/gpu/drm/amd/display/dc/link/link_detection.c"

# Does the checkout show the effect of this patch? Used both to verify a fresh
# apply and to decide whether an existing checkout is up to date. Every patch
# needs a case here, so adding one without a check is a hard error.
patch_applied() {
	case "$(basename "$1")" in
	0001-*)
		grep -q 'dc_is_hdmi_signal(sink->sink_signal)' "$DM_C" 2>/dev/null ;;
	0002-*)
		[ -f "$LINK_DETECTION_C" ] \
			&& ! grep -q 'config.skip_frl_pretraining' "$LINK_DETECTION_C" ;;
	0003-*)
		grep -q hdmi_allm_default "$DM_C" 2>/dev/null ;;
	*)
		die "no sanity check defined for $(basename "$1")" ;;
	esac
}

# Patches whose name starts with 0003- are optional: the first two are what
# gives the sink VRR, 0003 is a convenience on top (ALLM default). If an optional
# patch no longer applies to a newer kernel, the build carries on without it and
# the name is recorded in $SRC/.hdmi21-skipped so a re-run does not retry it
# against the same checkout forever.
is_optional_patch() {
	case "$(basename "$1")" in
		0003-*) return 0 ;;
		*) return 1 ;;
	esac
}

# BEGIN native-source (tests/build-native.sh extracts this block)
# Does the kernel source at $1 already carry the FRL feature mask default and the
# FRL VRR path, the two things patch 0001 adds? Used only when 0001 fails to
# apply, as a last check that the kernel is native after all.
source_is_native() {
	local src=$1 f
	grep -E -q '^[[:space:]]*uint[[:space:]]+amdgpu_dc_feature_mask[[:space:]]*=[^;]*DC_FRL_MASK' \
		"$src/drivers/gpu/drm/amd/amdgpu/amdgpu_drv.c" 2>/dev/null || return 1
	for f in "$src/drivers/gpu/drm/amd/display/amdgpu_dm/amdgpu_dm.c" \
		"$src/drivers/gpu/drm/amd/display/amdgpu_dm/amdgpu_dm_connector.c"; do
		[ -f "$f" ] || continue
		if grep -E -q 'sink_signal[[:space:]]*==[[:space:]]*SIGNAL_TYPE_HDMI_FRL[[:space:]]*\)\)' "$f" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}
# END native-source

skipped_patch() {
	[ -f "$SRC/.hdmi21-skipped" ] && grep -qxF "$(basename "$1")" "$SRC/.hdmi21-skipped"
}

# An existing checkout may predate a patch that was added since it was made.
# Applying only the missing ones on top is fragile (the earlier ones are already
# commits, order and context would have to be tracked), so a checkout that is
# missing any patch is simply not reusable: it gets thrown away and every patch
# is applied to a fresh clone of the tag. An optional patch recorded as skipped
# does not count as missing.
reusable_src() {
	[ -d "$SRC/.git" ] || return 1
	git -C "$SRC" merge-base --is-ancestor "$TAG_COMMIT" HEAD 2>/dev/null || return 1
	local p
	for p in "${PATCHES[@]}"; do
		skipped_patch "$p" && continue
		patch_applied "$p" || {
			log "checkout      $SRC is missing $(basename "$p"), re-creating it"
			return 1
		}
	done
}

if reusable_src; then
	log "checkout      $SRC (existing, all ${#PATCHES[@]} patches applied)"
else
	log "checkout      cloning $TAG into $SRC"
	rm -rf "$SRC"
	git clone --shared --quiet --branch "$TAG" "$BARE" "$SRC"
	got=$(git -C "$SRC" rev-parse --short="${#KHASH}" HEAD)
	[ "$got" = "$KHASH" ] || die "checkout is at $got but the running kernel is $KHASH"
	for p in "${PATCHES[@]}"; do
		log "applying      $(basename "$p")"
		git -C "$SRC" -c user.name='steam-machine-hdmi21' \
			-c user.email='hdmi21@localhost' am "$p" || {
			git -C "$SRC" am --abort || true
			if is_optional_patch "$p"; then
				log "WARNING $(basename "$p") is optional and does not apply to $TAG, building without it"
				printf '%s\n' "$(basename "$p")" >> "$SRC/.hdmi21-skipped"
				continue
			fi
			# 0001 is what makes the sink negotiate VRR over FRL. When it does not
			# apply because the tree already carries that code, this kernel is
			# native after all (the stock module was not readable to say so).
			case "$(basename "$p")" in
			0001-*)
				# HDMI21_NATIVE=0 (or .hdmi21-force-build, which the callers turn
				# into it) says to build whatever the kernel is: a failure here is
				# a build failure, not a reason to stamp the kernel native and
				# stand down, which the caller would only undo by building again.
				if [ "${HDMI21_NATIVE:-}" = 0 ]; then
					hint=""
					if source_is_native "$SRC"; then hint="; the source looks native, so the package is probably not needed (unset HDMI21_NATIVE / remove .hdmi21-force-build to let it stand down)"; fi
					die "$(basename "$p") does not apply to $TAG and detection is forced off (HDMI21_NATIVE=0)$hint"
				fi
				if source_is_native "$SRC"; then
					reason="the kernel source already carries the FRL feature mask default and the FRL VRR path"
					if command -v hdmi21_native_stamp >/dev/null 2>&1; then
						hdmi21_native_stamp "$OUT_DIR" source "$reason" \
							|| log "WARNING could not write the native stamp in $OUT_DIR"
					fi
					log "native HDMI 2.1: kernel $KREL: $reason; $(basename "$p") does not apply and this package is not needed, nothing to build"
					exit 10
				fi
				die "$(basename "$p") does not apply to $TAG and the source does not look native either; please report this kernel ($KREL)" ;;
			esac
			die "$(basename "$p") does not apply to $TAG; this kernel may already carry the fix or need an updated patch"
		}
		patch_applied "$p" \
			|| die "$(basename "$p") applied but the tree does not show its effect"
	done
fi

# --- build ---------------------------------------------------------------
# Out-of-tree only: SteamOS has no glibc headers, so the kernel host tools
# cannot be compiled and an in-tree build is impossible. The installed headers
# package ships those host tools prebuilt.
# CFLAGS_amdgpu_trace_points.o is needed because amdgpu_trace.h sets
# TRACE_INCLUDE_PATH relative to include/trace/define_trace.h, which resolves
# inside the headers tree where the driver sources do not exist.
MDIR="$SRC/drivers/gpu/drm/amd/amdgpu"
log "building      amdgpu against $BUILD_TREE"
start=$(date +%s)
make -C "$BUILD_TREE" M="$MDIR" -j"$JOBS" \
	"CFLAGS_amdgpu_trace_points.o=-I$SRC/include/trace" \
	modules
log "built         in $(( $(date +%s) - start ))s"
[ -f "$MDIR/amdgpu.ko" ] || die "make finished but $MDIR/amdgpu.ko is missing"

KO="$OUT_DIR/amdgpu-$KREL.ko"
ZST="$KO.zst"
install -m644 "$MDIR/amdgpu.ko" "$KO"
strip --strip-debug "$KO"
log "stripped      $(stat -c %s "$KO") bytes"
zstd -19 -T0 -q -f -o "$ZST" "$KO"
rm -f "$KO"
log "compressed    $ZST ($(stat -c %s "$ZST") bytes)"

VERMAGIC=$(modinfo -F vermagic "$ZST")
[ "${VERMAGIC%% *}" = "$KREL" ] \
	|| die "vermagic '$VERMAGIC' does not match the running kernel $KREL"
printf '%s\n' "$VERMAGIC" > "$ZST.vermagic"
# What setup.sh compares to decide whether this module is still current.
cat "${PATCHES[@]}" | sha256sum | cut -d' ' -f1 > "$ZST.patches"
log "vermagic      $VERMAGIC"
log "done          $ZST"
