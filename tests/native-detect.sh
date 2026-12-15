#!/usr/bin/env bash
# Tests lib/native.sh, the detector that decides whether the running kernel's
# stock amdgpu already does HDMI 2.1 natively. No root, SteamOS or real module
# is needed: the stock module is a few fake bytes under a temporary modules
# root, uname and zstd are PATH shims (the zstd one counts its calls), and the
# cmdline and the module parameter directory are the HDMI_FRL_TEST_* paths.
#
#   bash tests/native-detect.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
LIB=$HERE/../lib/native.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/modroot" "$T/out" "$T/mp" "$T/mp-on" "$T/mp-off"

cat > "$T/bin/uname" <<'STUB'
#!/bin/sh
echo "$STUB_UNAME"
STUB
# Stands in for zstd: counts the call, then "decompresses" by copying.
cat > "$T/bin/zstd" <<'STUB'
#!/bin/sh
echo call >> "$STUB_DIR/zstd.calls"
[ -z "${STUB_ZSTD_FAIL:-}" ] || exit 1
for a; do f=$a; done
cat "$f"
STUB
chmod +x "$T/bin/uname" "$T/bin/zstd"
: > "$T/zstd.calls"
: > "$T/cmdline.plain"
echo 'BOOT_IMAGE=/boot/vmlinuz root=/dev/sda quiet amdgpu.dcfeaturemask=0x402' > "$T/cmdline.mask"
echo 1026 > "$T/mp-on/dcfeaturemask"
echo 2 > "$T/mp-off/dcfeaturemask"

fail=0
pass=0
ok() { pass=$((pass + 1)); printf 'ok      %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAILED  %s\n' "$1"; }
expect() { # name, want, got
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}
zstd_calls() { wc -l < "$T/zstd.calls" | tr -d ' '; }

# shellcheck disable=SC1090
. "$LIB"
MARKERS=$HDMI21_NATIVE_MARKERS

N73=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
NOFRL=7.2.15-valve1-nofrl2-1-neptune-72-g6733856ed39d
OLD=7.2.0-valve1-1-neptune-72-gd39b4282853d

# mkmod release extension marker-count : a fake stock module holding the first
# N markers between NUL-padded junk, as strings sit in a real .ko
mkmod() {
	local d=$T/modroot/$1/kernel/drivers/gpu/drm/amd/amdgpu n=$3 i=0 m
	mkdir -p "$d"
	{
		printf 'junk\0\0amdgpu\0'
		while IFS= read -r m; do
			[ "$i" -lt "$n" ] || break
			printf '%s\0pad\0' "$m"
			i=$((i + 1))
		done <<< "$MARKERS"
		printf 'tail\n'
	} > "$d/amdgpu.ko$2"
}
rmmods() { rm -rf "$T/modroot"; mkdir -p "$T/modroot"; }

# detect release mode [VAR=value ...] : prints "rc source|reason"; the cmdline
# and the parameter directory default to nothing set
detect() {
	local rel=$1 mode=$2
	shift 2
	env STUB_UNAME="$rel" STUB_DIR="$T" PATH="$T/bin:$PATH" \
		HDMI21_TEST_MODROOT="$T/modroot" HDMI_FRL_TEST_CMDLINE="$T/cmdline.plain" \
		HDMI_FRL_TEST_MODPARAM="$T/mp" "$@" \
		sh -c '. "$1"; rc=0; hdmi21_native_detect "$2" "$3" || rc=$?
			printf "%s %s|%s\n" "$rc" "$HDMI21_NATIVE_SOURCE" "$HDMI21_NATIVE_REASON"' _ "$LIB" "$mode" "$T/out"
}
rc_of() { local r=${1%% *}; echo "$r"; }
src_of() { local r=${1#* }; echo "${r%%|*}"; }

# --- the markers themselves ----------------------------------------------
count=$(printf '%s\n' "$MARKERS" | grep -c .)
if [ "$count" -ge 4 ]; then ok "the marker list has $count entries"; else bad "the marker list has $count entries"; fi
leak=0
while IFS= read -r m; do
	if grep -q -F -e "$m" "$HERE"/../patches/*.patch; then leak=1; bad "marker appears in a patch: $m"; fi
done <<< "$MARKERS"
[ "$leak" = 0 ] && ok "no marker appears in patches/*.patch"

# --- module probe --------------------------------------------------------
mkmod "$N73" .zst 4
r=$(detect "$N73" full)
expect "native 7.3.5 module with every marker: native" 0 "$(rc_of "$r")"
expect "native 7.3.5 module: source module" module "$(src_of "$r")"
case "$r" in *"4 of 4"*) ok "native 7.3.5 module: reason counts the markers" ;; *) bad "reason: $r" ;; esac
if [ "$(zstd_calls)" -ge 1 ]; then ok "a .zst module is decompressed with zstd"; else bad "zstd was not called"; fi

rmmods; mkmod "$NOFRL" .zst 0
r=$(detect "$NOFRL" full)
expect "nofrl2 module without markers: not native" 1 "$(rc_of "$r")"
expect "nofrl2 module: source module" module "$(src_of "$r")"

rmmods; mkmod "$NOFRL" .zst 4
expect "nofrl release with markers: unknown" 2 "$(rc_of "$(detect "$NOFRL" full)")"

rmmods; mkmod "$N73" .zst 2
expect "two markers is partial: unknown" 2 "$(rc_of "$(detect "$N73" full)")"
rmmods; mkmod "$N73" .zst 1
expect "one marker is partial: unknown" 2 "$(rc_of "$(detect "$N73" full)")"

rmmods; mkmod "$N73" .zst 3
expect "three of four markers: native" 0 "$(rc_of "$(detect "$N73" full)")"

rmmods; mkmod "$N73" "" 4
expect "an uncompressed amdgpu.ko is read as it is" 0 "$(rc_of "$(detect "$N73" full)")"
if command -v xz >/dev/null 2>&1; then
	rmmods; mkmod "$N73" "" 4
	d=$T/modroot/$N73/kernel/drivers/gpu/drm/amd/amdgpu
	xz -c "$d/amdgpu.ko" > "$d/amdgpu.ko.xz"; rm -f "$d/amdgpu.ko"
	expect "an amdgpu.ko.xz module is read" 0 "$(rc_of "$(detect "$N73" full)")"
fi

rmmods; mkmod "$N73" .zst 4
expect "a module that cannot be decompressed counts as absent: unknown" 2 \
	"$(rc_of "$(detect "$N73" full STUB_ZSTD_FAIL=1)")"
r=$(detect "$N73" full STUB_ZSTD_FAIL=1 HDMI_FRL_TEST_MODPARAM="$T/mp-on")
expect "decompression fails, default mask on: falls back to the mask" mask-default "$(src_of "$r")"

rmmods; mkmod "$N73" .zst 4
mkdir -p "$T/nozstd"
for t in sh sed cat tr grep env printf wc dirname mktemp rm; do ln -sf "$(command -v $t)" "$T/nozstd/$t" 2>/dev/null || true; done
# shellcheck disable=SC2016 # the child shell expands these
r=$(env PATH="$T/nozstd" STUB_UNAME="$N73" HDMI21_TEST_MODROOT="$T/modroot" HDMI_FRL_TEST_CMDLINE="$T/cmdline.plain" \
	HDMI_FRL_TEST_MODPARAM="$T/mp" "$(command -v sh)" -c '. "$1"; rc=0
	uname() { echo "$STUB_UNAME"; }
	hdmi21_native_detect full "$2" || rc=$?; echo "$rc $HDMI21_NATIVE_SOURCE"' _ "$LIB" "$T/out")
expect "zstd missing counts as absent: unknown" "2 none" "$r"

# --- no module: the default mask and the release -------------------------
rmmods
expect "no module, mask default on, 7.3 release: native" "0 mask-default" \
	"$(detect "$N73" full HDMI_FRL_TEST_MODPARAM="$T/mp-on" | sed 's/|.*//')"
expect "no module, mask default 2: not native" "1 mask-default" \
	"$(detect "$N73" full HDMI_FRL_TEST_MODPARAM="$T/mp-off" | sed 's/|.*//')"
expect "no module, a mask on the cmdline: unknown" 2 \
	"$(rc_of "$(detect "$N73" full HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/mp-on")")"
expect "no module, nothing to go by: unknown" 2 "$(rc_of "$(detect "$N73" full)")"
expect "no module, nofrl release, no mask data: not native" "1 release" \
	"$(detect "$NOFRL" full | sed 's/|.*//')"
expect "no module, nofrl release, mask default on: not native" 1 \
	"$(rc_of "$(detect "$NOFRL" full HDMI_FRL_TEST_MODPARAM="$T/mp-on")")"

mkmod "$N73" .zst 4
expect "native module but the default mask has no FRL bit: unknown" 2 \
	"$(rc_of "$(detect "$N73" full HDMI_FRL_TEST_MODPARAM="$T/mp-off")")"
expect "native module and the default mask has the FRL bit: native" 0 \
	"$(rc_of "$(detect "$N73" full HDMI_FRL_TEST_MODPARAM="$T/mp-on")")"
expect "native module and a cmdline mask: the mask is ignored, native" 0 \
	"$(rc_of "$(detect "$N73" full HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/mp-off")")"
rmmods; mkmod "$OLD" .zst 0
expect "no markers but the default mask has the FRL bit: unknown" 2 \
	"$(rc_of "$(detect "$OLD" full HDMI_FRL_TEST_MODPARAM="$T/mp-on")")"

# --- stamp ---------------------------------------------------------------
rmmods
printf 'module\nthe stock amdgpu module has the native code\n' > "$T/out/amdgpu-$N73.native"
r=$(detect "$N73" full)
expect "a stamp for this release: native" "0 stamp" "${r%%|*}"
case "$r" in *"native code") ok "the stamp's second line is the reason" ;; *) bad "stamp reason: $r" ;; esac
expect "a stamp for another release is ignored" 2 "$(rc_of "$(detect 7.3.6-valve1-1-neptune-73-gaaaaaaaaaaaa full)")"
rm -f "$T/out/amdgpu-$N73.native"

r=$(env STUB_UNAME="$N73" PATH="$T/bin:$PATH" sh -c '. "$1"; hdmi21_native_stamp "$2" module "why not"; echo $?' _ "$LIB" "$T/out/new")
expect "hdmi21_native_stamp succeeds and creates the directory" 0 "$r"
expect "the stamp has the source and the reason" "module why not" "$(tr '\n' ' ' < "$T/out/new/amdgpu-$N73.native" | sed 's/ $//')"
rm -rf "$T/out/new"

# --- cached mode ---------------------------------------------------------
rmmods; mkmod "$N73" .zst 4
: > "$T/zstd.calls"
expect "cached: a plain 7.3 release is unknown" 2 "$(rc_of "$(detect "$N73" cached)")"
expect "cached: a nofrl release is not native" 1 "$(rc_of "$(detect "$NOFRL" cached)")"
printf 'module\nstamped\n' > "$T/out/amdgpu-$N73.native"
expect "cached: a stamp is native" "0 stamp" "$(detect "$N73" cached | sed 's/|.*//')"
rm -f "$T/out/amdgpu-$N73.native"
expect "cached mode never decompresses" 0 "$(zstd_calls)"
detect "$N73" full > /dev/null
if [ "$(zstd_calls)" -ge 1 ]; then ok "full mode does decompress (the shim counts it)"; else bad "full mode did not call zstd"; fi

# --- overrides -----------------------------------------------------------
printf 'module\nstamped\n' > "$T/out/amdgpu-$N73.native"
expect "HDMI21_NATIVE=0 beats a stamp" "1 override" "$(detect "$N73" full HDMI21_NATIVE=0 | sed 's/|.*//')"
expect "HDMI21_NATIVE=0 beats a stamp in cached mode" "1 override" "$(detect "$N73" cached HDMI21_NATIVE=0 | sed 's/|.*//')"
rm -f "$T/out/amdgpu-$N73.native"
rmmods
expect "HDMI21_NATIVE=1 forces native with no module" "0 override" "$(detect "$NOFRL" full HDMI21_NATIVE=1 | sed 's/|.*//')"
mkmod "$N73" .zst 4
expect "HDMI21_NATIVE=0 beats a native module" "1 override" "$(detect "$N73" full HDMI21_NATIVE=0 | sed 's/|.*//')"

# --- the loaded module -----------------------------------------------------
mkdir -p "$T/modsys-patched" "$T/modsys-stock"
printf 'O\n' > "$T/modsys-patched/taint"
: > "$T/modsys-stock/taint"
loaded() { # modsys dir
	if env HDMI_FRL_TEST_MODSYS="$1" sh -c '. "$1"; hdmi21_patched_loaded' _ "$LIB"; then echo yes; else echo no; fi
}
expect "patched_loaded: out-of-tree taint" yes "$(loaded "$T/modsys-patched")"
expect "patched_loaded: untainted stock module" no "$(loaded "$T/modsys-stock")"
expect "patched_loaded: amdgpu not loaded" no "$(loaded "$T/modsys-missing")"

# A patched override that is still loaded was built from a nofrl source, so its
# dcfeaturemask default (2) says nothing about the stock module on disk: the
# default mask is not consulted then, and the markers decide.
rmmods; mkmod "$N73" .zst 4
r=$(detect "$N73" full HDMI_FRL_TEST_MODSYS="$T/modsys-patched" HDMI_FRL_TEST_MODPARAM="$T/mp-off")
expect "patched loaded, native markers, loaded mask 2: native" 0 "$(rc_of "$r")"
expect "patched loaded, native markers, loaded mask 2: source module" module "$(src_of "$r")"
expect "stock loaded, native markers, mask 2: still unknown" 2 \
	"$(rc_of "$(detect "$N73" full HDMI_FRL_TEST_MODSYS="$T/modsys-stock" HDMI_FRL_TEST_MODPARAM="$T/mp-off")")"
rmmods; mkmod "$OLD" .zst 0
expect "patched loaded, no markers, loaded mask has the FRL bit: not native" 1 \
	"$(rc_of "$(detect "$OLD" full HDMI_FRL_TEST_MODSYS="$T/modsys-patched" HDMI_FRL_TEST_MODPARAM="$T/mp-on")")"
rmmods
expect "patched loaded, no stock module: the loaded mask is not used" 2 \
	"$(rc_of "$(detect "$N73" full HDMI_FRL_TEST_MODSYS="$T/modsys-patched" HDMI_FRL_TEST_MODPARAM="$T/mp-on")")"

# --- set -eu safety ------------------------------------------------------
rmmods
r=$(env STUB_UNAME="$N73" PATH="$T/bin:$PATH" HDMI21_TEST_MODROOT="$T/modroot" \
	HDMI_FRL_TEST_CMDLINE="$T/missing" HDMI_FRL_TEST_MODPARAM="$T/missing" \
	sh -eu -c '. "$1"; hdmi21_native_detect full "$2" || true; echo survived' _ "$LIB" "$T/out")
expect "missing cmdline, parameters and module do not trip set -eu" survived "$r"
if [ "$(grep -v '^[[:space:]]*#' "$LIB" | grep -c modinfo || true)" != 0 ]; then bad "lib/native.sh calls modinfo"; else ok "lib/native.sh never calls modinfo"; fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
