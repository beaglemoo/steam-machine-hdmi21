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
UNINSTALL=$HERE/../uninstall.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/modroot"

REL=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
cat > "$T/bin/uname" <<STUB
#!/bin/sh
case "\$1" in -r) echo $REL ;; *) exec /usr/bin/uname "\$@" ;; esac
STUB
printf '#!/bin/sh\necho 0\n' > "$T/bin/id"
for c in steamos-readonly depmod mkinitcpio; do
	printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"
done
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
	env PATH="$T/bin:$PATH" HDMI21_TEST_MODROOT="$T/modroot" bash "$UNINSTALL" "$@" > "$T/out" 2>&1 || RC=$?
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

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
