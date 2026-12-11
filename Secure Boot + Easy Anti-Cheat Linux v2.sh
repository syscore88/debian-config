#!/usr/bin/env bash

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    sys_lang="${sys_lang//\"/}"
    sys_lang="${sys_lang//\'/}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
info() { local m; m="$(_pick_msg "$1" "$2")"; echo "${GRN}[+]${RST} $m"; }
warn() { local m; m="$(_pick_msg "$1" "$2")"; echo "${YLW}[!]${RST} $m"; }
die()  { local m; m="$(_pick_msg "$1" "$2")"; echo "${RED}[x]${RST} $m" >&2; exit 1; }

SUDO_KEEPALIVE_PID=""
DO_REBOOT=0
REBOOT_TO_FIRMWARE=0

cleanup_on_exit() {
    local exit_code=$?
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ "$exit_code" -eq 0 && "${DO_REBOOT:-0}" == "1" ]]; then
        if [[ "${REBOOT_TO_FIRMWARE:-0}" == "1" ]]; then
            sudo systemctl reboot --firmware-setup || sudo systemctl reboot
        else
            sudo systemctl reboot
        fi
    else
        sudo -k 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT

MODE=""
WITH_EAC=""
REMOVE_EAC=0
ENROLL_MOK="auto"
WITH_FWUPD=1
SKIP_UPDATE=0
NO_FIRMWARE_SETUP=0
GRUB_ID="debian"
MOK_IMPORTED=0
MOK_REMOVAL_QUEUED=0

EAC_GRUB_DROPIN="/etc/default/grub.d/99-eac.cfg"
EAC_OPTS_BASE="lockdown=integrity lsm=landlock,lockdown,yama,integrity,bpf iommu.passthrough=0 module.sig_enforce=1 sysctl.kernel.kexec_load_disabled=1"

usage() {
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        cat <<EOF
Użycie: $0 [opcje]
  --mode=grub|systemd-boot   wymuś menedżer rozruchu (domyślnie autodetekcja)
  --eac                      konfiguruj Secure Boot + Easy Anti-Cheat Linux v2 (bez pytania)
  --no-eac                   konfiguruj tylko Secure Boot (bez pytania)
  --remove-eac               usuń parametry jądra EAC ($EAC_GRUB_DROPIN) i odśwież bootloader
  --enroll-mok               wymuś podpisanie DKMS i import klucza MOK (tylko bez EAC)
  --no-mok                   pomiń podpisywanie DKMS i import klucza MOK
  --no-fwupd                 pomiń instalację fwupd-amd64-signed
  --skip-update              pomiń apt-get update
  --no-firmware-setup        zamiast restartu do UEFI wykonaj zwykły restart
  -h, --help                 pomoc
EOF
    else
        cat <<EOF
Usage: $0 [options]
  --mode=grub|systemd-boot   force boot manager (autodetected by default)
  --eac                      configure Secure Boot + Easy Anti-Cheat Linux v2 (skip prompt)
  --no-eac                   configure Secure Boot only (skip prompt)
  --remove-eac               remove EAC kernel parameters ($EAC_GRUB_DROPIN) and refresh bootloader
  --enroll-mok               force DKMS signing and MOK key import (Secure Boot only)
  --no-mok                   skip DKMS signing and MOK key import
  --no-fwupd                 skip fwupd-amd64-signed installation
  --skip-update              skip apt-get update
  --no-firmware-setup        perform a regular reboot instead of rebooting into UEFI
  -h, --help                 help
EOF
    fi
}

for arg in "$@"; do
    case "$arg" in
        --mode=*) MODE="${arg#--mode=}" ;;
        --eac) WITH_EAC=1 ;;
        --no-eac) WITH_EAC=0 ;;
        --remove-eac) REMOVE_EAC=1 ;;
        --enroll-mok) ENROLL_MOK="yes" ;;
        --no-mok) ENROLL_MOK="no" ;;
        --no-fwupd) WITH_FWUPD=0 ;;
        --skip-update) SKIP_UPDATE=1 ;;
        --no-firmware-setup) NO_FIRMWARE_SETUP=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Nieznana opcja: $arg" "Unknown option: $arg" ;;
    esac
done

case "$MODE" in
    ""|grub|systemd-boot) ;;
    *) die "Nieprawidłowy tryb: $MODE" "Invalid mode: $MODE" ;;
esac

[[ $EUID -ne 0 ]] || die "Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z sudo." \
                         "Do not run this script as root. Run it as a regular user with sudo."
command -v sudo >/dev/null 2>&1 || die "Brak polecenia sudo." "sudo command not found."
[[ -d /sys/firmware/efi ]] || die "System nie jest uruchomiony w trybie UEFI." "The system is not booted in UEFI mode."
command -v apt-get >/dev/null 2>&1 || die "To nie jest system oparty na Debianie (brak apt-get)." "This is not a Debian-based system (apt-get not found)."
command -v dpkg >/dev/null 2>&1 || die "Brak polecenia dpkg." "dpkg command not found."

if [[ "$(uname -m)" != "x86_64" ]]; then
    die "Ten skrypt obsługuje wyłącznie architekturę x86_64 (amd64)." \
        "This script supports x86_64 (amd64) architecture only."
fi

if [[ -r /etc/os-release ]] && ! grep -qiE '^ID=debian|^ID_LIKE=.*debian' /etc/os-release; then
    warn "Nie wykryto Debiana w /etc/os-release - kontynuuję na własną odpowiedzialność." \
         "Debian was not detected in /etc/os-release - continuing at your own risk."
fi

detect_board_vendor() {
    local v=""
    if [[ -r /sys/devices/virtual/dmi/id/board_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/board_vendor 2>/dev/null || true)"
    fi
    if [[ -z "$v" && -r /sys/devices/virtual/dmi/id/sys_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || true)"
    fi
    echo "$v"
}

is_steam_deck() {
    local p=""
    if [[ -r /sys/devices/virtual/dmi/id/product_name ]]; then
        p="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true)"
    fi
    grep -qiE '^(Jupiter|Galileo|Steam Deck)$' <<< "$p"
}

if is_steam_deck; then
    die "Steam Deck nie ma standardowego przełącznika Secure Boot w UEFI - przerywam ze względów bezpieczeństwa." \
        "Steam Deck has no standard Secure Boot toggle in UEFI - aborting for safety."
fi

BOARD_VENDOR="$(detect_board_vendor)"
IS_ASUS=0
IS_GIGABYTE=0
IS_MSI=0
if grep -qiE 'asus|asustek' <<< "$BOARD_VENDOR"; then
    IS_ASUS=1
elif grep -qi 'gigabyte' <<< "$BOARD_VENDOR"; then
    IS_GIGABYTE=1
elif grep -qiE 'msi|micro-star' <<< "$BOARD_VENDOR"; then
    IS_MSI=1
fi

ask_yes_no() {
    local prompt_pl="$1" prompt_en="$2" choice=""
    echo -en "${BLU}==> $(_pick_msg "$prompt_pl" "$prompt_en")${RST}"
    if [[ -r /dev/tty ]]; then
        read -r choice < /dev/tty || return 1
    else
        read -r choice || return 1
    fi
    case "$choice" in
        [YyTt]*) return 0 ;;
        *) return 1 ;;
    esac
}

ask_eac_mode() {
    local choice=""
    while true; do
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo "${BLU}==> Wybierz tryb konfiguracji dla Debiana:${RST}"
            echo "  1) Tylko Secure Boot (Debian shim-signed + podpisane jądro + DKMS MOK)"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2 - bez lokalnych kluczy MOK)"
            echo -en "${BLU}==> Wybór [1/2]: ${RST}"
        else
            echo "${BLU}==> Choose Debian setup mode:${RST}"
            echo "  1) Secure Boot only (Debian shim-signed + signed kernel + DKMS MOK)"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2 - no local MOK keys)"
            echo -en "${BLU}==> Choice [1/2]: ${RST}"
        fi
        if [[ -r /dev/tty ]]; then
            read -r choice < /dev/tty || die "Przerwano wybór trybu." "Mode selection aborted."
        else
            read -r choice || die "Przerwano wybór trybu." "Mode selection aborted."
        fi
        case "$choice" in
            1)
                WITH_EAC=0
                info "Wybrano: tylko Secure Boot." "Selected: Secure Boot only."
                return 0
                ;;
            2)
                WITH_EAC=1
                info "Wybrano: Secure Boot + Easy Anti-Cheat (Linux v2)." \
                     "Selected: Secure Boot + Easy Anti-Cheat (Linux v2)."
                return 0
                ;;
            *)
                warn "Wpisz 1 lub 2." "Enter 1 or 2."
                ;;
        esac
    done
}

print_uefi_enable_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: Boot -> Secure Boot -> OS Type: Windows UEFI Mode oraz Secure Boot Mode: Standard (przywróć fabryczne klucze Microsoft, jeśli były czyszczone)." \
             "ASUS: Boot -> Secure Boot -> OS Type: Windows UEFI Mode and Secure Boot Mode: Standard (restore factory Microsoft keys if cleared)."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: Secure Boot Mode: Standard (fabryczne klucze Microsoft) i włącz Secure Boot." \
             "MSI: Secure Boot Mode: Standard (factory Microsoft keys) and enable Secure Boot."
    elif [[ $IS_GIGABYTE -eq 1 ]]; then
        warn "Gigabyte: ustaw Secure Boot Mode: Standard (Restore Factory Keys, jeśli był Setup Mode) i włącz Secure Boot." \
             "Gigabyte: set Secure Boot Mode: Standard (Restore Factory Keys if in Setup Mode) and enable Secure Boot."
    else
        warn "W UEFI ustaw Secure Boot na Enabled w trybie Standard (z fabrycznymi kluczami Microsoft - Debian korzysta z shim-signed i NIE wymaga Setup Mode)." \
             "In UEFI set Secure Boot to Enabled in Standard mode (with factory Microsoft keys - Debian uses shim-signed and does NOT require Setup Mode)."
    fi
}

if [[ $REMOVE_EAC -eq 0 && -z "$WITH_EAC" ]]; then
    ask_eac_mode
fi

sudo -v

(
    set +e
    trap - ERR
    while kill -0 "$$" 2>/dev/null; do
        sleep 50
        kill -0 "$$" 2>/dev/null || exit 0
        sudo -n -v 2>/dev/null || exit 0
    done
) </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

find_files() {
    { sudo find "$1" -mindepth "$3" -maxdepth "$3" -type f -iname "$2" 2>/dev/null || true; } | sort
}

detect_esp() {
    local p
    if command -v bootctl >/dev/null 2>&1; then
        p=$(sudo bootctl --print-esp-path 2>/dev/null || true)
        if [[ -n "$p" && -d "$p" ]]; then
            sudo ls "$p" >/dev/null 2>&1 || true
            if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
                echo "$p"
                return 0
            fi
        fi
    fi
    for p in /boot/efi /efi /boot; do
        [[ -d "$p" ]] || continue
        sudo ls "$p" >/dev/null 2>&1 || true
        if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

ESP=$(detect_esp) || die "Nie można wykryć partycji ESP." "Unable to detect the ESP partition."
info "ESP: $ESP" "ESP: $ESP"
if [[ -n "$BOARD_VENDOR" ]]; then
    info "Producent płyty głównej: $BOARD_VENDOR" "Motherboard vendor: $BOARD_VENDOR"
fi

detect_mode() {
    if command -v grub-install >/dev/null 2>&1 || dpkg-query -W -f='${Status}' grub-efi-amd64-bin 2>/dev/null | grep -q 'install ok installed'; then
        if [[ -n "$(find_files "$ESP/EFI" grubx64.efi 2)" ]] \
            || [[ -n "$(find_files "$ESP/EFI" shimx64.efi 2)" ]] \
            || sudo test -f /boot/grub/grub.cfg; then
            echo grub
            return 0
        fi
    fi
    if command -v bootctl >/dev/null 2>&1 && sudo bootctl is-installed >/dev/null 2>&1; then
        echo systemd-boot
        return 0
    fi
    if command -v grub-install >/dev/null 2>&1; then
        echo grub
        return 0
    fi
    return 1
}

if [[ -z "$MODE" ]]; then
    MODE=$(detect_mode) || die "Nie wykryto GRUB ani systemd-boot. Użyj --mode=." \
                               "Neither GRUB nor systemd-boot was detected. Use --mode=."
    info "Wykryty menedżer rozruchu: $MODE" "Detected boot manager: $MODE"
else
    info "Wymuszony menedżer rozruchu: $MODE" "Forced boot manager: $MODE"
fi

remove_eac_config() {
    local changed=0
    if sudo test -f "$EAC_GRUB_DROPIN"; then
        info "Usuwanie $EAC_GRUB_DROPIN..." "Removing $EAC_GRUB_DROPIN..."
        sudo rm -f "$EAC_GRUB_DROPIN"
        changed=1
    fi
    if [[ "$MODE" == "grub" ]] && command -v update-grub >/dev/null 2>&1; then
        info "Regenerowanie konfiguracji GRUB..." "Regenerating GRUB configuration..."
        sudo update-grub
    elif [[ "$MODE" == "systemd-boot" ]] && sudo test -f /etc/kernel/cmdline.eac.bak; then
        info "Przywracanie /etc/kernel/cmdline z kopii zapasowej..." "Restoring /etc/kernel/cmdline from backup..."
        sudo mv /etc/kernel/cmdline.eac.bak /etc/kernel/cmdline
        changed=1
        if command -v kernel-install >/dev/null 2>&1; then
            sudo dpkg-reconfigure -f noninteractive "linux-image-$(uname -r)" 2>/dev/null || true
        fi
    fi
    if [[ $changed -eq 1 ]]; then
        info "Usunięto konfigurację parametrów jądra EAC." "Removed EAC kernel parameter configuration."
    else
        info "Nie znaleziono aktywnej konfiguracji parametrów EAC." "No active EAC parameter configuration found."
    fi
    if ask_yes_no "Czy chcesz teraz zrestartować system? [T/N]: " "Do you want to restart the system now? [Y/N]: "; then
        DO_REBOOT=1
    fi
    exit 0
}

if [[ $REMOVE_EAC -eq 1 ]]; then
    remove_eac_config
fi

pkg_available() {
    apt-cache show "$1" >/dev/null 2>&1
}

pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

get_dkms_mok_paths() {
    DKMS_MOK_KEY="/var/lib/dkms/mok.key"
    DKMS_MOK_PUB="/var/lib/dkms/mok.pub"
    if [[ -r /etc/dkms/framework.conf ]]; then
        local k p
        k=$(awk -F= '/^[[:space:]]*mok_signing_key[[:space:]]*=/ { gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", $2); print $2; exit }' /etc/dkms/framework.conf)
        p=$(awk -F= '/^[[:space:]]*mok_certificate[[:space:]]*=/ { gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", $2); print $2; exit }' /etc/dkms/framework.conf)
        [[ -n "$k" ]] && DKMS_MOK_KEY="$k"
        [[ -n "$p" ]] && DKMS_MOK_PUB="$p"
    fi
}

check_eac_prerequisites() {
    local tpm_ver="" kcfg=""
    if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
        tpm_ver=$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || true)
    fi
    if [[ "$tpm_ver" != "2" && ! -e /dev/tpmrm0 ]]; then
        die "Brak TPM 2.0 - Easy Anti-Cheat Linux v2 wymaga włączonego TPM 2.0 (AMD fTPM / Intel PTT) w UEFI." \
            "TPM 2.0 not found - Easy Anti-Cheat Linux v2 requires TPM 2.0 (AMD fTPM / Intel PTT) enabled in UEFI."
    fi

    if [[ ! -e /sys/firmware/acpi/tables/DMAR && ! -e /sys/firmware/acpi/tables/IVRS ]] \
        && ! compgen -G "/sys/kernel/iommu_groups/*" >/dev/null 2>&1; then
        die "Brak aktywnego IOMMU - Easy Anti-Cheat Linux v2 wymaga włączonego IOMMU (AMD-Vi / Intel VT-d) w UEFI." \
            "Active IOMMU not found - Easy Anti-Cheat Linux v2 requires IOMMU (AMD-Vi / Intel VT-d) enabled in UEFI."
    fi

    kcfg="/boot/config-$(uname -r)"
    if [[ -r "$kcfg" ]]; then
        if ! grep -qx 'CONFIG_BPF_LSM=y' "$kcfg"; then
            warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_BPF_LSM=y - EAC Linux v2 może nie uruchomić się na tym jądrze (zalecany Debian 13 Trixie / nowsze jądro z backports)." \
                 "Current kernel ($(uname -r)) lacks CONFIG_BPF_LSM=y - EAC Linux v2 may fail on this kernel (Debian 13 Trixie / newer backports kernel recommended)."
        fi
        if ! grep -qx 'CONFIG_SECURITY_LOCKDOWN_LSM=y' "$kcfg"; then
            warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_SECURITY_LOCKDOWN_LSM=y." \
                 "Current kernel ($(uname -r)) lacks CONFIG_SECURITY_LOCKDOWN_LSM=y."
        fi
        if ! grep -qx 'CONFIG_MODULE_SIG=y' "$kcfg"; then
            warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_MODULE_SIG=y." \
                 "Current kernel ($(uname -r)) lacks CONFIG_MODULE_SIG=y."
        fi
    fi

    if command -v dkms >/dev/null 2>&1 && [[ -n "$(dkms status 2>/dev/null || true)" ]]; then
        warn "Wykryto moduły DKMS (np. sterownik NVIDIA) - w trybie EAC v2 lokalny klucz MOK jest blokowany, więc niepodpisane przez Debiana moduły DKMS nie załadują się przy lockdown=integrity i module.sig_enforce=1." \
             "DKMS modules detected (e.g. NVIDIA driver) - local MOK keys are blocked in EAC v2 mode, so DKMS modules without Debian's official signature will not load under lockdown=integrity and module.sig_enforce=1."
    fi

    if [[ "$ENROLL_MOK" == "yes" ]]; then
        warn "Ignoruję --enroll-mok w trybie EAC Linux v2 (własny klucz MOK blokuje uruchamianie gier z EAC)." \
             "Ignoring --enroll-mok in EAC Linux v2 mode (custom MOK keys prevent EAC games from launching)."
    fi
}

if [[ $WITH_EAC -eq 1 ]]; then
    check_eac_prerequisites
fi

if [[ $SKIP_UPDATE -eq 0 ]]; then
    info "Odświeżanie listy pakietów apt..." "Updating apt package lists..."
    sudo apt-get update
fi

PKGS=(mokutil efibootmgr)
if [[ "$MODE" == "grub" ]]; then
    PKGS+=(shim-signed grub-efi-amd64-signed)
elif [[ "$MODE" == "systemd-boot" ]]; then
    PKGS+=(shim-signed)
    if pkg_available systemd-boot-efi-amd64-signed; then
        PKGS+=(systemd-boot-efi-amd64-signed)
    else
        warn "Pakiet systemd-boot-efi-amd64-signed nie jest dostępny w repozytoriach tego wydania Debiana - dla pełnego Secure Boot z shim-signed zalecany jest GRUB." \
             "Package systemd-boot-efi-amd64-signed is not available in this Debian release - GRUB is recommended for full shim-signed Secure Boot."
    fi
fi

if [[ $WITH_FWUPD -eq 1 ]] && pkg_installed fwupd && pkg_available fwupd-amd64-signed; then
    PKGS+=(fwupd-amd64-signed)
fi

if [[ $WITH_EAC -eq 1 ]]; then
    pkg_available tpm2-tools && PKGS+=(tpm2-tools)
    pkg_available sbsigntool && PKGS+=(sbsigntool)
else
    if command -v dkms >/dev/null 2>&1 && ! command -v openssl >/dev/null 2>&1; then
        pkg_available openssl && PKGS+=(openssl)
    fi
fi

if ! dpkg-query -W -f='${Package}\n' 'linux-image-*' 2>/dev/null | grep -qE '^linux-image-[0-9].*-amd64$'; then
    warn "Nie wykryto oficjalnego podpisanego jądra Debiana (linux-image-*-amd64). Instaluję linux-image-amd64..." \
         "No official signed Debian kernel (linux-image-*-amd64) detected. Installing linux-image-amd64..."
    PKGS+=(linux-image-amd64)
fi

info "Instalacja wymaganych pakietów (${PKGS[*]})..." "Installing required packages (${PKGS[*]})..."
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${PKGS[@]}"

get_sb_state() {
    local st=""
    SB_ENABLED=0
    SETUP_MODE=0
    st="$(mokutil --sb-state 2>/dev/null || true)"
    if grep -qi 'SecureBoot enabled' <<< "$st"; then
        SB_ENABLED=1
    fi
    if [[ -r /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c ]]; then
        local byte
        byte=$(tail -c +5 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c 2>/dev/null | od -An -tu1 | tr -d ' \n' || true)
        [[ "$byte" == "1" ]] && SETUP_MODE=1
    fi
}

get_sb_state
if [[ $SETUP_MODE -eq 1 ]]; then
    warn "Firmware znajduje się w Setup Mode! Debian używa oficjalnego shim-signed podpisanego przez Microsoft - w UEFI przywróć fabryczne klucze (Restore Factory Keys) i włącz Secure Boot w trybie Standard." \
         "Firmware is in Setup Mode! Debian uses official Microsoft-signed shim-signed - restore factory keys in UEFI and enable Secure Boot in Standard mode."
fi

build_eac_cmdline_extra() {
    local opts="$EAC_OPTS_BASE"
    if grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        opts="$opts intel_iommu=on"
    fi
    echo "$opts"
}

configure_grub() {
    local shim_path shim_parent eac_opts

    shim_path=$(sudo find "$ESP/EFI" -mindepth 2 -maxdepth 2 -type f -iname shimx64.efi ! -ipath "$ESP/EFI/BOOT/*" 2>/dev/null | head -n1 || true)
    if [[ -n "$shim_path" ]]; then
        shim_parent="${shim_path%/*}"
        GRUB_ID="${shim_parent##*/}"
    fi

    if [[ $WITH_EAC -eq 1 ]]; then
        eac_opts="$(build_eac_cmdline_extra)"
        info "Zapisywanie parametrów jądra Easy Anti-Cheat w $EAC_GRUB_DROPIN..." \
             "Writing Easy Anti-Cheat kernel parameters to $EAC_GRUB_DROPIN..."
        sudo install -d -m 755 /etc/default/grub.d
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT %s"\n' "$eac_opts" | sudo tee "$EAC_GRUB_DROPIN" >/dev/null
    fi

    info "Instalacja podpisanego GRUB + shim-signed na ESP ($ESP, ID: $GRUB_ID)..." \
         "Installing signed GRUB + shim-signed on ESP ($ESP, ID: $GRUB_ID)..."
    sudo grub-install --target=x86_64-efi --efi-directory="$ESP" \
        --bootloader-id="$GRUB_ID" --uefi-secure-boot

    info "Generowanie konfiguracji GRUB (update-grub)..." "Generating GRUB configuration (update-grub)..."
    sudo update-grub
}

configure_systemd_boot() {
    local eac_opts cur_cmdline new_cmdline

    if command -v bootctl >/dev/null 2>&1; then
        info "Aktualizacja systemd-boot..." "Updating systemd-boot..."
        sudo bootctl update || sudo bootctl install
    fi

    if [[ $WITH_EAC -eq 1 ]]; then
        eac_opts="$(build_eac_cmdline_extra)"
        if sudo test -f /etc/kernel/cmdline; then
            if ! sudo test -f /etc/kernel/cmdline.eac.bak; then
                sudo cp -p /etc/kernel/cmdline /etc/kernel/cmdline.eac.bak
            fi
            cur_cmdline=$(grep -vE '^[[:space:]]*(#|$)' /etc/kernel/cmdline | tr '\n' ' ')
        else
            cur_cmdline=$(sed -E 's/(^| )BOOT_IMAGE=[^ ]*//g; s/(^| )initrd=[^ ]*//g' /proc/cmdline)
        fi
        cur_cmdline=$(echo "$cur_cmdline" | sed -E \
            's/(^| )lockdown=[^ ]*//g; s/(^| )lsm=[^ ]*//g; s/(^| )iommu\.passthrough=[^ ]*//g; s/(^| )module\.sig_enforce=[^ ]*//g; s/(^| )sysctl\.kernel\.kexec_load_disabled=[^ ]*//g; s/(^| )intel_iommu=[^ ]*//g; s/[[:space:]]+/ /g; s/^ +| +$//g')
        new_cmdline="$cur_cmdline $eac_opts"
        info "Aktualizacja /etc/kernel/cmdline dla Easy Anti-Cheat..." \
             "Updating /etc/kernel/cmdline for Easy Anti-Cheat..."
        printf '%s\n' "$new_cmdline" | sudo tee /etc/kernel/cmdline >/dev/null
        if dpkg-query -W -f='${Status}' "linux-image-$(uname -r)" 2>/dev/null | grep -q 'install ok installed'; then
            sudo dpkg-reconfigure -f noninteractive "linux-image-$(uname -r)" 2>/dev/null || true
        fi
    fi
}

kernel_has_unsigned_dkms() {
    local kver="$1"
    local dkms_dir="" ko signer
    local -a kos=()

    if [[ -d "/lib/modules/$kver/updates/dkms" ]]; then
        dkms_dir="/lib/modules/$kver/updates/dkms"
    elif [[ -d "/usr/lib/modules/$kver/updates/dkms" ]]; then
        dkms_dir="/usr/lib/modules/$kver/updates/dkms"
    else
        return 1
    fi

    mapfile -t kos < <(sudo find "$dkms_dir" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) 2>/dev/null || true)
    for ko in "${kos[@]}"; do
        [[ -n "$ko" ]] || continue
        signer=$(modinfo -F signer "$ko" 2>/dev/null || true)
        if [[ -z "$signer" ]]; then
            return 0
        fi
    done
    return 1
}

rebuild_and_sign_dkms_modules() {
    local force_all="${1:-0}"
    local dkms_out line mod ver kver
    local -A kernels_to_update=()
    local -a entries=()

    command -v dkms >/dev/null 2>&1 || return 0
    dkms_out="$(dkms status 2>/dev/null || true)"
    [[ -n "$dkms_out" ]] || return 0

    mapfile -t entries < <(awk '
        /: installed/ {
            gsub(/, +/, ",")
            split($0, fields, ",")
            m = split(fields[1], a, "/")
            if (m == 2) {
                mod = a[1]; ver = a[2]; kver = fields[2]
            } else {
                mod = fields[1]; ver = fields[2]; kver = fields[3]
            }
            if (mod != "" && ver != "" && kver != "") print mod "\t" ver "\t" kver
        }
    ' <<< "$dkms_out")

    (( ${#entries[@]} > 0 )) || return 0

    for line in "${entries[@]}"; do
        IFS=$'\t' read -r mod ver kver <<< "$line"
        if [[ "$force_all" -eq 1 ]] || kernel_has_unsigned_dkms "$kver"; then
            info "Przebudowywanie i podpisywanie modułu DKMS: $mod/$ver dla jądra $kver..." \
                 "Rebuilding and signing DKMS module: $mod/$ver for kernel $kver..."
            if sudo dkms build --force -m "$mod" -v "$ver" -k "$kver" \
                && sudo dkms install --force -m "$mod" -v "$ver" -k "$kver"; then
                kernels_to_update["$kver"]=1
            else
                warn "Nie udało się przebudować modułu DKMS $mod/$ver dla $kver (sprawdź czy zainstalowane są nagłówki linux-headers-$kver)." \
                     "Failed to rebuild DKMS module $mod/$ver for $kver (check if linux-headers-$kver is installed)."
            fi
        else
            info "Moduły DKMS dla jądra $kver ($mod/$ver) są już podpisane." \
                 "DKMS modules for kernel $kver ($mod/$ver) are already signed."
        fi
    done

    if command -v update-initramfs >/dev/null 2>&1; then
        for kver in "${!kernels_to_update[@]}"; do
            info "Aktualizacja initramfs dla jądra $kver..." "Updating initramfs for kernel $kver..."
            sudo update-initramfs -u -k "$kver"
        done
    fi
}

configure_dkms_mok_secureboot() {
    local new_mok=0
    local dkms_status_out=""

    [[ "$ENROLL_MOK" != "no" ]] || return 0
    get_dkms_mok_paths

    if command -v dkms >/dev/null 2>&1; then
        dkms_status_out="$(dkms status 2>/dev/null || true)"
    fi

    if [[ -n "$dkms_status_out" ]] && { ! sudo test -f "$DKMS_MOK_KEY" || ! sudo test -f "$DKMS_MOK_PUB"; }; then
        info "Generowanie pary kluczy MOK dla podpisywania modułów DKMS..." \
             "Generating MOK key pair for DKMS module signing..."
        sudo install -d -m 755 "$(dirname "$DKMS_MOK_KEY")" "$(dirname "$DKMS_MOK_PUB")"
        sudo dkms generate_mok 2>/dev/null || true
        if ! sudo test -f "$DKMS_MOK_KEY" || ! sudo test -f "$DKMS_MOK_PUB"; then
            command -v openssl >/dev/null 2>&1 || die "Brak openssl do wygenerowania klucza DKMS MOK." "openssl not found to generate DKMS MOK key."
            sudo openssl req -new -x509 -newkey rsa:2048 \
                -keyout "$DKMS_MOK_KEY" -outform DER -out "$DKMS_MOK_PUB" \
                -nodes -days 36500 -subj "/CN=DKMS module signing key/"
            sudo chmod 600 "$DKMS_MOK_KEY"
            sudo chmod 644 "$DKMS_MOK_PUB"
        fi
        new_mok=1
    fi

    if [[ -n "$dkms_status_out" ]]; then
        rebuild_and_sign_dkms_modules "$new_mok"
    fi

    sudo test -f "$DKMS_MOK_PUB" || return 0

    if mokutil --test-key "$DKMS_MOK_PUB" 2>/dev/null | grep -qi 'is already enrolled'; then
        info "Klucz DKMS MOK ($DKMS_MOK_PUB) jest już zarejestrowany w UEFI." \
             "DKMS MOK key ($DKMS_MOK_PUB) is already enrolled in UEFI."
        return 0
    fi

    info "Importowanie klucza DKMS MOK ($DKMS_MOK_PUB) przez mokutil..." \
         "Importing DKMS MOK key ($DKMS_MOK_PUB) via mokutil..."
    info "Ustaw jednorazowe hasło MOK i potwierdź je po restarcie (Enroll MOK -> Continue -> Yes):" \
         "Set a one-time MOK password and confirm it after reboot (Enroll MOK -> Continue -> Yes):"
    sudo mokutil --import "$DKMS_MOK_PUB"
    MOK_IMPORTED=1
}

check_eac_mok_conflicts() {
    local enrolled_out pending_out subjects_count dkms_enrolled=0
    local -a subjects=()

    get_dkms_mok_paths

    pending_out="$(mokutil --list-new 2>&1 || true)"
    if grep -qiE '^[[:space:]]*Subject:' <<< "$pending_out"; then
        warn "Wykryto oczekujący import nowego klucza MOK (mokutil --list-new) - jego rejestracja zablokuje Easy Anti-Cheat Linux v2!" \
             "Pending MOK key import detected (mokutil --list-new) - enrolling it will block Easy Anti-Cheat Linux v2!"
        if ask_yes_no "Anulować oczekujący import klucza MOK (mokutil --revoke-import)? [T/N]: " \
                      "Cancel pending MOK key import (mokutil --revoke-import)? [Y/N]: "; then
            sudo mokutil --revoke-import
            info "Anulowano oczekujący import klucza MOK." "Pending MOK key import revoked."
        fi
    fi

    enrolled_out="$(mokutil --list-enrolled 2>&1 || true)"
    if ! grep -qiE '^[[:space:]]*Subject:' <<< "$enrolled_out"; then
        info "Brak lokalnych kluczy MOK w MokListRT - wymaganie Easy Anti-Cheat Linux v2 spełnione." \
             "No local MOK keys found in MokListRT - Easy Anti-Cheat Linux v2 requirement satisfied."
        return 0
    fi

    mapfile -t subjects < <(grep -iE '^[[:space:]]*Subject:' <<< "$enrolled_out" | sed -E 's/^[[:space:]]+//')
    subjects_count="${#subjects[@]}"

    warn "Wykryto zarejestrowane lokalne klucze MOK w UEFI (MokListRT) - Easy Anti-Cheat Linux v2 odrzuca systemy z własnymi kluczami MOK!" \
         "Enrolled local MOK key(s) detected in UEFI (MokListRT) - Easy Anti-Cheat Linux v2 rejects systems with custom MOK keys!"
    for s in "${subjects[@]}"; do
        warn "  $s" "  $s"
    done

    if sudo test -f "$DKMS_MOK_PUB" && mokutil --test-key "$DKMS_MOK_PUB" 2>/dev/null | grep -qi 'is already enrolled'; then
        dkms_enrolled=1
    fi

    if [[ $subjects_count -eq 1 && $dkms_enrolled -eq 1 ]]; then
        if ask_yes_no "Usunąć zarejestrowany klucz DKMS MOK ($DKMS_MOK_PUB) przez mokutil --delete (wymaga potwierdzenia w MOK Manager po restarcie)? [T/N]: " \
                      "Delete enrolled DKMS MOK key ($DKMS_MOK_PUB) via mokutil --delete (requires confirmation in MOK Manager on reboot)? [Y/N]: "; then
            info "Ustaw jednorazowe hasło i potwierdź usunięcie po restarcie (Delete MOK -> Continue -> Yes):" \
                 "Set a one-time password and confirm deletion after reboot (Delete MOK -> Continue -> Yes):"
            sudo mokutil --delete "$DKMS_MOK_PUB"
            MOK_REMOVAL_QUEUED=1
        fi
    else
        if ask_yes_no "Wyczyścić wszystkie lokalne klucze MOK przez mokutil --reset (wymaga potwierdzenia w MOK Manager po restarcie)? [T/N]: " \
                      "Clear all local MOK keys via mokutil --reset (requires confirmation in MOK Manager on reboot)? [Y/N]: "; then
            info "Ustaw jednorazowe hasło i potwierdź reset po restarcie (Reset MOK -> Continue -> Yes):" \
                 "Set a one-time password and confirm reset after reboot (Reset MOK -> Continue -> Yes):"
            sudo mokutil --reset
            MOK_REMOVAL_QUEUED=1
        fi
    fi
}

case "$MODE" in
    grub)         configure_grub ;;
    systemd-boot) configure_systemd_boot ;;
esac

if [[ $WITH_EAC -eq 1 ]]; then
    check_eac_mok_conflicts
else
    configure_dkms_mok_secureboot
fi

echo
info "Stan Secure Boot i wpisów UEFI:" "Secure Boot and UEFI entries status:"
mokutil --sb-state 2>/dev/null || true
efibootmgr 2>/dev/null | head -n 15 || true

if [[ $WITH_EAC -eq 1 ]]; then
    echo
    info "Podsumowanie wymagań Easy Anti-Cheat (Linux v2):" "Easy Anti-Cheat (Linux v2) requirements summary:"
    echo "  TPM 2.0: $(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || echo 'ok (/dev/tpmrm0)')"
    if [[ -r /sys/kernel/security/lockdown ]]; then
        echo "  Lockdown (teraz): $(cat /sys/kernel/security/lockdown)"
    fi
    if [[ -r /sys/kernel/security/lsm ]]; then
        echo "  LSM (teraz): $(cat /sys/kernel/security/lsm)"
    fi
    if [[ -r /proc/sys/kernel/kexec_load_disabled ]]; then
        echo "  kexec_load_disabled (teraz): $(cat /proc/sys/kernel/kexec_load_disabled)"
    fi
    info "Parametry jądra EAC zaczną obowiązywać po restarcie systemu." \
         "EAC kernel parameters will take effect after reboot."
fi

echo
get_sb_state
if [[ $SB_ENABLED -eq 0 ]]; then
    info "Gotowe. Zrestartuj komputer do UEFI i włącz Secure Boot (tryb Standard / fabryczne klucze Microsoft)." \
         "Done. Reboot into UEFI and enable Secure Boot (Standard mode / factory Microsoft keys)."
    print_uefi_enable_hints
else
    info "Gotowe. Secure Boot jest włączony." "Done. Secure Boot is enabled."
fi

if [[ $MOK_IMPORTED -eq 1 ]]; then
    warn "Po restarcie wybierz w niebieskim menu MOK Manager: Enroll MOK -> Continue -> Yes -> wpisz ustawione hasło -> Reboot." \
         "After reboot select in the blue MOK Manager menu: Enroll MOK -> Continue -> Yes -> enter your password -> Reboot."
elif [[ $MOK_REMOVAL_QUEUED -eq 1 ]]; then
    warn "Po restarcie wybierz w niebieskim menu MOK Manager: Delete/Reset MOK -> Continue -> Yes -> wpisz ustawione hasło -> Reboot." \
         "After reboot select in the blue MOK Manager menu: Delete/Reset MOK -> Continue -> Yes -> enter your password -> Reboot."
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo "  Sprawdzenie po starcie: mokutil --sb-state && mokutil --list-enrolled"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Sprawdzenie parametrów jądra: cat /sys/kernel/security/lockdown /sys/kernel/security/lsm"
        echo "  Cofnięcie parametrów EAC: $0 --remove-eac"
        echo "  Pamiętaj o zainstalowaniu usługi Epic EAC oficjalnym instalatorem."
    fi
    echo "  Odzyskiwanie: wyłącz Secure Boot w UEFI."
else
    echo "  Check after boot: mokutil --sb-state && mokutil --list-enrolled"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Check kernel parameters: cat /sys/kernel/security/lockdown /sys/kernel/security/lsm"
        echo "  Revert EAC parameters: $0 --remove-eac"
        echo "  Remember to install Epic's EAC service with its official installer."
    fi
    echo "  Recovery: disable Secure Boot in UEFI."
fi
echo

if [[ $SB_ENABLED -eq 0 && $MOK_IMPORTED -eq 0 && $MOK_REMOVAL_QUEUED -eq 0 && $NO_FIRMWARE_SETUP -eq 0 ]]; then
    REBOOT_TO_FIRMWARE=1
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system do ustawień UEFI? [T/N]: "
    else
        RESTART_PROMPT="Do you want to reboot into UEFI firmware settings now? [Y/N]: "
    fi
else
    REBOOT_TO_FIRMWARE=0
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
    else
        RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
    fi
fi

echo -en "${BLU}==> ${RESTART_PROMPT}${RST}"
RESTART_CHOICE=""
if [[ -r /dev/tty ]]; then
    read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
else
    read -r RESTART_CHOICE || RESTART_CHOICE=""
fi
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0