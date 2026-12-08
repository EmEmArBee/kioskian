# Debian Kiosk for hotel business centers

An interactive script that turns a **Debian 12/13** installation into a kiosk PC with a full-screen tabbed browser, designed for hotel business centers. One machine at a time, downloaded from GitHub.

Stack: **Xorg + Openbox** (no desktop environment) + **Chromium** or **Firefox ESR**, chosen during setup. The session is started by the login manager (LightDM, SDDM or GDM3: the script detects it, and installs LightDM if there is none).

> **Test status.** The script passes `bash -n` and `shellcheck`, and the interactive flows, generated files, desktop/login-manager/printer detection, package cleanup (as a dry run) and the session loop were verified in a sandbox with automated tests. **v3 has not yet been tried on real hardware with all three login managers**: LightDM is the best-covered case, SDDM and GDM3 are best effort. Try it on a test machine before using it on a real PC.

## Installation

1. Install Debian. Either a **minimal** netinst (at *Software selection* untick every desktop, keep only *SSH server* and *standard system utilities*) or an installation **with a desktop** (GNOME, KDE, XFCE…) works: in the latter case the script offers to remove it (see below). Create the normal admin user (not the kiosk one).
2. Log in as admin and run:

   ```bash
   wget -O kiosk-setup.sh https://raw.githubusercontent.com/EmEmArBee/kioskian/refs/heads/main/kiosk-setup.sh
   sudo bash kiosk-setup.sh
   ```

   Always use the **raw** link (not `github.com/.../blob/...`, which downloads an HTML page and gives `syntax error near unexpected token newline`). Without `sudo`: `su -` (with the dash) and then `bash kiosk-setup.sh`. Download the file, then run it (never `curl | bash`).

   **If you get `syntax error near unexpected token $'in\r'`** the file has Windows line endings (CRLF), typical of a save from Windows or a browser. Fix with `sed -i 's/\r$//' kiosk-setup.sh`. In the repository it is worth adding a `.gitattributes` file with `*.sh text eol=lf`.

   **Important:** the kiosk user must be a **dedicated** user, different from the admin. The script turns it into a passwordless guest account; if you pick an existing name it warns you and asks for confirmation.
3. Answer the questions, check the summary, confirm. At the end the machine reboots by itself (if you chose so) and the kiosk starts.

The script can be re-run: it overwrites its own files. The log is in `/var/log/kiosk-setup.log`.

## What it asks

| Question | Default |
|---|---|
| Kiosk user name (no password, autologin) | `kiosk` |
| Browser (Chromium / Firefox ESR) | Chromium |
| Start page | `https://www.google.com` |
| Idle minutes before reset | 15 |
| Screensaver (XScreenSaver + Flurry) and after how many minutes | yes / 5 |
| Remove already-installed desktop and applications (with list and confirmation) | no |
| Hostname | the current one |
| USB read-only | yes |
| Printing (CUPS) and, separately, all drivers | yes / no |
| Audio (PipeWire) | yes |
| Extra fonts (Asian, Arabic, Indic, emoji, ~200 MB) | yes |
| SSH: admin user and public key | yes |
| Pre-filled Wi-Fi (SSID and password) | no |
| Remove unneeded locales and man pages | yes |
| Optimize boot | yes |
| Automatic reboot at the end | yes |

## What the kiosk does

- **Login manager and autologin**: the script detects LightDM, SDDM or GDM3 and configures autologin for the kiosk user (with a dedicated `99-kiosk.conf` file, neutralizing conflicting settings). The "Kiosk" session (`/usr/share/xsessions/kiosk.desktop`) starts from there: no more tty1 autologin.
- **Browser**: tabbed, full screen, no title bar, private mode. Guests can type any URL. If the browser is closed or crashes it reopens by itself (with a pause if it keeps crashing).
- **Minimal file manager** (PCManFM): opens from "Show in folder" in the browser's downloads. **Alt+Tab** switches windows.
- **Idle reset**: after N minutes without keyboard/mouse the browser is closed, Downloads, cache and profiles are wiped and a fresh browser starts, **without logging out** (the session stays up). The reset also happens at every start. It never wipes while a guest is working.
- **Screensaver** (optional): the Debian XScreenSaver package with only the **Flurry** hack, no screen lock and no password, starting after a few idle minutes (always fewer than the reset minutes). Configuration in `/etc/kiosk/xscreensaver`.
- **Existing printers**: if CUPS and at least one printer are already configured, the script tells you (listing the printers) and, if you confirm, skips the CUPS install. `cups-browsed` is disabled anyway.
- **Cleanup of a non-minimal system**: if it finds a desktop (GNOME, KDE, XFCE, MATE, Cinnamon, LXDE/LXQt…) it offers to remove it along with common applications (office, mail clients, media players, the browser you did not choose…). It shows the full list, saved to `/var/log/kiosk-setup-removal-list.txt`, and asks for confirmation (default **no**). Before removing it runs a simulation and stops if packages the kiosk needs would be affected.
- **Italian keyboard and English system**, not changeable by the guest.
- **Lockdowns**: Ctrl+Alt+F1–F6 and Ctrl+Alt+Backspace disabled, no screen blanking/DPMS, power button, suspend and lid ignored, Ctrl+Alt+Del masked.
- **Security-only automatic updates** and a **nightly reboot at 02:00** (`/etc/cron.d/kiosk-reboot`).
- **USB read-only** (udev rule + `ro,nosuid,nodev,noexec` options for udisks).
- **Networking** with NetworkManager: Ethernet DHCP and Wi-Fi.
- **Non-free firmware** enabled for maximum hardware compatibility.

## Screensaver from a shell (also on already-installed kiosks)

Connect over SSH as admin (`ssh admin@hostname.local`), then:

```bash
sudo apt install xscreensaver xscreensaver-gl          # Flurry is an OpenGL hack
dpkg -L xscreensaver-gl | grep -i flurry               # check that it is there

sudo tee /etc/kiosk/xscreensaver >/dev/null <<'EOF'
timeout:	0:05:00
lock:	False
splash:	False
fade:	False
unfade:	False
dpmsEnabled:	False
mode:	one
selected:	0
programs:					\
	GL: flurry -root					\
	
EOF
```

Then add to `/usr/local/lib/kiosk/session.sh`, right after the `xsetroot -solid black` line:

```bash
install -m 600 /etc/kiosk/xscreensaver "$HOME/.xscreensaver"
xscreensaver -no-splash &
```

and apply with `sudo kiosk-restart-session` (or reboot). Re-running the v3 script with the screensaver enabled does all this for you. Notes: the screensaver time must be **less** than the reset minutes; the Debian package is used (it gets security updates), not jwz's tarball, which would have to be built by hand. On PCs with very old graphics Flurry can be slow: in that case replace `GL: flurry -root` with a light 2D hack (for example `starfield -root`, if installed) or drop the screensaver.

## Remote management (SSH)

With SSH enabled, access is allowed **only for the admin user** (never root or the kiosk user). If you paste a public key, password login is disabled and only the key works: this is the recommended choice.

**Creating the key on Windows** (PowerShell):

```powershell
ssh-keygen -t ed25519
Get-Content $env:USERPROFILE\.ssh\id_ed25519.pub
```

Paste the printed line (it starts with `ssh-ed25519`) when the script asks for it.

**Connecting**:

```powershell
ssh admin@hostname.local     # or ssh admin@<IP address>
```

You can find the IP address in the router's DHCP table; `hostname.local` works thanks to avahi. If you answered "no" to the automatic reboot you can read it with `hostname -I`.

**Useful commands on the kiosk:**

```bash
sudo kiosk-set-url https://new.example.com    # change the start page and restart the guest browser
sudo kiosk-restart-session                    # closes the browser: the session reopens it clean
sudo nano /etc/kiosk/kiosk.conf               # browser, URL, idle minutes
systemd-analyze                               # boot time
```

## Printers

Most modern network printers work without drivers (IPP Everywhere):

```bash
sudo lpadmin -p Reception -E -v ipp://192.168.1.50/ipp/print -m everywhere
sudo lpoptions -d Reception
```

Alternatively open the CUPS web interface through an SSH tunnel: `ssh -L 6310:localhost:631 admin@hostname.local`, then `http://localhost:6310`. Auto-discovery (`cups-browsed`) is disabled on purpose on the guest network.

## Wi-Fi

If you did not set it during setup: `sudo nmtui`, or `sudo nmcli device wifi connect "NAME" password "PASSWORD"`. The profile created by the script is `/etc/NetworkManager/system-connections/kiosk-wifi.nmconnection`, readable only by root. The old `/etc/network/interfaces` is saved as `interfaces.kiosk-backup`.

## Important files

| Path | Purpose |
|---|---|
| `/etc/kiosk/kiosk.conf` | user, browser, URL, idle minutes |
| `/etc/kiosk/xscreensaver` | screensaver configuration (if enabled) |
| `/usr/local/lib/kiosk/session.sh` | session: browser loop, idle check, screensaver |
| `/usr/local/lib/kiosk/wipe.sh` | cleanup at session start |
| `/usr/local/lib/kiosk/openbox-rc.xml` | windows, shortcuts, mouse |
| `/usr/share/xsessions/kiosk.desktop` | session started by the login manager |
| `/etc/lightdm/lightdm.conf.d/99-kiosk.conf` (or SDDM / GDM3) | autologin |
| `/home/kiosk/.kiosk-session.log` | session log |
| `/var/log/kiosk-setup-removal-list.txt` | packages removed by the cleanup |
| `/etc/X11/xorg.conf.d/` | Italian keyboard and X lockdowns |
| `/etc/chromium/policies/managed/kiosk.json` or `/usr/lib/firefox-esr/distribution/policies.json` | browser policies |
| `/etc/udev/rules.d/99-kiosk-usb-readonly.rules` | USB read-only |
| `/etc/apt/apt.conf.d/99kiosk-security-only` | security-only updates |
| `/etc/cron.d/kiosk-reboot` | nightly reboot |

## Common problems

- **Autologin does not work / login screen shows**: check `/home/kiosk/.kiosk-session.log` and `journalctl -b -u lightdm` (or `sddm`/`gdm3`); make sure the kiosk user's password is not locked (`sudo passwd -u kiosk`).
- **Black screen after boot**: look at `/home/kiosk/.kiosk-session.log`, `/var/log/Xorg.0.log` or `~/.local/share/xorg/Xorg.0.log`, then `journalctl -b`. Check firmware (`apt-cache policy firmware-linux`).
- **Black screensaver**: Flurry is missing; check `dpkg -L xscreensaver-gl | grep -i flurry`.
- **No audio**: `aplay -l`; if muted, `alsamixer` (F6, `M`) and `sudo alsactl store`.
- **USB not writable**: intended. To disable it remove `/etc/udev/rules.d/99-kiosk-usb-readonly.rules` and `/etc/udisks2/mount_options.conf`, then `sudo udevadm control --reload` and reconnect.
- **Files that won't open from the file manager**: only the browser and the file manager are installed. For other formats add a viewer, for example `sudo apt install evince`.

## Limitations to know about

- After a reset the browser comes back within a few seconds (empty screen in the meantime).
- Someone watching a video without touching mouse or keyboard for N minutes is considered idle.
- It is not a "locked-down" kiosk (no `--kiosk`): the guest can open free tabs. The file manager is not confined, but the kiosk user has no privileges.
- Chromium policies only block DevTools, settings and `view-source`; `file://` is not blocked.
- Chromium starts **without** `--no-sandbox`: if it does not start on some machine, check `sysctl kernel.unprivileged_userns_clone` before forcing it.
- Debian 12/13 only; other distributions are not supported.
