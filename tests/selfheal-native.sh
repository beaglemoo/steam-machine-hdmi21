#!/usr/bin/env bash
# Tests how selfheal/hdmi-frl-selfheal.sh and hdmi-frl-resume.sh behave on a
# native HDMI 2.1 kernel and on one that is not. A fake checkout holds the real
# scripts and lib/native.sh next to stub build.sh, install.sh and uninstall.sh
# that only record that they ran; update-grub, systemd-run and uname are PATH
# shims, the stock module is a few fake bytes under a temporary modules root and
# the grub drop-ins are in a temporary directory. No root and no SteamOS needed.
#
#   bash tests/selfheal-native.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$HERE/..
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

N73=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
NOFRL=7.2.15-valve1-nofrl2-1-neptune-72-g6733856ed39d
R=$T/repo
S=$T/state
G=$T/grubd
M=$T/modroot
mkdir -p "$R/selfheal" "$R/lib" "$T/bin" "$S" "$G" "$M" "$T/empty"
cp "$ROOT/selfheal/hdmi-frl-selfheal.sh" "$ROOT/selfheal/hdmi-frl-resume.sh" "$R/selfheal/"
cp "$ROOT/lib/native.sh" "$R/lib/"
# shellcheck disable=SC1090,SC1091
. "$ROOT/lib/native.sh"
MARKERS=$HDMI21_NATIVE_MARKERS

# stub repo scripts: record the call, exit with the code the test asks for
for s in build install uninstall; do
	cat > "$R/$s.sh" <<STUB
#!/bin/sh
echo "$s.sh \$*" >> "$T/calls"
# like the real uninstall.sh, which deletes the module before it can fail
if [ -n "\${STUB_RM_TARGET:-}" ]; then rm -f "\$STUB_RM_TARGET"; fi
exit \${STUB_RC_$s:-0}
STUB
	chmod +x "$R/$s.sh"
done
for s in hdmi-mode hdmi-allm; do
	printf '#!/bin/sh\necho "%s.sh $*" >> "%s/calls"\n' "$s" "$T" > "$R/$s.sh"
	chmod +x "$R/$s.sh"
done
for c in update-grub systemd-run; do
	printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"
	chmod +x "$T/bin/$c"
done
cat > "$T/bin/uname" <<'STUB'
#!/bin/sh
case "$1" in -r) echo "$STUB_UNAME" ;; *) exec /usr/bin/uname "$@" ;; esac
STUB
chmod +x "$T/bin/uname"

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
called() { grep -c "^$1" "$T/calls" 2>/dev/null || true; }

# a fake stock module for a release; $2 is how many markers it carries
mkmod() {
	local d=$M/$1/kernel/drivers/gpu/drm/amd/amdgpu n=$2 i=0 m
	mkdir -p "$d"
	{
		printf 'junk\0'
		while IFS= read -r m; do
			[ "$i" -lt "$n" ] || break
			printf '%s\0' "$m"
			i=$((i + 1))
		done <<< "$MARKERS"
	} > "$d/amdgpu.ko"
}

# reset: the marker, the drop-in, an empty call log, no stamp, no override
reset() {
	rm -rf "$M" "$R/out" "$S"/.hdmi* "${G:?}"/*
	mkdir -p "$M" "$S" "$G"
	touch "$S/.hdmi-frl-enabled"
	printf '# managed\n' > "$G/hdmi-frl.cfg"
	: > "$T/calls"
}

# heal release [args...] : runs the self-heal, sets OUT and RC
heal() {
	local rel=$1
	shift
	RC=0
	# shellcheck disable=SC2086 # STUB_ENV is one VAR=value word or empty
	OUT=$(env STUB_UNAME="$rel" PATH="$T/bin:$PATH" HDMI_FRL_REPO="$R" STATE_DIR="$S" \
		HDMI_FRL_TEST_GRUBD="$G" HDMI21_TEST_MODROOT="$M" HDMI_FRL_TEST_CMDLINE="$T/empty/cmdline" \
		HDMI_FRL_TEST_MODPARAM="$T/empty" ${STUB_ENV:-} sh "$R/selfheal/hdmi-frl-selfheal.sh" "$@" 2>&1) || RC=$?
}

# --- a native kernel ------------------------------------------------------
reset; mkmod "$N73" 4
heal "$N73"
expect "native: exits 0" 0 "$RC"
expect_in "native: logs that it is not rebuilding" "hdmi-frl: native HDMI 2.1 in $N73" "$OUT"
expect_in "native: the log line ends in not rebuilding" "not rebuilding" "$OUT"
expect "native: no systemd-run" 0 "$(called systemd-run)"
expect "native: no build.sh" 0 "$(called build.sh)"
expect "native: no install.sh" 0 "$(called install.sh)"
expect "native: no uninstall.sh without an override" 0 "$(called uninstall.sh)"
expect "native: the stamp is written" "module" "$(sed -n 1p "$R/out/amdgpu-$N73.native" 2>/dev/null || true)"
expect "native: the marker is kept" yes "$([ -f "$S/.hdmi-frl-enabled" ] && echo yes || echo no)"
expect "native: the grub drop-in is kept" yes "$([ -f "$G/hdmi-frl.cfg" ] && echo yes || echo no)"

# the stamp makes the next boot cheap: no module needed any more
rm -rf "$M"; mkdir -p "$M"
heal "$N73"
expect "native by stamp: exits 0" 0 "$RC"
expect_in "native by stamp: not rebuilding" "not rebuilding" "$OUT"

# a leftover override of ours is removed, a failing removal is logged
reset; mkmod "$N73" 4
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
heal "$N73"
expect "native with an override: exits 0" 0 "$RC"
expect "native with an override: uninstall.sh ran" 1 "$(called uninstall.sh)"
reset; mkmod "$N73" 4
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
STUB_ENV=STUB_RC_uninstall=1 heal "$N73"
expect "native, uninstall.sh fails: exits 6" 6 "$RC"
expect_in "native, uninstall.sh fails: the error is logged" "ERROR uninstall.sh failed" "$OUT"
expect "native, uninstall.sh fails: the cleanup marker is kept" yes "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"

# uninstall.sh deletes the module and then fails (mkinitcpio): the next boot no
# longer sees an override, but the marker makes it run uninstall.sh --resume again
reset; mkmod "$N73" 4
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
STUB_ENV="STUB_RC_uninstall=1 STUB_RM_TARGET=$M/$N73/updates/amdgpu.ko.zst" heal "$N73"
expect "native, module gone and uninstall.sh failed: exits 6" 6 "$RC"
expect "native, module gone and uninstall.sh failed: no override file left" no "$([ -f "$M/$N73/updates/amdgpu.ko.zst" ] && echo yes || echo no)"
: > "$T/calls"
STUB_ENV=STUB_RC_uninstall=1 heal "$N73"
expect "next boot, still failing: uninstall.sh runs again without the file" 1 "$(called 'uninstall.sh --resume')"
expect "next boot, still failing: exits 6 again" 6 "$RC"
expect "next boot, still failing: the marker stays" yes "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
: > "$T/calls"
heal "$N73"
expect "next boot, uninstall.sh works: exits 0" 0 "$RC"
expect "next boot, uninstall.sh works: it ran with --resume" 1 "$(called 'uninstall.sh --resume')"
expect "next boot, uninstall.sh works: the marker is removed" no "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
: > "$T/calls"
heal "$N73"
expect "after the cleanup: uninstall.sh is not run again" 0 "$(called uninstall.sh)"

# the marker belongs to one kernel: another native kernel (a rollback to an older
# image) must not run uninstall.sh --resume for it, and the first one still does
N73B=7.3.1-valve3-1-neptune-73-g6fbfd992c8fe
reset; mkmod "$N73" 4; mkmod "$N73B" 4
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
STUB_ENV="STUB_RC_uninstall=1 STUB_RM_TARGET=$M/$N73/updates/amdgpu.ko.zst" heal "$N73"
expect "per-kernel marker: written for the failing kernel" yes "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
: > "$T/calls"
heal "$N73B"
expect "per-kernel marker: another kernel boots fine" 0 "$RC"
expect "per-kernel marker: another kernel does not run uninstall.sh" 0 "$(called uninstall.sh)"
expect "per-kernel marker: another kernel keeps the marker" yes "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
: > "$T/calls"
STUB_ENV=STUB_RC_uninstall=1 heal "$N73"
expect "per-kernel marker: the failing kernel resumes" 1 "$(called 'uninstall.sh --resume')"

# no marker: the TMDS branch ends it before any of this
reset; mkmod "$N73" 4; rm -f "$S/.hdmi-frl-enabled"
heal "$N73"
expect "TMDS mode: exits 0" 0 "$RC"
expect_in "TMDS mode: nothing to do" "TMDS mode configured" "$OUT"
expect "TMDS mode: no stamp" no "$([ -e "$R/out" ] && echo yes || echo no)"

# hdmi-mode.sh tmds only removes the drop-in and the marker: an override left
# from before (or a pending cleanup) on a native kernel is still removed
reset; mkmod "$N73" 4; rm -f "$S/.hdmi-frl-enabled"
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
heal "$N73"
expect "TMDS mode, native, override left: exits 0" 0 "$RC"
expect "TMDS mode, native, override left: uninstall.sh ran" 1 "$(called uninstall.sh)"
expect "TMDS mode, native, override left: no marker left behind" no "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
expect "TMDS mode, native, override left: no rebuild" 0 "$(called systemd-run)"
reset; mkmod "$N73" 4; rm -f "$S/.hdmi-frl-enabled"
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
STUB_ENV="STUB_RC_uninstall=1 STUB_RM_TARGET=$M/$N73/updates/amdgpu.ko.zst" heal "$N73"
expect "TMDS mode, native, removal fails: exits 6" 6 "$RC"
expect "TMDS mode, native, removal fails: the marker is kept" yes "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
: > "$T/calls"
heal "$N73"
expect "TMDS mode, native, next boot: resumes without the file" 1 "$(called 'uninstall.sh --resume')"
expect "TMDS mode, native, next boot: exits 0" 0 "$RC"
expect "TMDS mode, native, next boot: the marker is removed" no "$([ -f "$R/out/amdgpu-$N73.native-cleanup-pending" ] && echo yes || echo no)"
# TMDS boot, patched override still loaded (taint O, loaded dcfeaturemask 2 from
# its nofrl source), no stamp, no mask on the cmdline: the stock module on disk
# is native, so the override still goes
mkdir -p "$T/modsys-patched" "$T/mp-off"
printf 'O\n' > "$T/modsys-patched/taint"
echo 2 > "$T/mp-off/dcfeaturemask"
reset; mkmod "$N73" 4; rm -f "$S/.hdmi-frl-enabled"
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
STUB_ENV="HDMI_FRL_TEST_MODSYS=$T/modsys-patched HDMI_FRL_TEST_MODPARAM=$T/mp-off" heal "$N73"
expect "TMDS mode, patched loaded, mask 2, no stamp: exits 0" 0 "$RC"
expect "TMDS mode, patched loaded, mask 2, no stamp: the override is removed" 1 "$(called uninstall.sh)"
expect_in "TMDS mode, patched loaded, mask 2, no stamp: logs the stand-down" "native HDMI 2.1 in $N73" "$OUT"
# not native: the TMDS path is unchanged, a patched override is not ours to touch
reset; mkmod "$NOFRL" 0; rm -f "$S/.hdmi-frl-enabled"
mkdir -p "$M/$NOFRL/updates"; : > "$M/$NOFRL/updates/amdgpu.ko.zst"
heal "$NOFRL"
expect "TMDS mode, not native, override present: exits 0" 0 "$RC"
expect "TMDS mode, not native, override present: uninstall.sh not run" 0 "$(called uninstall.sh)"

# --- a kernel that is not native ------------------------------------------
reset; mkmod "$NOFRL" 0
heal "$NOFRL"
expect "not native: exits 0" 0 "$RC"
expect "not native: the rebuild is started with systemd-run" 1 "$(called systemd-run)"
expect_in "not native: the rebuild unit runs the script with rebuild" "hdmi-frl-selfheal.sh rebuild" "$(cat "$T/calls")"
expect "not native: no stamp" no "$([ -e "$R/out/amdgpu-$NOFRL.native" ] && echo yes || echo no)"

# .hdmi21-force-build beats a native module and a stamp
reset; mkmod "$N73" 4
touch "$S/.hdmi21-force-build"
heal "$N73"
expect "force-build: the rebuild is started" 1 "$(called systemd-run)"
mkdir -p "$R/out"; printf 'module\nx\n' > "$R/out/amdgpu-$N73.native"
: > "$T/calls"
heal "$N73"
expect "force-build beats a stamp: the rebuild is started" 1 "$(called systemd-run)"
rm -rf "$R/out"

# the detached rebuild: build.sh exit codes
reset; mkmod "$N73" 4
STUB_ENV=STUB_RC_build=10 heal "$N73" rebuild
expect "rebuild, build.sh exit 10: exits 0" 0 "$RC"
expect_in "rebuild, build.sh exit 10: logs why" "hdmi-frl: build.sh found native HDMI 2.1 in $N73, nothing to rebuild" "$OUT"
expect "rebuild, build.sh exit 10: no install.sh" 0 "$(called install.sh)"
expect "rebuild, build.sh exit 10: the stamp is written" module "$(sed -n 1p "$R/out/amdgpu-$N73.native" 2>/dev/null || true)"
reset; mkmod "$NOFRL" 0
STUB_ENV=STUB_RC_build=1 heal "$NOFRL" rebuild
expect "rebuild, build.sh exit 1: exits 1" 1 "$RC"
expect_in "rebuild, build.sh exit 1: logs the error" "hdmi-frl: ERROR build.sh failed" "$OUT"
expect "rebuild, build.sh exit 1: no install.sh" 0 "$(called install.sh)"
reset; mkmod "$NOFRL" 0
heal "$NOFRL" rebuild
expect "rebuild, build.sh exit 0: exits 0" 0 "$RC"
expect "rebuild, build.sh exit 0: install.sh runs" 1 "$(called install.sh)"
expect_in "rebuild, build.sh exit 0: the log line status --json reads" "rebuild complete" "$OUT"

# every line starts with the prefix status --json looks for
reset; mkmod "$N73" 4
heal "$N73"
# (macOS has no /proc/cmdline, so grep's own complaint about it is not a log line)
bad_lines=$(printf '%s\n' "$OUT" | grep -v -e '^hdmi-frl: ' -e '^grep: /proc/cmdline' | grep -c . || true)
expect "every log line starts with 'hdmi-frl: '" 0 "$bad_lines"

# --- the resume script ----------------------------------------------------
echo 'quiet amdgpu.dcfeaturemask=0x402' > "$T/cmdline.mask"
resume() { # release ; sets OUT and RC
	RC=0
	# shellcheck disable=SC2086 # STUB_ENV is one VAR=value word or empty
	OUT=$(env STUB_UNAME="$1" PATH="$T/bin:$PATH" HDMI_FRL_REPO="$R" HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" \
		HDMI_FRL_TEST_SYSFS="$T/empty" HDMI_FRL_TEST_DEBUGFS="$T/empty" HDMI_FRL_TEST_MODSYS="${MODSYS:-$T/empty}" ${STUB_ENV:-} \
		bash "$R/selfheal/hdmi-frl-resume.sh" "${@:2}" 2>&1) || RC=$?
}
reset
mkdir -p "$R/out"; printf 'module\nx\n' > "$R/out/amdgpu-$N73.native"
resume "$N73"
expect "resume, native by stamp: exits 0" 0 "$RC"
expect_in "resume, native by stamp: says so" "native HDMI 2.1 kernel $N73, nothing to do" "$OUT"
# .hdmi21-force-build in the state directory beats the stamp, as for the boot unit
touch "$S/.hdmi21-force-build"
STUB_ENV="STATE_DIR=$S" resume "$N73"
case "$OUT" in *"native HDMI 2.1 kernel"*) bad "resume stood down with .hdmi21-force-build: $OUT" ;; *) ok "resume, force-build and a stamp: carries on" ;; esac
rm -f "$S/.hdmi21-force-build"
STUB_ENV="STATE_DIR=$S" resume "$N73"
expect_in "resume, STATE_DIR set and no force-build: native by stamp" "native HDMI 2.1 kernel $N73, nothing to do" "$OUT"
rm -rf "$R/out"

# a stamp describes the stock module on disk; the patched override can still be the
# loaded one (until the reboot, or after a failed removal), and then resume
# recovery is still wanted
mkdir -p "$T/modsys-patched" "$T/modsys-stock"
printf 'O\n' > "$T/modsys-patched/taint"
: > "$T/modsys-stock/taint"
mkdir -p "$R/out"; printf 'module\nx\n' > "$R/out/amdgpu-$N73.native"
MODSYS="$T/modsys-patched" resume "$N73"
expect "resume, native stamp, patched module loaded: exits 0" 0 "$RC"
case "$OUT" in *"nothing to do"*) bad "resume skipped recovery with the patched module loaded: $OUT" ;; *) ok "resume, native stamp, patched module loaded: does not stand down" ;; esac
expect_in "resume, native stamp, patched module loaded: carries on to the connectors" "no HDMI connectors" "$OUT"
MODSYS="$T/modsys-stock" resume "$N73"
expect_in "resume, native stamp, stock module loaded: stands down" "native HDMI 2.1 kernel $N73, nothing to do" "$OUT"
MODSYS="$T/nonexistent" resume "$N73"
expect_in "resume, native stamp, amdgpu not loaded: stands down" "native HDMI 2.1 kernel $N73, nothing to do" "$OUT"
rm -rf "$R/out"

# the resume unit gets the state directory, like the boot unit, on every (re)install
SU=$(STATE_DIR=/home/someone bash "$ROOT/setup-selfheal.sh" --dry-run 2>&1)
expect_in "setup-selfheal.sh: the resume unit carries STATE_DIR" "Environment=STATE_DIR=/home/someone" "${SU#*hdmi-frl-resume.service:}"
resume "$N73"
expect "resume, not native: exits 0" 0 "$RC"
case "$OUT" in *"native HDMI 2.1 kernel"*) bad "resume stood down without a stamp: $OUT" ;; *) ok "resume, not native: carries on (cached detection never decompresses)" ;; esac
resume "$NOFRL"
case "$OUT" in *"native HDMI 2.1 kernel"*) bad "resume stood down on nofrl: $OUT" ;; *) ok "resume, nofrl release: carries on" ;; esac

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
