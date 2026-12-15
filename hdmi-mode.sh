#!/bin/sh
# hdmi-mode.sh frl|tmds|status -- switch the Steam Machine HDMI link between
#   frl : HDMI 2.1 FRL (4K144, 10-bit 4:4:4, HDR; VRR needs the patched amdgpu)
#   tmds: HDMI 2.0 TMDS (4K120 4:2:0 8-bit HDR, VRR works with the stock module)
#
# Writes or removes /etc/default/grub.d/hdmi-frl.cfg and the marker file
# $STATE_DIR/.hdmi-frl-enabled, then regenerates grub. The marker is what
# selfheal/hdmi-frl-selfheal.sh enforces after a SteamOS update.
# A reboot is required afterwards.
#
# STATE_DIR defaults to the home directory of the user who invoked sudo, or to
# $HOME when run directly.
set -eu

if [ -z "${STATE_DIR:-}" ]; then
	if [ -n "${SUDO_USER:-}" ]; then
		STATE_DIR=$(getent passwd "$SUDO_USER" | cut -d: -f6)
	else
		STATE_DIR=${HOME:-/home/deck}
	fi
fi

F=/etc/default/grub.d/hdmi-frl.cfg
M=$STATE_DIR/.hdmi-frl-enabled
MASK=amdgpu.dcfeaturemask=0x402

# Cached detection (a stamp or the release name): status must stay quick and
# writes nothing.
hdmi21_is_native() {
	d=$(dirname -- "$0")
	[ -r "$d/lib/native.sh" ] || return 1
	# shellcheck disable=SC1091
	. "$d/lib/native.sh"
	n=0
	hdmi21_native_detect cached "$d/out" || n=$?
	[ "$n" = 0 ]
}

# Is the FRL bit (0x400) of the dcfeaturemask in effect set? The cmdline mask
# wins; without one the module's own default applies, and a native kernel has
# the bit on by default (so it runs FRL with nothing on the cmdline).
frl_running() {
	CMDLINE=${HDMI_FRL_TEST_CMDLINE:-/proc/cmdline}
	MODPARAM=${HDMI_FRL_TEST_MODPARAM:-/sys/module/amdgpu/parameters}
	m=""
	if [ -r "$CMDLINE" ]; then
		m=$(tr -s '[:space:]' '\n' < "$CMDLINE" | sed -n 's/^amdgpu\.dcfeaturemask=//p' | tail -1)
	fi
	if [ -z "$m" ] && [ -r "$MODPARAM/dcfeaturemask" ]; then
		m=$(tr -d '[:space:]' < "$MODPARAM/dcfeaturemask")
	fi
	case "$m" in
		0[xX]?*) case ${m#??} in *[!0-9a-fA-F]*) return 1 ;; esac ;;
		''|*[!0-9]*) return 1 ;;
	esac
	[ $((m & 1024)) -ne 0 ]
}

need_root() { [ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }; }

case "${1:-status}" in
  frl)
	need_root
	mkdir -p /etc/default/grub.d
	cat > "$F" <<CFG
# HDMI 2.1 FRL on kernel 7.2 (DC_FRL_MASK 0x400 + default 0x2).
# Managed by steam-machine-hdmi21/hdmi-mode.sh
GRUB_CMDLINE_LINUX_DEFAULT="\${GRUB_CMDLINE_LINUX_DEFAULT} $MASK"
CFG
	touch "$M"
	if [ -n "${SUDO_USER:-}" ]; then chown "$SUDO_USER" "$M" 2>/dev/null || true; fi
	update-grub
	echo "FRL enabled in grub (marker $M). Reboot to apply."
	;;
  tmds)
	need_root
	rm -f "$F" "$M"
	update-grub
	echo "FRL disabled in grub (TMDS + VRR). Reboot to apply."
	;;
  status)
	if frl_running; then echo "running: FRL"; else echo "running: TMDS"; fi
	if [ -f "$M" ]; then echo "configured: FRL (next boot)"; else echo "configured: TMDS (next boot)"; fi
	K=$(uname -r)
	if [ -f "/lib/modules/$K/updates/amdgpu.ko.zst" ]; then
		if grep -q O /sys/module/amdgpu/taint 2>/dev/null; then
			echo "amdgpu: patched override installed and loaded"
		else
			echo "amdgpu: patched override installed, not loaded yet (reboot)"
		fi
	elif hdmi21_is_native; then
		echo "amdgpu: stock module with native HDMI 2.1 (VRR over FRL works)"
	else
		echo "amdgpu: stock module (no VRR on an FRL link)"
	fi
	if command -v modetest >/dev/null 2>&1; then
		modetest -M amdgpu -p 2>/dev/null \
			| grep -A1 -E "^[0-9]+\s+[0-9]+\s+\(0,0\)" \
			| sed -n 2p | awk '{print "mode: " $2 " @ " $3 " Hz"}'
	fi
	;;
  *) echo "usage: $0 frl|tmds|status"; exit 2 ;;
esac
