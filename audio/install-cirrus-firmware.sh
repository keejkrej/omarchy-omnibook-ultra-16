#!/usr/bin/env bash
# Install HP's Cirrus Logic CS35L56 speaker-protection, 2-woofer/2-tweeter
# crossover, and calibration DSP firmware (103c8e6a-spkid0) into
# /usr/lib/firmware/updates/cirrus/.
#
# By default, installs from the bundled blobs in ./audio/firmware/cirrus/
# (no Windows partition required). Pass --from-windows or --driver-dir <dir>
# to extract directly from a Windows DriverStore instead.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLED_DIR="${SCRIPT_DIR}/firmware/cirrus"
FW_DEST_DIR="/usr/lib/firmware/updates/cirrus"
SUBSYS_ID="103c8e6a"
SPKID="spkid0"
FW_BASE="cs35l56-b0-dsp1-misc-${SUBSYS_ID}"
FW_PREFIX="${FW_BASE}-${SPKID}"

DRIVER_DIR=""
FROM_WINDOWS=0
SAVE_TO_REPO=0
DO_RELOAD=1
UNINSTALL=0

usage() {
    cat <<'EOF'
Usage: ./audio/install-cirrus-firmware.sh [OPTIONS]

Options:
  --from-windows      Extract firmware from the local Windows partition instead
                      of using the bundled ./audio/firmware/cirrus/ files
  --driver-dir <dir>  Path to extracted Windows xucsmeext_8e6a_fdl.inf_arm64_* folder
  --save-to-repo      Refresh ./audio/firmware/cirrus/ & SHA256SUMS from the
                      selected Windows driver source
  --no-reload         Install/remove firmware files without reloading audio modules
  --uninstall         Remove installed 103c8e6a firmware from /usr/lib/firmware/updates/cirrus
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from-windows)
            FROM_WINDOWS=1
            shift
            ;;
        --driver-dir)
            DRIVER_DIR="${2:?--driver-dir requires a path}"
            FROM_WINDOWS=1
            shift 2
            ;;
        --save-to-repo)
            SAVE_TO_REPO=1
            shift
            ;;
        --no-reload)
            DO_RELOAD=0
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

MOUNTED_BY_US=""
STAGE_DIR=""
AUDIO_STOPPED=0
HEX_WAS_ACTIVE=0

restore_user_audio() {
    if [[ "${AUDIO_STOPPED}" -eq 1 ]]; then
        echo "==> Starting PipeWire / WirePlumber audio services..."
        systemctl --user start pipewire.socket pipewire-pulse.socket 2>/dev/null || true
        if command -v omarchy >/dev/null 2>&1; then
            omarchy restart audio || true
        else
            systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service || true
        fi
        AUDIO_STOPPED=0
    fi
    if [[ "${HEX_WAS_ACTIVE}" -eq 1 ]]; then
        echo "==> Restarting hex.service..."
        systemctl --user start hex.service || true
        HEX_WAS_ACTIVE=0
    fi
}

cleanup() {
    local rc=$?
    restore_user_audio
    if [[ -n "${STAGE_DIR}" && -d "${STAGE_DIR}" ]]; then
        rm -rf "${STAGE_DIR}"
    fi
    if [[ -n "${MOUNTED_BY_US}" ]]; then
        echo "==> Unmounting temporary Windows mount (${MOUNTED_BY_US})..."
        udisksctl unmount -b "${MOUNTED_BY_US}" >/dev/null 2>&1 || true
    fi
    exit "${rc}"
}
trap cleanup EXIT

run_privileged() {
    if [[ "${EUID}" -eq 0 ]]; then
        bash -euo pipefail -c "$1" _ "${@:2}"
    elif sudo -n true 2>/dev/null; then
        sudo bash -euo pipefail -c "$1" _ "${@:2}"
    elif [[ "${USE_PKEXEC:-0}" == "1" ]] && command -v pkexec >/dev/null 2>&1; then
        setsid -w pkexec bash -euo pipefail -c "$1" _ "${@:2}" </dev/null
    elif [[ -t 0 ]]; then
        sudo bash -euo pipefail -c "$1" _ "${@:2}"
    elif command -v pkexec >/dev/null 2>&1; then
        pkexec bash -euo pipefail -c "$1" _ "${@:2}"
    else
        echo "Error: Root privileges required (neither interactive sudo nor pkexec available)." >&2
        exit 1
    fi
}

stop_user_audio_for_reload() {
    if [[ "${DO_RELOAD}" -ne 1 ]]; then
        return 0
    fi
    if systemctl --user is-active --quiet hex.service 2>/dev/null; then
        HEX_WAS_ACTIVE=1
        echo "==> Pausing hex.service before kernel audio reload..."
        systemctl --user stop hex.service
    fi
    echo "==> Stopping PipeWire / WirePlumber user units to release /dev/snd/*..."
    AUDIO_STOPPED=1
    systemctl --user stop \
        wireplumber.service \
        pipewire-pulse.socket pipewire-pulse.service \
        pipewire.socket pipewire.service 2>/dev/null || true
    sleep 1
}

if [[ "${UNINSTALL}" -eq 1 ]]; then
    echo "==> Removing Cirrus CS35L56 (${SUBSYS_ID}) firmware from ${FW_DEST_DIR}..."
    stop_user_audio_for_reload
    run_privileged '
        dest="$1"
        base="$2"
        do_reload="$3"
        rm -f "${dest}/${base}.wmfw" "${dest}/${base}"-*.wmfw "${dest}/${base}"-*.bin
        rm -f "${dest}/cs35l56/CS35L56_Rev"*.wmfw
        rmdir --ignore-fail-on-non-empty "${dest}/cs35l56" "${dest}" 2>/dev/null || true
        if [[ "${do_reload}" -eq 1 ]]; then
            modprobe -r mt8901_acp_sdw_legacy_mach && modprobe -r snd_soc_cs35l56_sdw
            modprobe snd_soc_cs35l56_sdw && modprobe mt8901_acp_sdw_legacy_mach
        fi
    ' "${FW_DEST_DIR}" "${FW_BASE}" "${DO_RELOAD}"
    sleep 2
    restore_user_audio
    echo "==> Uninstall complete."
    exit 0
fi

find_windows_driver_dir() {
    local win_root=""
    local cand=""

    # 1. Check already-mounted Windows partitions first
    while IFS= read -r mp; do
        if [[ -d "${mp}/Windows/System32/DriverStore/FileRepository" ]]; then
            win_root="${mp}"
            break
        fi
    done < <(findmnt -rn -o TARGET | sed 's/\\x20/ /g')

    # 2. Otherwise mount the local Windows NTFS partition read-only via udisksctl
    if [[ -z "${win_root}" ]]; then
        local blk=""
        for dev in /dev/disk/by-label/Windows /dev/nvme0n1p3; do
            if [[ -b "${dev}" ]]; then
                blk="$(readlink -f "${dev}")"
                break
            fi
        done
        if [[ -z "${blk}" ]]; then
            blk="$(lsblk -pnro NAME,FSTYPE,LABEL | awk '$2=="ntfs" && $3=="Windows" {print $1; exit}')"
        fi
        if [[ -z "${blk}" ]]; then
            echo "Error: Could not find a Windows partition. Mount it manually or pass --driver-dir <dir>." >&2
            exit 1
        fi
        echo "==> Mounting Windows partition (${blk}) read-only via udisksctl..." >&2
        udisksctl mount -b "${blk}" -o ro >/dev/null
        MOUNTED_BY_US="${blk}"
        win_root="$(findmnt -rn -S "${blk}" -o TARGET | head -n1 | sed 's/\\x20/ /g')"
    fi

    local repo="${win_root}/Windows/System32/DriverStore/FileRepository"
    local newest=""
    local newest_mtime=0
    shopt -s nullglob
    for cand in "${repo}"/xucsmeext_8e6a_fdl.inf_arm64_*/; do
        [[ -d "${cand}" ]] || continue
        if compgen -G "${cand}fw/35L56/*/dflt/b0_dflt_35l56_*.wmfw" >/dev/null; then
            local mtime
            mtime="$(stat -c '%Y' "${cand}")"
            if (( mtime >= newest_mtime )); then
                newest_mtime="${mtime}"
                newest="${cand%/}"
            fi
        fi
    done
    shopt -u nullglob

    if [[ -z "${newest}" ]]; then
        echo "Error: No xucsmeext_8e6a_fdl.inf_arm64_* package found under ${repo}." >&2
        exit 1
    fi
    DRIVER_DIR="${newest}"
}

verify_magic() {
    local file="$1"
    local expected="$2"
    if [[ ! -f "${file}" ]]; then
        echo "Error: Missing firmware file: ${file}" >&2
        exit 1
    fi
    local magic
    magic="$(head -c 4 "${file}")"
    if [[ "${magic}" != "${expected}" ]]; then
        echo "Error: Invalid header magic in ${file} (expected '${expected}', got '${magic}')" >&2
        exit 1
    fi
}

declare -A ROLES=(
    [l0u0]="Right Woofer (RW, sdw:0:0:01fa:3556:01:0)"
    [l0u1]="Left Woofer  (LW, sdw:0:0:01fa:3556:01:1)"
    [l0u2]="Left Tweeter (LT, sdw:0:0:01fa:3556:01:2)"
    [l0u3]="Right Tweeter(RT, sdw:0:0:01fa:3556:01:3)"
)
declare -A TUNINGS=()

if [[ "${FROM_WINDOWS}" -eq 0 && -d "${BUNDLED_DIR}/cs35l56" ]]; then
    echo "==> Using bundled Cirrus firmware from ${BUNDLED_DIR}"
    if [[ -f "${BUNDLED_DIR}/SHA256SUMS" ]]; then
        (cd "${BUNDLED_DIR}" && sha256sum -c --quiet SHA256SUMS)
    fi
    shopt -s nullglob
    wmfw_matches=( "${BUNDLED_DIR}"/cs35l56/CS35L56_Rev*.wmfw )
    shopt -u nullglob
    if [[ "${#wmfw_matches[@]}" -eq 0 ]]; then
        echo "Error: Missing CS35L56_Rev*.wmfw under ${BUNDLED_DIR}/cs35l56/" >&2
        exit 1
    fi
    SRC_WMFW="${wmfw_matches[0]}"
    DEST_WMFW_REL="cs35l56/$(basename "${SRC_WMFW}")"
    for uid in l0u0 l0u1 l0u2 l0u3; do
        TUNINGS[${uid}]="${BUNDLED_DIR}/${FW_PREFIX}-${uid}.bin"
    done
else
    if [[ -z "${DRIVER_DIR}" ]]; then
        find_windows_driver_dir
    fi
    echo "==> Extracting from HP Windows Cirrus driver package: ${DRIVER_DIR}"
    shopt -s nullglob
    wmfw_matches=( "${DRIVER_DIR}"/fw/35L56/*/dflt/b0_dflt_35l56_*.wmfw )
    shopt -u nullglob
    if [[ "${#wmfw_matches[@]}" -eq 0 ]]; then
        echo "Error: Could not locate b0_dflt_35l56_*.wmfw under ${DRIVER_DIR}/fw/35L56/" >&2
        exit 1
    fi
    SRC_WMFW="${wmfw_matches[0]}"
    FW_VER="$(basename "$(dirname "$(dirname "${SRC_WMFW}")")")"
    DEST_WMFW_REL="cs35l56/CS35L56_Rev${FW_VER}.wmfw"
    TN_DIR="${DRIVER_DIR}/tn/35L56/8E6A/dflt"
    TUNINGS[l0u0]="${TN_DIR}/b0_dflt_8e6a_rw_l0u0.bin"
    TUNINGS[l0u1]="${TN_DIR}/b0_dflt_8e6a_lw_l0u1.bin"
    TUNINGS[l0u2]="${TN_DIR}/b0_dflt_8e6a_lt_l0u2.bin"
    TUNINGS[l0u3]="${TN_DIR}/b0_dflt_8e6a_rt_l0u3.bin"
fi

verify_magic "${SRC_WMFW}" "WMFW"
for uid in l0u0 l0u1 l0u2 l0u3; do
    verify_magic "${TUNINGS[${uid}]}" "WMDR"
done

if [[ "${SAVE_TO_REPO}" -eq 1 ]]; then
    echo "==> Updating bundled firmware in ${BUNDLED_DIR}..."
    mkdir -p "${BUNDLED_DIR}/cs35l56"
    install -Dm644 "${SRC_WMFW}" "${BUNDLED_DIR}/${DEST_WMFW_REL}"
    for uid in l0u0 l0u1 l0u2 l0u3; do
        install -Dm644 "${TUNINGS[${uid}]}" "${BUNDLED_DIR}/${FW_PREFIX}-${uid}.bin"
    done
    (
        cd "${BUNDLED_DIR}"
        sha256sum "${DEST_WMFW_REL}" \
            "${FW_PREFIX}-l0u0.bin" \
            "${FW_PREFIX}-l0u1.bin" \
            "${FW_PREFIX}-l0u2.bin" \
            "${FW_PREFIX}-l0u3.bin" > SHA256SUMS
    )
fi

STAGE_DIR="$(mktemp -d)"
chmod 755 "${STAGE_DIR}"
install -Dm644 "${SRC_WMFW}" "${STAGE_DIR}/${DEST_WMFW_REL}"
ln -s "${DEST_WMFW_REL}" "${STAGE_DIR}/${FW_PREFIX}.wmfw"

echo "==> Verified Halo DSP firmware & hardware-keyed speaker protection tunings:"
printf '    %-44s <- %s (SHA256: %s)\n' \
    "${DEST_WMFW_REL}" "$(basename "${SRC_WMFW}")" "$(sha256sum "${SRC_WMFW}" | awk '{print $1}')"
for uid in l0u0 l0u1 l0u2 l0u3; do
    src="${TUNINGS[${uid}]}"
    dst="${FW_PREFIX}-${uid}.bin"
    install -Dm644 "${src}" "${STAGE_DIR}/${dst}"
    printf '    %-44s <- %-46s [%s]\n' \
        "${dst}" "$(basename "${src}")" "${ROLES[${uid}]}"
done

if [[ "${DO_RELOAD}" -eq 1 && -d "/lib/modules/$(uname -r)/build" && -f "${SCRIPT_DIR}/cs35l56_live_reset.c" ]]; then
    echo "==> Building transient CS35L56 live-reset helper against $(uname -r)..."
    mkdir -p "${STAGE_DIR}/reset"
    cp "${SCRIPT_DIR}/cs35l56_live_reset.c" "${STAGE_DIR}/reset/"
    printf 'obj-m += cs35l56_live_reset.o\n' > "${STAGE_DIR}/reset/Makefile"
    make -s -C "/lib/modules/$(uname -r)/build" M="${STAGE_DIR}/reset" modules
fi

stop_user_audio_for_reload

echo "==> Installing into ${FW_DEST_DIR} and reloading SoundWire CS35L56 driver..."
run_privileged '
    stage="$1"
    dest="$2"
    fw_rel="$3"
    prefix="$4"
    base="$5"
    do_reload="$6"

    if [[ -w /sys/kernel/debug/dynamic_debug/control ]]; then
        echo "func wm_adsp_request_firmware_file -p" > /sys/kernel/debug/dynamic_debug/control 2>/dev/null || true
        echo "module snd_soc_cs35l56 -p" > /sys/kernel/debug/dynamic_debug/control 2>/dev/null || true
    fi

    install -Dm644 "${stage}/${fw_rel}" "${dest}/${fw_rel}"
    ln -sfn "${fw_rel}" "${dest}/${prefix}.wmfw"
    ln -sfn "${prefix}.wmfw" "${dest}/${base}.wmfw"
    for uid in l0u0 l0u1 l0u2 l0u3; do
        install -Dm644 "${stage}/${prefix}-${uid}.bin" "${dest}/${prefix}-${uid}.bin"
        ln -sfn "${prefix}-${uid}.bin" "${dest}/${base}-${uid}.bin"
    done

    if [[ "${do_reload}" -eq 1 ]]; then
        modprobe -r mt8901_acp_sdw_legacy_mach
        if [[ -f "${stage}/reset/cs35l56_live_reset.ko" ]]; then
            insmod "${stage}/reset/cs35l56_live_reset.ko" 2>/dev/null || true
        fi
        modprobe -r snd_soc_cs35l56_sdw
        modprobe snd_soc_cs35l56_sdw
        modprobe mt8901_acp_sdw_legacy_mach
    fi
' "${STAGE_DIR}" "${FW_DEST_DIR}" "${DEST_WMFW_REL}" "${FW_PREFIX}" "${FW_BASE}" "${DO_RELOAD}"

if [[ "${DO_RELOAD}" -eq 1 ]]; then
    echo "==> Waiting for CS35L56 Halo DSP boot, speaker crossover tunings, & UEFI calibration..."
    for _ in {1..30}; do
        if grep -q "mt8901soundwire" /proc/asound/cards 2>/dev/null; then
            sleep 1
            break
        fi
        sleep 0.5
    done
fi

restore_user_audio

echo "==> Kernel CS35L56 DSP & calibration status:"
journalctl -k -n 45 --no-pager | grep -E 'cs35l56|mtk_sdw_mc' || true
