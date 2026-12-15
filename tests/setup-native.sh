#!/usr/bin/env bash
# Runs `setup.sh install` and `setup.sh status` end to end against a fake
# checkout on a native HDMI 2.1 kernel: the real setup.sh, lib/native.sh,
# hdmi-mode.sh, hdmi-allm.sh and selfheal/hdmi-frl-selfheal.sh sit next to stub
# build.sh, install.sh, uninstall.sh and setup-selfheal.sh that only record that
# they ran. sudo, systemctl, passwd, uname, update-grub and systemd-run are PATH
# shims (the sudo shim resets the environment like the real one), the stock
# module is a few fake bytes under a temporary modules root and the install
# location is under a temporary directory. No root and no SteamOS needed.
#
#   bash tests/setup-native.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$HERE/..
T=$(cd -- "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$T"' EXIT

N73=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
NOFRL=7.2.15-valve1-nofrl2-1-neptune-72-g6733856ed39d

SRC=$T/src
HOMES=$T/home
H=$HOMES/deck
M=$T/modroot
G=$T/grubd
UNIT=$T/unit
mkdir -p "$SRC/lib" "$SRC/selfheal" "$SRC/patches" "$T/bin" "$H" "$G" "$M" "$T/empty"
cp "$ROOT/setup.sh" "$ROOT/VERSION" "$ROOT/hdmi-mode.sh" "$ROOT/hdmi-allm.sh" "$SRC/"
cp "$ROOT/lib/native.sh" "$SRC/lib/"
cp "$ROOT/selfheal/hdmi-frl-selfheal.sh" "$ROOT/selfheal/hdmi-frl-resume.sh" "$SRC/selfheal/"
# shellcheck disable=SC1090,SC1091
. "$ROOT/lib/native.sh"
MARKERS=$HDMI21_NATIVE_MARKERS

# $T/uninstall.rc, when present, is the exit code of uninstall.sh (the sudo shim
# wipes the environment, so a file is the only way to reach it)
for s in build install uninstall; do
	# shellcheck disable=SC2016 # the stub expands $* and the rc file itself
	printf '#!/bin/sh\necho "%s.sh $*" >> "%s/calls"\nexit $(cat "%s/%s.rc" 2>/dev/null || echo 0)\n' "$s" "$T" "$T" "$s" > "$SRC/$s.sh"
done
# uninstall.sh also records the install dir it was handed, to tell a dry run that
# forgot HDMI_FRL_REPO from the real one
cat > "$SRC/uninstall.sh" <<STUB
#!/bin/sh
echo "uninstall.sh \$*" >> "$T/calls"
echo "uninstall-repo \${HDMI_FRL_REPO:-unset}" >> "$T/calls"
exit \$(cat "$T/uninstall.rc" 2>/dev/null || echo 0)
STUB
# the unit installer: record which checkout it ran from, so a stand-down that
# went to the wrong directory shows
cat > "$SRC/setup-selfheal.sh" <<STUB
#!/bin/sh
echo "setup-selfheal.sh from \$(cd "\$(dirname "\$0")" && pwd -P)" >> "$T/calls"
STUB
chmod +x "$SRC"/*.sh
echo 'p' > "$SRC/patches/0001-x.patch"

cat > "$T/bin/uname" <<STUB
#!/bin/sh
case "\$1" in -r) cat "$T/release" ;; *) exec /usr/bin/uname "\$@" ;; esac
STUB
# sudo: record, then run the command with a clean environment as the real one does
cat > "$T/bin/sudo" <<STUB
#!/bin/sh
echo "sudo \$*" >> "$T/calls"
if [ "\$1" = -n ]; then shift; fi
if [ "\$1" = -v ]; then exit 0; fi
exec env -i PATH="\$PATH" "\$@"
STUB
cat > "$T/bin/passwd" <<STUB
#!/bin/sh
echo "tester \$(cat "$T/pwstate") 2026-01-01 0 99999 7 -1"
STUB
for c in systemctl journalctl; do printf '#!/bin/sh\nexit 1\n' > "$T/bin/$c"; done
for c in update-grub systemd-run; do
	printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"
done
chmod +x "$T/bin/"*
printf 'ID=steamos\n' > "$T/os-release"
: > "$T/cmdline"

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
expect_not_in() { # name, needle, haystack
	case "$3" in *"$2"*) bad "$1 ('$2' is in: $3)" ;; *) ok "$1" ;; esac
}
called() { grep -c "^$1" "$T/calls" 2>/dev/null || true; }
exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }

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

# a clean world: no install, no unit, no stamp, the FRL marker and drop-in set
reset() {
	rm -rf "$HOMES" "$M" "$G" "$UNIT" "$T/calls" "$T/log"
	mkdir -p "$H" "$M" "$G"
	: > "$T/calls"
	echo "$1" > "$T/release"
	echo P > "$T/pwstate"
	touch "$H/.hdmi-frl-enabled"
	printf '# managed\n' > "$G/hdmi-frl.cfg"
}
# an install that was made into $1 (a unit pointing at it, the installer's marker)
mkinstall() {
	mkdir -p "$1/out"
	cp -R "$SRC/." "$1/"
	echo 1.1.1 > "$1/.installed-by-setup"
	printf '[Service]\nEnvironment=HDMI_FRL_REPO=%s\nEnvironment=STATE_DIR=%s\n' "$1" "$H" > "$UNIT"
}

# run_setup args... : runs the fake checkout's setup.sh, sets OUT and RC.
# VAR=value words in SETUP_ENV are added to the environment.
run_setup() {
	RC=0
	# shellcheck disable=SC2086 # SETUP_ENV is a few VAR=value words
	OUT=$(env PATH="$T/bin:$PATH" HOME="$H" USER=tester HDMI21_LOG="$T/log" \
		HDMI21_TEST_UNIT_PATH="$UNIT" HDMI21_TEST_OS_RELEASE="$T/os-release" HDMI21_TEST_HOME_ROOT="$HOMES" \
		HDMI21_TEST_MODROOT="$M" HDMI_FRL_TEST_GRUBD="$G" HDMI_FRL_TEST_CMDLINE="$T/cmdline" \
		HDMI_FRL_TEST_MODPARAM="$T/empty" ${SETUP_ENV:-} \
		bash "$SRC/setup.sh" "$@" 2>&1 < /dev/null) || RC=$?
}

# --- the self-heal run by the stand-down sees the same override -----------------
# sudo resets the environment, so an HDMI21_NATIVE=1 given to setup.sh has to be
# passed on by name or the self-heal decides "not native" and starts a rebuild.
reset "$N73"
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV=HDMI21_NATIVE=1 run_setup install --yes
expect "override, existing install: exits 5" 5 "$RC"
expect_in "override: setup says it stands down" "native HDMI 2.1" "$OUT"
expect_in "override: the self-heal agrees it is native" "hdmi-frl: native HDMI 2.1 in $N73" "$OUT"
expect_not_in "override: the self-heal does not rebuild" "rebuilding the patched amdgpu module" "$OUT"
expect "override: no systemd-run" 0 "$(called systemd-run)"
expect "override: no build.sh" 0 "$(called build.sh)"
expect "override: no stamp written for a one-off override" no "$(exists "$H/steam-machine-hdmi21/out/amdgpu-$N73.native")"
expect "override: the marker is kept" yes "$(exists "$H/.hdmi-frl-enabled")"
expect "override: the grub drop-in is kept" yes "$(exists "$G/hdmi-frl.cfg")"

# the same through the stock module under a test modules root
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup install --yes
expect "module, existing install: exits 5" 5 "$RC"
expect_in "module: the self-heal agrees it is native" "hdmi-frl: native HDMI 2.1 in $N73" "$OUT"
expect "module: no systemd-run" 0 "$(called systemd-run)"
expect "module: the self-heal stamped the kernel" module "$(sed -n 1p "$H/steam-machine-hdmi21/out/amdgpu-$N73.native" 2>/dev/null || true)"

# --- a failed removal of the override is a failure, not "not needed" ----------
reset "$N73"; mkmod "$N73" 4
mkdir -p "$M/$N73/updates"; : > "$M/$N73/updates/amdgpu.ko.zst"
mkinstall "$H/steam-machine-hdmi21"
echo 1 > "$T/uninstall.rc"
SETUP_ENV='' run_setup install --yes
expect "uninstall.sh fails during the stand-down: exits 1, not 5" 1 "$RC"
expect_in "uninstall.sh fails during the stand-down: says the override could not be removed" "could not be removed" "$OUT"
expect "uninstall.sh fails during the stand-down: the retry marker is kept" yes "$(exists "$H/steam-machine-hdmi21/out/amdgpu-$N73.native-cleanup-pending")"
rm -f "$T/uninstall.rc"
SETUP_ENV='' run_setup install --yes
expect "the retry works: exits 5" 5 "$RC"
expect "the retry works: the marker is removed" no "$(exists "$H/steam-machine-hdmi21/out/amdgpu-$N73.native-cleanup-pending")"

# a self-heal that exits 0 but leaves the pending marker for this kernel has not
# finished the removal either: not "not needed"
mkdir -p "$T/real"; cp "$SRC/selfheal/hdmi-frl-selfheal.sh" "$T/real/"
cat > "$SRC/selfheal/hdmi-frl-selfheal.sh" <<'STUB'
#!/bin/sh
mkdir -p "$HDMI_FRL_REPO/out"
: > "$HDMI_FRL_REPO/out/amdgpu-$(uname -r).native-cleanup-pending"
exit 0
STUB
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup install --yes
expect "self-heal leaves the marker: exits 1, not 5" 1 "$RC"
expect_in "self-heal leaves the marker: says the removal is not finished" "not finished" "$OUT"
# another kernel's marker is not this kernel's problem
cat > "$SRC/selfheal/hdmi-frl-selfheal.sh" <<'STUB'
#!/bin/sh
mkdir -p "$HDMI_FRL_REPO/out"
: > "$HDMI_FRL_REPO/out/amdgpu-6.1.0-other.native-cleanup-pending"
exit 0
STUB
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup install --yes
expect "self-heal leaves another kernel's marker: still exits 5" 5 "$RC"
cp "$T/real/hdmi-frl-selfheal.sh" "$SRC/selfheal/"

# --- setup.sh uninstall finishes a half done stand-down ----------------------------
# uninstall.sh has to look in the install the unit points at (that is where the
# self-heal keeps its marker), which need not be the directory setup.sh runs from.
# If it fails, the units and the install stay so the retry still works.
# the real hdmi-mode.sh and hdmi-allm.sh want root, which the sudo shim is not
mkdir -p "$T/real"; cp "$SRC/hdmi-mode.sh" "$SRC/hdmi-allm.sh" "$T/real/"
for s in hdmi-mode hdmi-allm; do printf '#!/bin/sh\nexit 0\n' > "$SRC/$s.sh"; done
reset "$N73"
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup uninstall --yes --no-reboot
expect "uninstall: exits 0" 0 "$RC"
expect "uninstall: uninstall.sh is told where the install is" 1 \
	"$(called "sudo env HDMI_FRL_REPO=$H/steam-machine-hdmi21 bash $SRC/uninstall.sh")"
expect "uninstall: the units are removed" 1 "$(called "sudo bash $SRC/setup-selfheal.sh --remove")"
reset "$N73"
mkinstall "$H/steam-machine-hdmi21"
echo 1 > "$T/uninstall.rc"
SETUP_ENV='' run_setup uninstall --yes --no-reboot
expect "uninstall, uninstall.sh fails: exits non-zero" 1 "$([ "$RC" != 0 ] && echo 1 || echo 0)"
expect "uninstall, uninstall.sh fails: the units are not removed" 0 "$(called "sudo bash $SRC/setup-selfheal.sh --remove")"
expect "uninstall, uninstall.sh fails: the install stays" yes "$(exists "$H/steam-machine-hdmi21/out")"
rm -f "$T/uninstall.rc"
# the dry run hands uninstall.sh the same install dir, or it misses a pending
# cleanup marker there and previews something else than the real run does
reset "$N73"
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup uninstall --dry-run --yes --no-reboot
expect "uninstall --dry-run: uninstall.sh ran with --dry-run" 1 "$(called 'uninstall.sh --dry-run')"
expect "uninstall --dry-run: uninstall.sh is told where the install is" 1 \
	"$(called "uninstall-repo $H/steam-machine-hdmi21")"
cp "$T/real/hdmi-mode.sh" "$T/real/hdmi-allm.sh" "$SRC/"

# --- an install made with --dir is found again without --dir -----------------
# The unit's HDMI_FRL_REPO says where the install is; running the one-liner again
# without --dir must upgrade (or stand down) that copy, not make a second one in
# the default location and repoint the unit at it.
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/mydir"
SETUP_ENV='' run_setup install --yes
expect "custom dir, native: exits 5" 5 "$RC"
expect_in "custom dir, native: says where it upgrades" "existing install in $H/mydir" "$OUT"
expect "custom dir, native: no copy in the default location" no "$(exists "$H/steam-machine-hdmi21")"
expect "custom dir, native: the units are refreshed from the custom dir" 1 \
	"$(grep -c "^setup-selfheal.sh from $H/mydir\$" "$T/calls" || true)"
expect "custom dir, native: the upgrade reached the custom dir" yes "$(exists "$H/mydir/lib/native.sh")"

# an explicit --dir still wins
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/mydir"
SETUP_ENV='' run_setup install --yes --dir "$H/elsewhere"
expect "--dir given: exits 5" 5 "$RC"
expect "--dir given: goes where it was told" yes "$(exists "$H/elsewhere/lib/native.sh")"
expect_not_in "--dir given: no upgrade of the other install" "existing install in" "$OUT"

# the unit in the default location is just the default
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup install --yes
expect "default dir: exits 5" 5 "$RC"
expect_not_in "default dir: no relocation message" "existing install in" "$OUT"

# a unit that points outside the allowed root is ignored, not trusted
reset "$N73"; mkmod "$N73" 4
mkinstall "$H/mydir"
sed -i.bak "s|=$H/mydir|=/opt/x|" "$UNIT"
SETUP_ENV='' run_setup install --yes
expect_not_in "unit outside the home root: not used" "existing install in" "$OUT"

# the same code path decides for a kernel that is not native (dry run: nothing
# is copied, the log says where it would go)
reset "$NOFRL"; mkmod "$NOFRL" 0
mkinstall "$H/mydir"
SETUP_ENV='' run_setup install --dry-run --yes
expect_in "custom dir, build kernel: upgrades the existing install" "would upgrade $H/mydir from" "$OUT"
expect "custom dir, build kernel: no copy in the default location" no "$(exists "$H/steam-machine-hdmi21")"

# --- a user with no sudo password -------------------------------------------
# A fresh install on a native kernel runs nothing as root, so the missing
# password must not stop it; everything that does use sudo still asks for one.
reset "$N73"; mkmod "$N73" 4
echo NP > "$T/pwstate"
SETUP_ENV='' run_setup install --yes
expect "no password, fresh install on a native kernel: exits 5" 5 "$RC"
expect_in "no password, fresh install on a native kernel: explains" "not needed" "$OUT"
expect "no password, fresh install on a native kernel: nothing copied" no "$(exists "$H/steam-machine-hdmi21")"
expect "no password, fresh install on a native kernel: no sudo" 0 "$(called sudo)"

reset "$N73"; mkmod "$N73" 4
echo NP > "$T/pwstate"
mkinstall "$H/steam-machine-hdmi21"
SETUP_ENV='' run_setup install --yes
expect "no password, existing install on a native kernel: exits 3" 3 "$RC"
expect_in "no password, existing install on a native kernel: says to set one" "No password is set" "$OUT"
expect "no password, existing install on a native kernel: no sudo" 0 "$(called sudo)"

reset "$NOFRL"; mkmod "$NOFRL" 0
echo NP > "$T/pwstate"
SETUP_ENV='' run_setup install --yes
expect "no password, fresh install on a build kernel: exits 3" 3 "$RC"
expect "no password, fresh install on a build kernel: nothing copied" no "$(exists "$H/steam-machine-hdmi21")"

reset "$N73"; mkmod "$N73" 4
echo L > "$T/pwstate"
SETUP_ENV='' run_setup uninstall --yes
expect "locked password, uninstall: still exits 3" 3 "$RC"
SETUP_ENV='' run_setup allm always-on --yes
expect "locked password, allm: still exits 3" 3 "$RC"

# the platform check still comes first and does not need a password
reset "$N73"; mkmod "$N73" 4
printf 'ID=arch\n' > "$T/os-release"
SETUP_ENV='' run_setup install --yes
expect "not SteamOS: exits 3" 3 "$RC"
printf 'ID=steamos\n' > "$T/os-release"

# --- plain `status` and the helpers it calls agree ------------------------------
# A native kernel that has no stamp yet (the self-heal has not run): full
# detection reads the module, and the helpers must be told, not re-detect from
# the release name alone. With no mask on the cmdline the module default decides
# the running mode, so FRL is on.
mkdir -p "$T/mp-on" "$T/mp-off"
echo 1026 > "$T/mp-on/dcfeaturemask"
echo 2 > "$T/mp-off/dcfeaturemask"
echo 'BOOT_IMAGE=/boot/vmlinuz quiet' > "$T/cmdline.plain"
echo 'BOOT_IMAGE=/boot/vmlinuz quiet amdgpu.dcfeaturemask=0x402' > "$T/cmdline.mask"
line() { printf '%s\n' "$OUT" | grep "^$1" | head -1; }

reset "$N73"; mkmod "$N73" 4
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.plain HDMI_FRL_TEST_MODPARAM=$T/mp-on" run_setup status --dir "$H/steam-machine-hdmi21"
expect "native, no stamp: status exits 0" 0 "$RC"
expect_in "native, no stamp: native yes" "native      yes: the stock amdgpu module has the native HDMI 2.1 code (4 of 4 markers)" "$(line native)"
expect "native, no stamp: one pair of parentheses in the native line" 1 "$(line native | tr -cd '(' | wc -c | tr -d ' ')"
expect "native, no stamp: hdmi-mode agrees on the module" "amdgpu: stock module with native HDMI 2.1 (VRR over FRL works)" "$(line amdgpu)"
expect "native, no stamp: the default mask means FRL is running" "running: FRL" "$(line running:)"
expect_in "native, no stamp: hdmi-allm agrees" "allm running: native kernel" "$OUT"
expect_not_in "native, no stamp: no TMDS verdict from the helper" "running: TMDS" "$OUT"
expect_not_in "native, no stamp: the helper does not call the module stock-only" "no VRR on an FRL link" "$OUT"

# the stand-down removed the override but the patched module is still loaded
mkdir -p "$T/modsys-patched" "$T/modsys-stock"
printf 'O\n' > "$T/modsys-patched/taint"
: > "$T/modsys-stock/taint"
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.plain HDMI_FRL_TEST_MODPARAM=$T/mp-on HDMI_FRL_TEST_MODSYS=$T/modsys-patched" run_setup status --dir "$H/steam-machine-hdmi21"
expect_in "native, override still loaded: status says to reboot" "still loaded; reboot to load the stock native module" "$(line module)"
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.plain HDMI_FRL_TEST_MODPARAM=$T/mp-on HDMI_FRL_TEST_MODSYS=$T/modsys-stock" run_setup status --dir "$H/steam-machine-hdmi21"
expect_not_in "native, stock module loaded: no reboot line" "still loaded" "$OUT"

# a native kernel booted with an explicit mask that has no FRL bit runs TMDS
echo 'quiet amdgpu.dcfeaturemask=0x2' > "$T/cmdline.low"
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.low HDMI_FRL_TEST_MODPARAM=$T/mp-on" run_setup status --dir "$H/steam-machine-hdmi21"
expect "explicit mask without the FRL bit beats the module default" "running: TMDS" "$(line running:)"

# not native: the module has no markers and the default mask has no FRL bit
reset "$NOFRL"; mkmod "$NOFRL" 0
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.plain HDMI_FRL_TEST_MODPARAM=$T/mp-off" run_setup status --dir "$H/steam-machine-hdmi21"
expect "build kernel: native no" "native      no" "$(line native)"
expect "build kernel: hdmi-mode says stock" "amdgpu: stock module (no VRR on an FRL link)" "$(line amdgpu)"
expect "build kernel: no mask means TMDS" "running: TMDS" "$(line running:)"
expect_in "build kernel: hdmi-allm does not claim native" "allm running: patched module not loaded" "$OUT"
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.mask HDMI_FRL_TEST_MODPARAM=$T/mp-off" run_setup status --dir "$H/steam-machine-hdmi21"
expect "build kernel: the cmdline mask means FRL" "running: FRL" "$(line running:)"

# a helper that would otherwise detect native on its own is overruled when the
# full detection says no (HDMI21_NATIVE=0 in the stamp-less, module-less case)
reset "$N73"
mkdir -p "$H/steam-machine-hdmi21/out"
printf 'module\nfake\n' > "$H/steam-machine-hdmi21/out/amdgpu-$N73.native"
SETUP_ENV="HDMI_FRL_TEST_CMDLINE=$T/cmdline.plain HDMI_FRL_TEST_MODPARAM=$T/mp-on" run_setup status --dir "$H/steam-machine-hdmi21"
expect_in "stamped: native yes" "native      yes: fake" "$(line native)"
expect "stamped: hdmi-mode agrees" "amdgpu: stock module with native HDMI 2.1 (VRR over FRL works)" "$(line amdgpu)"

# --- hdmi-mode.sh alone, under dash, on the effective mask ------------------------
mode_status() { # cmdline-file modparam-dir [VAR=value ...]
	local c=$1 m=$2
	shift 2
	env PATH="$T/bin:$PATH" STATE_DIR="$H" HDMI_FRL_TEST_CMDLINE="$c" HDMI_FRL_TEST_MODPARAM="$m" "$@" \
		dash "$ROOT/hdmi-mode.sh" status 2>&1 | sed -n 1p
}
if command -v dash > /dev/null 2>&1; then
	expect "hdmi-mode (dash): cmdline mask 0x402" "running: FRL" "$(mode_status "$T/cmdline.mask" "$T/mp-off")"
	expect "hdmi-mode (dash): no cmdline mask, default 1026" "running: FRL" "$(mode_status "$T/cmdline.plain" "$T/mp-on")"
	expect "hdmi-mode (dash): no cmdline mask, default 2" "running: TMDS" "$(mode_status "$T/cmdline.plain" "$T/mp-off")"
	expect "hdmi-mode (dash): cmdline 0x2 over default 1026" "running: TMDS" "$(mode_status "$T/cmdline.low" "$T/mp-on")"
	expect "hdmi-mode (dash): no module parameter at all" "running: TMDS" "$(mode_status "$T/cmdline.plain" "$T/empty")"
	echo 'quiet amdgpu.dcfeaturemask=junk' > "$T/cmdline.junk"
	expect "hdmi-mode (dash): a junk mask is not FRL and does not abort" "running: TMDS" "$(mode_status "$T/cmdline.junk" "$T/mp-on")"
else
	printf 'skipped hdmi-mode under dash (no dash)\n'
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
