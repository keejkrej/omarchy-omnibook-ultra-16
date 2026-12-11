# MT8901 SoundWire Audio UCM Dispatch Bug & `xdg-desktop-portal` `SIGABRT` Cascade

## Summary

> [!NOTE]
> **Upstream Status (`omarchy-settings 4.6.1-1`):** Root Cause #1 (the sequential `If` fallthrough in `mt8901-soundwir.conf`) is **fixed upstream** via [`omacom/omarchy#17664`](https://github.com/omacom/omarchy/pull/17664) and shipped in `omarchy-settings 4.6.1-1`. You no longer need [`./audio/install.sh`](../audio/install.sh) on Omarchy `>= 4.6.1` (if previously installed, remove it with `./audio/install.sh --uninstall`).
>
> **Still Required:** Section 5 ([`./audio/install-cirrus-firmware.sh`](../audio/install-cirrus-firmware.sh)) is **still required** because `linux-firmware-cirrus` (`20261124-1`) and upstream `linux-firmware` do not yet ship `CS35L56_Rev3.13.5.wmfw` or the `103c8e6a-spkid0` crossover/protection blobs.

On the **HP OmniBook Ultra Laptop 16-bk0xxx** (`HP-HPOmniBookUltraLaptop16_bk0xxx-8E6A`, NVIDIA N1X / `GB20B`, board `8E6A`) running Omarchy `4.5.0-3` (`omarchy-settings 4.5.0-3`, `linux-omarchy 7.3-3.1`), the entire built-in audio stack failed at session startup:

1. **No speakers, headphone jack, or microphone in PipeWire:** `alsa_card.platform-mtk_sdw_mc` (`card 1: mt8901-soundwire`) stayed on `Active Profile: off`, leaving PipeWire with only a `Dummy Output` sink and zero audio input sources.
2. **Repeated `xdg-desktop-portal` `SIGABRT` core dumps:** When the background voice-dictation daemon **`hex`** (`hex-bin 3.3.0-1`, `/usr/bin/hex service`) ran without any available audio capture source, it entered a tight retry loop testing dozens of channel/sample-format combinations per second. Each short-lived audio thread requested realtime scheduling from `/usr/lib/xdg-desktop-portal` (`org.freedesktop.portal.Realtime`), exposing a concurrent heap-corruption bug (`malloc(): unaligned tcache chunk detected`) that crashed `xdg-desktop-portal` with `SIGABRT` every ~2 minutes.

Fixing the ALSA UCM2 profile selection restores quad internal speakers, the 3.5mm headphone/headset jack, and the internal digital microphone array — and immediately stops `hex`'s retry storm and the `xdg-desktop-portal` crashes.

---

## 1. Hardware & SoundWire Topology on HP Board `8E6A`

The N1X audio subsystem exposes two ALSA cards:

- **Card 0 (`NVIDIA`, `snd_hda_acpi`, `NVDA2014:00`)**: HDMI / DisplayPort audio controller.
- **Card 1 (`mt8901-soundwire`, `mt8901_acp_sdw_legacy_mach`, `NVDA9022:00` + `NVDA9100:00`)**:
  - `CardDriver`: `mt8901-soundwir` (truncated from `mt8901-soundwire` by the 15-char ALSA driver-name limit)
  - `CardLongName`: `HP-HPOmniBookUltraLaptop16_bk0xxx-8E6A`
  - `alsa.components`: `cfg-amp:4 spk:cs35l56 hs:cs42l43 mic:cs42l43-dmic`

SoundWire bus enumeration (`/sys/bus/soundwire/devices/`) shows a **split Link 0 + Link 1** topology:

| SoundWire Device | Bus : Link | Manufacturer : Part | Physical Speaker / Codec Role (`XuCsMeExt_8E6A_FDL.inf`) |
| :--- | :--- | :--- | :--- |
| `sdw:0:0:01fa:3556:01:0` (`l0u0`) | `0:0` | Cirrus `0x01fa:0x3556` | `AMP1` (`CS35L56`) — **Right Woofer (`RW`)** |
| `sdw:0:0:01fa:3556:01:1` (`l0u1`) | `0:0` | Cirrus `0x01fa:0x3556` | `AMP2` (`CS35L56`) — **Left Woofer (`LW`)** |
| `sdw:0:0:01fa:3556:01:2` (`l0u2`) | `0:0` | Cirrus `0x01fa:0x3556` | `AMP3` (`CS35L56`) — **Left Tweeter (`LT`)** |
| `sdw:0:0:01fa:3556:01:3` (`l0u3`) | `0:0` | Cirrus `0x01fa:0x3556` | `AMP4` (`CS35L56`) — **Right Tweeter (`RT`)** |
| `sdw:0:1:01fa:4243:01` | `0:1` | Cirrus `0x01fa:0x4243` | Headset Jack Codec + Internal DMICs (`CS42L43`) |

> [!CAUTION]
> **Speaker Hardware Safety (`CS35L56` DSP Protection & Crossover Firmware Required):**
> Do **not** run the speakers long-term on unpatched `CS35L56` ROM (`FIRMWARE_MISSING`, `v3.4.4`). On board `8E6A`, two of the four `CS35L56` amps drive **woofers** (`l0u0`, `l0u1`) and two drive **tweeters** (`l0u2`, `l0u3`), while SoundWire `asoc_sdw_hw_params` sends full-range stereo (`ch_mask = 0x3`) to all four amps simultaneously. Without HP's Halo DSP firmware (`v3.13.5`) and per-amp `.bin` tuning files, there is **no tweeter high-pass crossover, no stereo channel selection per amp, and no excursion/thermal speaker protection** — sending unfiltered low-frequency bass straight into the tweeters, which causes progressive mechanical coil damage over weeks or months. Always install the DSP firmware via [`./audio/install-cirrus-firmware.sh`](../audio/install-cirrus-firmware.sh) (see [Section 5](#5-hardware-speaker-protection-crossover--uefi-calibration-cs35l56-103c8e6a-spkid0)).

---

## 2. Root Cause #1 (Audio Stack): Sequential `If` Fallthrough in `mt8901-soundwir.conf`

`omarchy-settings 4.5.0-3` ships a board-validated UCM profile specifically for this topology at:

- `/usr/share/alsa/ucm2/MediaTek/mt8901-soundwir/HiFi-cs35l56x4-cs42l43.conf` (`4x CS35L56 on link 0 and CS42L43 on link 1`)

However, the top-level dispatcher `/usr/share/alsa/ucm2/MediaTek/mt8901-soundwir/mt8901-soundwir.conf` uses independent top-level `If.<name>` blocks without nesting later checks inside `False { ... }`:

```alsaucm
# CS35L56 on link 0: 4x CS35L56 (link 0) + CS42L43 (link 1)
If.cs35l56x4_cs42l43 {
	Condition {
		Type Path
		Mode exist
		Path "/sys/bus/soundwire/devices/sdw:0:0:01fa:3556:01:0"
	}
	True {
		SectionUseCase."HiFi" {
			File "/MediaTek/mt8901-soundwir/HiFi-cs35l56x4-cs42l43.conf"
			Comment "Play HiFi quality music"
		}
	}
}
...
# otherwise a CS42L43 on link 1: CS42L43 + 2x CS35L56, all on link 1
If.cs42l43_cs35l56x2 {
	Condition {
		Type Path
		Mode exist
		Path "/sys/bus/soundwire/devices/sdw:0:1:01fa:4243:01"
	}
	True {
		SectionUseCase."HiFi" {
			File "/MediaTek/mt8901-soundwir/HiFi-cs42l43-cs35l56x2.conf"
			Comment "Play HiFi quality music"
		}
	}
}
```

### Failure Sequence

1. In ALSA UCM Syntax 4, consecutive `If.<id>` blocks are **not** `else if` — every block whose `Condition` matches runs its `True` branch in order.
2. On the HP OmniBook Ultra 16 (`8E6A`), **both** `/sys/bus/soundwire/devices/sdw:0:0:01fa:3556:01:0` (link 0 amps) **and** `/sys/bus/soundwire/devices/sdw:0:1:01fa:4243:01` (link 1 codec) exist.
3. `If.cs35l56x4_cs42l43` sets `SectionUseCase."HiFi".File` to `HiFi-cs35l56x4-cs42l43.conf`, and then `If.cs42l43_cs35l56x2` immediately **overwrites** `SectionUseCase."HiFi".File` with `HiFi-cs42l43-cs35l56x2.conf` (an all-link-1 2-amp layout).
4. When WirePlumber / PipeWire ACP probes the `HiFi` verb (`spa-acp-tool -vvvv -c 1 info`), `HiFi-cs42l43-cs35l56x2.conf` routes `DL0` (`I032`/`I033`) to `O152`/`O153` -> `PDI3` (`SDW1_Playback1`, link-1 amplifiers) instead of `O150`/`O151` -> `PDI2..4` (link-0 amplifiers).
5. Because no speaker amplifiers exist on SoundWire link 1 on this board, the ASoC frontend `DL0_FE` (`hw:1,0`) has no connected backend DAI:
   ```text
   kernel: DL0_FE: ASoC: no backend DAIs enabled for DL0_FE, possibly missing ALSA mixer-based routing or UCM profile
   ```
   and `spa-acp-tool` logs:
   ```text
   Error opening PCM device _ucm0001.hw:mt8901soundwire,0: Invalid argument
   Profile 'HiFi (Headphones, Headset, Speaker)' mapping 'HiFi: Speaker: sink': output PCM open failed
   Profile HiFi (Headphones, Headset, Speaker) not supported
   Profile 'HiFi (Headphones, Mic, Speaker)' mapping 'HiFi: Speaker: sink': output PCM open failed
   Profile HiFi (Headphones, Mic, Speaker) not supported
   ```
6. PipeWire ACP drops the entire `HiFi` UCM verb, leaving only `off` and `pro-audio` profiles with `Active Profile: off`.

---

## 3. Root Cause #2 (Cascade Crash): `xdg-desktop-portal` `SIGABRT`

### Symptom

With no audio capture source in PipeWire and `hex-bin 3.3.0-1` (`/usr/bin/hex service`) running in the background, `/usr/lib/xdg-desktop-portal` (`xdg-desktop-portal 1.22.1-2`) repeatedly aborted (`SIGABRT`, `SI_TKILL`) roughly every two minutes (`PID 1525` at `13:12:57`, `PID 63676` at `13:14:52`):

```text
xdg-desktop-portal[1525]: malloc(): unaligned tcache chunk detected
xdg-desktop-portal[63676]: malloc(): unaligned tcache chunk detected
```

### Causal Chain & Core Dump Analysis

1. **Tight microphone polling in `hex`:** Because PipeWire exposed no microphone source, `hex` continuously retried opening `Default Audio Device` across dozens of channel counts (`1..12` channels), sample formats (`F32`, `I16`), and buffer sizes (`Default`, `Fixed(960)`, `Fixed(4800)`) every second, consuming ~69% of a CPU core.
2. **Flood of failing `org.freedesktop.portal.Realtime` requests:** Each audio stream open attempt spawned a short-lived audio thread in `hex` (`PID 47356`) that requested realtime thread priority via `xdg-desktop-portal`'s Realtime portal, then immediately exited when opening the stream failed. `xdg-desktop-portal` logged dozens of errors per second:
   ```text
   /usr/lib/xdg-desktop-portal[63676]: Realtime error: Could not map tid 67041 of pid 47356: Process ids could not be found: 67041
   /usr/lib/xdg-desktop-portal[63676]: Realtime error: Could not get pidns for pid 47356: pidns required but no pidfd provided
   /usr/lib/xdg-desktop-portal[67299]: Failed to parse 'status::NSpid:': Numerical result out of range
   ```
3. **Concurrent Realtime portal workers & `tcache` corruption:** Inspecting the `systemd-coredump` image for `PID 63676` showed:
   - **Crashing thread (`TID 63681`, `gdbus`):** Aborted inside `malloc()` <- `g_malloc()` <- `g_variant_new_dict_entry()` <- `g_dbus_message_new_from_blob()` when glibc detected an unaligned `tcache` freelist pointer.
   - **In-flight worker threads (`TIDs 63685`, `64846`, `66367`):** Three pooled worker threads were simultaneously executing the exact same code path in `/usr/lib/xdg-desktop-portal` (`+0xfb0c4` -> `+0xfab40` -> `+0x118450`), whose string references (`"realtime"`, `"(ttu)"`) correspond to the `org.freedesktop.portal.Realtime` (`rtkit` D-Bus proxy) handler.
   - Under concurrent failing lookups of vanishing `/proc/<pid>/task/<tid>/status` entries, heap corruption in `xdg-desktop-portal` poisoned glibc's allocator freelist until the next `g_malloc()` on the `gdbus` reader thread triggered `abort()`.

### Component Attribution

| Component | Bug / Role | Upstream |
| :--- | :--- | :--- |
| `omarchy-settings` (`mt8901-soundwir.conf`) | Sequential `If` fallthrough selects wrong `HiFi-cs42l43-cs35l56x2.conf` profile on `cs35l56x4_cs42l43` boards, breaking audio | Omarchy (`omacom/omarchy`) |
| `xdg-desktop-portal` (`1.22.1-2`) | Heap corruption (`unaligned tcache chunk`) under concurrent failing `org.freedesktop.portal.Realtime` D-Bus calls | Flatpak (`flatpak/xdg-desktop-portal`) |
| `hex-bin` (`3.3.0-1`) | Tight format-probing retry loop without backoff when no capture device exists | Anomaly (`anomalyco/hex`) |

---

## 4. User-Space Fix (`audio/`) — Fixed Upstream in `omarchy-settings 4.6.1-1`

> [!NOTE]
> `omarchy-settings 4.6.1-1` ([`omacom/omarchy#17664`](https://github.com/omacom/omarchy/pull/17664)) now nests `If.cs42l43_cs35l56x4` and `If.cs42l43_cs35l56x2` inside `False` and checks `sdw:0:0:01fa:3556:01:2`, selecting `HiFi-cs35l56x4-cs42l43.conf` out of the box on board `8E6A`. This user-space override is only needed on `omarchy-settings <= 4.5.x`. If you previously installed it, remove it with `./audio/install.sh --uninstall`.

Because `/usr/share/alsa/ucm2/ucm.conf` resolves `conf.d/${CardDriver}/${CardLongName}.conf` (`UseCasePath.confd1`) **before** `conf.d/${CardDriver}/${CardDriver}.conf` (`UseCasePath.confd2`), we can fix the profile selection cleanly in `~/.config/` without root privileges or modifying package-owned files in `/usr/share/`:

1. [`audio/ucm2/conf.d/mt8901-soundwir/HP-HPOmniBookUltraLaptop16_bk0xxx-8E6A.conf`](../audio/ucm2/conf.d/mt8901-soundwir/HP-HPOmniBookUltraLaptop16_bk0xxx-8E6A.conf) matches `CardLongName` directly and loads `HiFi-hp-8e6a.conf`.
2. [`audio/ucm2/conf.d/mt8901-soundwir/HiFi-hp-8e6a.conf`](../audio/ucm2/conf.d/mt8901-soundwir/HiFi-hp-8e6a.conf) resets the 5 wrong link-1/DP7 mixer controls (`O152 I032 Switch`, `O153 I033 Switch`, `PDI13 Mux`, `O020 I180 Switch`, `O021 I181 Switch`) in case root `alsactl` ran the stock system `mt8901-soundwir.conf` at boot, then includes the stock `/MediaTek/mt8901-soundwir/HiFi-cs35l56x4-cs42l43.conf`.
3. `ALSA_CONFIG_UCM2=%h/.config/alsa/ucm2` drop-ins for `wireplumber.service`, `pipewire.service`, and `environment.d` ensure PipeWire/WirePlumber and user-session ALSA tools always use the overlay across reboots and `omarchy update` runs.

### Installation

```bash
./audio/install.sh
```

To remove the user-space override (e.g., once `omarchy-settings` fixes `mt8901-soundwir.conf` upstream):

```bash
./audio/install.sh --uninstall
```

### Upstream Fix for `mt8901-soundwir.conf`

In `/usr/share/alsa/ucm2/MediaTek/mt8901-soundwir/mt8901-soundwir.conf`, nest `If.cs42l43_cs35l56x4` inside the `False` block of `If.cs35l56x4_cs42l43`, and nest `If.cs42l43_cs35l56x2` inside the `False` block of `If.cs42l43_cs35l56x4` so that `sdw:0:1:01fa:4243:01` is only matched as a fallback when no link-0 `CS35L56` (and no 4-amp link-1 `CS35L56`) exists.

---

## 5. Hardware Speaker Protection, Crossover, & UEFI Calibration (`CS35L56` `103c8e6a-spkid0`)

### Why Uncalibrated `FIRMWARE_MISSING` Mode Risks Speaker Damage

Inspecting HP's official Windows 11 ARM64 Cirrus driver package (`Windows/System32/DriverStore/FileRepository/xucsmeext_8e6a_fdl.inf_arm64_767d77eb045f2b83/XuCsMeExt_8E6A_FDL.inf`, `SUBSYS_8E6A103C`, `DriverVer = 06/17/2026,1.0.0.7`) revealed that the HP OmniBook Ultra 16 (`8E6A`) uses a **2-way quad-speaker array (2 woofers + 2 tweeters)** on SoundWire Link 0:

| SoundWire Device | Unique ID | Windows Tuning Blob (`tn/35L56/8E6A/dflt/`) | Size | Tuning `SID` | Speaker Driver |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `sdw:0:0:01fa:3556:01:0` | `l0u0` | `b0_dflt_8e6a_rw_l0u0.bin` | `11,480` B | `0x231009` | **Right Woofer (`RW`)** |
| `sdw:0:0:01fa:3556:01:1` | `l0u1` | `b0_dflt_8e6a_lw_l0u1.bin` | `11,480` B | `0x231109` | **Left Woofer (`LW`)** |
| `sdw:0:0:01fa:3556:01:2` | `l0u2` | `b0_dflt_8e6a_lt_l0u2.bin` | `11,448` B | `0x231209` | **Left Tweeter (`LT`)** |
| `sdw:0:0:01fa:3556:01:3` | `l0u3` | `b0_dflt_8e6a_rt_l0u3.bin` | `11,448` B | `0x231309` | **Right Tweeter (`RT`)** |

Along with Halo DSP firmware:

- `fw/35L56/3.13.5/dflt/b0_dflt_35l56_3.13.5.wmfw` (`35,804` B, `CS35L56` Rev B0 Halo DSP `v3.13.5`, 41 algorithms)

Because `linux-firmware-cirrus` (`20260410-1`) does not yet include `103c8e6a` blobs, `snd_soc_cs35l56` fell back to ROM `v3.4.4` (`FIRMWARE_MISSING` / `Calibration disabled due to missing firmware controls`). Without `.wmfw` + `.bin`:

1. **Full-range bass hits the tweeters:** `asoc_sdw_hw_params` routes stereo `ch_mask = 0x3` to every `CS35L56` on Link 0; the high-pass tweeter crossover and low-pass woofer crossover live entirely inside the `.bin` DSP coefficients.
2. **Excursion & thermal protection are disabled:** Real-time IV-sense membrane excursion limiting and voice-coil thermal modeling require Halo DSP `v3.13.5` + factory calibration.
3. **Factory UEFI impedance calibration is ignored:** This machine stores per-speaker factory calibration in `/sys/firmware/efi/efivars/CirrusSmartAmpCalibrationData-02f9af02-7734-4233-b43d-93fe5aa35db3` (`172` B, 4 entries at `Ambient = 30°C` with `CalR = 8178, 7845, 7379, 7663`), matched by each amplifier's 64-bit silicon serial ID — which `snd_soc_cs35l56` can only apply after Halo `.wmfw` + `.bin` boot.

### Exact Kernel Firmware Naming on `mt8901-soundwire` (`103c8e6a-spkid0`)

1. `mtk_sdw_machine_select` (`soundwire-mtk.ko`) reads `\_SB.CNT0._SUB` (`"8E6A103C"`) and sets `subsystem_vendor = 0x103c`, `subsystem_device = 0x8e6a`.
2. `cs35l56_component_probe` reads the on-chip speaker ID (`spkid = 0`), setting `system_name = "103c8e6a-spkid0"`.
3. `wm_adsp_request_firmware_file` searches `/usr/lib/firmware/updates/` **before** `/usr/lib/firmware/` (both in `vmlinux` and `mkinitcpio`), allowing clean installation into `/usr/lib/firmware/updates/cirrus/` with zero `pacman` package ownership conflicts:
   - `cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0.wmfw` -> `cs35l56/CS35L56_Rev3.13.5.wmfw`
   - `cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u0.bin` (`b0_dflt_8e6a_rw_l0u0.bin`)
   - `cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u1.bin` (`b0_dflt_8e6a_lw_l0u1.bin`)
   - `cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u2.bin` (`b0_dflt_8e6a_lt_l0u2.bin`)
   - `cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u3.bin` (`b0_dflt_8e6a_rt_l0u3.bin`)

Using the SoundWire hardware-address suffix (`-l0u{0..3}.bin`) rather than positional `-amp{1..4}.bin` binds each tuning file directly to SoundWire `link_id = 0` + `unique_id = 0..3`, guaranteeing woofer and tweeter crossovers can never be swapped regardless of ASoC component registration order.

### Live Reload Note (`CS35L56_B0_PROTECTION_STATUS` `0x034000d8`)

If the machine booted once without `.wmfw` present, `wm_adsp_power_up` zero-clears Halo YMEM including `CS35L56_B0_PROTECTION_STATUS` (`0x034000d8`, bit 0 = `FIRMWARE_MISSING`). A plain `modprobe -r snd_soc_cs35l56_sdw && modprobe snd_soc_cs35l56_sdw` would then read `prot_sts == 0` (`patched=1`) and skip `.wmfw` download until a cold reboot. [`audio/cs35l56_live_reset.c`](../audio/cs35l56_live_reset.c) (compiled and run transiently by [`audio/install-cirrus-firmware.sh`](../audio/install-cirrus-firmware.sh) when kernel headers are installed) writes `1` back to `0x034000d8` across the active SoundWire AHB bridge prior to module reload so Halo `v3.13.5` + `.bin` tunings + UEFI calibration load immediately without rebooting.

### Firmware Installation (Bundled Offline in `audio/firmware/cirrus/`)

All 5 unmodified Cirrus Logic firmware files (`CS35L56_Rev3.13.5.wmfw` + `cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u{0..3}.bin`), [`SHA256SUMS`](../audio/firmware/cirrus/SHA256SUMS), and Cirrus Logic's redistribution license ([`LICENSE.cirrus`](../audio/firmware/cirrus/LICENSE.cirrus)) are bundled directly in [`audio/firmware/cirrus/`](../audio/firmware/cirrus/) so installation works completely offline without needing a Windows partition:

```bash
./audio/install-cirrus-firmware.sh
```

*(Optional: pass `--from-windows` or `--driver-dir <path>` with `--save-to-repo` if you ever want to refresh the bundled files from a newer Windows DriverStore update.)*

---

## 6. Verified Results

### Kernel `CS35L56` Halo DSP, Crossover Tunings, & UEFI Calibration

```text
cs35l56 sdw:0:0:01fa:3556:01:0: DSP1: Firmware: 1a00d6 vendor: 0x2 v3.13.5, 41 algorithms
cs35l56 sdw:0:0:01fa:3556:01:0: DSP1: cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u0.bin (v1): v3.13.5
cs35l56 sdw:0:0:01fa:3556:01:0: DSP1: Misc: C:\Tuning_Bin\b0_dflt_8e6a_rw_l0u0.bin
cs35l56 sdw:0:0:01fa:3556:01:1: DSP1: Firmware: 1a00d6 vendor: 0x2 v3.13.5, 41 algorithms
cs35l56 sdw:0:0:01fa:3556:01:1: DSP1: cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u1.bin (v1): v3.13.5
cs35l56 sdw:0:0:01fa:3556:01:1: DSP1: Misc: C:\Tuning_Bin\b0_dflt_8e6a_lw_l0u1.bin
cs35l56 sdw:0:0:01fa:3556:01:2: DSP1: Firmware: 1a00d6 vendor: 0x2 v3.13.5, 41 algorithms
cs35l56 sdw:0:0:01fa:3556:01:2: DSP1: cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u2.bin (v1): v3.13.5
cs35l56 sdw:0:0:01fa:3556:01:2: DSP1: Misc: C:\Tuning_Bin\b0_dflt_8e6a_lt_l0u2.bin
cs35l56 sdw:0:0:01fa:3556:01:3: DSP1: Firmware: 1a00d6 vendor: 0x2 v3.13.5, 41 algorithms
cs35l56 sdw:0:0:01fa:3556:01:3: DSP1: cirrus/cs35l56-b0-dsp1-misc-103c8e6a-spkid0-l0u3.bin (v1): v3.13.5
cs35l56 sdw:0:0:01fa:3556:01:3: DSP1: Misc: C:\Tuning_Bin\b0_dflt_8e6a_rt_l0u3.bin
cs35l56 sdw:0:0:01fa:3556:01:2: Calibration applied
cs35l56 sdw:0:0:01fa:3556:01:2: Tuning PID: 0x103135, SID: 0x231209, TID: 0x5e0618
cs35l56 sdw:0:0:01fa:3556:01:1: Calibration applied
cs35l56 sdw:0:0:01fa:3556:01:1: Tuning PID: 0x103135, SID: 0x231109, TID: 0x5e0618
cs35l56 sdw:0:0:01fa:3556:01:0: Calibration applied
cs35l56 sdw:0:0:01fa:3556:01:0: Tuning PID: 0x103135, SID: 0x231009, TID: 0x5e0618
cs35l56 sdw:0:0:01fa:3556:01:3: Calibration applied
cs35l56 sdw:0:0:01fa:3556:01:3: Tuning PID: 0x103135, SID: 0x231309, TID: 0x5e0618
```

### PipeWire & `hex` Status

After running `./audio/install.sh` and `./audio/install-cirrus-firmware.sh`:

```text
Audio
 ├─ Devices:
 │      54. Built-in Audio                      [alsa]
 │      55. Built-in Audio                      [alsa]
 │
 ├─ Sinks:
 │      63. Built-in Audio Headphone jack       [vol: 1.00]
 │  *   64. Built-in Audio Internal speakers    [vol: 0.40]
 │
 ├─ Sources:
 │  *   65. Built-in Audio Internal microphone array [vol: 1.00]
 │
 └─ Streams:
        75. PipeWire ALSA [hex]
             76. input_FL        < Internal microphone array:capture_FL [active]
             77. input_FR        < Internal microphone array:capture_FR [active]
```

And in the journal:

```text
rtkit-daemon[1205]: Successfully made thread 94695 of process 47356 owned by '1000' RT at priority 20.
hex[47356]: INFO hex::audio: dictation microphone reopened device=Default Audio Device
```

> **Next step for Hex dictation:** Because `xdg-desktop-portal-hyprland` does not auto-bind physical keys for `GlobalShortcuts` (and `hex` only subscribes to press events on the portal), hold-to-dictate shortcuts such as `Alt+D` must be bound in `~/.config/hypr/bindings.lua` using `o.bind_hold`. See [**Hex Voice Dictation (`hex-bin`) Hold-to-Dictate Shortcut on Hyprland / Omarchy**](hex-dictation-hyprland-shortcuts.md).
