#!/usr/bin/env bash
# Tests uninstall.sh --resume: after an interrupted removal the module file is
# gone but the initramfs was not rebuilt, and a plain run then stops at "not
# installed". --resume must still run depmod and mkinitcpio, and must be
# harmless when the file is still there. uname, id, steamos-readonly, depmod
# and mkinitcpio are PATH shims that record their calls; the modules root is
# temporary. No root and no SteamOS needed.
#
#   bash tests/uninstall-resume.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# a copy in a fake checkout: the script looks for its pending-cleanup marker in
# out/ next to itself
mkdir -p "$T/bin" "$T/modroot" "$T/repo/out"
cp "$HERE/../uninstall.sh" "$T/repo/"
UNINSTALL=$T/repo/uninstall.sh

REL=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
cat > "$T/bin/uname" <<STUB
#!/bin/sh
case "\$1" in -r) echo $REL ;; *) exec /usr/bin/uname "\$@" ;; esac
STUB
printf '#!/bin/sh\necho 0\n' > "$T/bin/id"
for c in steamos-readonly depmod mkinitcpio; do
	# $T/mkinitcpio.rc, when present, is the exit code of mkinitcpio
	printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"
done
# shellcheck disable=SC2016 # the shim expands $(cat ...) itself
printf 'exit $(cat "%s/mkinitcpio.rc" 2>/dev/null || echo 0)\n' "$T" >> "$T/bin/mkinitcpio"
# GNU rmdir --ignore-fail-on-non-empty (the BSD rmdir on macOS has no such flag)
cat > "$T/bin/rmdir" <<'STUB'
#!/bin/sh
for a; do d=$a; done
/bin/rmdir "$d" 2>/dev/null || true
STUB
chmod +x "$T/bin/"*

fail=0
pass=0
ok() { pass=$((pass + 1)); printf 'ok      %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAILED  %s\n' "$1"; }
expect() { # name, want, got
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}
called() { grep -c "^$1" "$T/calls" 2>/dev/null || true; }

run() { # args... : sets RC
	RC=0
	: > "$T/calls"
	# shellcheck disable=SC2086 # RUN_ENV is a few VAR=value words or empty
	env PATH="$T/bin:$PATH" HDMI21_TEST_MODROOT="$T/modroot" ${RUN_ENV:-} bash "$UNINSTALL" "$@" > "$T/out" 2>&1 || RC=$?
}
UPD=$T/modroot/$REL/updates

# the file is gone: a plain run does nothing, --resume finishes the job
rm -rf "$T/modroot"; mkdir -p "$T/modroot/$REL"
run
expect "file gone, plain run: exits 0" 0 "$RC"
expect "file gone, plain run: no mkinitcpio" 0 "$(called mkinitcpio)"
run --resume
expect "file gone, --resume: exits 0" 0 "$RC"
expect "file gone, --resume: depmod runs" 1 "$(called depmod)"
expect "file gone, --resume: mkinitcpio runs" 1 "$(called mkinitcpio)"

# the file is there: --resume removes it like a plain run
mkdir -p "$UPD"; : > "$UPD/amdgpu.ko.zst"
run --resume
expect "file present, --resume: exits 0" 0 "$RC"
expect "file present, --resume: the file is removed" no "$([ -f "$UPD/amdgpu.ko.zst" ] && echo yes || echo no)"
expect "file present, --resume: the empty updates directory is removed" no "$([ -d "$UPD" ] && echo yes || echo no)"
expect "file present, --resume: mkinitcpio runs" 1 "$(called mkinitcpio)"

mkdir -p "$UPD"; : > "$UPD/amdgpu.ko.zst"
run
expect "file present, plain run: mkinitcpio runs" 1 "$(called mkinitcpio)"

# --resume with no updates directory at all (rmdir on a missing path would fail)
rm -rf "$T/modroot"; mkdir -p "$T/modroot/$REL"
run --resume
expect "no updates directory, --resume: exits 0" 0 "$RC"

# a stand-down that deleted the module but did not finish leaves the marker; a
# later plain run (setup.sh uninstall) must finish the job, not return early
MARK=$T/repo/out/amdgpu-$REL.native-cleanup-pending
rm -rf "$T/modroot"; mkdir -p "$T/modroot/$REL"
: > "$MARK"
run
expect "pending marker, file gone, plain run: exits 0" 0 "$RC"
expect "pending marker, file gone, plain run: depmod runs" 1 "$(called depmod)"
expect "pending marker, file gone, plain run: mkinitcpio runs" 1 "$(called mkinitcpio)"
expect "pending marker, file gone, plain run: the marker is removed" no "$([ -e "$MARK" ] && echo yes || echo no)"

: > "$MARK"
echo 1 > "$T/mkinitcpio.rc"
run
expect "pending marker, mkinitcpio fails: exits non-zero" 1 "$RC"
expect "pending marker, mkinitcpio fails: the marker stays" yes "$([ -e "$MARK" ] && echo yes || echo no)"
rm -f "$T/mkinitcpio.rc"

run --dry-run
expect "pending marker, dry run: the marker stays" yes "$([ -e "$MARK" ] && echo yes || echo no)"
expect "pending marker, dry run: nothing is run" 0 "$(called mkinitcpio)"

# the marker belongs to one kernel
rm -f "$MARK"; : > "$T/repo/out/amdgpu-6.1.0-other.native-cleanup-pending"
run
expect "marker of another kernel: plain run does nothing" 0 "$(called mkinitcpio)"
expect "marker of another kernel: it stays" yes "$([ -e "$T/repo/out/amdgpu-6.1.0-other.native-cleanup-pending" ] && echo yes || echo no)"
rm -f "$T/repo/out/amdgpu-6.1.0-other.native-cleanup-pending"

# HDMI_FRL_REPO says where the install is when setup.sh runs from a download
mkdir -p "$T/install/out"
: > "$T/install/out/amdgpu-$REL.native-cleanup-pending"
RUN_ENV="HDMI_FRL_REPO=$T/install" run
RUN_ENV=''
expect "marker in HDMI_FRL_REPO: mkinitcpio runs" 1 "$(called mkinitcpio)"
expect "marker in HDMI_FRL_REPO: the marker is removed" no "$([ -e "$T/install/out/amdgpu-$REL.native-cleanup-pending" ] && echo yes || echo no)"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
