# Changelog

## 0.2.8 (2026-12-18)

Firefox reliability (after Ubuntu's snap "firefox 1:1snap1" replaced Mozilla's deb through an automatic upgrade):

- Firefox install: apt pin `Package: firefox* / Pin: release o=Ubuntu / Pin-Priority: -1` (Debian: `firefox` from o=Debian blocked, `firefox-esr` untouched); snap Firefox removed (its profile copied out first if it is the only one); Mozilla key fingerprint checked; result verified (no snap version, binary not under /snap).
- New **Repair Firefox** action (panel button, menu 11): safety backup → close Firefox politely (window close, then TERM, then KILL) → pins → remove snap → reinstall Mozilla's deb → policies → clear stale profile locks (only when no Firefox runs). Never reinstalls the desktop.
- System policies `/etc/firefox/policies/policies.json` (only if no foreign one exists): no telemetry/studies/promo pages, tab unloading on low memory, 256 MB disk cache; under 2 GB RAM `dom.ipc.processCount=2` and `dom.ipc.processCount.webIsolated=1`. All as defaults the user can change. No fingerprint-relevant prefs, Fission and updates stay on.
- Firefox profile **backup / list / restore** (panel buttons and menu 12/13, works for remote servers too): refuses while Firefox runs, tar.gz in `/var/backups/server-desktop` (dir 700, files 600), keeps the last 5, handles `~/.config/mozilla/firefox` and `~/.mozilla/firefox`. Backup and restore run as the desktop user (no symlink tricks into root files); restore checks archive paths and moves the current profile aside. Uninstall backs up the profile before deleting the user.
- Daily `server-desktop-maint.timer`: updates Mozilla's Firefox when it is closed (or after 3 days anyway), trims `~/.xsession-errors*` / `~/.xorgxrdp.*.log` over 20 MB.
- Optional **end disconnected sessions after 6/12/24/48/72 h** (default off; panel form and menu 14): sesman `KillDisconnected`/`DisconnectedTimeLimit` (+10 min) and a 5-minute check that closes Firefox cleanly first. Applied without reinstalling.

Long-run hardening:

- needrestart never restarts xrdp (it would end the session).
- `.rdp` file uses 24-bit colour, the same depth xrdp gives a client that connects by address, so both reconnect to the same session (xrdp's policy matches on colour depth).
- Swap file (1–2 GB) when a server under 4 GB RAM has no swap and enough disk.
- apt waits for the dpkg lock (unattended-upgrades at boot) instead of failing; status shows swap, Firefox source, pending update, backups.
- `restart` closes Firefox politely before ending the session.
- Fixed: status/settings aborted silently when `xrdp.ini` was missing (set -e + pipefail); grep -q pipe races (shellcheck SC2337).
- Panel: keeps serving after "too many open files" instead of exiting; installer no longer offers a desktop install when one already exists.
- i18n: languages without the new strings fall back to English (`i18n/build.py`); English and Persian complete.
