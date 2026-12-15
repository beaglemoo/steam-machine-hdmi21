#!/bin/sh
# Runs at boot from hdmi-frl-grub.service and re-asserts the HDMI mode chosen
# with hdmi-mode.sh after a SteamOS atomic update has replaced /etc and
# /lib/modules:
#   1. the grub drop-in and the amdgpu.dcfeaturemask=0x402 cmdline
#   2. the patched amdgpu module in /lib/modules/<running>/updates/
#   3. the ALLM grub drop-in chosen with hdmi-allm.sh, from its marker
#
# If the running kernel changed and no matching module has been built yet, the
# rebuild (build.sh, then install.sh) is started as a detached transient unit
# so that it does not hold up the boot. Follow it with
#   journalctl -fu hdmi-frl-rebuild
#
# Everything keys off the marker file $STATE_DIR/.hdmi-frl-enabled. No marker
# means TMDS was chosen: the drop-in is removed and nothing else happens. The
# ALLM drop-in follows its own marker, $STATE_DIR/.hdmi21-allm, in either mode.
#
# On a kernel whose stock amdgpu already does HDMI 2.1 (lib/native.sh) no module
# is built or kept: a leftover override is removed and the script stops before
# the module section. The drop-ins and markers stay, so a later SteamOS image
# that reverts native support (the nofrl builds) picks the setup straight up.
# The override is removed in TMDS mode too (hdmi-mode.sh tmds leaves it in place).
# The file $STATE_DIR/.hdmi21-force-build turns the native check off.
#
# Removing a leftover override is retried until it works:
# $OUT_DIR/amdgpu-<kernel>.native-cleanup-pending is written before uninstall.sh
# runs and deleted only when it succeeded, and while it exists a boot of that
# kernel runs uninstall.sh --resume again, even though the module file is gone by
# then (the initramfs may not be rebuilt yet). It is per kernel because
# uninstall.sh works on the running kernel only.
# A failed removal exits 6, so the unit shows as failed.
set -u

REPO_DIR=${HDMI_FRL_REPO:-$(cd -- "$(dirname -- "$0")/.." && pwd)}
STATE_DIR=${STATE_DIR:-/home/deck}
MARKER=$STATE_DIR/.hdmi-frl-enabled
# HDMI_FRL_TEST_GRUBD and HDMI21_TEST_MODROOT are test-only: the real paths are
# the defaults and nothing in the units sets them.
GRUBD=${HDMI_FRL_TEST_GRUBD:-/etc/default/grub.d}
DROPIN=$GRUBD/hdmi-frl.cfg
MASK=amdgpu.dcfeaturemask=0x402
ALLM_MARKER=$STATE_DIR/.hdmi21-allm
ALLM_DROPIN=$GRUBD/hdmi21-allm.cfg
K=$(uname -r)
TARGET=${HDMI21_TEST_MODROOT:-/lib/modules}/$K/updates/amdgpu.ko.zst
MODULE=$REPO_DIR/out/amdgpu-$K.ko.zst
OUT_DIR=$REPO_DIR/out
NATIVE_LIB=$REPO_DIR/lib/native.sh
PENDING=$OUT_DIR/amdgpu-$K.native-cleanup-pending

# A transient rebuild unit is a fresh process, so the override has to be set here.
if [ -f "$STATE_DIR/.hdmi21-force-build" ]; then HDMI21_NATIVE=0; export HDMI21_NATIVE; fi

log() { echo "hdmi-frl: $*"; }

vermagic_ok() {
	[ -f "$1" ] || return 1
	v=$(modinfo -F vermagic "$1" 2>/dev/null | awk '{print $1}')
	[ "$v" = "$K" ]
}

# Remember that this kernel is native so the status JSON and the resume unit can
# tell without decompressing the module. Owned by whoever owns the checkout.
record_native() {
	if [ "$HDMI21_NATIVE_SOURCE" = stamp ] || [ "$HDMI21_NATIVE_SOURCE" = override ]; then return 0; fi
	if hdmi21_native_stamp "$OUT_DIR" "$HDMI21_NATIVE_SOURCE" "$HDMI21_NATIVE_REASON"; then
		owner=$(stat -c %u:%g "$REPO_DIR" 2>/dev/null || true)
		if [ -n "$owner" ] && [ "$owner" != 0:0 ]; then
			chown "$owner" "$OUT_DIR" "$OUT_DIR/amdgpu-$K.native" 2>/dev/null || true
		fi
	else
		log "could not write the native stamp in $OUT_DIR"
	fi
}

# Sets NATIVE_RC: 0 when the running kernel is native, anything else when it is
# not or cannot be told (callers carry on as before). Quiet when the lib is gone.
native_check() {
	NATIVE_RC=2
	[ -r "$NATIVE_LIB" ] || return 0
	# shellcheck disable=SC1090
	. "$NATIVE_LIB"
	NATIVE_RC=0
	hdmi21_native_detect full "$OUT_DIR" || NATIVE_RC=$?
}

# The running kernel is native: nothing is built and a leftover override of ours
# goes. Used in both modes, since hdmi-mode.sh tmds removes only the drop-in and
# the marker and leaves the override in place. Exits 6 when the removal fails.
native_standdown() {
	log "native HDMI 2.1 in $K ($HDMI21_NATIVE_REASON), not rebuilding"
	record_native
	if [ -f "$TARGET" ] || [ -f "$PENDING" ]; then
		if [ -f "$PENDING" ]; then
			log "finishing the earlier removal of the patched amdgpu override"
		else
			log "removing the patched amdgpu override $TARGET"
		fi
		# written first and kept until uninstall.sh has succeeded: it deletes
		# the module before it rebuilds the initramfs, so a failure in between
		# leaves no $TARGET behind to tell the next boot about it
		mkdir -p "$OUT_DIR" 2>/dev/null || true
		: > "$PENDING" 2>/dev/null || log "could not write $PENDING, a failed removal will not be retried"
		if "$REPO_DIR/uninstall.sh" --resume; then
			rm -f "$PENDING"
		else
			log "ERROR uninstall.sh failed, the override is not fully removed; retrying at the next boot"
			exit 6
		fi
	fi
}

do_rebuild() {
	log "rebuilding the patched amdgpu module for $K"
	rc=0
	"$REPO_DIR/build.sh" || rc=$?
	if [ "$rc" = 10 ]; then
		log "build.sh found native HDMI 2.1 in $K, nothing to rebuild"
		if [ -r "$NATIVE_LIB" ]; then
			# shellcheck disable=SC1090
			. "$NATIVE_LIB"
			nrc=0
			hdmi21_native_detect full "$OUT_DIR" || nrc=$?
			[ "$nrc" != 0 ] || record_native
		fi
		exit 0
	fi
	if [ "$rc" != 0 ]; then log "ERROR build.sh failed"; exit 1; fi
	if ! "$REPO_DIR/install.sh"; then log "ERROR install.sh failed"; exit 1; fi
	log "rebuild complete, reboot to load the patched module"
}

if [ "${1:-}" = "rebuild" ]; then
	do_rebuild
	exit 0
fi

# --- ALLM drop-in ---------------------------------------------------------
if [ -f "$ALLM_MARKER" ]; then
	if [ ! -f "$ALLM_DROPIN" ]; then
		if STATE_DIR=$STATE_DIR "$REPO_DIR/hdmi-allm.sh" restore >/dev/null; then
			log "ALLM drop-in was missing, recreated from the marker"
		else
			log "ALLM drop-in was missing and could not be recreated"
		fi
	fi
elif [ -f "$ALLM_DROPIN" ]; then
	rm -f "$ALLM_DROPIN"
	update-grub
	log "ALLM marker absent, removed stale grub drop-in"
fi

# --- marker ---------------------------------------------------------------
if [ ! -f "$MARKER" ]; then
	if [ -f "$DROPIN" ]; then
		rm -f "$DROPIN"
		update-grub
		log "marker absent, removed stale grub drop-in"
	fi
	# a native kernel does not need the override in either mode; only look when
	# there is one to remove (the module is not unpacked on every TMDS boot)
	if [ -f "$TARGET" ] || [ -f "$PENDING" ]; then
		native_check
		if [ "$NATIVE_RC" = 0 ]; then native_standdown; fi
	fi
	log "TMDS mode configured, nothing to do"
	exit 0
fi

# --- grub -----------------------------------------------------------------
if [ ! -f "$DROPIN" ]; then
	STATE_DIR=$STATE_DIR "$REPO_DIR/hdmi-mode.sh" frl
	log "grub drop-in was missing, recreated"
elif ! grep -q "$MASK" /proc/cmdline; then
	log "FRL mask missing from the cmdline, regenerating grub (applies next reboot)"
	update-grub
else
	log "FRL mask present"
fi

# --- native HDMI 2.1 ------------------------------------------------------
native_check
if [ "$NATIVE_RC" = 0 ]; then
	native_standdown
	exit 0
fi
if [ ! -r "$NATIVE_LIB" ]; then
	log "$NATIVE_LIB is missing, cannot tell whether $K is native; carrying on as before"
fi

# --- patched amdgpu module ------------------------------------------------
if vermagic_ok "$TARGET"; then
	log "patched amdgpu override present for $K"
	exit 0
fi

if vermagic_ok "$MODULE"; then
	log "installing prebuilt module $MODULE"
	"$REPO_DIR/install.sh" || log "ERROR install.sh failed"
	exit 0
fi

log "no module for $K, starting a detached rebuild"
if command -v systemd-run >/dev/null 2>&1; then
	systemd-run --collect --unit=hdmi-frl-rebuild \
		--description="Rebuild the patched amdgpu module for $K" \
		--property=TimeoutStartSec=0 \
		--setenv=HDMI_FRL_REPO="$REPO_DIR" \
		--setenv=STATE_DIR="$STATE_DIR" \
		"$REPO_DIR/selfheal/hdmi-frl-selfheal.sh" rebuild \
		|| { log "systemd-run failed, rebuilding inline"; do_rebuild; }
else
	do_rebuild
fi
