# Detects a SteamOS kernel whose stock amdgpu module already does HDMI 2.1 FRL,
# VRR over FRL and the FRL retrain on hotplug itself. The patches in this
# package do not apply to such a kernel and are not needed there.
#
# Sourced, never run: POSIX sh, functions and variables only. Safe under
# `set -eu` and bash `set -o pipefail`. Names start with hdmi21_ / HDMI21_ and
# there is no `local`, so the helpers use prefixed globals. The only things
# written are a mktemp file (removed again) and the stamp.
#
# The kernel version or series cannot tell: 7.2.10, 7.2.15 and 7.3.1 builds are
# native in some releases and not in others (the nofrl builds revert it). So the
# stock module is inspected for strings that exist only in the native code.
#
#   hdmi21_native_detect MODE OUT_DIR   MODE is full or cached; returns 0 native,
#                                       1 not native, 2 unknown (callers treat 1
#                                       and 2 as "build as today"); sets
#                                       HDMI21_NATIVE_SOURCE and _REASON
#   hdmi21_native_stamp OUT_DIR SOURCE REASON
#   hdmi21_stock_module KERNEL_RELEASE  path of the stock amdgpu.ko[.zst|.xz]
#   hdmi21_module_markers FILE          prints "found total"
#   hdmi21_patched_loaded               0 when the loaded amdgpu carries the
#                                       out-of-tree taint (our patched module)
#
# Inputs: HDMI21_NATIVE (1 force native, 0 force a build), and for tests
# HDMI21_TEST_MODROOT, HDMI21_TEST_NATIVE_MARKERS, HDMI_FRL_TEST_CMDLINE,
# HDMI_FRL_TEST_MODPARAM and HDMI_FRL_TEST_MODSYS. The kernel release is `uname -r`.
# shellcheck shell=sh disable=SC2034

# One marker per line. Each is a string literal in the log or symbol tables of
# the native amdgpu and appears in none of the non-native modules nor in
# patches/*.patch (tests/native-detect.sh checks the latter). Found >= 3 of 4
# is native, 0 is not, 1 or 2 is an unclear module.
HDMI21_NATIVE_MARKERS='ALLM: flip on crtc=%u: sink_allm=%d vrr_state=%d -> ALLM_Mode=%d
VRR: caps result: freesync_capable=%d min_vfreq=%d max_vfreq=%d
HDMI FRL retrain failed
mod_build_infopacket_vtem'

HDMI21_NATIVE_SOURCE=none
HDMI21_NATIVE_REASON=""

# A native stamp describes the stock module on disk, but the patched override can
# still be the loaded one (until the reboot after the stand-down, or after a
# failed removal). setup.sh status --json reads the same taint for patched-loaded.
hdmi21_patched_loaded() {
	hdmi21_pl_taint=$(cat "${HDMI_FRL_TEST_MODSYS:-/sys/module/amdgpu}/taint" 2>/dev/null || true)
	case "$hdmi21_pl_taint" in *O*) return 0 ;; esac
	return 1
}

# First existing stock module of kernel release $1. modinfo is not used: it
# resolves amdgpu to our updates/ override when one is installed.
hdmi21_stock_module() {
	hdmi21_sm_root=${HDMI21_TEST_MODROOT:-/lib/modules}
	for hdmi21_sm_ext in .zst .xz ""; do
		hdmi21_sm_file=$hdmi21_sm_root/$1/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko$hdmi21_sm_ext
		if [ -f "$hdmi21_sm_file" ]; then
			printf '%s\n' "$hdmi21_sm_file"
			return 0
		fi
	done
	return 1
}

# Prints "found total": how many of the markers occur in module file $1, out of
# how many were looked for. The file is decompressed once into a temporary file.
# Prints nothing and returns non-zero when it cannot be read or decompressed.
hdmi21_module_markers() {
	hdmi21_mm_src=$1
	hdmi21_mm_tmp=""
	[ -f "$hdmi21_mm_src" ] || return 1
	case "$hdmi21_mm_src" in
		*.zst|*.xz)
			hdmi21_mm_tmp=$(mktemp 2>/dev/null) || return 1
			hdmi21_mm_ok=0
			case "$hdmi21_mm_src" in
				*.zst)
					if command -v zstd >/dev/null 2>&1 \
						&& zstd -dc -q "$hdmi21_mm_src" > "$hdmi21_mm_tmp" 2>/dev/null; then hdmi21_mm_ok=1; fi ;;
				*)
					if command -v xz >/dev/null 2>&1 \
						&& xz -dc "$hdmi21_mm_src" > "$hdmi21_mm_tmp" 2>/dev/null; then hdmi21_mm_ok=1; fi ;;
			esac
			if [ "$hdmi21_mm_ok" != 1 ] || [ ! -s "$hdmi21_mm_tmp" ]; then
				rm -f "$hdmi21_mm_tmp"
				return 1
			fi
			hdmi21_mm_file=$hdmi21_mm_tmp ;;
		*) hdmi21_mm_file=$hdmi21_mm_src ;;
	esac
	hdmi21_mm_list=${HDMI21_TEST_NATIVE_MARKERS:-$HDMI21_NATIVE_MARKERS}
	hdmi21_mm_found=0
	hdmi21_mm_total=0
	while IFS= read -r hdmi21_mm_m; do
		[ -n "$hdmi21_mm_m" ] || continue
		hdmi21_mm_total=$((hdmi21_mm_total + 1))
		# grep -c prints 0 and exits 1 on no match; only a non-zero count counts
		hdmi21_mm_n=$(LC_ALL=C grep -a -c -F -e "$hdmi21_mm_m" "$hdmi21_mm_file" 2>/dev/null) || hdmi21_mm_n=0
		case "$hdmi21_mm_n" in ''|0|*[!0-9]*) ;; *) hdmi21_mm_found=$((hdmi21_mm_found + 1)) ;; esac
	done <<EOF
$hdmi21_mm_list
EOF
	[ -z "$hdmi21_mm_tmp" ] || rm -f "$hdmi21_mm_tmp"
	printf '%s %s\n' "$hdmi21_mm_found" "$hdmi21_mm_total"
}

# Records that this kernel release is native, so a later cached lookup (the
# status JSON, the resume unit) needs no decompression: line 1 the source, line 2
# the reason.
hdmi21_native_stamp() {
	hdmi21_st_dir=$1
	[ -n "$hdmi21_st_dir" ] || return 1
	mkdir -p "$hdmi21_st_dir" 2>/dev/null || return 1
	hdmi21_st_file=$hdmi21_st_dir/amdgpu-$(uname -r).native
	printf '%s\n%s\n' "$2" "$3" > "$hdmi21_st_file" 2>/dev/null
}

# Sets HDMI21_NATIVE_SOURCE and HDMI21_NATIVE_REASON, returns 0 native, 1 not
# native, 2 unknown. Call it as `rc=0; hdmi21_native_detect ... || rc=$?`.
hdmi21_native_detect() {
	hdmi21_nd_mode=${1:-full}
	hdmi21_nd_out=${2:-}
	HDMI21_NATIVE_SOURCE=none
	HDMI21_NATIVE_REASON="no signal either way"
	hdmi21_nd_k=$(uname -r)

	case "${HDMI21_NATIVE:-}" in
		1) HDMI21_NATIVE_SOURCE=override; HDMI21_NATIVE_REASON="forced native by HDMI21_NATIVE=1"; return 0 ;;
		0) HDMI21_NATIVE_SOURCE=override; HDMI21_NATIVE_REASON="forced to build by HDMI21_NATIVE=0 or .hdmi21-force-build"; return 1 ;;
	esac

	hdmi21_nd_stamp=$hdmi21_nd_out/amdgpu-$hdmi21_nd_k.native
	if [ -n "$hdmi21_nd_out" ] && [ -f "$hdmi21_nd_stamp" ]; then
		HDMI21_NATIVE_SOURCE=stamp
		HDMI21_NATIVE_REASON=$(sed -n 2p "$hdmi21_nd_stamp" 2>/dev/null | tr -d '\r' || true)
		[ -n "$HDMI21_NATIVE_REASON" ] || HDMI21_NATIVE_REASON="a native stamp exists for this kernel"
		return 0
	fi

	case "$hdmi21_nd_k" in *-nofrl*) hdmi21_nd_r=nofrl ;; *) hdmi21_nd_r=other ;; esac

	if [ "$hdmi21_nd_mode" = cached ]; then
		if [ "$hdmi21_nd_r" = nofrl ]; then
			HDMI21_NATIVE_SOURCE=release
			HDMI21_NATIVE_REASON="the kernel release says nofrl, native HDMI 2.1 is reverted"
			return 1
		fi
		return 2
	fi

	# P: the stock module
	hdmi21_nd_p=na
	hdmi21_nd_found=0
	hdmi21_nd_total=0
	hdmi21_nd_mod=$(hdmi21_stock_module "$hdmi21_nd_k" 2>/dev/null || true)
	if [ -n "$hdmi21_nd_mod" ]; then
		hdmi21_nd_cnt=$(hdmi21_module_markers "$hdmi21_nd_mod" 2>/dev/null || true)
		case "$hdmi21_nd_cnt" in
			[0-9]*" "[0-9]*)
				hdmi21_nd_found=${hdmi21_nd_cnt% *}
				hdmi21_nd_total=${hdmi21_nd_cnt#* }
				if [ "$hdmi21_nd_found" -ge 3 ]; then hdmi21_nd_p=native
				elif [ "$hdmi21_nd_found" -eq 0 ]; then hdmi21_nd_p=none
				else hdmi21_nd_p=partial; fi ;;
		esac
	fi

	# D: the default feature mask, only meaningful while the cmdline sets none and
	# the loaded module is the stock one (a loaded patched override was built from
	# a nofrl source whose default mask has no FRL bit, so it says nothing about
	# the stock module on disk)
	hdmi21_nd_d=na
	hdmi21_nd_cmd=$(cat "${HDMI_FRL_TEST_CMDLINE:-/proc/cmdline}" 2>/dev/null || true)
	case " $hdmi21_nd_cmd " in
		*" amdgpu.dcfeaturemask="*) ;;
		*)
			if hdmi21_patched_loaded; then :; else
				hdmi21_nd_mp=$(cat "${HDMI_FRL_TEST_MODPARAM:-/sys/module/amdgpu/parameters}/dcfeaturemask" 2>/dev/null || true)
				case "$hdmi21_nd_mp" in
					''|*[!0-9]*) ;;
					*) if [ $((hdmi21_nd_mp & 1024)) -ne 0 ]; then hdmi21_nd_d=on; else hdmi21_nd_d=off; fi ;;
				esac
			fi ;;
	esac

	case "$hdmi21_nd_p" in
		native)
			if [ "$hdmi21_nd_r" = nofrl ]; then
				HDMI21_NATIVE_REASON="the stock module has the native code ($hdmi21_nd_found of $hdmi21_nd_total markers) but the release says nofrl"
				return 2
			fi
			if [ "$hdmi21_nd_d" = off ]; then
				HDMI21_NATIVE_REASON="the stock module has the native code ($hdmi21_nd_found of $hdmi21_nd_total markers) but its default dcfeaturemask has no FRL bit"
				return 2
			fi
			HDMI21_NATIVE_SOURCE=module
			HDMI21_NATIVE_REASON="the stock amdgpu module has the native HDMI 2.1 code ($hdmi21_nd_found of $hdmi21_nd_total markers)"
			return 0 ;;
		none)
			if [ "$hdmi21_nd_d" = on ]; then
				HDMI21_NATIVE_REASON="the stock module has none of the native markers but its default dcfeaturemask has the FRL bit"
				return 2
			fi
			HDMI21_NATIVE_SOURCE=module
			HDMI21_NATIVE_REASON="the stock amdgpu module has none of the native HDMI 2.1 markers (0 of $hdmi21_nd_total)"
			return 1 ;;
		partial)
			HDMI21_NATIVE_REASON="the stock module has only $hdmi21_nd_found of $hdmi21_nd_total native markers"
			return 2 ;;
	esac

	# no readable stock module: the default mask and the release have to do
	if [ "$hdmi21_nd_d" = on ] && [ "$hdmi21_nd_r" = other ]; then
		HDMI21_NATIVE_SOURCE=mask-default
		HDMI21_NATIVE_REASON="no stock module to read; the default dcfeaturemask already has the FRL bit"
		return 0
	fi
	if [ "$hdmi21_nd_d" = off ]; then
		HDMI21_NATIVE_SOURCE=mask-default
		HDMI21_NATIVE_REASON="no stock module to read; the default dcfeaturemask has no FRL bit"
		return 1
	fi
	if [ "$hdmi21_nd_r" = nofrl ]; then
		HDMI21_NATIVE_SOURCE=release
		HDMI21_NATIVE_REASON="no stock module to read; the kernel release says nofrl"
		return 1
	fi
	HDMI21_NATIVE_REASON="no stock module to read and no default dcfeaturemask to go by"
	return 2
}
