#!/usr/bin/env bash
# Tests build.sh on a native HDMI 2.1 kernel. It must exit 10 before it downloads,
# installs, creates a directory or takes a lock, both with and without
# --check-kernel (stub curl, pacman, sudo and make record any call), and the
# source check it falls back to when patch 0001 does not apply must accept a
# tree with both the FRL feature mask default and the FRL VRR path and nothing
# less. The stock module is a few fake bytes under a temporary modules root and
# uname is a PATH shim; no root, network or SteamOS needed.
#
#   bash tests/build-native.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BUILD=$HERE/../build.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/modroot"

N73=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
NOFRL=7.2.15-valve1-nofrl2-1-neptune-72-g6733856ed39d

cat > "$T/bin/uname" <<'STUB'
#!/bin/sh
case "$1" in -r) echo "$STUB_UNAME" ;; *) exec /usr/bin/uname "$@" ;; esac
STUB
for c in curl pacman sudo make gcc git; do
	printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 1\n' "$c" "$T" > "$T/bin/$c"
done
chmod +x "$T/bin/"*

fail=0
pass=0
ok() { pass=$((pass + 1)); printf 'ok      %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAILED  %s\n' "$1"; }
expect() { # name, want, got
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}
expect_in() { # name, needle, haystack
	case "$3" in *"$2"*) ok "$1" ;; *) bad "$1 (no '$2' in: $3)" ;; esac
}

# shellcheck disable=SC1090,SC1091
. "$HERE/../lib/native.sh"
mkmod() { # release marker-count
	local d=$T/modroot/$1/kernel/drivers/gpu/drm/amd/amdgpu n=$2 i=0 m
	mkdir -p "$d"
	{
		printf 'junk\0'
		while IFS= read -r m; do
			[ "$i" -lt "$n" ] || break
			printf '%s\0' "$m"
			i=$((i + 1))
		done <<< "$HDMI21_NATIVE_MARKERS"
	} > "$d/amdgpu.ko"
}

# build release [args...] : sets OUT (stdout), ERR (stderr) and RC
build() {
	local rel=$1
	shift
	RC=0
	: > "$T/calls"
	env STUB_UNAME="$rel" PATH="$T/bin:$PATH" JOBS=1 HDMI21_TEST_MODROOT="$T/modroot" \
		HDMI_FRL_TEST_CMDLINE="$T/empty" HDMI_FRL_TEST_MODPARAM="$T/empty-dir" \
		bash "$BUILD" --cache-dir "$T/cache" --work-dir "$T/work" --out-dir "$T/out" "$@" \
		> "$T/stdout" 2> "$T/stderr" || RC=$?
	OUT=$(cat "$T/stdout")
	ERR=$(cat "$T/stderr")
}
calls() { wc -l < "$T/calls" | tr -d ' '; }

# --- exit 10 on a native kernel -------------------------------------------
mkmod "$N73" 4
build "$N73"
expect "native: no arguments exit 10" 10 "$RC"
expect_in "native: the log says nothing needs building" "native HDMI 2.1: kernel $N73" "$ERR"
expect_in "native: the log says the package is not needed" "this package is not needed, nothing to build" "$ERR"
expect "native: no curl, pacman, sudo or make call" 0 "$(calls)"
expect "native: no cache directory created" no "$([ -e "$T/cache" ] && echo yes || echo no)"
expect "native: no work directory created" no "$([ -e "$T/work" ] && echo yes || echo no)"
expect "native: no out directory created" no "$([ -e "$T/out" ] && echo yes || echo no)"

build "$N73" --check-kernel
expect "native: --check-kernel exits 10" 10 "$RC"
expect_in "native: --check-kernel prints the verdict on stdout" "kernel native: $N73 (" "$OUT"
expect "native: --check-kernel makes no calls" 0 "$(calls)"

build "$N73" --jobs 1 --src-tarball /nonexistent
expect "native: a tarball argument does not matter" 10 "$RC"

# a stamp alone is enough
rm -rf "$T/modroot"; mkdir -p "$T/modroot" "$T/out"
printf 'module\nstamped\n' > "$T/out/amdgpu-$N73.native"
build "$N73" --check-kernel
expect "native by stamp: --check-kernel exits 10" 10 "$RC"
rm -rf "$T/out"

# --- a kernel that is not native ---------------------------------------------
mkmod "$NOFRL" 0
build "$NOFRL" --check-kernel
expect "nofrl: --check-kernel exits 0" 0 "$RC"
expect_in "nofrl: --check-kernel prints kernel OK" "kernel OK: $NOFRL" "$OUT"
expect "nofrl: --check-kernel makes no calls" 0 "$(calls)"

rm -rf "$T/modroot"; mkdir -p "$T/modroot"
build "$NOFRL" --check-kernel
expect "no module and a nofrl release: --check-kernel exits 0" 0 "$RC"

# the override forces the old behaviour even on a native module
mkmod "$N73" 4
RC=0
env STUB_UNAME="$N73" PATH="$T/bin:$PATH" JOBS=1 HDMI21_NATIVE=0 HDMI21_TEST_MODROOT="$T/modroot" \
	bash "$BUILD" --check-kernel > "$T/stdout" 2>/dev/null || RC=$?
expect "HDMI21_NATIVE=0 on a native module: --check-kernel passes" 0 "$RC"

# --- source_is_native -------------------------------------------------------
# shellcheck disable=SC1090
source <(sed -n '/^# BEGIN native-source/,/^# END native-source/p' "$BUILD")
[ "$(type -t source_is_native)" = function ] || { echo "native-source block not found in build.sh"; exit 1; }

S1='uint amdgpu_dc_feature_mask = DC_FRL_MASK | 0x2;'
S2='	if (dc_is_hdmi_signal(sink->sink_signal) && (sink->sink_signal == SIGNAL_TYPE_HDMI_FRL))'
DRV=drivers/gpu/drm/amd/amdgpu/amdgpu_drv.c
DM=drivers/gpu/drm/amd/display/amdgpu_dm/amdgpu_dm.c
CONN=drivers/gpu/drm/amd/display/amdgpu_dm/amdgpu_dm_connector.c
tree() { # name : prints the tree path, empty
	rm -rf "$T/src/$1"; mkdir -p "$T/src/$1/drivers/gpu/drm/amd/amdgpu" "$T/src/$1/drivers/gpu/drm/amd/display/amdgpu_dm"
	printf '%s\n' "$T/src/$1"
}
isnative() { if source_is_native "$1"; then echo yes; else echo no; fi; }

d=$(tree s1s2dm);   printf '%s\n' "$S1" > "$d/$DRV"; printf '%s\n' "$S2" > "$d/$DM"
expect "S1 and S2 in amdgpu_dm.c: native" yes "$(isnative "$d")"
d=$(tree s1s2conn); printf '%s\n' "$S1" > "$d/$DRV"; printf '%s\n' "$S2" > "$d/$CONN"
expect "S1 and S2 in amdgpu_dm_connector.c: native" yes "$(isnative "$d")"
d=$(tree s1only);   printf '%s\n' "$S1" > "$d/$DRV"; printf 'nothing here\n' > "$d/$DM"
expect "S1 only: not native" no "$(isnative "$d")"
d=$(tree s2only);   printf 'uint amdgpu_dc_feature_mask = 2;\n' > "$d/$DRV"; printf '%s\n' "$S2" > "$d/$DM"
expect "S2 only (no FRL bit in the mask): not native" no "$(isnative "$d")"
d=$(tree empty)
expect "files missing: not native" no "$(isnative "$d")"
d=$(tree comment); printf '// %s\n' "$S1" > "$d/$DRV"; printf '%s\n' "$S2" > "$d/$DM"
expect "S1 only in a comment: not native" no "$(isnative "$d")"
d=$(tree spaced);  printf '  uint   amdgpu_dc_feature_mask  =  0x2 | DC_FRL_MASK;\n' > "$d/$DRV"
printf 'if (x(sink->sink_signal   ==   SIGNAL_TYPE_HDMI_FRL ))\n' > "$d/$DM"
expect "whitespace variations still match" yes "$(isnative "$d")"
expect "a missing directory: not native" no "$(isnative "$T/does-not-exist")"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
