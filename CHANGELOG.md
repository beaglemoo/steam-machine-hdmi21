# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [1.2.1] - 2026-12-18

### Fixed

- `build.sh` derives the package version for Valve's dot-joined kernel naming,
  introduced with SteamOS 3.9.10 Beta (`7.2.15-valve-stable3.9-3`, package
  `7.2.15.valve.stable3.9.3-1`). It now tries both the joined and the dot-joined
  form; previously only the `pacman -Q` fallback found the source.

## [1.2.0] - 2026-12-15

### Added

- The package now stands down on a kernel whose stock `amdgpu` already does
  HDMI 2.1 natively (FRL on by default, VRR over FRL, FRL retrained on hotplug,
  ALLM sent while VRR is active). That is `7.2.10-valve1` (Preview),
  `7.2.15-valve1` (Preview and Main), `7.3.1-valve2` and later, including 3.10.2 Preview
  `7.3.5-valve1-1`. `lib/native.sh` decides by looking for four strings that only
  the native module has, because the kernel version cannot tell: SteamOS 3.9.7
  Stable (`7.2.15-valve1-nofrl-1`), 3.9.9 Beta (`7.2.15-valve1-nofrl2-1`), the
  older 7.2 builds and the very first 3.10 Preview build `7.3.1-valve1-1` still
  need the package. It falls back to the default `dcfeaturemask` and the release
  name when the module cannot be read, and treats anything unclear as "needed".
- `build.sh` exits 10 on a native kernel before it downloads, installs or creates
  anything; `--check-kernel` prints `kernel native: ...` and exits 10. When patch
  0001 does not apply it also checks the kernel source for the FRL mask default
  and the FRL VRR path.
- `setup.sh` exits 5 ("not needed") on a native kernel. A fresh install copies
  and changes nothing. An existing install is stood down: the rebuild is stopped,
  the units are refreshed, the self-heal runs once and the source cache can be
  deleted. `setup.sh allm` also exits 5 there.
- `setup.sh status` prints a `native` line. `status --json` has a new `native`
  object (`detected`, `source`, `reason`), `module.state` can be `native` and
  `rebuild.state` can be `not-needed`; schema stays 1 and every other key is
  unchanged. Consumers must tolerate enum values they do not know.
- `HDMI21_NATIVE=1|0` and the file `~/.hdmi21-force-build` override the
  detection. `hdmi-mode.sh status` and `hdmi-allm.sh status` say when the kernel
  is native.

### Changed

- On a native kernel the self-heal no longer rebuilds: it logs
  `native HDMI 2.1 in <kernel>`, removes a leftover patched module and stops
  before the module step. The grub drop-ins and markers are kept, so a later
  SteamOS image without native support (a `nofrl` build) is picked up again by
  itself. The resume unit stays installed and does nothing on a native kernel.
- `status --json` reads `mode.running` from `/sys/module/amdgpu/parameters/dcfeaturemask`
  when the cmdline has no mask (a native kernel has the FRL bit on by default),
  and the README no longer names a specific consumer of the JSON.
- The README now quotes which kernels need the package and has a "Kernel
  support" table, kept apart from "Tested on".

### Fixed

- On a native kernel `build.sh` died at `git am 0001`, the self-heal downloaded
  the source and failed again on every boot, and `setup.sh install` stopped at
  step 1 of 5. All three now recognise the kernel and stop quietly.
- With native detection forced off (`HDMI21_NATIVE=0` or `~/.hdmi21-force-build`)
  a patch 0001 failure is a plain build failure; it no longer stamps the kernel
  native and stands down.
- A failed removal of the patched module during the stand-down exits 6 from the
  self-heal and is reported by `setup.sh` as an error (exit 1, not 5), as is a
  self-heal that returns 0 while the pending marker for the running kernel is
  still there. The self-heal keeps `out/amdgpu-<kernel>.native-cleanup-pending` and
  reruns `uninstall.sh --resume` at every boot of that kernel until it works, also
  when the module file is already gone.
- The native stand-down also runs in TMDS mode: `hdmi-mode.sh tmds` only removes the
  grub drop-in and the marker, and the self-heal used to stop there without
  removing a leftover override or finishing a pending cleanup.
- `setup.sh uninstall` (and a plain `uninstall.sh`) now finishes a removal the stand-down
  left half done: with the pending marker for the running kernel present it runs
  `depmod` and the initramfs rebuild even though the module file is gone, and stops
  with an error, keeping the units and the install, if that fails.
- The resume unit no longer trusts a native stamp while the patched module is still
  loaded (out-of-tree taint on amdgpu): the stamp describes the stock module on disk,
  and until the reboot the FRL link recovery is still wanted.
- `status --json` no longer reports `module.state` `native` while the patched
  module is still loaded after the stand-down: it reads `patched-loaded` with the
  new reboot reason `module_removed_still_loaded`.
- The resume unit now gets `STATE_DIR` and honours `~/.hdmi21-force-build`
  instead of trusting a cached native stamp.

## [1.1.1] - 2026-12-10

### Fixed

- The build now finds the kernel source for SteamOS 3.9.7, which runs
  `7.2.15-valve1-nofrl`. Valve reverted its HDMI 2.1 series in that build, so
  this package is needed again, but its source tarball is published only in the
  `jupiter-3.9` mirror branch. The build used to take the newest tarball of the
  first mirror branch that had any (always `jupiter-main`, which holds a
  different 7.2.15 build) and stopped with "does not contain commit". It now
  looks for the exact package version of the running kernel (from pacman, or
  from the kernel release when pacman is missing) in `jupiter-3.9`,
  `jupiter-3.10` and `jupiter-main`. If there is no exact match it tries the
  other tarballs round-robin across the branches, up to three downloads per
  run (`HDMI21_MAX_DOWNLOADS`), instead of giving up on the first. A tarball
  that turns out not to hold the kernel is deleted again, the free space is
  checked before each download, and a 404 counts as a miss rather than
  stopping the build. Reported in issue #8. Patches 0001 to 0003 apply cleanly to that tree; a full build and
  boot on a 3.9.7 device has not been verified yet.

## [1.1.0] - 2026-11-07

### Added

- `setup.sh status --json` prints the whole state (build, mode, module,
  display, VRR, units, rebuild progress, reboot reasons) as one JSON object for
  tools such as a Decky plugin. Plain `status` is unchanged.
- The JSON reports the live signal: link state and the rule that decided it,
  pixel format (RGB or YCbCr and chroma), bits per colour, HDR and its transfer
  function, and the HDMI content type. Fields the driver does not expose read
  as null rather than a guess.
- HDMI ALLM (Auto Low Latency Mode) is on by default. Patch 0003 adds the
  module parameter `amdgpu.hdmi_allm_default` (0 disabled, 1 dynamic, 2 always
  on) and applies it whenever the display output is set up, because gamescope
  never sets ALLM itself. `setup.sh allm disabled|dynamic|always-on|default`
  changes it for the next boot. The patch is optional: if it stops applying on
  a future kernel the build continues without it.
- A debugfs file, `crtc-N/amdgpu_current_hdmi`, reads back whether ALLM is
  being sent and which content type the stream carries.

### Changed

- `status --json` classifies the link with the 1.0.1 rules instead of a pixel
  clock threshold, so 120 Hz TVs on FRL report correctly.
- Upgrading from 1.0.x rebuilds the module once, because the patch set changed.

## [1.0.1] - 2026-10-23

### Fixed

- `hdmi-frl-resume.sh` no longer judges the link by the highest mode pixel
  clock alone. On a TV that tops out at 120 Hz (an LG C9) 4K120 is 1188000 kHz
  over FRL and over TMDS 4:2:0 alike, so the 1.0.0 check could never see FRL:
  every resume forced five `trigger_hotplug` cycles, each blanking the screen,
  and then failed the unit while FRL was running fine. The link is now classified
  by rule, first match wins: an `HPO:` row in `amdgpu_dm_dtn_log` (the driver
  prints it only while an HDMI FRL stream encoder is active) is `frl`; a
  connector mode above 1200000 kHz is `frl`; a complete dump with no HPO row
  while the CRTC runs a mode above 600000 kHz is `tmds` (FRL lost); anything else
  is `unknown`, which does nothing and exits 0. A 120 Hz TV running 4K60 or lower
  is therefore left alone, and a 144 Hz TV keeps the 1.0.0 behaviour.
- After a resume the link is polled for up to 20 s before anything is decided,
  so a TV that is still waking, or patch 0002 retraining FRL by itself, no
  longer triggers a re-detect.
- The synthetic `change` uevent is now emitted after every re-detect cycle,
  before the link state is read again. 1.0.0 only sent it once the modes were
  back, but the compositor needs it to re-read the connector.
- `--check` prints the link state, the rule that decided it, its inputs and the
  `HPO` row.
- `setup.sh install` over an existing copy install no longer downloads and
  builds the module again when `out/` already holds one for the running kernel
  that was built from the same patches. `build.sh` stamps each module with the
  hash of its patch set; `HDMI21_REBUILD=1` forces a rebuild.

### Added

- `tests/frl-detect.sh`: fixture dtn_log and modetest output for every link
  rule, the resume script against a fake debugfs tree, and the module reuse
  rule.

## [1.0.0] - 2026-10-18

### Added

- Patch 0001: FreeSync/VRR capability detection for HDMI FRL sinks.
- Patch 0002: verify the link capability destructively on hotplug, so FRL
  survives a TV re-handshake, an input switch and a resume.
- `build.sh`, `install.sh` and `uninstall.sh` to build, install and remove the
  patched `amdgpu` module for the running kernel.
- `hdmi-mode.sh` to switch between FRL and TMDS and report the state.
- Boot self-heal: `hdmi-frl-grub.service` re-asserts the grub mode and the
  module after a SteamOS update, and rebuilds it when the kernel changed.
- Resume self-heal: `hdmi-frl-resume.service` restores the FRL modes after
  suspend.
- `setup.sh`: one-step `install`, `uninstall` and `status`, with preflight
  checks, a log and an offer to reboot.
- `get.sh`: bootstrap that downloads a release and runs `setup.sh`.
- Desktop Mode launchers for installing and uninstalling.
- `VERSION` file.

### Fixed

- `build.sh` now installs `base-devel`; the stock SteamOS image has no `gcc` or
  `make`.
- The tag lookup no longer fails on a source repository owned by another user
  (git's dubious ownership check), and git errors are no longer hidden.
- `steamos-readonly` is re-enabled when `pacman-key` or `pacman` fails.
- `setup-selfheal.sh --remove` succeeds when the units are already missing.
- Build output is handed back to the owner of the checkout instead of being
  left root-owned, and concurrent builds are serialised.
