#!/usr/bin/env bash
#
# kiosk-setup.sh - Debian browser-kiosk installer (hotel business centers)
# Version 3.0
#
# Run on Debian 12/13, either a fresh netinst (no desktop) or a machine that already
# has a desktop installed (the script can bring it back to a minimal system):
#   wget -O kiosk-setup.sh https://raw.githubusercontent.com/<you>/<repo>/main/kiosk-setup.sh
#   sudo bash kiosk-setup.sh          (or:  su -   then   bash kiosk-setup.sh)
#
# Stack: Xorg + Openbox (no desktop environment) + Chromium or Firefox ESR,
# started by the machine's login manager (LightDM, SDDM or GDM3) with autologin.
# The script is interactive and can be re-run safely (it overwrites its own files).
#
set -Eeuo pipefail

# "su" without the dash keeps the user's PATH, which lacks /usr/sbin (usermod, locale-gen, ...)
export PATH="/usr/local/sbin:/usr/sbin:/sbin:$PATH"

SCRIPT_VERSION="3.0"
LOG_FILE="/var/log/kiosk-setup.log"
CONF_DIR="/etc/kiosk"
LIB_DIR="/usr/local/lib/kiosk"
CHROMIUM_POLICY_DIR="/etc/chromium/policies/managed"

# Paths that are overridden by the test-suite
XSESSIONS_DIR="/usr/share/xsessions"
DEFAULT_DM_FILE="/etc/X11/default-display-manager"
LIGHTDM_CONF_DIR="/etc/lightdm/lightdm.conf.d"
LIGHTDM_MAIN_CONF="/etc/lightdm/lightdm.conf"
SDDM_CONF_DIR="/etc/sddm.conf.d"
SDDM_MAIN_CONF="/etc/sddm.conf"
GDM_DIR="/etc/gdm3"
ACCOUNTS_DIR="/var/lib/AccountsService/users"
PRINTERS_CONF="/etc/cups/printers.conf"
REMOVAL_LIST_FILE="/var/log/kiosk-setup-removal-list.txt"
SAVER_HACK_DIRS="/usr/libexec/xscreensaver /usr/lib/xscreensaver"

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

trap 'warn "Error on line $LINENO (command: $BASH_COMMAND). Details: $LOG_FILE"' ERR

# ----------------------------------------------------------------------------
# Interactive helpers (prompts go to /dev/tty so they work even when logged)
# ----------------------------------------------------------------------------
ask() { # ask "Prompt" "default"  -> prints the answer
    local prompt="$1" def="${2:-}" a=""
    if [ -n "$def" ]; then
        printf '%s [%s]: ' "$prompt" "$def" >/dev/tty
    else
        printf '%s: ' "$prompt" >/dev/tty
    fi
    IFS= read -r a </dev/tty || a=""
    printf '%s' "${a:-$def}"
}

ask_yn() { # ask_yn "Prompt" Y|N  -> exit status 0 = yes
    local prompt="$1" def="${2:-Y}" a hint
    if [ "$def" = "Y" ]; then hint="Y/n"; else hint="y/N"; fi
    while true; do
        printf '%s [%s]: ' "$prompt" "$hint" >/dev/tty
        IFS= read -r a </dev/tty || a=""
        a="${a:-$def}"
        case "${a,,}" in
            y|yes|s|si|sì) return 0 ;;
            n|no) return 1 ;;
        esac
        echo "Please answer y or n." >/dev/tty
    done
}

choose() { # choose "Title" default_number item1 item2 ...  -> prints chosen item
    local title="$1" def="$2" a i
    shift 2
    local items=("$@")
    {
        echo "$title"
        for i in "${!items[@]}"; do
            printf '  %d) %s\n' "$((i + 1))" "${items[$i]}"
        done
    } >/dev/tty
    while true; do
        printf 'Choice [%s]: ' "$def" >/dev/tty
        IFS= read -r a </dev/tty || a=""
        a="${a:-$def}"
        if [[ "$a" =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] && [ "$a" -le "${#items[@]}" ]; then
            printf '%s' "${items[$((a - 1))]}"
            return 0
        fi
        echo "Invalid choice." >/dev/tty
    done
}

valid_url() {
    case "$1" in http://?*|https://?*) ;; *) return 1 ;; esac
    case "$1" in *[[:space:]\"\'\`\$\\]*) return 1 ;; esac
    return 0
}

valid_username() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }
valid_hostname() { [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; }

pkg_installed() { dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null | grep -qx installed; }

# ----------------------------------------------------------------------------
# Detection: desktop environment, login manager, printers
# ----------------------------------------------------------------------------
DESKTOP_MARKERS=(task-desktop task-gnome-desktop task-xfce-desktop task-kde-desktop
    task-lxde-desktop task-lxqt-desktop task-mate-desktop task-cinnamon-desktop
    gnome-shell xfce4-session plasma-desktop kde-plasma-desktop lxsession lxqt-session
    mate-session-manager cinnamon-session)

detect_desktop() { # prints the names of the desktop packages that are installed
    local p found=()
    for p in "${DESKTOP_MARKERS[@]}"; do
        if pkg_installed "$p"; then found+=("$p"); fi
    done
    printf '%s' "${found[*]:-}"
    return 0
}

detect_display_manager() { # prints lightdm|gdm3|sddm|lxdm|slim|xdm|nodm or nothing
    local dm="" c
    if [ -r "$DEFAULT_DM_FILE" ]; then
        dm="$(basename "$(head -n1 "$DEFAULT_DM_FILE")")"
    fi
    case "$dm" in lightdm|gdm3|sddm|lxdm|slim|xdm|nodm) ;; *) dm="" ;; esac
    if [ -n "$dm" ] && ! pkg_installed "$dm"; then dm=""; fi
    if [ -z "$dm" ]; then
        for c in lightdm sddm gdm3; do
            if pkg_installed "$c"; then dm="$c"; break; fi
        done
    fi
    printf '%s' "$dm"
    return 0
}

detect_existing_printers() { # prints "name|model|device-uri" lines if CUPS is installed
    pkg_installed cups-daemon || pkg_installed cups || return 0
    local out=""
    if [ -r "$PRINTERS_CONF" ]; then
        out="$(awk '
            /^<(Default)?Printer / { name=$2; sub(/>$/, "", name); model=""; uri=""; next }
            /^MakeModel /          { model=substr($0, 11); next }
            /^DeviceURI /          { uri=$2; next }
            /^<\/(Default)?Printer>/ { if (name != "") printf "%s|%s|%s\n", name, model, uri; name="" }
        ' "$PRINTERS_CONF")"
    fi
    if [ -z "$out" ] && command -v lpstat >/dev/null 2>&1; then
        out="$(lpstat -v 2>/dev/null | sed -n 's/^device for \([^:]*\): \(.*\)$/\1||\2/p' || true)"
    fi
    printf '%s' "$out"
    return 0
}

# Packages that are removed to bring a desktop machine back to a minimal system
REMOVE_DE_RE='task-desktop|task-[a-z-]+-desktop|xfce4|xfce4-.*|xfce-.*|xfwm4|xfdesktop4|thunar|thunar-.*|tumbler|tumbler-.*|mousepad|ristretto|parole|orage|xfburn|xfconf|exo-utils|light-locker|catfish|gigolo|xarchiver|engrampa|lightdm-settings|network-manager-gnome|blueman|pavucontrol|gnome|gnome-core|gnome-.*|nautilus|nautilus-.*|mutter|gjs|evince|evince-.*|eog|eog-.*|file-roller|totem|totem-.*|cheese|rhythmbox|rhythmbox-.*|shotwell|simple-scan|seahorse|baobab|yelp|yelp-.*|evolution|evolution-.*|gedit|gedit-.*|kde-.*|plasma-.*|kwin-.*|dolphin|dolphin-.*|konsole|kate|kate-.*|okular|ark|gwenview|spectacle|kdeconnect|kscreen|khelpcenter|kmail|korganizer|kontact|akonadi-.*|systemsettings|powerdevil|bluedevil|kinfocenter|kmenuedit|kwrite|kwalletmanager|print-manager|breeze|breeze-.*|lxde|lxde-.*|lxqt|lxqt-.*|lxsession|lxsession-.*|lxpanel|lxpanel-.*|lxappearance|lxterminal|lxtask|lxrandr|lxinput|lxmusic|mate-.*|caja|caja-.*|atril|atril-.*|pluma|marco|mozo|eom|cinnamon|cinnamon-.*|muffin|nemo|nemo-.*|lxdm|slim|xdm|nodm|xscreensaver|xscreensaver-.*'
REMOVE_APPS_RE='libreoffice.*|thunderbird.*|vlc.*|transmission-.*|hexchat.*|pidgin.*|gimp.*|inkscape.*|audacious.*|celluloid.*|brasero.*|k3b|aisleriot|five-or-more|four-in-a-row|hitori|iagno|lightsoff|quadrapassel|swell-foop|tali|atomix|epiphany-browser|konqueror|falkon|midori|qutebrowser'
# ...except these, which match the patterns above but are harmless
REMOVE_KEEP_RE='gnome-keyring.*|gnome-themes-extra.*|gnome-icon-theme'

build_removal_list() { # fills REMOVE_PKGS (needs BROWSER)
    REMOVE_PKGS=()
    local re="$REMOVE_DE_RE|$REMOVE_APPS_RE" keep="$REMOVE_KEEP_RE" p
    # the screensaver we install ourselves must survive the cleanup
    if [ "${WANT_SAVER:-0}" = 1 ]; then keep="$keep|xscreensaver|xscreensaver-.*"; fi
    if [ "$BROWSER" = "chromium" ]; then
        re="$re|firefox|firefox-l10n-.*|firefox-esr|firefox-esr-l10n-.*"
    else
        re="$re|chromium|chromium-.*"
    fi
    # gdm3 cannot work without GNOME Shell: it is replaced by LightDM
    if [ "$(detect_display_manager)" = "gdm3" ]; then re="$re|gdm3"; fi
    while IFS= read -r p; do
        if [ -n "$p" ]; then REMOVE_PKGS+=("$p"); fi
    done < <(dpkg-query -W -f='${Package} ${db:Status-Status}\n' 2>/dev/null \
        | awk -v re="$re" -v keep="$keep" \
            '$2=="installed" && $1 ~ ("^(" re ")$") && $1 !~ ("^(" keep ")$") {print $1}' | sort -u)
    return 0
}

protected_re() { # packages whose removal means the cleanup must not run
    local b s=""
    if [ "$BROWSER" = "chromium" ]; then b='chromium|chromium-.*'; else b="$BROWSER|$BROWSER-.*"; fi
    if [ "${WANT_SAVER:-0}" = 1 ]; then s='|xscreensaver|xscreensaver-.*'; fi
    printf '%s' "openbox|pcmanfm$s|libfm[a-z0-9-]*|$b|network-manager|wpasupplicant|openssh-server|sudo|cups|cups-.*|printer-driver-.*|hplip|lightdm|lightdm-gtk-greeter|sddm|xserver-xorg|xserver-xorg-core|xorg|systemd|systemd-sysv|udisks2|unattended-upgrades|cron|locales|console-setup|keyboard-configuration|xprintidle|dbus|dbus-x11|dbus-user-session|pipewire|wireplumber|apt|dpkg|linux-image-.*|grub-.*|firmware-.*|bash|coreutils|libc6"
}

# ----------------------------------------------------------------------------
# Pre-flight
# ----------------------------------------------------------------------------
need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        if command -v sudo >/dev/null 2>&1 && [ -f "$0" ]; then
            exec sudo -E bash "$0" "$@"
        fi
        die "Run this script as root (sudo bash $0  /  su - then bash $0)."
    fi
}

setup_logging() {
    : >>"$LOG_FILE"
    chmod 600 "$LOG_FILE"
    exec > >(tee -a "$LOG_FILE") 2>&1
}

check_system() {
    [ -r /etc/os-release ] || die "Cannot read /etc/os-release."
    # shellcheck disable=SC1091
    . /etc/os-release
    [ "${ID:-}" = "debian" ] || die "This script is for Debian (found: ${ID:-unknown})."
    if [ "${VERSION_ID:-0}" -lt 12 ] 2>/dev/null; then
        warn "Tested on Debian 12/13. Found version ${VERSION_ID:-unknown}: continue at your own risk."
    fi
    [ "$(dpkg --print-architecture)" = "amd64" ] || warn "Architecture is not amd64: untested."
    if ! ping -c1 -W3 deb.debian.org >/dev/null 2>&1; then
        warn "Cannot reach deb.debian.org by ping (ICMP may just be blocked). apt will tell us."
    fi
}

# ----------------------------------------------------------------------------
# Questions
# ----------------------------------------------------------------------------
ask_cleanup() { # offers to remove an existing desktop environment (sets DO_CLEANUP)
    DO_CLEANUP=0
    DESKTOP_FOUND="$(detect_desktop)"
    [ -n "$DESKTOP_FOUND" ] || return 0
    build_removal_list
    [ "${#REMOVE_PKGS[@]}" -gt 0 ] || return 0
    printf '%s\n' "${REMOVE_PKGS[@]}" >"$REMOVAL_LIST_FILE"
    {
        echo
        echo "A desktop environment is installed on this machine (found: $DESKTOP_FOUND)."
        echo "To bring it back to a minimal system, these ${#REMOVE_PKGS[@]} packages would be REMOVED"
        echo "(plus the libraries nobody needs any more afterwards):"
        head -n 60 "$REMOVAL_LIST_FILE" | paste -sd' ' | fold -s -w 76 | sed 's/^/  /'
        if [ "${#REMOVE_PKGS[@]}" -gt 60 ]; then
            echo "  ... and $((${#REMOVE_PKGS[@]} - 60)) more. Full list: $REMOVAL_LIST_FILE"
        fi
        echo "Kept: printing (CUPS and your printers), networking, SSH, the chosen browser."
        if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || [ "${XDG_SESSION_TYPE:-}" = "x11" ] \
            || [ "${XDG_SESSION_TYPE:-}" = "wayland" ]; then
            echo
            echo "WARNING: this looks like a graphical session. Removing the desktop can close it in the"
            echo "middle of the installation. Run the script from a text console (Ctrl+Alt+F3) or over SSH."
        fi
    } >/dev/tty
    if ask_yn "Remove the desktop environment and these applications?" N; then DO_CLEANUP=1; fi
    return 0
}

collect_answers() {
    say "Kiosk setup v$SCRIPT_VERSION - a few questions"

    while true; do
        KIOSK_USER="$(ask "Name of the (passwordless) kiosk user" "kiosk")"
        if ! valid_username "$KIOSK_USER"; then echo "Invalid user name." >/dev/tty; continue; fi
        if [ "$KIOSK_USER" = "root" ] || [ "$KIOSK_USER" = "${SUDO_USER:-}" ]; then
            echo "Pick a dedicated user, not root or your admin account." >/dev/tty; continue
        fi
        if id "$KIOSK_USER" >/dev/null 2>&1; then
            if [ "$(id -u "$KIOSK_USER")" -lt 1000 ]; then
                echo "That is a system account: pick another name." >/dev/tty; continue
            fi
            {
                echo "User '$KIOSK_USER' already exists. It will be reconfigured as the passwordless guest"
                echo "account (password locked, sudo removed). If it is the administrator account you"
                echo "created during the Debian installation, answer N and pick another name."
            } >/dev/tty
            ask_yn "Reconfigure '$KIOSK_USER' as the kiosk guest account?" N || continue
        fi
        break
    done

    local b
    b="$(choose "Which browser?" 1 "Chromium" "Firefox ESR")"
    if [ "$b" = "Chromium" ]; then BROWSER="chromium"; else BROWSER="firefox-esr"; fi

    while true; do
        START_URL="$(ask "Start page" "https://www.google.com")"
        case "$START_URL" in http://*|https://*) ;; *) START_URL="https://$START_URL" ;; esac
        valid_url "$START_URL" && break
        echo "Invalid URL (no spaces or quotes)." >/dev/tty
    done

    while true; do
        IDLE_MINUTES="$(ask "Inactivity timeout before the session is reset (minutes)" "15")"
        [[ "$IDLE_MINUTES" =~ ^[0-9]+$ ]] && [ "$IDLE_MINUTES" -ge 1 ] && [ "$IDLE_MINUTES" -le 240 ] && break
        echo "Enter a number between 1 and 240." >/dev/tty
    done

    while true; do
        NEW_HOSTNAME="$(ask "Hostname of this machine" "$(hostname)")"
        valid_hostname "$NEW_HOSTNAME" && break
        echo "Invalid hostname." >/dev/tty
    done

    # asked before the cleanup, because the cleanup must not remove the screensaver
    WANT_SAVER=0; SAVER_MINUTES=5
    if [ "$IDLE_MINUTES" -gt 1 ]; then
        if ask_yn "Install a screensaver (XScreenSaver with Flurry, no lock, no logo)?" Y; then
            WANT_SAVER=1
            while true; do
                SAVER_MINUTES="$(ask "  Start the screensaver after how many idle minutes" "$((IDLE_MINUTES > 5 ? 5 : 1))")"
                if [[ "$SAVER_MINUTES" =~ ^[0-9]+$ ]] && [ "$SAVER_MINUTES" -ge 1 ] && [ "$SAVER_MINUTES" -lt "$IDLE_MINUTES" ]; then break; fi
                echo "Enter a number between 1 and $((IDLE_MINUTES - 1)): the session reset happens at $IDLE_MINUTES min." >/dev/tty
            done
        fi
    else
        echo "Idle reset is 1 minute: a screensaver would never show, skipping that question." >/dev/tty
    fi

    ask_cleanup

    if ask_yn "Make USB storage read-only for guests?" Y; then USB_RO=1; else USB_RO=0; fi

    WANT_CUPS=0; ALL_DRIVERS=0; CUPS_KEEP=0
    EXISTING_PRINTERS="$(detect_existing_printers)"
    if [ -n "$EXISTING_PRINTERS" ]; then
        {
            echo
            echo "CUPS is already installed and these printers are configured:"
            while IFS='|' read -r pname pmodel puri; do
                printf '  - %s  (%s)  %s\n' "$pname" "${pmodel:-unknown model}" "${puri:-no device URI}"
            done <<<"$EXISTING_PRINTERS"
        } >/dev/tty
        if ask_yn "Keep the existing printing setup and skip the CUPS installation?" Y; then CUPS_KEEP=1; fi
    fi
    if [ "$CUPS_KEEP" = 0 ]; then
        if ask_yn "Install printing support (CUPS)?" Y; then
            WANT_CUPS=1
            if ask_yn "  Also install ALL printer drivers (large; most network printers don't need it)?" N; then ALL_DRIVERS=1; fi
        fi
    fi

    if ask_yn "Install audio (PipeWire)?" Y; then WANT_AUDIO=1; else WANT_AUDIO=0; fi
    if ask_yn "Install extra fonts for international websites (Asian/Arabic/Indic/emoji, ~200 MB)?" Y; then WANT_FONTS=1; else WANT_FONTS=0; fi

    WANT_SSH=0; ADMIN_USER=""; ADMIN_PUBKEY=""; CREATE_ADMIN=0
    if ask_yn "Enable remote administration over SSH?" Y; then
        WANT_SSH=1
        local def_admin="${SUDO_USER:-}"
        if [ -z "$def_admin" ]; then
            def_admin="$(getent passwd | awk -F: '$3>=1000 && $3<60000 {print $1; exit}')"
        fi
        while true; do
            ADMIN_USER="$(ask "  Admin user allowed to log in via SSH" "$def_admin")"
            valid_username "$ADMIN_USER" || { echo "Invalid user name." >/dev/tty; continue; }
            [ "$ADMIN_USER" != "$KIOSK_USER" ] || { echo "Must differ from the kiosk user." >/dev/tty; continue; }
            if ! id "$ADMIN_USER" >/dev/null 2>&1; then
                if ask_yn "  User '$ADMIN_USER' does not exist. Create it now?" Y; then CREATE_ADMIN=1; else continue; fi
            fi
            break
        done
        while true; do
            ADMIN_PUBKEY="$(ask "  Paste the admin's SSH PUBLIC key (Enter = keep password login)" "")"
            [ -z "$ADMIN_PUBKEY" ] && break
            if ssh-keygen -l -f /dev/stdin <<<"$ADMIN_PUBKEY" >/dev/null 2>&1; then break; fi
            echo "That does not look like a valid public key (should start with ssh-ed25519 / ssh-rsa ...)." >/dev/tty
        done
    fi

    WIFI_SSID=""; WIFI_PSK=""
    if ask_yn "Preconfigure a Wi-Fi network (Ethernet/DHCP works anyway)?" N; then
        while true; do
            WIFI_SSID="$(ask "  Wi-Fi name (SSID)" "")"
            if [ -z "$WIFI_SSID" ] || [ "${#WIFI_SSID}" -gt 32 ]; then echo "SSID must be 1-32 characters." >/dev/tty; continue; fi
            case "$WIFI_SSID" in *\;*|*\\*) echo "SSIDs with ; or \\ are not supported here: set it later with nmtui." >/dev/tty; WIFI_SSID=""; break ;; esac
            printf '  Wi-Fi password (Enter = open network): ' >/dev/tty
            IFS= read -rs WIFI_PSK </dev/tty || WIFI_PSK=""
            echo >/dev/tty
            if [ -n "$WIFI_PSK" ] && { [ "${#WIFI_PSK}" -lt 8 ] || [ "${#WIFI_PSK}" -gt 63 ]; }; then
                echo "WPA password must be 8-63 characters." >/dev/tty; continue
            fi
            break
        done
    fi

    if ask_yn "Remove unused languages/man pages to save space?" Y; then SLIM=1; else SLIM=0; fi
    if ask_yn "Optimize boot (hidden GRUB, no wait-online, quiet boot)?" Y; then BOOTOPT=1; else BOOTOPT=0; fi
    if ask_yn "Reboot automatically when finished?" Y; then DO_REBOOT=1; else DO_REBOOT=0; fi
}

confirm_answers() {
    local dm_now printing desktop
    dm_now="$(detect_display_manager)"
    if [ "$CUPS_KEEP" = 1 ]; then printing="existing setup kept (cups-browsed disabled)"
    elif [ "$WANT_CUPS" = 1 ]; then printing="install$([ "$ALL_DRIVERS" = 1 ] && echo " + all drivers")"
    else printing="no"; fi
    if [ "$DO_CLEANUP" = 1 ]; then desktop="REMOVE ${#REMOVE_PKGS[@]} packages (list: $REMOVAL_LIST_FILE)"
    elif [ -n "${DESKTOP_FOUND:-}" ]; then desktop="keep it (found: $DESKTOP_FOUND)"
    else desktop="none installed"; fi
    cat >/dev/tty <<EOF

---------------- Summary ----------------
 Kiosk user .......... $KIOSK_USER (no password, autologin)
 Login manager ....... ${dm_now:-none: LightDM will be installed}
 Desktop cleanup ..... $desktop
 Browser ............. $BROWSER
 Start page .......... $START_URL
 Idle reset .......... $IDLE_MINUTES min
 Screensaver ......... $([ "$WANT_SAVER" = 1 ] && echo "XScreenSaver (Flurry) after $SAVER_MINUTES min" || echo no)
 Hostname ............ $NEW_HOSTNAME
 USB read-only ....... $([ "$USB_RO" = 1 ] && echo yes || echo no)
 Printing (CUPS) ..... $printing
 Audio ............... $([ "$WANT_AUDIO" = 1 ] && echo yes || echo no)
 Extra fonts ......... $([ "$WANT_FONTS" = 1 ] && echo yes || echo no)
 SSH ................. $([ "$WANT_SSH" = 1 ] && echo "yes, admin '$ADMIN_USER' ($([ -n "$ADMIN_PUBKEY" ] && echo "key only" || echo "password allowed"))" || echo no)
 Wi-Fi preset ........ $([ -n "$WIFI_SSID" ] && echo "$WIFI_SSID" || echo none)
 Keyboard / language . Italian keyboard, English system (locked)
 Updates ............. security only, nightly reboot at 02:00
-----------------------------------------
EOF
    ask_yn "Proceed with the installation?" Y || die "Aborted by user."
}

# ----------------------------------------------------------------------------
# APT
# ----------------------------------------------------------------------------
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install "${APT_OPTS[@]}" --no-install-recommends "$@"; }

apt_try() { # optional packages: one by one, never fatal
    local p
    for p in "$@"; do
        if DEBIAN_FRONTEND=noninteractive apt-get install "${APT_OPTS[@]}" --no-install-recommends "$p" >/dev/null 2>&1; then
            echo "  ok: $p"
        else
            warn "optional package not installed: $p"
        fi
    done
}

enable_nonfree_firmware() { # optional args (for testing): sources.list  sources.list.d
    local list="${1:-/etc/apt/sources.list}" dir="${2:-/etc/apt/sources.list.d}" f
    if [ -f "$list" ]; then
        sed -i -E 's/^(deb(-src)?[[:space:]]+cdrom:)/# \1/' "$list"
        sed -i -E '/^deb(-src)?[[:space:]]+[^#]/{/non-free-firmware/b;s/$/ non-free-firmware/}' "$list"
    fi
    if [ -d "$dir" ]; then
        for f in "$dir"/*.sources; do
            [ -e "$f" ] || continue
            sed -i -E '/^Components:/{/non-free-firmware/b;s/$/ non-free-firmware/}' "$f"
        done
    fi
}

step_apt() {
    say "Enabling non-free-firmware and updating the system"
    enable_nonfree_firmware
    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get upgrade "${APT_OPTS[@]}"
}

harden_cups_browsed() {
    # cups-browsed auto-discovers remote printers: not wanted on a guest network
    systemctl disable --now cups-browsed.service >/dev/null 2>&1 || true
    systemctl mask cups-browsed.service >/dev/null 2>&1 || true
    return 0
}

step_packages() {
    say "Installing packages"
    apt_install \
        ca-certificates cron locales console-setup keyboard-configuration systemd-timesyncd \
        xserver-xorg x11-xserver-utils x11-xkb-utils xprintidle \
        libgl1-mesa-dri dbus-x11 dbus-user-session libpam-systemd \
        openbox pcmanfm xdg-utils adwaita-icon-theme udisks2 gvfs gvfs-backends \
        fonts-liberation fonts-dejavu-core unattended-upgrades

    say "Installing firmware (best effort: hardware varies)"
    apt_try firmware-linux firmware-iwlwifi firmware-realtek firmware-atheros firmware-brcm80211 \
        firmware-misc-nonfree firmware-amd-graphics firmware-sof-signed intel-microcode amd64-microcode

    say "Installing the browser ($BROWSER)"
    if [ "$BROWSER" = "chromium" ]; then
        apt_install chromium
    else
        local p="" c
        for c in firefox-esr firefox; do
            if apt-cache show "$c" >/dev/null 2>&1; then p="$c"; break; fi
        done
        [ -n "$p" ] || die "No Firefox package found in the configured repositories."
        apt_install "$p"
        BROWSER="$p"
    fi

    if [ "$WANT_FONTS" = 1 ]; then apt_try fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji; fi
    if [ "$WANT_SAVER" = 1 ]; then
        apt_install xscreensaver
        apt_try xscreensaver-gl xscreensaver-gl-extra   # OpenGL hacks, Flurry included
        saver_ok=0
        for d in $SAVER_HACK_DIRS; do [ -x "$d/flurry" ] && saver_ok=1; done
        if [ "$saver_ok" = 0 ]; then
            warn "The Flurry hack was not found after installing xscreensaver-gl: the screensaver will stay black. Check: dpkg -L xscreensaver-gl | grep -i flurry"
        fi
    fi
    if [ "$WANT_AUDIO" = 1 ]; then
        apt_install pipewire pipewire-pulse pipewire-alsa wireplumber alsa-utils
        systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber.service >/dev/null 2>&1 || true
    fi
    if [ "$WANT_CUPS" = 1 ]; then
        apt_install cups cups-filters
        if [ "$ALL_DRIVERS" = 1 ]; then apt_try printer-driver-all; fi
        harden_cups_browsed
    elif [ "$CUPS_KEEP" = 1 ]; then
        echo "Keeping the existing CUPS installation and printers."
        harden_cups_browsed
    fi
    return 0
}

# ----------------------------------------------------------------------------
# User, locale, keyboard
# ----------------------------------------------------------------------------
step_user() {
    say "Creating the kiosk user ($KIOSK_USER)"
    local g
    if id "$KIOSK_USER" >/dev/null 2>&1; then
        warn "User $KIOSK_USER already exists: reusing it."
        if id -nG "$KIOSK_USER" | tr ' ' '\n' | grep -qx sudo; then
            warn "$KIOSK_USER is in the sudo group! Removing it."
            gpasswd -d "$KIOSK_USER" sudo >/dev/null || true
        fi
    else
        useradd --create-home --shell /bin/bash --comment "Kiosk guest" "$KIOSK_USER"
    fi
    passwd -l "$KIOSK_USER" >/dev/null
    usermod -aG audio,video "$KIOSK_USER"
    # some login managers only autologin members of these groups (when they exist)
    for g in nopasswdlogin autologin; do
        if getent group "$g" >/dev/null; then usermod -aG "$g" "$KIOSK_USER"; fi
    done
    KIOSK_HOME="$(getent passwd "$KIOSK_USER" | cut -d: -f6)"
    chmod 750 "$KIOSK_HOME"
}

step_locale_keyboard() {
    say "Locking language (English) and keyboard (Italian)"
    sed -i -E 's/^#[[:space:]]*(en_US\.UTF-8 UTF-8)/\1/' /etc/locale.gen
    grep -q '^en_US.UTF-8 UTF-8' /etc/locale.gen || echo 'en_US.UTF-8 UTF-8' >>/etc/locale.gen
    locale-gen
    update-locale LANG=en_US.UTF-8 LANGUAGE=en_US:en

    cat >/etc/default/keyboard <<'EOF'
XKBMODEL="pc105"
XKBLAYOUT="it"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
EOF
    install -d /etc/X11/xorg.conf.d
    cat >/etc/X11/xorg.conf.d/00-kiosk-keyboard.conf <<'EOF'
Section "InputClass"
    Identifier "kiosk keyboard"
    MatchIsKeyboard "on"
    Option "XkbModel" "pc105"
    Option "XkbLayout" "it"
    Option "XkbVariant" ""
    Option "XkbOptions" ""
EndSection
EOF
    setupcon --save >/dev/null 2>&1 || true
}

step_hostname() {
    if [ "$NEW_HOSTNAME" != "$(hostname)" ]; then
        say "Setting hostname to $NEW_HOSTNAME"
        hostnamectl set-hostname "$NEW_HOSTNAME" 2>/dev/null || echo "$NEW_HOSTNAME" >/etc/hostname
        if grep -q '^127\.0\.1\.1' /etc/hosts; then
            sed -i -E "s/^127\.0\.1\.1.*/127.0.1.1\t$NEW_HOSTNAME/" /etc/hosts
        else
            printf '127.0.1.1\t%s\n' "$NEW_HOSTNAME" >>/etc/hosts
        fi
    fi
}

# ----------------------------------------------------------------------------
# Kiosk session files
# ----------------------------------------------------------------------------
write_session_files() {
    install -d -m 755 "$CONF_DIR" "$LIB_DIR"

    cat >"$CONF_DIR/kiosk.conf" <<EOF
# Kiosk configuration. After editing run:  sudo kiosk-restart-session
KIOSK_USER="$KIOSK_USER"
BROWSER="$BROWSER"
START_URL="$START_URL"
IDLE_MINUTES=$IDLE_MINUTES
EOF
    chmod 644 "$CONF_DIR/kiosk.conf"

    rm -f "$CONF_DIR/xscreensaver"
    if [ "${WANT_SAVER:-0}" = 1 ]; then
        # Simple, no-lock screensaver: Flurry only, starts after SAVER_MINUTES idle minutes.
        {
            printf 'timeout:\t0:%02d:00\n' "$SAVER_MINUTES"
            printf 'cycle:\t0:10:00\n'
            printf 'lock:\tFalse\n'
            printf 'lockTimeout:\t0:00:00\n'
            printf 'splash:\tFalse\n'
            printf 'fade:\tFalse\n'
            printf 'unfade:\tFalse\n'
            printf 'dpmsEnabled:\tFalse\n'
            printf 'mode:\tone\n'
            printf 'selected:\t0\n'
            printf 'programs:\t\t\t\t\t\\\n'
            printf '\tGL: flurry -root\t\t\t\t\\\n'
            printf '\t\n'
        } >"$CONF_DIR/xscreensaver"
        chmod 644 "$CONF_DIR/xscreensaver"
    fi

    # --- wipe: remove everything a guest may have left behind -------------
    cat >"$LIB_DIR/wipe.sh" <<'EOF'
#!/bin/bash
# Runs as the kiosk user before every browser start.
[ -n "${HOME:-}" ] && [ "$HOME" != "/" ] || exit 1
for d in Downloads Documents Desktop Music Pictures Videos Public Templates tmp .temp .cache \
         .local/share/Trash .local/share/recently-used.xbel .config/chromium .config/pcmanfm \
         .config/libfm .config/gtk-3.0 .mozilla .cache/mozilla; do
    rm -rf -- "${HOME:?}/$d"
done
mkdir -p "$HOME/Downloads"
find /tmp -mindepth 1 -maxdepth 1 -user "$(id -un)" ! -name '.X*' ! -name '.ICE*' \
     -exec rm -rf -- {} + 2>/dev/null
exit 0
EOF

    # --- session: runs inside X, started by the login manager --------------
    cat >"$LIB_DIR/session.sh" <<'EOF'
#!/bin/bash
# Kiosk X session. Started by the login manager (see /usr/share/xsessions/kiosk.desktop).
# It stays alive: whenever the browser exits (closed, crashed, or idle timeout) the guest's
# data is wiped and a fresh browser is started. No logout is needed.
LIB="${KIOSK_LIB:-/usr/local/lib/kiosk}"
CONF="${KIOSK_CONF:-/etc/kiosk/kiosk.conf}"
POLL="${KIOSK_POLL_SECS:-5}"
CRASH_WAIT="${KIOSK_CRASH_WAIT_SECS:-10}"
APP_RE='chromium|firefox-esr|firefox|firefox-bin|pcmanfm'

LOG="$HOME/.kiosk-session.log"
[ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ] && : >"$LOG"
exec >>"$LOG" 2>&1
echo "=== kiosk session started $(date -Is) ==="

export LANG=en_US.UTF-8 LANGUAGE=en_US:en
. "$CONF"

xset s off
xset -dpms
xset s noblank
setxkbmap -layout it -option ""
xsetroot -solid black

# Optional screensaver (config written by kiosk-setup.sh; no file = no screensaver).
# It never locks: the idle reset below wipes the guest's session anyway.
SAVER_CONF="$(dirname "$CONF")/xscreensaver"
if [ -r "$SAVER_CONF" ] && command -v xscreensaver >/dev/null 2>&1; then
    install -m 600 "$SAVER_CONF" "$HOME/.xscreensaver"
    xscreensaver -no-splash &
fi

launch_browser() {
    case "$BROWSER" in
        chromium)
            chromium --lang=en-US --start-maximized --incognito --no-first-run --noerrdialogs \
                --disable-infobars --disable-session-crashed-bubble --password-store=basic \
                --disable-features=Translate "$START_URL" ;;
        *)
            "$BROWSER" --private-window "$START_URL" ;;
    esac
}

kill_apps() {
    pkill -u "$(id -u)" -x "$APP_RE" 2>/dev/null
    sleep 2
    pkill -9 -u "$(id -u)" -x "$APP_RE" 2>/dev/null
    return 0
}

openbox --config-file "$LIB/openbox-rc.xml" &
OB_PID=$!
trap 'kill "$OB_PID" 2>/dev/null' EXIT
sleep 1

while kill -0 "$OB_PID" 2>/dev/null; do
    . "$CONF"                      # picks up changes of URL, browser and idle minutes
    limit_ms=$((IDLE_MINUTES * 60 * 1000))
    "$LIB/wipe.sh"
    started=$SECONDS
    echo "$(date -Is) starting $BROWSER"
    launch_browser &
    BPID=$!
    fresh=1                        # no input since the browser started: do not reset again
    while kill -0 "$BPID" 2>/dev/null && kill -0 "$OB_PID" 2>/dev/null; do
        sleep "$POLL"
        idle="$(xprintidle 2>/dev/null)"
        [[ "$idle" =~ ^[0-9]+$ ]] || continue
        if [ "$idle" -lt "$limit_ms" ]; then
            fresh=0
        elif [ "$fresh" = 0 ]; then
            echo "$(date -Is) idle for $((idle / 60000)) min: resetting the session"
            kill_apps
            break
        fi
    done
    wait "$BPID" 2>/dev/null
    # a browser that dies at once (broken install, no display...) must not spin the CPU
    if [ $((SECONDS - started)) -lt 5 ]; then sleep "$CRASH_WAIT"; fi
done
echo "=== kiosk session ended $(date -Is) ==="
EOF

    # --- openbox: no menus/keybindings, browser maximized, file manager floating
    cat >"$LIB_DIR/openbox-rc.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <focus><focusNew>yes</focusNew><followMouse>no</followMouse></focus>
  <placement><policy>Smart</policy></placement>
  <theme><name>Clearlooks</name><titleLayout>NLC</titleLayout><keepBorder>no</keepBorder></theme>
  <desktops><number>1</number></desktops>
  <keyboard>
    <keybind key="A-Tab"><action name="NextWindow"/></keybind>
  </keyboard>
  <mouse>
    <context name="Frame">
      <mousebind button="A-Left" action="Press"><action name="Focus"/><action name="Raise"/></mousebind>
    </context>
    <context name="Titlebar">
      <mousebind button="Left" action="Press"><action name="Focus"/><action name="Raise"/></mousebind>
      <mousebind button="Left" action="Drag"><action name="Move"/></mousebind>
    </context>
    <context name="Close">
      <mousebind button="Left" action="Click"><action name="Close"/></mousebind>
    </context>
    <context name="Client">
      <mousebind button="Left" action="Press"><action name="Focus"/><action name="Raise"/></mousebind>
    </context>
  </mouse>
  <applications>
    <application class="Chromium"><decor>no</decor><maximized>yes</maximized></application>
    <application class="chromium"><decor>no</decor><maximized>yes</maximized></application>
    <application class="firefox-esr"><decor>no</decor><maximized>yes</maximized></application>
    <application class="Firefox-esr"><decor>no</decor><maximized>yes</maximized></application>
    <application class="firefox"><decor>no</decor><maximized>yes</maximized></application>
    <application class="Firefox"><decor>no</decor><maximized>yes</maximized></application>
    <application class="Pcmanfm">
      <size><width>80%</width><height>80%</height></size>
      <position force="no"><x>center</x><y>center</y></position>
    </application>
    <application class="pcmanfm">
      <size><width>80%</width><height>80%</height></size>
      <position force="no"><x>center</x><y>center</y></position>
    </application>
  </applications>
</openbox_config>
EOF

    rm -f "$LIB_DIR/idle-watcher.sh"   # v2 leftover: the idle check now lives in session.sh
    chmod 755 "$LIB_DIR"/wipe.sh "$LIB_DIR"/session.sh
    chmod 644 "$LIB_DIR"/openbox-rc.xml
    chown -R root:root "$LIB_DIR" "$CONF_DIR"
}

write_admin_helpers() {
    cat >/usr/local/sbin/kiosk-restart-session <<'EOF'
#!/bin/bash
# Restarts the guest's browser: the session wipes everything, re-reads /etc/kiosk/kiosk.conf
# and starts a fresh browser within a few seconds.
[ "$(id -u)" -eq 0 ] || { echo "Run as root."; exit 1; }
. /etc/kiosk/kiosk.conf
if pkill -u "$KIOSK_USER" -x 'chromium|firefox-esr|firefox|firefox-bin|pcmanfm'; then
    echo "Kiosk session restarting."
else
    echo "No running kiosk browser found for user $KIOSK_USER (is the kiosk logged in?)."
fi
EOF
    cat >/usr/local/sbin/kiosk-set-url <<'EOF'
#!/bin/bash
# Usage: sudo kiosk-set-url https://example.com
usage() { echo "Usage: kiosk-set-url https://example.com"; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "Run as root."; exit 1; }
url="${1:-}"
case "$url" in http://?*|https://?*) ;; *) usage ;; esac
case "$url" in *[[:space:]\"\'\`\$\\]*) usage ;; esac
tmp="$(mktemp)"
grep -v '^START_URL=' /etc/kiosk/kiosk.conf >"$tmp"
printf 'START_URL="%s"\n' "$url" >>"$tmp"
install -m 644 "$tmp" /etc/kiosk/kiosk.conf
rm -f "$tmp"
echo "Start page set to $url. Restarting the kiosk session..."
exec /usr/local/sbin/kiosk-restart-session
EOF
    chmod 755 /usr/local/sbin/kiosk-restart-session /usr/local/sbin/kiosk-set-url
}

write_browser_policies() {
    if [ "$BROWSER" = "chromium" ]; then
        install -d -m 755 "$CHROMIUM_POLICY_DIR"
        cat >"$CHROMIUM_POLICY_DIR/kiosk.json" <<EOF
{
  "IncognitoModeAvailability": 2,
  "DeveloperToolsAvailability": 2,
  "BrowserSignin": 0,
  "SyncDisabled": true,
  "PasswordManagerEnabled": false,
  "AutofillAddressEnabled": false,
  "AutofillCreditCardEnabled": false,
  "DefaultBrowserSettingEnabled": false,
  "MetricsReportingEnabled": false,
  "TranslateEnabled": false,
  "BackgroundModeEnabled": false,
  "PromptForDownloadLocation": false,
  "DownloadDirectory": "$KIOSK_HOME/Downloads",
  "URLBlocklist": ["chrome://flags", "chrome://inspect", "chrome://policy", "chrome://settings", "view-source:*"]
}
EOF
    else
        local dir="/usr/lib/$BROWSER/distribution"
        install -d -m 755 "$dir"
        cat >"$dir/policies.json" <<EOF
{
  "policies": {
    "DisableAppUpdate": true,
    "DisableTelemetry": true,
    "DisableFirefoxStudies": true,
    "DisablePocket": true,
    "DisableFirefoxAccounts": true,
    "DisableDeveloperTools": true,
    "DontCheckDefaultBrowser": true,
    "OfferToSaveLogins": false,
    "PasswordManagerEnabled": false,
    "NoDefaultBookmarks": true,
    "OverrideFirstRunPage": "",
    "OverridePostUpdatePage": "",
    "PromptForDownloadLocation": false,
    "DownloadDirectory": "$KIOSK_HOME/Downloads",
    "RequestedLocales": ["en-US"]
  }
}
EOF
    fi
}

write_xsession() {
    install -d "$XSESSIONS_DIR"
    cat >"$XSESSIONS_DIR/kiosk.desktop" <<'EOF'
[Desktop Entry]
Name=Kiosk
Comment=Locked-down browser kiosk
Exec=/usr/local/lib/kiosk/session.sh
TryExec=/usr/local/lib/kiosk/session.sh
Type=Application
DesktopNames=Kiosk
EOF
    chmod 644 "$XSESSIONS_DIR/kiosk.desktop"
}

step_session() {
    say "Writing the kiosk session"
    write_session_files
    write_admin_helpers
    write_browser_policies
    write_xsession

    # Default file manager for "show in folder" from the browser
    cat >/etc/xdg/mimeapps.list <<'EOF'
[Default Applications]
inode/directory=pcmanfm.desktop
EOF

    # Leftovers of version 2 (autologin on the text console): they would fight the login manager
    rm -f /etc/profile.d/kiosk-autostart.sh /etc/systemd/system/getty@tty1.service.d/autologin.conf
    rmdir /etc/systemd/system/getty@tty1.service.d 2>/dev/null || true
    systemctl daemon-reload
}

# ----------------------------------------------------------------------------
# Network (NetworkManager: Ethernet + Wi-Fi)
# ----------------------------------------------------------------------------
step_network() {
    say "Configuring networking (NetworkManager)"
    apt_install network-manager wpasupplicant
    apt_try wireless-regdb iw

    if ! grep -q 'Managed by NetworkManager (kiosk-setup)' /etc/network/interfaces 2>/dev/null; then
        [ -f /etc/network/interfaces ] && cp -a /etc/network/interfaces /etc/network/interfaces.kiosk-backup
        cat >/etc/network/interfaces <<'EOF'
# Managed by NetworkManager (kiosk-setup). Original saved as interfaces.kiosk-backup
auto lo
iface lo inet loopback
EOF
    fi

    if [ -n "$WIFI_SSID" ]; then
        local f="/etc/NetworkManager/system-connections/kiosk-wifi.nmconnection" uuid
        uuid="$(cat /proc/sys/kernel/random/uuid)"
        install -d -m 755 /etc/NetworkManager/system-connections
        umask 077
        {
            printf '[connection]\nid=kiosk-wifi\nuuid=%s\ntype=wifi\nautoconnect=true\n\n' "$uuid"
            printf '[wifi]\nmode=infrastructure\nssid=%s\n\n' "$WIFI_SSID"
            if [ -n "$WIFI_PSK" ]; then
                printf '[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n' "$WIFI_PSK"
            fi
            printf '[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n'
        } >"$f"
        umask 022
        chmod 600 "$f"
    fi
    systemctl enable NetworkManager >/dev/null 2>&1 || true
}

# ----------------------------------------------------------------------------
# SSH
# ----------------------------------------------------------------------------
step_ssh() {
    [ "$WANT_SSH" = 1 ] || return 0
    say "Configuring SSH"
    if [ "$CREATE_ADMIN" = 1 ]; then
        adduser --gecos "" "$ADMIN_USER" </dev/tty >/dev/tty
    fi
    apt_install openssh-server
    apt_try avahi-daemon   # lets you reach the machine as <hostname>.local

    local home
    home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    if [ -n "$ADMIN_PUBKEY" ]; then
        install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$home/.ssh"
        touch "$home/.ssh/authorized_keys"
        grep -qxF "$ADMIN_PUBKEY" "$home/.ssh/authorized_keys" || echo "$ADMIN_PUBKEY" >>"$home/.ssh/authorized_keys"
        chown "$ADMIN_USER:$ADMIN_USER" "$home/.ssh/authorized_keys"
        chmod 600 "$home/.ssh/authorized_keys"
    fi

    install -d -m 755 /etc/ssh/sshd_config.d
    {
        echo "PermitRootLogin no"
        echo "AllowUsers $ADMIN_USER"
        echo "MaxAuthTries 4"
        echo "X11Forwarding no"
        [ -n "$ADMIN_PUBKEY" ] && echo "PasswordAuthentication no"
    } >/etc/ssh/sshd_config.d/10-kiosk.conf

    if sshd -t 2>/dev/null; then
        systemctl enable ssh >/dev/null 2>&1 || true
        systemctl restart ssh
    else
        warn "sshd config test failed: removing my SSH settings."
        rm -f /etc/ssh/sshd_config.d/10-kiosk.conf
    fi
}

# ----------------------------------------------------------------------------
# Desktop cleanup (back to a minimal system)
# ----------------------------------------------------------------------------
protect_packages() { # mark what we must keep as manually installed, so autoremove never takes it
    local keep
    keep="$(dpkg-query -W -f='${Package} ${db:Status-Status}\n' 2>/dev/null \
        | awk '$2=="installed" && $1 ~ /^(network-manager|wpasupplicant|openssh-server|sudo|cups|cups-.*|printer-driver-.*|hplip.*|foomatic-.*|openprinting-ppds|lightdm|lightdm-gtk-greeter|sddm|avahi-daemon)$/ {print $1}')"
    if [ -n "$keep" ]; then
        # shellcheck disable=SC2086
        apt-mark manual $keep >/dev/null
    fi
    return 0
}

step_cleanup() {
    [ "$DO_CLEANUP" = 1 ] || return 0
    say "Removing the desktop environment and preinstalled applications"
    build_removal_list
    if [ "${#REMOVE_PKGS[@]}" -eq 0 ]; then echo "Nothing to remove."; return 0; fi
    printf '%s\n' "${REMOVE_PKGS[@]}" >"$REMOVAL_LIST_FILE"
    protect_packages

    # Dry run first: if apt would drag a package we need along, do not touch anything.
    local sim bad
    sim="$(apt-get -s purge "${REMOVE_PKGS[@]}" 2>/dev/null | awk '/^Purg /{print $2}')" || sim=""
    if [ -z "$sim" ]; then
        warn "Could not simulate the removal: desktop cleanup skipped."
        return 0
    fi
    bad="$(printf '%s\n' "$sim" | grep -E "^($(protected_re))$" || true)"
    if [ -n "$bad" ]; then
        warn "Removing the desktop would also remove packages the kiosk needs: desktop cleanup skipped."
        printf '    %s\n' $bad >&2
        return 0
    fi

    DEBIAN_FRONTEND=noninteractive apt-get purge "${APT_OPTS[@]}" "${REMOVE_PKGS[@]}" \
        || warn "Some packages could not be removed (see the log): continuing."
    DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge "${APT_OPTS[@]}" \
        || warn "autoremove failed: continuing."
    return 0
}

# ----------------------------------------------------------------------------
# Login manager: detect it and configure the autologin on the kiosk session
# ----------------------------------------------------------------------------
comment_keys() { # comment_keys FILE KEY_REGEX [SECTION]  (comments active "key =" lines)
    local file="$1" re="$2" sec="${3:-}" tmp
    [ -f "$file" ] || return 0
    tmp="$(mktemp)"
    awk -v re="$re" -v sec="$sec" '
        /^\[/ { insec = (sec == "" || $0 == "[" sec "]") }
        { if (insec && $0 ~ ("^(" re ")[ \t]*=")) print "# disabled by kiosk-setup: " $0; else print }
    ' "$file" >"$tmp"
    if ! cmp -s "$file" "$tmp"; then
        [ -e "$file.kiosk-backup" ] || cp -a "$file" "$file.kiosk-backup"
        cat "$tmp" >"$file"
    fi
    rm -f "$tmp"
    return 0
}

ini_set() { # ini_set FILE SECTION KEY VALUE  (set key in [SECTION], replacing a commented default)
    local file="$1" sec="$2" key="$3" val="$4" tmp
    [ -f "$file" ] || : >"$file"
    tmp="$(mktemp)"
    awk -v sec="$sec" -v key="$key" -v val="$val" '
        /^\[/ {
            if (insec && !done) { print key "=" val; done = 1 }
            insec = ($0 == "[" sec "]"); if (insec) seen = 1
        }
        insec && $0 ~ ("^#?[ \t]*" key "[ \t]*=") { if (!done) { print key "=" val; done = 1 }; next }
        { print }
        END { if (!done) { if (!seen) print "[" sec "]"; print key "=" val } }
    ' "$file" >"$tmp"
    cat "$tmp" >"$file"
    rm -f "$tmp"
    return 0
}

dm_lightdm() {
    install -d "$LIGHTDM_CONF_DIR"
    cat >"$LIGHTDM_CONF_DIR/99-kiosk.conf" <<EOF
[Seat:*]
autologin-user=$KIOSK_USER
autologin-user-timeout=0
autologin-session=kiosk
user-session=kiosk
allow-guest=false
xserver-command=X -s 0 -dpms
EOF
    # /etc/lightdm/lightdm.conf has the highest priority: switch off older autologin settings there
    comment_keys "$LIGHTDM_MAIN_CONF" 'autologin-user-timeout|autologin-user|autologin-session|user-session|autologin-guest'
    rm -f "$LIGHTDM_CONF_DIR/12-autologin.conf"
    return 0
}

dm_sddm() {
    install -d "$SDDM_CONF_DIR"
    cat >"$SDDM_CONF_DIR/99-kiosk.conf" <<EOF
[Autologin]
User=$KIOSK_USER
Session=kiosk.desktop
Relogin=true
EOF
    comment_keys "$SDDM_MAIN_CONF" 'User|Session|Relogin' 'Autologin'
    return 0
}

dm_gdm3() {
    install -d "$GDM_DIR" "$ACCOUNTS_DIR"
    local f
    for f in "$GDM_DIR/daemon.conf" "$GDM_DIR/custom.conf"; do
        ini_set "$f" daemon AutomaticLoginEnable true
        ini_set "$f" daemon AutomaticLogin "$KIOSK_USER"
        ini_set "$f" daemon WaylandEnable false   # the kiosk session is an X11 session
    done
    cat >"$ACCOUNTS_DIR/$KIOSK_USER" <<'EOF'
[User]
Session=kiosk
XSession=kiosk
SystemAccount=false
EOF
    chmod 600 "$ACCOUNTS_DIR/$KIOSK_USER"
    return 0
}

install_lightdm() {
    local had_policy=0
    [ -e /usr/sbin/policy-rc.d ] && had_policy=1
    # do not let the new login manager start (and grab the screen) while the script is running
    if [ "$had_policy" = 0 ]; then
        printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d
        chmod 755 /usr/sbin/policy-rc.d
    fi
    echo 'lightdm shared/default-x-display-manager select lightdm' | debconf-set-selections
    apt_install lightdm lightdm-gtk-greeter
    if [ "$had_policy" = 0 ]; then rm -f /usr/sbin/policy-rc.d; fi
    return 0
}

enable_dm() { # enable_dm NAME: make it the only login manager and boot to the graphical target
    local dm="$1" other path
    for other in gdm3 sddm lightdm lxdm slim xdm nodm; do
        if [ "$other" != "$dm" ]; then systemctl disable "$other.service" >/dev/null 2>&1 || true; fi
    done
    path="$(command -v "$dm" || echo "/usr/sbin/$dm")"
    echo "$path" >"$DEFAULT_DM_FILE"
    rm -f /etc/systemd/system/display-manager.service
    systemctl enable "$dm.service" >/dev/null 2>&1 || warn "could not enable $dm.service"
    systemctl set-default graphical.target >/dev/null 2>&1 || true
    return 0
}

step_display_manager() {
    say "Configuring the login manager (autologin as $KIOSK_USER)"
    local dm
    dm="$(detect_display_manager)"
    case "$dm" in
        lightdm|sddm|gdm3) echo "Login manager found: $dm" ;;
        *)
            if [ -n "$dm" ]; then
                warn "Login manager '$dm' is not supported here: installing LightDM instead."
            else
                echo "No login manager found: installing LightDM."
            fi
            install_lightdm
            dm="lightdm"
            ;;
    esac
    case "$dm" in
        lightdm) dm_lightdm ;;
        sddm)    dm_sddm ;;
        gdm3)    dm_gdm3 ;;
    esac
    enable_dm "$dm"
    DM_USED="$dm"
    return 0
}

# ----------------------------------------------------------------------------
# Lockdown
# ----------------------------------------------------------------------------
step_lockdown() {
    say "Locking the system down for guests"
    install -d /etc/X11/xorg.conf.d
    cat >/etc/X11/xorg.conf.d/10-kiosk-server.conf <<'EOF'
Section "ServerFlags"
    Option "DontVTSwitch" "true"
    Option "DontZap" "true"
    Option "BlankTime" "0"
    Option "StandbyTime" "0"
    Option "SuspendTime" "0"
    Option "OffTime" "0"
EndSection
EOF

    install -d /etc/systemd/logind.conf.d
    cat >/etc/systemd/logind.conf.d/10-kiosk.conf <<'EOF'
[Login]
NAutoVTs=0
ReserveVT=0
HandlePowerKey=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
    local u
    for u in ctrl-alt-del.target sleep.target suspend.target hibernate.target hybrid-sleep.target; do
        systemctl mask "$u" >/dev/null 2>&1 || true
    done
}

# ----------------------------------------------------------------------------
# Updates, reboot, journal
# ----------------------------------------------------------------------------
step_updates() {
    say "Configuring security-only automatic updates and nightly reboot"
    cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    # 99- sorts after the stock 50unattended-upgrades: clear its origins, keep security only.
    # (The Debian security suite codename is "<release>-security" since Debian 11.)
    cat >/etc/apt/apt.conf.d/99kiosk-security-only <<'EOF'
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
    cat >/etc/cron.d/kiosk-reboot <<'EOF'
# Nightly reboot: applies kernel updates and gives every day a clean start
0 2 * * * root /sbin/shutdown -r now "Scheduled kiosk reboot"
EOF
    chmod 644 /etc/cron.d/kiosk-reboot

    install -d /etc/systemd/journald.conf.d
    cat >/etc/systemd/journald.conf.d/10-kiosk.conf <<'EOF'
[Journal]
SystemMaxUse=50M
EOF
}

# ----------------------------------------------------------------------------
# USB read-only
# ----------------------------------------------------------------------------
step_usb() {
    [ "$USB_RO" = 1 ] || return 0
    say "Making USB storage read-only"
    local root_src
    root_src="$(findmnt -no SOURCE / 2>/dev/null || true)"
    if [ -n "$root_src" ] && lsblk -sno TRAN "$root_src" 2>/dev/null | grep -qx usb; then
        warn "The system disk is on USB: skipping the USB read-only rule (it would freeze the system)."
        return 0
    fi
    cat >/etc/udev/rules.d/99-kiosk-usb-readonly.rules <<'EOF'
# Kiosk: every USB block device (disks and partitions) is read-only
ACTION=="add|change", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", RUN+="/sbin/blockdev --setro /dev/%k"
EOF
    install -d /etc/udisks2
    cat >/etc/udisks2/mount_options.conf <<'EOF'
[defaults]
defaults=ro,nosuid,nodev,noexec
EOF
    udevadm control --reload-rules 2>/dev/null || true
}

# ----------------------------------------------------------------------------
# Boot speed, slimming
# ----------------------------------------------------------------------------
set_grub_var() { # set_grub_var KEY VALUE [file]
    local key="$1" val="$2" file="${3:-/etc/default/grub}"
    if grep -qE "^${key}=" "$file"; then
        sed -i -E "s|^${key}=.*|${key}=${val}|" "$file"
    else
        echo "${key}=${val}" >>"$file"
    fi
}

step_boot() {
    [ "$BOOTOPT" = 1 ] || return 0
    say "Optimizing boot"
    local u
    for u in NetworkManager-wait-online.service systemd-networkd-wait-online.service \
             man-db.timer e2scrub_all.timer e2scrub_reap.service; do
        systemctl mask "$u" >/dev/null 2>&1 || true
    done
    if [ -f /etc/default/grub ]; then
        set_grub_var GRUB_TIMEOUT 0
        set_grub_var GRUB_TIMEOUT_STYLE hidden
        set_grub_var GRUB_CMDLINE_LINUX_DEFAULT '"quiet loglevel=3 consoleblank=0"'
        command -v update-grub >/dev/null 2>&1 && update-grub
    else
        warn "No /etc/default/grub (not using GRUB?): skipped bootloader tweaks."
    fi
}

step_slim() {
    if [ "$SLIM" = 1 ]; then
        say "Removing unused languages and man pages"
        debconf-set-selections <<'EOF'
localepurge localepurge/nopurge multiselect en, en_US, en_US.UTF-8, it, it_IT, it_IT.UTF-8
localepurge localepurge/mandelete boolean true
localepurge localepurge/dontbothernew boolean false
localepurge localepurge/quickndirtycalc boolean false
localepurge localepurge/use-dpkg-feature boolean false
EOF
        apt_install localepurge
        localepurge || true
        apt-get purge -y manpages >/dev/null 2>&1 || true
    fi
    say "Cleaning up packages"
    apt-get autoremove --purge -y
    apt-get clean
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
    need_root "$@"
    setup_logging
    check_system
    collect_answers
    confirm_answers

    step_apt
    step_packages
    step_user
    step_locale_keyboard
    step_hostname
    step_session
    step_network
    step_ssh
    step_cleanup
    step_display_manager
    step_lockdown
    step_updates
    step_usb
    step_boot
    step_slim

    say "Done!"
    cat <<EOF

Kiosk installed. After the reboot the login manager ($DM_USED) logs in as '$KIOSK_USER'
and the kiosk session opens $START_URL in $BROWSER.

Useful commands (as root / sudo):
  kiosk-set-url https://new.example.com   change the start page and restart the browser
  kiosk-restart-session                   restart the guest's browser
  systemd-analyze                         boot time (after the first reboot)
  Log of this installation: $LOG_FILE
  Log of the kiosk session: ~$KIOSK_USER/.kiosk-session.log

Read README.md for printers, SSH keys, Wi-Fi and troubleshooting.
EOF
    if [ "$DO_REBOOT" = 1 ]; then
        echo "Rebooting in 10 seconds (Ctrl+C to cancel)..."
        sleep 10
        systemctl reboot
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
