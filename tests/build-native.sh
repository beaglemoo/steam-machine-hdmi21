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

# --- patch 0001 does not apply: the late source check -------------------------
# The whole of build.sh up to `git am`, with a real git, a tiny kernel "source"
# repository packed like a Valve source tarball, and stubs for everything that
# would touch the system (flock, gcc, make, curl, pacman, sudo). The stock module
# is missing and the cmdline carries a mask, so detection cannot decide and the
# build goes on to patch the tree; the real patches/0001 cannot apply to it.
mkdir -p "$T/bin2" "$T/ksrc"
cat > "$T/bin2/uname" <<'STUB'
#!/bin/sh
case "$1" in -r) echo "$STUB_UNAME" ;; *) exec /usr/bin/uname "$@" ;; esac
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin2/flock"
for c in curl sudo make gcc; do
	printf '#!/bin/sh\necho "%s $*" >> "%s/calls2"\nexit 1\n' "$c" "$T" > "$T/bin2/$c"
done
# no package is installed: `pacman -Q` finds nothing (and must not stop a set -e script)
printf '#!/bin/sh\necho "pacman $*" >> "%s/calls2"\nexit 0\n' "$T" > "$T/bin2/pacman"
chmod +x "$T/bin2/"*
echo 'quiet amdgpu.dcfeaturemask=0x402' > "$T/cmdline.mask"

GITQ() { git -C "$T/ksrc" -c user.name=t -c user.email=t@localhost "$@"; }
mksrc() { # name : commits a tree for the case and prints the 12 character hash
	local name=$1 s1=$2 s2=$3 d=$T/ksrc
	rm -rf "$d" "$T/pack.$name"; mkdir -p "$d"
	git -C "$d" init -q
	mkdir -p "$d/drivers/gpu/drm/amd/amdgpu" "$d/drivers/gpu/drm/amd/display/amdgpu_dm"
	printf '%s\n' "$s1" > "$d/$DRV"
	printf '%s\n' "$s2" > "$d/$DM"
	GITQ add -A
	GITQ commit -q -m "kernel $name"
	GITQ tag 7.3.9-valve1
	mkdir -p "$T/pack.$name/kernel"
	git clone -q --bare "$d" "$T/pack.$name/kernel/linux.git"
	tar -C "$T/pack.$name" -czf "$T/$name.src.tar.gz" kernel
	GITQ rev-parse --short=12 HEAD
}
build_src() { # release name : runs build.sh against $T/<name>.src.tar.gz
	RC=0
	: > "$T/calls2"
	rm -rf "$T/cache2" "$T/work2" "$T/out2"
	env STUB_UNAME="$1" PATH="$T/bin2:$PATH" JOBS=1 HDMI21_TEST_MODROOT="$T/modroot2" \
		HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/empty-dir" \
		bash "$BUILD" --cache-dir "$T/cache2" --work-dir "$T/work2" --out-dir "$T/out2" \
		--src-tarball "$T/$2.src.tar.gz" > "$T/stdout" 2> "$T/stderr" || RC=$?
	OUT=$(cat "$T/stdout")
	ERR=$(cat "$T/stderr")
}

h=$(mksrc native "$S1" "$S2")
REL=7.3.9-valve1-1-neptune-73-g$h
mkdir -p "$T/modroot2/$REL/build"
build_src "$REL" native
expect "0001 fails on a native tree: exit 10" 10 "$RC"
expect_in "0001 fails on a native tree: it did try 0001" "applying      0001-" "$ERR"
expect_in "0001 fails on a native tree: the log says native" "native HDMI 2.1: kernel $REL" "$ERR"
expect "0001 fails on a native tree: the stamp is written" "source" "$(sed -n 1p "$T/out2/amdgpu-$REL.native" 2>/dev/null)"
expect_in "0001 fails on a native tree: the stamp has a reason" "FRL feature mask" "$(sed -n 2p "$T/out2/amdgpu-$REL.native" 2>/dev/null)"
expect "0001 fails on a native tree: nothing was built" 0 "$(grep -c '^make ' "$T/calls2" || true)"
expect "0001 fails on a native tree: no 0002 attempted" 0 "$(grep -c 'applying      0002' <<< "$ERR" || true)"
expect "0001 fails on a native tree: the failed am left no state behind" no \
	"$([ -d "$T/work2/src/.git/rebase-apply" ] && echo yes || echo no)"

# the stamp makes the next run stop before it looks at any source
cp -R "$T/out2" "$T/out2.keep"
RC=0
env STUB_UNAME="$REL" PATH="$T/bin2:$PATH" JOBS=1 HDMI21_TEST_MODROOT="$T/modroot2" \
	HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/empty-dir" \
	bash "$BUILD" --cache-dir "$T/cache3" --work-dir "$T/work3" --out-dir "$T/out2.keep" \
	--src-tarball /nonexistent > /dev/null 2> "$T/stderr" || RC=$?
expect "after the stamp: exit 10 before any source is read" 10 "$RC"
expect "after the stamp: no cache directory" no "$([ -e "$T/cache3" ] && echo yes || echo no)"

# detection forced off (HDMI21_NATIVE=0, which setup and the self-heal set for
# .hdmi21-force-build): 0001 failing is a build failure, not a stand-down. No
# stamp, no exit 10, and the message still hints that the source looks native.
h=$(mksrc native "$S1" "$S2")
REL=7.3.9-valve1-1-neptune-73-g$h
mkdir -p "$T/modroot2/$REL/build"
RC=0
rm -rf "$T/cache2" "$T/work2" "$T/out2"
env STUB_UNAME="$REL" PATH="$T/bin2:$PATH" JOBS=1 HDMI21_NATIVE=0 HDMI21_TEST_MODROOT="$T/modroot2" \
	HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/empty-dir" \
	bash "$BUILD" --cache-dir "$T/cache2" --work-dir "$T/work2" --out-dir "$T/out2" \
	--src-tarball "$T/native.src.tar.gz" > "$T/stdout" 2> "$T/stderr" || RC=$?
ERR=$(cat "$T/stderr")
expect "forced build, 0001 fails on a native tree: exit 1, not 10" 1 "$RC"
expect_in "forced build, 0001 fails on a native tree: the failure says forced off" "detection is forced off" "$ERR"
expect_in "forced build, 0001 fails on a native tree: hints that the source looks native" "the source looks native" "$ERR"
expect "forced build, 0001 fails on a native tree: no stamp" no "$([ -e "$T/out2/amdgpu-$REL.native" ] && echo yes || echo no)"
h=$(mksrc plain 'uint amdgpu_dc_feature_mask = 2;' 'nothing here')
REL=7.3.9-valve1-1-neptune-73-g$h
mkdir -p "$T/modroot2/$REL/build"
RC=0
rm -rf "$T/cache2" "$T/work2" "$T/out2"
env STUB_UNAME="$REL" PATH="$T/bin2:$PATH" JOBS=1 HDMI21_NATIVE=0 HDMI21_TEST_MODROOT="$T/modroot2" \
	HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/empty-dir" \
	bash "$BUILD" --cache-dir "$T/cache2" --work-dir "$T/work2" --out-dir "$T/out2" \
	--src-tarball "$T/plain.src.tar.gz" > "$T/stdout" 2> "$T/stderr" || RC=$?
ERR=$(cat "$T/stderr")
expect "forced build, 0001 fails on a plain tree: exit 1" 1 "$RC"
case "$ERR" in *"the source looks native"*) bad "forced build, plain tree: no native hint" ;; *) ok "forced build, plain tree: no native hint" ;; esac

h=$(mksrc s1only "$S1" 'nothing here')
REL=7.3.9-valve1-1-neptune-73-g$h
mkdir -p "$T/modroot2/$REL/build"
build_src "$REL" s1only
expect "0001 fails and only S1 matches: exit 1" 1 "$RC"
expect_in "0001 fails and only S1 matches: asks for a report" "please report this kernel" "$ERR"
expect "0001 fails and only S1 matches: no stamp" no "$([ -e "$T/out2/amdgpu-$REL.native" ] && echo yes || echo no)"

h=$(mksrc plain 'uint amdgpu_dc_feature_mask = 2;' 'nothing here')
REL=7.3.9-valve1-1-neptune-73-g$h
mkdir -p "$T/modroot2/$REL/build"
build_src "$REL" plain
expect "0001 fails on a tree that is not native: exit 1" 1 "$RC"
expect_in "0001 fails on a tree that is not native: asks for a report" "please report this kernel" "$ERR"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
