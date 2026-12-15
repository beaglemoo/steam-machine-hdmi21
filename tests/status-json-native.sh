#!/usr/bin/env bash
# Checks what `setup.sh status --json` says on a native HDMI 2.1 kernel: the
# native object, module.state "native", rebuild.state "not-needed", no
# mode_configured_differs, and that every key of the 1.1.1 schema is still
# there in the same place. The kernel release is a uname shim and the stamp that
# makes the kernel native (cached detection only, nothing is decompressed) is a
# file in a temporary install directory.
#
#   bash tests/status-json-native.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SETUP=$HERE/../setup.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/inst/out" "$T/home" "$T/empty" "$T/mp-on" "$T/mp-off" "$T/mod-patched" "$T/mod-stock"
printf 'O\n' > "$T/mod-patched/taint"
: > "$T/mod-stock/taint"

N73=7.3.5-valve1-1-neptune-73-gb34e3e1d99a9
NOFRL=7.2.15-valve1-nofrl2-1-neptune-72-g6733856ed39d

cat > "$T/bin/uname" <<'STUB'
#!/bin/sh
case "$1" in -r) echo "$STUB_UNAME" ;; *) exec /usr/bin/uname "$@" ;; esac
STUB
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
for a; do u=$a; done
if [ "$u" = "${STUB_ACTIVE_UNIT:-}" ]; then
	printf 'LoadState=loaded\nUnitFileState=\nActiveState=active\nSubState=running\nResult=success\n'
else
	printf 'LoadState=not-found\nUnitFileState=\nActiveState=inactive\nSubState=dead\nResult=success\n'
fi
STUB
chmod +x "$T/bin/uname" "$T/bin/systemctl"
echo 1026 > "$T/mp-on/dcfeaturemask"
echo 2 > "$T/mp-off/dcfeaturemask"
echo 'BOOT_IMAGE=/boot/vmlinuz quiet' > "$T/cmdline.plain"
echo 'BOOT_IMAGE=/boot/vmlinuz quiet amdgpu.dcfeaturemask=0x402' > "$T/cmdline.mask"
mkdir -p "$T/grubd"

fail=0
pass=0
ok() { pass=$((pass + 1)); printf 'ok      %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAILED  %s\n' "$1"; }
expect() { # name, want, got
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}

# run_status release [VAR=value ...] : writes $T/out.json, sets RC
run_status() {
	local rel=$1
	shift
	RC=0
	env STUB_UNAME="$rel" PATH="$T/bin:$PATH" HOME="$T/home" STATE_DIR="$T/home" \
		HDMI_FRL_TEST_CMDLINE="$T/cmdline.plain" HDMI_FRL_TEST_MODPARAM="$T/empty" \
		HDMI_FRL_TEST_GRUBD="$T/grubd" HDMI_FRL_TEST_SYSFS="$T/empty" HDMI_FRL_TEST_DEBUGFS="$T/empty" \
		"$@" bash "$SETUP" status --json --dir "$T/inst" > "$T/out.json" 2> "$T/err" || RC=$?
}
field() { # python expression on the parsed object d -> printed
	python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$T/out.json" "$1"
}
stamp() { printf 'module\nthe stock amdgpu module has the native code\n' > "$T/inst/out/amdgpu-$1.native"; }
unstamp() { rm -f "$T/inst/out"/*.native; }

# the configured mode is FRL (marker) while nothing runs it: the next reboot
# would change something on a build kernel
touch "$T/home/.hdmi-frl-enabled"

# --- a stamped native kernel ---------------------------------------------
stamp "$N73"
run_status "$N73"
expect "native: exits 0" 0 "$RC"
expect "native: detected" True "$(field 'd["native"]["detected"]')"
expect "native: source is the stamp" stamp "$(field 'd["native"]["source"]')"
expect "native: reason from the stamp" "the stock amdgpu module has the native code" "$(field 'd["native"]["reason"]')"
expect "native: module.state native" native "$(field 'd["module"]["state"]')"
expect "native: rebuild.state not-needed" not-needed "$(field 'd["rebuild"]["state"]')"
expect "native: no mode_configured_differs" "[]" "$(field 'd["reboot_reasons"]')"
expect "native: no reboot needed" False "$(field 'd["reboot_needed"]')"
expect "native: schema is still 1" 1 "$(field 'd["schema"]')"
expect "native: module.installed is false" False "$(field 'd["module"]["installed"]')"
expect "native: native follows kernel in the key order" "kernel native build" \
	"$(field '" ".join(list(d.keys())[list(d.keys()).index("kernel"):][:3])')"

# an active rebuild unit still reads running
run_status "$N73" STUB_ACTIVE_UNIT=hdmi-frl-rebuild
expect "native: a running rebuild unit is running" running "$(field 'd["rebuild"]["state"]')"

# --- not native ------------------------------------------------------------
unstamp
run_status "$N73"
expect "no stamp: not detected" False "$(field 'd["native"]["detected"]')"
expect "no stamp: source null" None "$(field 'd["native"]["source"]')"
expect "no stamp: reason null" None "$(field 'd["native"]["reason"]')"
expect "no stamp: module.state stock" stock "$(field 'd["module"]["state"]')"
expect "no stamp: rebuild.state idle" idle "$(field 'd["rebuild"]["state"]')"
expect "no stamp: mode_configured_differs is reported" "['mode_configured_differs']" "$(field 'd["reboot_reasons"]')"

stamp "$N73"
run_status "$NOFRL"
expect "a stamp for another release is ignored" False "$(field 'd["native"]["detected"]')"
touch "$T/home/.hdmi21-force-build"
run_status "$N73"
expect ".hdmi21-force-build turns the native state off" False "$(field 'd["native"]["detected"]')"
rm -f "$T/home/.hdmi21-force-build"
run_status "$N73" HDMI21_NATIVE=0
expect "HDMI21_NATIVE=0 turns the native state off" False "$(field 'd["native"]["detected"]')"
unstamp

# --- mode.running without a cmdline mask ----------------------------------
run_status "$N73" HDMI_FRL_TEST_MODPARAM="$T/mp-on"
expect "no cmdline mask, default mask 1026: running FRL" FRL "$(field 'd["mode"]["running"]')"
expect "no cmdline mask: cmdline_mask stays null" None "$(field 'd["mode"]["cmdline_mask"]')"
run_status "$N73" HDMI_FRL_TEST_MODPARAM="$T/mp-off"
expect "no cmdline mask, default mask 2: running TMDS" TMDS "$(field 'd["mode"]["running"]')"
run_status "$N73"
expect "no cmdline mask, no parameter file: running TMDS" TMDS "$(field 'd["mode"]["running"]')"
run_status "$N73" HDMI_FRL_TEST_CMDLINE="$T/cmdline.mask" HDMI_FRL_TEST_MODPARAM="$T/mp-off"
expect "a cmdline mask wins over the parameter" FRL "$(field 'd["mode"]["running"]')"
expect "cmdline mask is reported" 0x402 "$(field 'd["mode"]["cmdline_mask"]')"

# --- the grub drop-in comes from the test directory -------------------------
printf 'GRUB_CMDLINE_LINUX_DEFAULT="x"\n' > "$T/grubd/hdmi-frl.cfg"
run_status "$N73"
expect "dropin is read from HDMI_FRL_TEST_GRUBD" True "$(field 'd["mode"]["dropin"]')"
rm -f "$T/grubd/hdmi-frl.cfg"

# --- the override was removed but is still loaded ---------------------------
# The stand-down deletes the module file; the loaded one (out-of-tree taint) stays
# until the next boot, so the state is not "native" yet and a reboot is due.
stamp "$N73"
run_status "$N73" HDMI_FRL_TEST_MODSYS="$T/mod-patched"
expect "override still loaded: native is detected" True "$(field 'd["native"]["detected"]')"
expect "override still loaded: module.state is not native" patched-loaded "$(field 'd["module"]["state"]')"
expect "override still loaded: module.loaded" True "$(field 'd["module"]["loaded"]')"
expect "override still loaded: module.installed is false" False "$(field 'd["module"]["installed"]')"
expect "override still loaded: reboot reason" "['module_removed_still_loaded']" "$(field 'd["reboot_reasons"]')"
expect "override still loaded: reboot needed" True "$(field 'd["reboot_needed"]')"
expect "override still loaded: reboot reason in words" True "$(field '"still loaded" in d["reboot_reason"]')"
expect "override still loaded: rebuild.state stays not-needed" not-needed "$(field 'd["rebuild"]["state"]')"
run_status "$N73" HDMI_FRL_TEST_MODSYS="$T/mod-stock"
expect "stock module loaded: module.state native" native "$(field 'd["module"]["state"]')"
expect "stock module loaded: no reboot reasons" "[]" "$(field 'd["reboot_reasons"]')"
unstamp
run_status "$N73" HDMI_FRL_TEST_MODSYS="$T/mod-patched"
expect "not native, tainted module and no file: unchanged (stock)" stock "$(field 'd["module"]["state"]')"
expect "not native, tainted module and no file: no new reason" "['mode_configured_differs']" "$(field 'd["reboot_reasons"]')"

# --- every 1.1.1 key is still there, in place ------------------------------
stamp "$N73"
run_status "$N73"
shape=$(python3 -I - "$T/out.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
want = {
    "": ["schema", "version", "generated_at", "boot_id", "as_root", "install_dir", "state_dir", "installed",
         "kernel", "native", "build", "mode", "module", "display", "vrr", "allm", "units", "rebuild",
         "reboot_needed", "reboot_reasons", "reboot_reason", "tools", "warnings"],
    "native": ["detected", "source", "reason"],
    "build": ["module", "vermagic", "matches_kernel"],
    "mode": ["running", "cmdline_mask", "configured", "marker", "dropin", "consistent"],
    "module": ["installed", "installed_vermagic", "installed_matches_kernel", "resolves_to_updates", "loaded",
               "taint_o", "srcversion_match", "installed_after_boot", "state"],
    "display": ["connector", "connected", "current_mode", "max_pixel_clock_khz", "frl_modes_present",
                "sink_frl", "link", "pixel", "hdr", "content_type", "content_type_sent"],
    "vrr": ["capable", "range"],
    "allm": ["capable", "mode", "active", "driver_default", "configured"],
    "units": ["hdmi-frl-grub", "hdmi-frl-resume", "hdmi-frl-rebuild"],
    "rebuild": ["state", "last_line", "source_unit", "log_command"],
    "tools": ["modetest", "edid_decode", "journal_readable"],
}
bad = []
for path, keys in want.items():
    node = d if not path else d[path]
    if list(node.keys()) != keys:
        bad.append("%s: %s" % (path or "top", list(node.keys())))
print("ok" if not bad else "; ".join(bad))
PY
)
expect "all schema 1 keys are present in the same order" ok "$shape"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
