# Server Desktop remote script. Runs on the target server as root, fed via
# stdin by the panel with SD_ACTION, SD_USER, SD_PASS, SD_PORT, SD_FIREFOX,
# SD_SUDO, SD_ARG and SD_DISC_HOURS set. Installs a light IceWM desktop
# reachable over RDP (xrdp), and keeps Firefox (Mozilla's deb) healthy.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
step() { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*"; exit 1; }
[ "$(id -u)" -eq 0 ] || die "root (or passwordless sudo) is required"
UNITS="xrdp xrdp-sesman"
MARK=/etc/server-desktop.user
CONF_DIR=/etc/server-desktop
HELPER=/usr/local/sbin/server-desktop-helper
BK_DIR=/var/backups/server-desktop
BK_KEEP=5
SD_ARG="${SD_ARG:-}"
SD_DISC_HOURS="${SD_DISC_HOURS:-0}"
# Wait for an apt/dpkg lock (unattended-upgrades at boot) instead of failing;
# keep changed config files instead of asking.
APTO=(-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
# aptq ARGS: apt-get with a short log; prints the tail of the full log on failure.
aptq() {
  local log rc=0
  log=$(mktemp)
  apt-get -q "${APTO[@]}" "$@" >"$log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then grep -E '^(Setting up|Removing|E:)' "$log" || true; else tail -n 25 "$log"; fi
  rm -f "$log"
  return "$rc"
}
# restart xrdp even when an old session hangs its stop
xrestart() {
  # shellcheck disable=SC2086
  timeout 20 systemctl restart $UNITS && return 0
  echo "xrdp did not stop cleanly; forcing it"
  systemctl kill -s KILL xrdp xrdp-sesman 2>/dev/null; pkill -9 -x xrdp 2>/dev/null; pkill -9 -x xrdp-sesman 2>/dev/null; sleep 1
  systemctl reset-failed xrdp xrdp-sesman 2>/dev/null
  # shellcheck disable=SC2086
  systemctl start $UNITS
}
ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -c 'Status: active' >/dev/null; }
# (never fails: a missing xrdp.ini must not abort the script under set -e/pipefail)
rdp_port() { [ -f /etc/xrdp/xrdp.ini ] || return 0; sed -n 's/^port=\([0-9]*\).*/\1/p' /etc/xrdp/xrdp.ini | head -n1; }
home_of() { getent passwd "$1" | cut -d: -f6; }
mem_kb() { awk '/^MemTotal:/{print $2}' /proc/meminfo; }

# ------------------------------------------------------------ Firefox helpers
FF_RE='(^|/)(firefox|firefox-esr|firefox-bin)( |$)'
ff_running() { pgrep -u "$1" -f "$FF_RE" >/dev/null 2>&1; }
# ff_roots HOME: the Firefox profile folders that exist (new XDG path and the classic one)
ff_roots() {
  local r
  for r in .config/mozilla/firefox .mozilla/firefox; do [ -d "$1/$r" ] && echo "$r"; done
  return 0
}
need_user() {
  grep -Eq '^[a-z_][a-z0-9_-]{2,31}$' <<<"$SD_USER" || die "invalid desktop username: $SD_USER"
  id "$SD_USER" >/dev/null 2>&1 || die "desktop user $SD_USER does not exist on this server"
  H=$(home_of "$SD_USER"); [ -n "$H" ] && [ -d "$H" ] || die "home folder of $SD_USER not found"
}

# ff_backup USER HOME [tag]: profile -> $BK_DIR/firefox-USER-DATE-TIME[-tag].tar.gz (mode 600), keeps the last $BK_KEEP.
ff_backup() {
  local u=$1 h=$2 tag=${3:-} roots kb avail name tmp rc=0
  if ff_running "$u"; then
    pgrep -u "$u" -af "$FF_RE" | head -n 3 | sed 's/^/    /'
    die "Firefox is running for $u. Close it in the desktop (or use Repair Firefox, which closes it) and try again."
  fi
  roots=$(ff_roots "$h")
  [ -n "$roots" ] || die "no Firefox profile found for $u (looked in ~/.config/mozilla/firefox and ~/.mozilla/firefox)"
  install -d -m 0700 -o root -g root "$BK_DIR"
  # shellcheck disable=SC2086
  kb=$(cd "$h" && du -sk $roots 2>/dev/null | awk '{s+=$1} END{print s+0}')
  avail=$(df -Pk "$BK_DIR" | awk 'NR==2{print $4}')
  [ "$avail" -gt $((kb + 204800)) ] || die "not enough free disk for a backup (profile ${kb} KB, free ${avail} KB)"
  name="firefox-$u-$(date +%Y%m%d-%H%M%S)${tag:+-$tag}.tar.gz"
  tmp="$BK_DIR/.$name.part"
  (umask 077; : >"$tmp")
  # tar runs as the desktop user, so links inside the home cannot reach root-only files.
  # shellcheck disable=SC2086
  runuser -u "$u" -- tar -czf - -C "$h" --exclude=lock --exclude=.parentlock --exclude=cache2 \
    --exclude=startupCache --exclude=minidumps --exclude=saved-telemetry-pings $roots >"$tmp" || rc=$?
  # tar exit 1 = a file changed while reading (harmless); 2+ = real error
  if [ "$rc" -gt 1 ] || [ ! -s "$tmp" ]; then rm -f "$tmp"; die "backup failed (tar exit $rc)"; fi
  chmod 600 "$tmp"; mv -f "$tmp" "$BK_DIR/$name"
  echo "Backup written: $BK_DIR/$name ($(du -h "$BK_DIR/$name" | cut -f1))"
  # keep the newest $BK_KEEP backups of this user
  find "$BK_DIR" -maxdepth 1 -type f -name "firefox-$u-[0-9]*.tar.gz" -printf '%T@ %p\n' | sort -rn | \
    awk -v k="$BK_KEEP" 'NR>k{print $2}' | while read -r old; do rm -f "$old"; echo "Old backup removed: $(basename "$old")"; done
}

ff_list() {
  local u=$1 f n=0
  [ -d "$BK_DIR" ] || { echo "No backups yet."; return 0; }
  while read -r f; do
    [ -n "$f" ] || continue
    n=$((n + 1))
    printf 'BACKUP|%s|%s|%s\n' "$(basename "$f")" "$(du -h "$f" | cut -f1)" "$(date -r "$f" '+%Y-%m-%d %H:%M')"
  done < <(find "$BK_DIR" -maxdepth 1 -type f -name "firefox-$u-[0-9]*.tar.gz" -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
  [ "$n" -gt 0 ] || echo "No backups yet."
}

ff_restore() {
  local u=$1 h=$2 name=$3 f ts r bad
  grep -Eq "^firefox-$u-[0-9]{8}-[0-9]{6}(-[a-z]+)?\.tar\.gz$" <<<"$name" || die "invalid backup name: $name"
  f="$BK_DIR/$name"; [ -f "$f" ] || die "backup not found: $f"
  ff_running "$u" && die "Firefox is running for $u. Close it in the desktop and try again."
  # only profile folders, no absolute paths or ..
  bad=$(tar -tzf "$f" | grep -Ev '^(\./)?(\.config/mozilla/firefox|\.mozilla/firefox)(/|$)' | head -n 3 || true)
  [ -z "$bad" ] || die "backup contains unexpected paths: $bad"
  if tar -tzf "$f" | grep -Ec '(^|/)\.\.(/|$)' >/dev/null; then die "backup contains .. paths"; fi
  ts=$(date +%Y%m%d-%H%M%S)
  for r in $(ff_roots "$h"); do
    # earlier set-aside copies of this folder are replaced by the new one (only the newest is kept)
    runuser -u "$u" -- find "$h/$(dirname "$r")" -maxdepth 1 -name "firefox.before-restore-*" -exec rm -rf {} +
    runuser -u "$u" -- mv "$h/$r" "$h/$r.before-restore-$ts"
    echo "Current profile moved aside: ~/$r.before-restore-$ts"
  done
  # extracted by the desktop user itself, so every file is owned by $u (no root chown needed)
  runuser -u "$u" -- tar -xzf - -C "$h" --no-same-permissions <"$f"
  echo "Restored $name for $u. Start Firefox in the desktop."
}

ff_clear_locks() {
  local u=$1 h=$2 r
  ff_running "$u" && { note "Firefox is running for $u; profile locks left alone"; return 0; }
  for r in $(ff_roots "$h"); do
    runuser -u "$u" -- find "$h/$r" -maxdepth 2 \( \( -name lock -type l \) -o \( -name .parentlock -type f \) \) -print -delete | sed 's/^/    removed stale lock /'
  done
}

# Mozilla's apt repo, pinned so Ubuntu's snap transitional "firefox" (epoch 1:)
# or a distro firefox can never replace it again. Debian's firefox-esr is left alone.
ff_repo() {
  local k=/etc/apt/keyrings/packages.mozilla.org.asc t fp g
  install -d -m 0755 /etc/apt/keyrings
  t=$(mktemp)
  if { wget -q -T 30 -t 2 https://packages.mozilla.org/apt/repo-signing-key.gpg -O "$t" 2>/dev/null ||
       curl -fsSL --max-time 60 https://packages.mozilla.org/apt/repo-signing-key.gpg -o "$t"; } && [ -s "$t" ]; then
    g=$(mktemp -d)
    fp=$(GNUPGHOME="$g" gpg -n -q --import --import-options import-show "$t" 2>/dev/null | tr -d ' ' | grep -Eo '[0-9A-F]{40}' | head -n1 || true)
    rm -rf "$g"
    if [ -n "$fp" ] && [ "$fp" != 35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3 ]; then rm -f "$t"; die "unexpected Mozilla signing key ($fp)"; fi
    install -m 0644 "$t" "$k"
  fi
  rm -f "$t"
  [ -s "$k" ] || die "could not download Mozilla's apt signing key"
  echo "deb [signed-by=$k] https://packages.mozilla.org/apt mozilla main" >/etc/apt/sources.list.d/mozilla.list
  printf 'Package: *\nPin: origin packages.mozilla.org\nPin-Priority: 1000\n' >/etc/apt/preferences.d/mozilla
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ "$ID" = ubuntu ]; then
    printf 'Package: firefox*\nPin: release o=Ubuntu\nPin-Priority: -1\n' >/etc/apt/preferences.d/no-ubuntu-firefox
    note "apt pin: Ubuntu's firefox (snap transitional) blocked"
  else
    printf 'Package: firefox firefox-l10n-*\nPin: release o=Debian\nPin-Priority: -1\n' >/etc/apt/preferences.d/no-debian-firefox
  fi
}

# Remove the snap Firefox; if it holds the only profile, copy that profile out first.
ff_snap_remove() {
  local u=${1:-} h sp
  command -v snap >/dev/null 2>&1 && snap list firefox >/dev/null 2>&1 || return 0
  if [ -n "$u" ] && id "$u" >/dev/null 2>&1; then
    h=$(home_of "$u"); sp="$h/snap/firefox/common/.mozilla/firefox"
    if [ -d "$sp" ] && [ -z "$(ff_roots "$h")" ]; then
      runuser -u "$u" -- mkdir -p "$h/.mozilla"
      runuser -u "$u" -- cp -a "$sp" "$h/.mozilla/firefox"
      echo "Snap Firefox profile copied to ~/.mozilla/firefox"
    fi
  fi
  echo "Removing the snap Firefox (snapd keeps an automatic snapshot of its data)"
  snap remove firefox || echo "WARNING: snap remove firefox failed; run it by hand"
}

ff_install() {
  aptq update || die "apt update failed"
  aptq install -y --no-install-recommends wmctrl || note "(wmctrl not available; Firefox is closed with a signal instead)"
  ff_snap_remove "${SD_USER:-}"
  aptq install -y --allow-downgrades firefox || true
  ff_verify
}

ff_verify() {
  local v bin
  command -v firefox >/dev/null || die "Firefox failed to install"
  v=$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || true)
  case "$v" in *snap*|"") die "firefox package is '$v', not Mozilla's deb; check: apt-cache policy firefox" ;; esac
  bin=$(readlink -f "$(command -v firefox)")
  case "$bin" in /snap/*) die "firefox still points to the snap ($bin)" ;; esac
  echo "Firefox $v ($bin, from Mozilla's repository)"
}

# System-wide policies: lighter on RAM/CPU, no telemetry or promo pages. Nothing that
# changes what websites see (no resistFingerprinting, no user agent, no fission off),
# and updates stay on (apt + the daily maintenance timer).
ff_policies() {
  local d=/etc/firefox/policies low=""
  install -d -m 0755 "$d"
  if [ -f "$d/policies.json" ] && [ ! -f "$d/.server-desktop" ]; then
    note "$d/policies.json exists and was not written by Server Desktop; left as is"
    return 0
  fi
  if [ "$(mem_kb)" -lt 2097152 ]; then
    low='"dom.ipc.processCount": {"Value": 2, "Status": "default"},
      "dom.ipc.processCount.webIsolated": {"Value": 1, "Status": "default"},'
    note "RAM under 2 GB: Firefox limited to fewer content processes"
  fi
  cat >"$d/policies.json" <<JSON
{
  "policies": {
    "DisableTelemetry": true,
    "DisableFirefoxStudies": true,
    "DontCheckDefaultBrowser": true,
    "OverrideFirstRunPage": "",
    "OverridePostUpdatePage": "",
    "UserMessaging": {"ExtensionRecommendations": false, "FeatureRecommendations": false, "SkipOnboarding": true, "MoreFromMozilla": false},
    "FirefoxHome": {"SponsoredTopSites": false, "SponsoredPocket": false},
    "Preferences": {
      $low
      "browser.tabs.unloadOnLowMemory": {"Value": true, "Status": "default"},
      "browser.tabs.warnOnClose": {"Value": false, "Status": "default"},
      "browser.cache.disk.smart_size.enabled": {"Value": false, "Status": "default"},
      "browser.cache.disk.capacity": {"Value": 262144, "Status": "default"}
    }
  }
}
JSON
  chmod 644 "$d/policies.json"; : >"$d/.server-desktop"
  echo "Firefox policies: $d/policies.json"
}

# ------------------------------------------------- helper + timers (long-run care)
write_helper() {
  install -d -m 0755 "$CONF_DIR"
  local p; p=$(rdp_port); p=${p:-${SD_PORT:-}}
  printf 'DESK_USER=%s\nRDP_PORT=%s\nIDLE_HOURS=%s\n' "${SD_USER:-}" "$p" "${SD_DISC_HOURS:-0}" >"$CONF_DIR/helper.conf"
  cat >"$HELPER" <<'HLP'
#!/bin/bash
# Server Desktop helper (installed by remote.sh).
#   close-firefox USER  close Firefox politely (window close), then TERM, then KILL
#   maint               daily: trim huge session logs, update Mozilla's Firefox
#   idle                every 5 min: close Firefox after the disconnect timeout
set -uo pipefail
C=/etc/server-desktop/helper.conf
# shellcheck disable=SC1090
[ -f "$C" ] && . "$C"
FF_RE='(^|/)(firefox|firefox-esr|firefox-bin)( |$)'
log() { logger -t server-desktop "$*"; echo "$*"; }
running() { pgrep -u "$1" -f "$FF_RE" >/dev/null 2>&1; }
waitgone() { local i; for ((i = 0; i < $2; i++)); do running "$1" || return 0; sleep 1; done; return 1; }
close_firefox() {
  local u=$1 h d w
  running "$u" || return 0
  h=$(getent passwd "$u" | cut -d: -f6)
  if command -v wmctrl >/dev/null; then
    for d in $(pgrep -u "$u" -a Xorg | grep -Eo ' :[0-9]+' | tr -d ' ' | sort -u); do
      for w in $(runuser -u "$u" -- env DISPLAY="$d" XAUTHORITY="$h/.Xauthority" wmctrl -l -x 2>/dev/null | awk 'tolower($3) ~ /firefox/ {print $1}'); do
        runuser -u "$u" -- env DISPLAY="$d" XAUTHORITY="$h/.Xauthority" wmctrl -i -c "$w" 2>/dev/null
      done
    done
    waitgone "$u" 40 && { log "Firefox of $u closed"; return 0; }
  fi
  pkill -TERM -u "$u" -f "$FF_RE"; waitgone "$u" 20 && { log "Firefox of $u stopped (TERM)"; return 0; }
  pkill -KILL -u "$u" -f "$FF_RE"; sleep 2; log "Firefox of $u killed (did not exit)"
}
trim_logs() {
  local u h
  while IFS=: read -r u _ uid _ _ h _; do
    [ "$uid" -ge 1000 ] 2>/dev/null && [ "$uid" -lt 60000 ] && [ -d "$h" ] || continue
    runuser -u "$u" -- find "$h" -maxdepth 1 -type f \( -name '.xsession-errors*' -o -name '.xorgxrdp.*.log' \) -size +20M \
      -exec truncate -s 0 {} \; -exec logger -t server-desktop "trimmed {}" \; 2>/dev/null
  done </etc/passwd
}
update_firefox() {
  local inst cand pend=/var/lib/server-desktop-ff-pending busy=""
  [ -f /etc/apt/sources.list.d/mozilla.list ] || return 0
  dpkg-query -W -f='${Status}' firefox 2>/dev/null | grep -c 'install ok installed' >/dev/null || return 0
  apt-get -q update -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/mozilla.list -o Dir::Etc::sourceparts=- \
    -o APT::Get::List-Cleanup=0 >/dev/null 2>&1 || { log "Firefox update check failed (Mozilla repo not reachable)"; return 0; }
  inst=$(dpkg-query -W -f='${Version}' firefox); cand=$(apt-cache policy firefox | awk '/Candidate:/{print $2}')
  if [ -z "$cand" ] || [ "$cand" = "(none)" ] || [ "$cand" = "$inst" ]; then rm -f "$pend"; return 0; fi
  case "$cand" in *snap*) log "refusing Firefox candidate $cand (snap); run Repair Firefox"; return 0 ;; esac
  pgrep -f "$FF_RE" >/dev/null 2>&1 && busy=yes
  if [ -n "$busy" ]; then
    [ -f "$pend" ] || date +%s >"$pend"
    # never more than 3 days behind on security fixes; after that update anyway
    # (a running Firefox then asks for a restart; tabs are restored)
    [ $(($(date +%s) - $(cat "$pend"))) -ge 259200 ] || { log "Firefox $cand waiting: Firefox is in use"; return 0; }
  fi
  # shellcheck disable=SC2046
  if apt-get -q -y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold install --only-upgrade firefox \
      $(dpkg-query -W -f='${Package} ${Status}\n' 'firefox-l10n-*' 2>/dev/null | awk '/installed$/{print $1}') >/dev/null 2>&1; then
    log "Firefox updated $inst -> $cand"; rm -f "$pend"
  else log "Firefox update to $cand failed"; fi
}
idle() {
  local st=/run/server-desktop-idle.since n
  [ "${IDLE_HOURS:-0}" -gt 0 ] 2>/dev/null && [ -n "${RDP_PORT:-}" ] && [ -n "${DESK_USER:-}" ] || exit 0
  n=$(ss -Htn state established "( sport = :$RDP_PORT )" 2>/dev/null | wc -l)
  if [ "$n" -gt 0 ]; then rm -f "$st"; exit 0; fi
  [ -f "$st" ] || { date +%s >"$st"; exit 0; }
  [ $(($(date +%s) - $(cat "$st"))) -ge $((IDLE_HOURS * 3600)) ] || exit 0
  running "$DESK_USER" && { log "disconnected for ${IDLE_HOURS}h: closing Firefox of $DESK_USER"; close_firefox "$DESK_USER"; }
  exit 0
}
case "${1:-}" in
  close-firefox) close_firefox "${2:?user}" ;;
  maint) trim_logs; update_firefox ;;
  idle) idle ;;
  *) echo "usage: $0 close-firefox USER | maint | idle"; exit 2 ;;
esac
HLP
  chmod 755 "$HELPER"
  cat >/etc/systemd/system/server-desktop-maint.service <<U
[Unit]
Description=Server Desktop daily care (trim session logs, update Firefox)
After=network-online.target
[Service]
Type=oneshot
ExecStart=$HELPER maint
Nice=10
U
  cat >/etc/systemd/system/server-desktop-maint.timer <<'U'
[Unit]
Description=Server Desktop daily care
[Timer]
OnCalendar=*-*-* 04:30
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
U
  cat >/etc/systemd/system/server-desktop-idle.service <<U
[Unit]
Description=Server Desktop: close Firefox after a long RDP disconnect
[Service]
Type=oneshot
ExecStart=$HELPER idle
U
  cat >/etc/systemd/system/server-desktop-idle.timer <<'U'
[Unit]
Description=Server Desktop disconnect check
[Timer]
OnBootSec=5min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
U
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable --now server-desktop-maint.timer >/dev/null 2>&1 || true
}

# needrestart (Ubuntu 24.04 restarts services by itself after upgrades) must never
# restart xrdp: that would end the open desktop session.
needrestart_guard() {
  if [ -d /etc/needrestart ]; then
    install -d -m 0755 /etc/needrestart/conf.d
    # shellcheck disable=SC2016  # literal Perl for needrestart
    printf '# Server Desktop: never restart xrdp automatically (it would end the desktop session)\n$nrconf{override_rc}{qr(^xrdp)} = 0;\n' \
      >/etc/needrestart/conf.d/50-server-desktop.conf
  fi
}

# Swap for small servers without any (Firefox needs headroom).
ensure_swap() {
  local free_kb size
  [ -n "$(swapon --noheadings --show 2>/dev/null)" ] && return 0
  [ "$(mem_kb)" -lt 4194304 ] || return 0
  [ -e /swapfile ] && return 0
  free_kb=$(df -Pk / | awk 'NR==2{print $4}')
  [ "$free_kb" -gt 6291456 ] || { note "no swap and under 6 GB free disk: swap not created"; return 0; }
  size=1024; [ "$free_kb" -gt 20971520 ] && size=2048
  if { fallocate -l "${size}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="$size" status=none; } &&
     chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
    echo "Swap: ${size} MB /swapfile created"
  else
    swapoff /swapfile 2>/dev/null; rm -f /swapfile; note "swap could not be created here (container?)"
  fi
}

# Disconnected sessions: end them after SD_DISC_HOURS (0 = never). Firefox is
# closed politely by the idle timer first; xrdp ends the session 10 minutes later.
apply_disc_timeout() {
  local hrs=$SD_DISC_HOURS f=/etc/xrdp/sesman.ini
  # 0 = never (default). Otherwise whole hours, at least 1 (the panel offers 6/12/24/48/72):
  # a short internet drop must never end the session.
  grep -Eq '^[0-9]{1,3}$' <<<"$hrs" && [ "$hrs" -le 720 ] || die "invalid disconnect timeout: $hrs"
  [ -f $f ] || die "$f not found (is xrdp installed?)"
  setkv() { if grep -q "^$1=" $f; then sed -i "s/^$1=.*/$1=$2/" $f; else sed -i "/^\[Sessions\]/a $1=$2" $f; fi; }
  if [ "$hrs" -gt 0 ]; then
    setkv KillDisconnected true; setkv DisconnectedTimeLimit $((hrs * 3600 + 600))
    write_helper; systemctl enable --now server-desktop-idle.timer >/dev/null 2>&1 || true
    echo "Disconnected sessions end after $hrs h without any connection (Firefox is closed first)."
    note "Reconnecting before that resumes the same desktop; short internet drops never end it."
  else
    setkv KillDisconnected false; setkv DisconnectedTimeLimit 0
    [ -f "$CONF_DIR/helper.conf" ] && sed -i 's/^IDLE_HOURS=.*/IDLE_HOURS=0/' "$CONF_DIR/helper.conf"
    systemctl disable --now server-desktop-idle.timer >/dev/null 2>&1 || true
    echo "Disconnected sessions are kept (no timeout)."
  fi
  note "xrdp reads this for new sessions after its next restart or a reboot; the open session is not touched now."
}

status() {
  local u P n
  for u in $UNITS; do printf '%-16s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
  P=$(rdp_port)
  [ -n "$P" ] && printf 'RDP port          %s\n' "$P"
  [ -f $MARK ] && printf 'Desktop user      %s\n' "$(cat $MARK)"
  if [ -n "$P" ]; then
    n=$(ss -Htn state established "( sport = :$P )" 2>/dev/null | wc -l || true)
    printf 'Connected now     %s\n' "$n"
  fi
  if command -v firefox >/dev/null; then
    printf 'Firefox           %s (%s)\n' "$(firefox --version 2>/dev/null | awk '{print $NF}')" "$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || echo '?')"
    command -v snap >/dev/null && snap list firefox >/dev/null 2>&1 && echo "WARNING: snap Firefox is installed; run Repair Firefox"
    [ -f /etc/apt/preferences.d/no-ubuntu-firefox ] || [ -f /etc/apt/preferences.d/no-debian-firefox ] || echo "NOTE: Firefox pin missing; run Repair Firefox"
  fi
  [ -f /var/lib/server-desktop-ff-pending ] && echo "Firefox update   waiting since $(date -d "@$(cat /var/lib/server-desktop-ff-pending)" '+%Y-%m-%d') (Firefox in use)"
  n=$(sed -n 's/^DisconnectedTimeLimit=\([0-9]*\).*/\1/p' /etc/xrdp/sesman.ini 2>/dev/null | head -n1 || true)
  if grep -Eqi '^KillDisconnected=(true|yes|1)' /etc/xrdp/sesman.ini 2>/dev/null; then printf 'Disconnected     end after %s h\n' "$(( (${n:-0} - 600) / 3600 ))"; fi
  free -h | sed -n 2p | awk '{print "RAM               "$3" / "$2}'
  free -h | awk '/^Swap:/{print "Swap              "$3" / "$2}'
  df -h / | awk 'NR==2{print "Disk              "$3" / "$2" ("$5")"}'
  [ -d "$BK_DIR" ] && printf 'Firefox backups   %s in %s\n' "$(find "$BK_DIR" -maxdepth 1 -name 'firefox-*.tar.gz' | wc -l)" "$BK_DIR"
  return 0
}

case "$SD_ACTION" in
status) status; exit 0 ;;
restart)
  step "Restarting xrdp"
  if [ -f $MARK ]; then
    U=$(cat $MARK)
    [ -x $HELPER ] && $HELPER close-firefox "$U" || true
    pkill -u "$U" -f 'Xorg|icewm|xrdp-chansrv' 2>/dev/null && echo "closed the open desktop session of $U" || true
  fi
  xrestart; sleep 2; status
  for u in $UNITS; do systemctl is-active --quiet "$u" || die "$u is not running (journalctl -u $u)"; done
  exit 0 ;;
ff-repair)
  need_user
  step "Repairing Firefox for $SD_USER"
  if ff_running "$SD_USER"; then
    echo "Closing Firefox of $SD_USER (tabs come back at the next start)"
    write_helper; $HELPER close-firefox "$SD_USER"
  fi
  # safety backup first (in a subshell: a failed backup must not stop the repair)
  if [ -n "$(ff_roots "$H")" ]; then (ff_backup "$SD_USER" "$H" auto) || echo "WARNING: safety backup failed; continuing"; fi
  ff_repo
  ff_install
  ff_policies
  ff_clear_locks "$SD_USER" "$H"
  write_helper; needrestart_guard
  echo "Daily care timer on (Firefox security updates, log trimming)."
  echo "Firefox repaired. Open it from the desktop."
  exit 0 ;;
ff-backup) need_user; step "Backing up the Firefox profile of $SD_USER"; ff_backup "$SD_USER" "$H"; exit 0 ;;
ff-list) need_user; ff_list "$SD_USER"; exit 0 ;;
ff-restore) need_user; step "Restoring the Firefox profile of $SD_USER"; ff_restore "$SD_USER" "$H" "$SD_ARG"; exit 0 ;;
settings) step "Disconnected sessions"; apply_disc_timeout; exit 0 ;;
uninstall)
  step "Removing Server Desktop from this server"
  P=$(rdp_port)
  # shellcheck disable=SC2086
  systemctl disable --now $UNITS 2>/dev/null || true
  aptq purge -y xrdp xorgxrdp || true
  if [ -f $MARK ]; then
    U=$(cat $MARK)
    pkill -u "$U" 2>/dev/null || true; sleep 2; pkill -9 -u "$U" 2>/dev/null || true; sleep 1
    UH=$(home_of "$U" || true)
    if [ -n "$UH" ] && [ -n "$(ff_roots "$UH")" ]; then
      (ff_backup "$U" "$UH" uninstall) || echo "WARNING: Firefox profile backup failed"
    fi
    userdel -r "$U" 2>/dev/null && echo "user $U and its home folder removed" || true
    rm -f $MARK /etc/sudoers.d/server-desktop
  fi
  systemctl disable --now server-desktop-maint.timer server-desktop-idle.timer 2>/dev/null || true
  rm -f /etc/systemd/system/server-desktop-maint.* /etc/systemd/system/server-desktop-idle.* "$HELPER" \
    /etc/needrestart/conf.d/50-server-desktop.conf "$CONF_DIR/helper.conf"
  systemctl daemon-reload || true
  if [ -n "$P" ] && ufw_active; then ufw delete allow "$P/tcp" >/dev/null 2>&1 || true; fi
  echo "IceWM and Firefox packages were kept (apt purge icewm firefox to remove them)."
  [ -d "$BK_DIR" ] && echo "Firefox profile backups are kept in $BK_DIR."
  exit 0 ;;
install) ;;
*) die "unknown action $SD_ACTION" ;;
esac

# ---------------------------------------------------------------- install
grep -Eq '^[a-z_][a-z0-9_-]{2,31}$' <<<"$SD_USER" || die "invalid desktop username: $SD_USER (lowercase letters, digits, - and _)"
case "$SD_USER" in root|daemon|bin|sys|sync|games|man|lp|mail|news|nobody|xrdp|messagebus|sshd|www-data) die "username $SD_USER is reserved; choose another" ;; esac
[ ${#SD_PASS} -ge 8 ] || die "desktop password must be at least 8 characters"
{ grep -Eq '^[0-9]{2,5}$' <<<"$SD_PORT" && [ "$SD_PORT" -ge 1 ] && [ "$SD_PORT" -le 65535 ]; } || die "invalid RDP port: $SD_PORT"
# shellcheck disable=SC1091
. /etc/os-release
case "$ID:$VERSION_ID" in
  ubuntu:22.04|ubuntu:24.04|debian:12|debian:13) echo "OS: $PRETTY_NAME" ;;
  *) die "supported: Ubuntu 22.04, Ubuntu 24.04, Debian 12/13 (this is ${PRETTY_NAME:-unknown})" ;;
esac
if [ -f $MARK ] && [ "$(cat $MARK)" != "$SD_USER" ]; then
  echo "NOTE: previous desktop user $(cat $MARK) is kept; new user is $SD_USER"
fi
INUSE=$(ss -Hltnp "( sport = :$SD_PORT )" 2>/dev/null | grep -v xrdp || true)
[ -z "$INUSE" ] || die "port $SD_PORT is already used by another program: $INUSE"

step "Installing packages (IceWM desktop + xrdp)"
if [ "$ID" = ubuntu ] && ! grep -rhqs '^deb .* universe' /etc/apt/sources.list /etc/apt/sources.list.d/ && ! grep -rqs 'universe' /etc/apt/sources.list.d/*.sources; then
  aptq update && aptq install -y software-properties-common && add-apt-repository -y universe
fi
aptq update || die "apt update failed"
aptq install -y --no-install-recommends ca-certificates curl wget gnupg openssl \
  xrdp xorgxrdp icewm xterm pcmanfm scrot dbus-x11 x11-xserver-utils xdg-utils wmctrl \
  fonts-dejavu-core fonts-liberation fonts-noto-core ssl-cert || true
for c in xrdp xrdp-sesman icewm-session xterm scrot; do command -v $c >/dev/null || die "$c failed to install"; done
for f in fonts-vazirmatn fonts-noto-color-emoji; do aptq install -y --no-install-recommends $f >/dev/null 2>&1 || echo "(optional font $f not available)"; done
ensure_swap

if [ "${SD_FIREFOX:-0}" = 1 ]; then
  step "Installing Firefox from Mozilla's official repository"
  ff_repo
  if ff_running "$SD_USER" 2>/dev/null && command -v snap >/dev/null && snap list firefox >/dev/null 2>&1; then
    note "Firefox is open; the snap is replaced anyway (use Repair Firefox if it misbehaves)"
  fi
  ff_install
  ff_policies
fi

step "Creating the desktop user $SD_USER"
if ! id "$SD_USER" >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash "$SD_USER"
fi
printf '%s:%s\n' "$SD_USER" "$SD_PASS" | chpasswd
H=$(home_of "$SD_USER")
echo "$SD_USER" >$MARK; chmod 600 $MARK
if [ "${SD_SUDO:-0}" = 1 ]; then
  usermod -aG sudo "$SD_USER"; echo "sudo: enabled for $SD_USER"
else
  gpasswd -d "$SD_USER" sudo >/dev/null 2>&1 || true
fi
echo "icewm-session" >"$H/.xsession"
install -d -m 755 -o "$SD_USER" -g "$SD_USER" "$H/.icewm" "$H/Desktop"
cat >"$H/.icewm/preferences" <<'P'
TaskBarShowWorkspaces=0
TaskBarShowCPUStatus=1
TaskBarShowNetStatus=1
TaskBarShowMEMStatus=1
ShowTaskBar=1
TaskBarAtTop=0
DesktopBackgroundColor="rgb:1E/22/2A"
P
{
  echo 'prog "Terminal" utilities-terminal xterm -fa Monospace -fs 11'
  echo 'prog "Files" system-file-manager pcmanfm'
  if command -v firefox >/dev/null; then echo 'prog "Firefox" firefox firefox'; fi
} >"$H/.icewm/toolbar"
cp "$H/.icewm/toolbar" "$H/.icewm/menu"
# Screenshots: saved to ~/Pictures (Print = whole screen, Shift+Print or the menu = pick an area)
# shellcheck disable=SC2088  # the ~ is expanded later by sh -c inside the session
SHOT='mkdir -p ~/Pictures && scrot'
# shellcheck disable=SC2088
SHOTF='~/Pictures/screenshot-%Y-%m-%d_%H-%M-%S.png'
echo "prog \"Screenshot\" camera-photo sh -c \"$SHOT -d 1 $SHOTF\"" >>"$H/.icewm/toolbar"
{
  echo "prog \"Screenshot\" camera-photo sh -c \"$SHOT -d 1 $SHOTF\""
  echo "prog \"Screenshot (area)\" camera-photo sh -c \"$SHOT -s $SHOTF\""
  echo 'prog "Pictures" folder pcmanfm Pictures'
} >>"$H/.icewm/menu"
cat >"$H/.icewm/keys" <<K
key "Print" sh -c "$SHOT $SHOTF"
key "Shift+Print" sh -c "$SHOT -s $SHOTF"
key "Ctrl+Alt+s" sh -c "$SHOT -s $SHOTF"
K
install -d -m 755 -o "$SD_USER" -g "$SD_USER" "$H/Pictures"
chown -R "$SD_USER:$SD_USER" "$H/.xsession" "$H/.icewm" "$H/Pictures"
# Default system-wide session too, so any user logs into IceWM.
update-alternatives --set x-session-manager /usr/bin/icewm-session >/dev/null 2>&1 || true
if [ "${SD_FIREFOX:-0}" = 1 ]; then ff_clear_locks "$SD_USER" "$H"; fi

step "Configuring xrdp (port $SD_PORT)"
adduser xrdp ssl-cert >/dev/null 2>&1 || true
# Only the listen port in [Globals]; the session sections keep port=-1 (a fixed
# port there makes the session connect back to xrdp itself = black screen).
sed -i "0,/^port=/s/^port=.*/port=$SD_PORT/" /etc/xrdp/xrdp.ini
sed -i '/^\[Xorg\]/,$ s/^port=.*/port=-1/' /etc/xrdp/xrdp.ini
grep -q "^port=$SD_PORT" /etc/xrdp/xrdp.ini || die "could not set the RDP port in /etc/xrdp/xrdp.ini"
sed -i 's/^max_bpp=.*/max_bpp=24/' /etc/xrdp/xrdp.ini
# Speed: bigger send buffer (xrdp's own advice for laggy links) + compression on.
sed -i 's/^#\?tcp_send_buffer_bytes=.*/tcp_send_buffer_bytes=4194304/' /etc/xrdp/xrdp.ini
grep -q '^tcp_send_buffer_bytes=' /etc/xrdp/xrdp.ini || sed -i '0,/^\[Globals\]/s//[Globals]\ntcp_send_buffer_bytes=4194304/' /etc/xrdp/xrdp.ini
sed -i 's/^bitmap_compression=.*/bitmap_compression=true/; s/^bulk_compression=.*/bulk_compression=true/' /etc/xrdp/xrdp.ini
echo 'net.core.wmem_max = 8388608' >/etc/sysctl.d/60-server-desktop.conf; sysctl -q -p /etc/sysctl.d/60-server-desktop.conf || true
# Only offer the Xorg session on the login screen (Xvnc/vnc-any/neutrinordp are not installed/used).
awk '/^\[/{n=$0; gsub(/[][]/,"",n); skip=(n=="Xvnc"||n=="vnc-any"||n=="neutrinordp-any"||n=="Xvnc-any")} !skip' /etc/xrdp/xrdp.ini >/etc/xrdp/xrdp.ini.sd && mv /etc/xrdp/xrdp.ini.sd /etc/xrdp/xrdp.ini
# Root login over RDP off; one session per user that reconnects on return.
sed -i 's/^AllowRootLogin=.*/AllowRootLogin=false/' /etc/xrdp/sesman.ini
sed -i 's/^Policy=.*/Policy=Default/' /etc/xrdp/sesman.ini
apply_disc_timeout
# Stop the polkit "authentication required" popups some systems show in RDP.
if [ -d /etc/polkit-1/localauthority/50-local.d ]; then
cat >/etc/polkit-1/localauthority/50-local.d/45-server-desktop.pkla <<'K'
[Allow colord for all users]
Identity=unix-user:*
Action=org.freedesktop.color-manager.create-device;org.freedesktop.color-manager.create-profile;org.freedesktop.color-manager.delete-device;org.freedesktop.color-manager.delete-profile;org.freedesktop.color-manager.modify-device;org.freedesktop.color-manager.modify-profile
ResultAny=no
ResultInactive=no
ResultActive=yes
K
fi
write_helper; needrestart_guard
# shellcheck disable=SC2086
systemctl enable $UNITS >/dev/null 2>&1
xrestart
if ufw_active; then ufw allow "$SD_PORT/tcp" >/dev/null; echo "ufw: $SD_PORT opened"; fi

step "Checking"
sleep 2
status
for u in $UNITS; do systemctl is-active --quiet "$u" || { journalctl -u "$u" -n 15 --no-pager; die "$u is not running"; }; done
ss -Hltn "( sport = :$SD_PORT )" | grep -c . >/dev/null || die "xrdp is not listening on port $SD_PORT"
MYIP=$(curl -4 -fsS --max-time 8 https://api.ipify.org || hostname -I | awk '{print $1}')
echo "Connect with Remote Desktop: ${MYIP:-this server}:$SD_PORT   user: $SD_USER"
