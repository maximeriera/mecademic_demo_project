#!/usr/bin/env bash
# Demo cell setup: Docker, Pi-hole (local DNS for the demo domain), nginx and the
# Mecademic demo app, all started from ONE compose file, then a static IP on the
# first wired interface.
#
# Layout created in the target user's home:
#   ~/demo_ws/
#   ├── docker-compose.yml      <- the only compose file: app + nginx + pihole
#   ├── mecademic_demo_app/     <- git clone (image build context)
#   ├── demo_workspace/         <- the cell's workspace: new (git init) or cloned
#   ├── kiosk/kiosk.sh          <- Firefox fullscreen at login (desktop installs)
#   ├── nginx/default.conf
#   └── pihole/etc-pihole/
#
# Day to day:  cd ~/demo_ws && docker compose up -d   (or: down / logs -f / ps)
#
# Run with: sudo ./setup.bash
# It first asks whether this is a new demo workspace or an existing one on GitHub.
# The static IP is applied LAST. If you are connected over SSH through the wired
# interface, run this inside tmux or screen: the session drops when the IP changes.
set -euo pipefail

# ================= Configuration =================
STATIC_IP_CIDR="192.168.0.50/24"
GATEWAY_IP="192.168.0.1"
UPSTREAM_DNS_1="1.1.1.1"
UPSTREAM_DNS_2="8.8.8.8"

# Local DNS records served by Pi-hole, all pointing at STATIC_IP. The first one is
# the main address of the demo.
CUSTOM_DOMAINS=("mecademo.link" "meca.demo" "mecademo.app")
REPO_URL="https://github.com/maximeriera/mecademic_demo_app"

# The cell's workspace, always in ~/demo_ws/${WORKSPACE_NAME}. Leave WORKSPACE_MODE
# empty to be asked when the script starts, or preset it to run without questions:
#   WORKSPACE_MODE="new"       -> seeded from the app's app_logic/ template,
#                                 then git init (no remote)
#   WORKSPACE_MODE="existing"  -> git clone WORKSPACE_REPO_URL into that folder
# An existing workspace folder is never overwritten.
WORKSPACE_MODE=""
WORKSPACE_NAME="demo_workspace"
WORKSPACE_REPO_URL=""

# Empty = first wired (Ethernet) interface. Set a name to force one, e.g. "enp3s0".
WIRED_IFACE=""

PIHOLE_WEB_PORT="8080"   # Pi-hole admin UI (nginx owns port 80)
APP_PORT="5000"          # demo app, reachable directly and through nginx on port 80
PIHOLE_PASSWORD='Mecademic!'

# Kiosk: on a GNOME desktop install, log the user in automatically (Xorg session)
# and open the workspace's custom view fullscreen in Firefox at every boot. Falls
# back to the main UI when the workspace has no custom view.
KIOSK_ENABLE=true
KIOSK_PATH="/view/"

# Pi-hole DHCP server. Keep STATIC_IP outside this range, and turn the router's DHCP off.
DHCP_START="192.168.0.200"
DHCP_END="192.168.0.254"
# =================================================

if [ "$EUID" -ne 0 ]; then
  echo "Error: This script must be run as root. Run with: sudo $0" >&2
  exit 1
fi

STATIC_IP_RAW="${STATIC_IP_CIDR%/*}"
CUSTOM_DOMAIN="${CUSTOM_DOMAINS[0]}"

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_GROUP=$(id -gn "$TARGET_USER")
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)

WS_DIR="${TARGET_HOME}/demo_ws"
APP_NAME=$(basename "${REPO_URL%.git}")
APP_DIR="${WS_DIR}/${APP_NAME}"
PIHOLE_DIR="${WS_DIR}/pihole"
NGINX_DIR="${WS_DIR}/nginx"
COMPOSE_FILE="${WS_DIR}/docker-compose.yml"

# Ask on the terminal even when stdin is redirected. Fails (and stops the script)
# when there is no terminal: preset WORKSPACE_MODE for unattended runs.
ask() {
  local reply
  if ! read -r -p "$1" reply </dev/tty; then
    echo "Error: no terminal to ask on. Preset WORKSPACE_MODE in the configuration." >&2
    exit 1
  fi
  echo "${reply:-${2:-}}"
}

echo "=== 0. Demo Workspace ==="
if [ -z "$WORKSPACE_MODE" ]; then
  while true; do
    answer=$(ask "Is this a new demo workspace? [Y/n] " "y")
    case "${answer,,}" in
      y|yes) WORKSPACE_MODE="new"; break ;;
      n|no)  WORKSPACE_MODE="existing"; break ;;
      *)     echo "Please answer y or n." ;;
    esac
  done
fi

case "$WORKSPACE_MODE" in
  new) ;;
  existing)
    while [ -z "$WORKSPACE_REPO_URL" ]; do
      WORKSPACE_REPO_URL=$(ask "GitHub URL of the demo workspace: " "")
    done ;;
  *)
    echo "Error: WORKSPACE_MODE must be 'new' or 'existing'." >&2
    exit 1 ;;
esac

if ! [[ "$WORKSPACE_NAME" =~ ^[A-Za-z0-9._-]+$ ]] \
   || [[ "$WORKSPACE_NAME" =~ ^(\.|\.\.|pihole|nginx)$ ]] || [ "$WORKSPACE_NAME" = "$APP_NAME" ]; then
  echo "Error: '${WORKSPACE_NAME}' can't be used as the workspace folder name." >&2
  exit 1
fi
WORKSPACE_DIR="${WS_DIR}/${WORKSPACE_NAME}"
if [ "$WORKSPACE_MODE" = "new" ]; then
  echo "New workspace: ${WORKSPACE_DIR}"
else
  echo "Workspace: ${WORKSPACE_REPO_URL} -> ${WORKSPACE_DIR}"
fi

# First physical, non-wireless Ethernet interface, in name order (eno1, enp3s0, eth0...).
# Skips lo, docker0, br-*, veth*, Wi-Fi and mobile modems.
detect_wired_iface() {
  local dev name
  for dev in /sys/class/net/*; do
    name=$(basename "$dev")
    [ -e "$dev/device" ] || continue                       # physical NICs only
    [ -d "$dev/wireless" ] || [ -e "$dev/phy80211" ] && continue
    [ "$(cat "$dev/type" 2>/dev/null)" = "1" ] || continue # ARPHRD_ETHER
    case "$name" in ww*) continue ;; esac
    echo "$name"
    return 0
  done
  return 1
}

echo "=== 1. Detecting the wired network interface ==="
if [ -n "$WIRED_IFACE" ]; then
  [ -e "/sys/class/net/${WIRED_IFACE}" ] || { echo "Error: interface ${WIRED_IFACE} not found." >&2; exit 1; }
  PRIMARY_IFACE="$WIRED_IFACE"
else
  PRIMARY_IFACE=$(detect_wired_iface) || { echo "Error: no wired Ethernet interface found. Set WIRED_IFACE." >&2; exit 1; }
fi
echo "Using wired interface: ${PRIMARY_IFACE}"

HAS_RESOLVED=false
systemctl cat systemd-resolved.service &>/dev/null && HAS_RESOLVED=true

echo "=== 2. Updating System & Installing Prerequisites ==="
# Replace the resolv.conf symlink with a plain file during bootstrap so apt/curl/docker
# builds never depend on the stub resolver we are about to turn off.
rm -f /etc/resolv.conf
printf 'nameserver %s\nnameserver %s\n' "$UPSTREAM_DNS_1" "$UPSTREAM_DNS_2" > /etc/resolv.conf

apt-get update
apt-get install -y ca-certificates curl gnupg lsb-release git dnsutils

echo "=== 3. Installing Official Docker & Compose Plugin ==="
# shellcheck disable=SC1091
. /etc/os-release
case "$ID" in
  ubuntu|debian|raspbian)
    DOCKER_DISTRO="$ID"
    DOCKER_CODENAME="${VERSION_CODENAME:-$(lsb_release -cs)}" ;;
  *)
    if [[ " ${ID_LIKE:-} " == *" ubuntu "* ]]; then
      DOCKER_DISTRO="ubuntu"
      DOCKER_CODENAME="${UBUNTU_CODENAME:-$(lsb_release -cs)}"
    else
      echo "Error: unsupported distribution '${ID}'." >&2
      exit 1
    fi ;;
esac

install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${DOCKER_DISTRO}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${DOCKER_DISTRO} ${DOCKER_CODENAME} stable" \
  > /etc/apt/sources.list.d/docker.list

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# Containers use public DNS directly instead of inheriting the host's 127.0.0.1
mkdir -p /etc/docker
cat <<EOF > /etc/docker/daemon.json
{
  "dns": ["${UPSTREAM_DNS_1}", "${UPSTREAM_DNS_2}"]
}
EOF

systemctl enable --now docker
systemctl restart docker
usermod -aG docker "$TARGET_USER"

echo "=== 4. Freeing Port 53 (systemd-resolved) ==="
if $HAS_RESOLVED; then
  mkdir -p /etc/systemd/resolved.conf.d/
  cat <<EOF > /etc/systemd/resolved.conf.d/pihole-port53.conf
[Resolve]
DNSStubListener=no
EOF
  systemctl restart systemd-resolved
else
  echo "systemd-resolved not installed, nothing to free."
fi

echo "=== 5. Cloning Demo Repository ==="
# demo_ws must belong to the user, otherwise the clone below (run as that user) fails
install -d -o "$TARGET_USER" -g "$TARGET_GROUP" "$WS_DIR"
chown "${TARGET_USER}:${TARGET_GROUP}" "$WS_DIR"

if [ -d "${APP_DIR}/.git" ]; then
  echo "Repository already present in ${APP_DIR}. Skipping git clone."
elif [ -e "$APP_DIR" ]; then
  echo "Error: ${APP_DIR} exists but is not a git repository." >&2
  exit 1
else
  sudo -u "$TARGET_USER" git clone "$REPO_URL" "$APP_DIR"
fi
# Mounted into the app container: create it as the user, not as root by Docker
sudo -u "$TARGET_USER" mkdir -p "${APP_DIR}/logs"

echo "=== 6. Setting up the Workspace (${WORKSPACE_NAME}) ==="
has_config() { [ -e "$1/config.yaml" ] || [ -e "$1/app_logic/config.yaml" ]; }
WORKSPACE_NEEDS_REMOTE=false

if [ "$WORKSPACE_MODE" = "existing" ]; then
  if [ -d "${WORKSPACE_DIR}/.git" ]; then
    echo "${WORKSPACE_DIR} is already a git repository. Skipping git clone."
    CURRENT_ORIGIN=$(sudo -u "$TARGET_USER" git -C "$WORKSPACE_DIR" remote get-url origin 2>/dev/null || true)
    if [ "${CURRENT_ORIGIN%.git}" != "${WORKSPACE_REPO_URL%.git}" ]; then
      echo "Warning: its origin is '${CURRENT_ORIGIN:-none}', not ${WORKSPACE_REPO_URL}." >&2
      echo "         Move or rename ${WORKSPACE_DIR} and rerun to clone the requested repo." >&2
    fi
  elif [ -e "$WORKSPACE_DIR" ]; then
    echo "Error: ${WORKSPACE_DIR} exists but is not a git repository." >&2
    exit 1
  else
    # Runs as the user, so their SSH keys / GitHub credentials are used
    # (a private HTTPS repo asks for the username and a personal access token)
    sudo -u "$TARGET_USER" git clone "$WORKSPACE_REPO_URL" "$WORKSPACE_DIR"
  fi
  if ! has_config "$WORKSPACE_DIR"; then
    echo "Warning: no config.yaml (or app_logic/config.yaml) in ${WORKSPACE_DIR}." >&2
    echo "         The app will start, but without a cell configuration." >&2
  fi
else
  if has_config "$WORKSPACE_DIR"; then
    echo "Workspace ${WORKSPACE_DIR} already exists. Leaving its files untouched."
  elif [ -e "$WORKSPACE_DIR" ] && [ -n "$(ls -A "$WORKSPACE_DIR")" ]; then
    echo "Error: ${WORKSPACE_DIR} exists, is not empty and holds no config.yaml." >&2
    exit 1
  else
    # Flat layout (config.yaml at the top, like the superproject's create_project.bat
    # and the repo's examples/): copy the template, minus the package glue and the
    # machine-written state of the repo copy.
    sudo -u "$TARGET_USER" mkdir -p "$WORKSPACE_DIR"
    sudo -u "$TARGET_USER" cp -a "${APP_DIR}/app_logic/." "$WORKSPACE_DIR/"
    rm -rf "${WORKSPACE_DIR}/__init__.py" "${WORKSPACE_DIR}"/*.state.json
    find "$WORKSPACE_DIR" -name __pycache__ -type d -prune -exec rm -rf {} +
    echo "Workspace created from ${APP_NAME}/app_logic."
  fi

  if [ ! -d "${WORKSPACE_DIR}/.git" ]; then
    sudo -u "$TARGET_USER" git -C "$WORKSPACE_DIR" init -q
    sudo -u "$TARGET_USER" git -C "$WORKSPACE_DIR" symbolic-ref HEAD refs/heads/main
    echo "Initialised an empty git repository (branch main)."
  fi
  if [ ! -e "${WORKSPACE_DIR}/.gitignore" ]; then
    # What the app writes at runtime stays out of git
    sudo -u "$TARGET_USER" tee "${WORKSPACE_DIR}/.gitignore" >/dev/null <<'EOF'
backups/
logs/
*.state.json
__pycache__/
EOF
  fi
  if [ -z "$(sudo -u "$TARGET_USER" git -C "$WORKSPACE_DIR" remote)" ]; then
    WORKSPACE_NEEDS_REMOTE=true
    echo "NOTE: the workspace has no git remote. Add it manually (see the end of the setup)."
  fi
fi
# The app writes robot backups into the active workspace
sudo -u "$TARGET_USER" mkdir -p "${WORKSPACE_DIR}/backups"

echo "=== 7. Writing nginx, Pi-hole and the single docker-compose.yml ==="
mkdir -p "${PIHOLE_DIR}/etc-pihole" "$NGINX_DIR"

# Earlier versions of this script started Pi-hole from its own compose file.
OLD_COMPOSE="${PIHOLE_DIR}/docker-compose.yml"
if [ -f "$OLD_COMPOSE" ]; then
  echo "Stopping the old standalone Pi-hole stack..."
  docker compose -f "$OLD_COMPOSE" down || true
  mv "$OLD_COMPOSE" "${OLD_COMPOSE}.old"
fi

# nginx: reverse proxy to the app. /api/events is a Server-Sent Events stream,
# so it must not be buffered and must stay open.
cat <<'EOF' > "${NGINX_DIR}/default.conf"
server {
    listen 80 default_server;
    server_name _;

    # Backup/Restore tab uploads robot archives
    client_max_body_size 512m;

    proxy_http_version 1.1;
    proxy_set_header Host              $host;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;

    location /api/events {
        proxy_pass http://127.0.0.1:__APP_PORT__;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 1h;
    }

    location / {
        proxy_pass http://127.0.0.1:__APP_PORT__;
        proxy_read_timeout 300s;
    }
}
EOF
sed -i "s/__APP_PORT__/${APP_PORT}/g" "${NGINX_DIR}/default.conf"

TZ_NAME=$(timedatectl show -p Timezone --value 2>/dev/null || true)
[ -n "$TZ_NAME" ] || TZ_NAME=$(cat /etc/timezone 2>/dev/null || echo "UTC")

# pihole/pihole:latest is Pi-hole v6: v5 variables (PIHOLE_DNS_, DNSMASQ_LISTENING,
# pihole-FTL.conf, custom.list) are ignored there, so everything goes through FTLCONF_*.
cat <<EOF > "$COMPOSE_FILE"
# Demo cell: app + nginx + Pi-hole. Start with:  docker compose up -d --build
name: mecademo

services:
  mecademic-demo:
    build: ./${APP_NAME}
    image: mecademic-demo:latest
    container_name: mecademic-demo
    restart: unless-stopped
    init: true
    stop_grace_period: 30s
    # Host networking: the app reaches the cell's devices directly, including the
    # UDP broadcasts used by GigE Vision discovery. It listens on port ${APP_PORT}.
    network_mode: host
    # Start on the cell's workspace instead of the app_logic/ baked into the image
    command: ["python", "app.py", "--workspace", "/workspaces/${WORKSPACE_NAME}", "--host", "0.0.0.0", "--port", "${APP_PORT}"]
    environment:
      MECADEMIC_LOG_LEVEL: "\${MECADEMIC_LOG_LEVEL:-DEBUG}"
      MECADEMIC_CONSOLE_LOG_LEVEL: "\${MECADEMIC_CONSOLE_LOG_LEVEL:-INFO}"
      # Workspace picker lists the folders of ~/demo_ws that hold a config.yaml
      MECADEMIC_WORKSPACES_ROOT: /workspaces
    volumes:
      # ~/demo_ws holds the workspaces. Writable: the app saves context.state.json
      # and robot backups (<workspace>/backups) inside the active workspace.
      - ./:/workspaces
      - ./${APP_NAME}/logs:/webapp/logs
    healthcheck:
      test: ["CMD", "python", "-c", "import sys, urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:${APP_PORT}/api/status', timeout=3).status == 200 else 1)"]
      interval: 30s
      timeout: 5s
      start_period: 15s
      retries: 3
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

  nginx:
    image: nginx:1.28-alpine
    container_name: nginx
    # Host networking too, so it can proxy to the app on 127.0.0.1:${APP_PORT}
    network_mode: host
    restart: unless-stopped
    depends_on:
      - mecademic-demo
    volumes:
      - ./nginx/default.conf:/etc/nginx/conf.d/default.conf:ro

  pihole:
    image: pihole/pihole:latest
    container_name: pihole
    network_mode: host
    cap_add:
      - NET_ADMIN   # needed by the DHCP server
    restart: unless-stopped
    environment:
      TZ: '${TZ_NAME}'
      FTLCONF_webserver_api_password: '${PIHOLE_PASSWORD}'
      # Admin UI port (port 80 belongs to nginx)
      FTLCONF_webserver_port: '${PIHOLE_WEB_PORT}o,[::]:${PIHOLE_WEB_PORT}o'
      FTLCONF_dns_listeningMode: 'all'
      FTLCONF_dns_upstreams: '${UPSTREAM_DNS_1};${UPSTREAM_DNS_2}'
      FTLCONF_dns_rateLimit_count: '0'
      # Local DNS records (shown under Settings > Local DNS Records)
      FTLCONF_dns_hosts: '${STATIC_IP_RAW} ${CUSTOM_DOMAINS[*]}'
      # If the packet-size timeouts come back, add:
      #   FTLCONF_misc_dnsmasq_lines: 'edns-packet-max=1232'
      # DHCP server: leases ${DHCP_START}-${DHCP_END}, gateway ${GATEWAY_IP},
      # and Pi-hole itself as the DNS server
      FTLCONF_dhcp_active: 'true'
      FTLCONF_dhcp_start: '${DHCP_START}'
      FTLCONF_dhcp_end: '${DHCP_END}'
      FTLCONF_dhcp_router: '${GATEWAY_IP}'
      # Don't run an NTP server on the demo box
      FTLCONF_ntp_ipv4_active: 'false'
      FTLCONF_ntp_ipv6_active: 'false'
      FTLCONF_ntp_sync_active: 'false'
    volumes:
      - ./pihole/etc-pihole:/etc/pihole
EOF

chown "${TARGET_USER}:${TARGET_GROUP}" "$COMPOSE_FILE" "$PIHOLE_DIR"
chown -R "${TARGET_USER}:${TARGET_GROUP}" "$NGINX_DIR"

echo "=== 8. Building & Starting the Stack ==="
# Done before the IP change, while the current network still reaches the internet
docker compose -f "$COMPOSE_FILE" up -d --build

wait_for_pihole() {
  echo "Waiting for Pi-hole to answer DNS..."
  for _ in $(seq 1 60); do
    if dig +short +time=2 +tries=1 @127.0.0.1 "$CUSTOM_DOMAIN" 2>/dev/null | grep -qx "$STATIC_IP_RAW"; then
      echo "Pi-hole is up."
      return 0
    fi
    sleep 2
  done
  echo "Error: Pi-hole did not answer within 2 minutes. Check: docker logs pihole" >&2
  exit 1
}
wait_for_pihole

echo "=== 9. Configuring the Firefox Kiosk ==="
KIOSK_STATUS="disabled (KIOSK_ENABLE=false)"
if ! $KIOSK_ENABLE; then
  echo "Kiosk disabled in the configuration. Skipping."
elif [ ! -d /etc/gdm3 ]; then
  KIOSK_STATUS="skipped (no GNOME desktop / GDM on this machine)"
  echo "No GDM desktop found. Skipping the kiosk."
else
  KIOSK_URL="http://localhost${KIOSK_PATH}"
  KIOSK_FALLBACK_URL="http://localhost/"
  KIOSK_DIR="${WS_DIR}/kiosk"

  # The Xorg session is required: under Wayland, Firefox in kiosk/fullscreen shows a
  # black screen and xdotool can't press F11. Ubuntu 25.10+ is phasing Xorg out.
  if [ "$ID" = "ubuntu" ] && dpkg --compare-versions "${VERSION_ID:-0}" ge 25.10; then
    echo "Warning: Ubuntu ${VERSION_ID} is phasing out the Xorg session. Use 24.04 LTS for the kiosk." >&2
  fi
  if ! ls /usr/share/xsessions/*.desktop &>/dev/null; then
    echo "Warning: no Xorg session is installed. The kiosk needs 'Ubuntu on Xorg'." >&2
  fi

  apt-get install -y xdotool curl

  FIREFOX_SNAP=false
  if command -v snap &>/dev/null && snap list firefox &>/dev/null; then
    FIREFOX_SNAP=true
  elif ! command -v firefox &>/dev/null; then
    if command -v snap &>/dev/null; then
      snap install firefox
      FIREFOX_SNAP=true
    else
      apt-get install -y firefox
    fi
  fi

  if $FIREFOX_SNAP; then
    # Snap confinement: the profile must live in ~/snap/firefox/common
    KIOSK_PROFILE="${TARGET_HOME}/snap/firefox/common/kiosk-profile"
    # No surprise Firefox updates during a demo (update by hand: sudo snap refresh firefox)
    snap refresh --hold firefox || echo "Warning: could not hold Firefox snap updates." >&2
  else
    KIOSK_PROFILE="${TARGET_HOME}/.kiosk-firefox-profile"
  fi

  # 1. GDM: force Xorg and log the user in automatically
  GDM_CONF=/etc/gdm3/custom.conf
  [ -f "$GDM_CONF" ] || printf '[daemon]\n' > "$GDM_CONF"
  cp -n "$GDM_CONF" "${GDM_CONF}.before-demo-setup"
  sed -i -E '/^[[:space:]]*#?[[:space:]]*(WaylandEnable|AutomaticLoginEnable|AutomaticLogin)[[:space:]]*=/d' "$GDM_CONF"
  if grep -q '^\[daemon\]' "$GDM_CONF"; then
    sed -i "/^\[daemon\]/a WaylandEnable=false\nAutomaticLoginEnable=true\nAutomaticLogin=${TARGET_USER}" "$GDM_CONF"
  else
    printf '\n[daemon]\nWaylandEnable=false\nAutomaticLoginEnable=true\nAutomaticLogin=%s\n' "$TARGET_USER" >> "$GDM_CONF"
  fi
  echo "GDM: Xorg session and automatic login for ${TARGET_USER} (original kept in ${GDM_CONF}.before-demo-setup)"

  # 2. Firefox profile: start page and no popups, banners or permission prompts
  sudo -u "$TARGET_USER" mkdir -p "$KIOSK_PROFILE"
  sudo -u "$TARGET_USER" tee "${KIOSK_PROFILE}/user.js" >/dev/null <<EOF
// Managed by setup.bash: rerunning the setup rewrites this file.

// Start page
user_pref("browser.startup.homepage", "${KIOSK_URL}");
user_pref("browser.startup.page", 1);

// Fullscreen: no "Press Esc" message, no animation
user_pref("full-screen-api.warning.timeout", 0);
user_pref("full-screen-api.warning.delay", -1);
user_pref("full-screen-api.transition-duration.enter", "0 0");
user_pref("full-screen-api.transition-duration.leave", "0 0");

// Block site permission requests
user_pref("permissions.default.desktop-notification", 2);
user_pref("permissions.default.geo", 2);
user_pref("permissions.default.camera", 2);
user_pref("permissions.default.microphone", 2);
user_pref("permissions.default.xr", 2);
user_pref("dom.webnotifications.enabled", false);
user_pref("dom.push.enabled", false);

// No Firefox popups or banners
user_pref("browser.aboutwelcome.enabled", false);
user_pref("browser.startup.homepage_override.mstone", "ignore");
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.sessionstore.resume_from_crash", false);
user_pref("browser.tabs.warnOnClose", false);
user_pref("browser.tabs.warnOnCloseOtherTabs", false);
user_pref("browser.warnOnQuit", false);
user_pref("datareporting.policy.dataSubmissionPolicyBypassNotification", true);
user_pref("datareporting.healthreport.uploadEnabled", false);
user_pref("toolkit.telemetry.enabled", false);
user_pref("browser.crashReports.unsubmittedCheck.autoSubmit2", false);
user_pref("browser.newtabpage.activity-stream.asrouter.userprefs.cfr.addons", false);
user_pref("browser.newtabpage.activity-stream.asrouter.userprefs.cfr.features", false);
user_pref("messaging-system.rsexperimentloader.enabled", false);
user_pref("app.shield.optoutstudies.enabled", false);
user_pref("browser.translations.automaticallyPopup", false);
user_pref("browser.translations.enable", false);

// Passwords, forms, downloads
user_pref("signon.rememberSignons", false);
user_pref("extensions.formautofill.addresses.enabled", false);
user_pref("extensions.formautofill.creditCards.enabled", false);
user_pref("browser.download.alwaysOpenPanel", false);

// Media (autoplay allowed: 0; use 5 to block)
user_pref("media.eme.enabled", false);
user_pref("media.autoplay.default", 0);
EOF

  # 3. Launch script, run at every login inside the graphical session
  sudo -u "$TARGET_USER" mkdir -p "$KIOSK_DIR"
  {
    echo '#!/bin/bash'
    echo '# Managed by setup.bash: opens the demo fullscreen in Firefox at login.'
    printf 'KIOSK_URL=%q\nFALLBACK_URL=%q\nPROFILE_DIR=%q\n' "$KIOSK_URL" "$KIOSK_FALLBACK_URL" "$KIOSK_PROFILE"
    cat <<'EOF'
F11_DELAY=3   # seconds between the window appearing and F11; raise it if the page loads slowly

LOG="$HOME/.cache/demo-kiosk.log"
mkdir -p "$(dirname "$LOG")"
exec >>"$LOG" 2>&1
echo "=== $(date '+%F %T') kiosk start (session: ${XDG_SESSION_TYPE:-unknown}) ==="
[ "${XDG_SESSION_TYPE:-}" = "x11" ] || echo "Warning: not an Xorg session. Expect a black screen and no F11."

# Session settings: no notification banners, no screen blanking, lock or sleep
gsettings set org.gnome.desktop.notifications show-banners false || true
gsettings set org.gnome.desktop.session idle-delay 0 || true
gsettings set org.gnome.desktop.screensaver lock-enabled false || true
gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' || true
gsettings set com.ubuntu.update-notifier no-show-notifications true 2>/dev/null || true

# Wait for the app (up to 3 minutes after boot). 200 = custom view ready.
# 404 = the app is up but the workspace has no custom view: show the main UI.
URL="$FALLBACK_URL"
for _ in $(seq 1 90); do
  code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "$KIOSK_URL")
  if [ "$code" = "200" ]; then URL="$KIOSK_URL"; break; fi
  if [ "$code" = "404" ]; then echo "No custom view in the workspace, opening the main UI."; break; fi
  sleep 2
done
echo "Opening ${URL}"

firefox --new-instance --profile "$PROFILE_DIR" "$URL" &
FF_PID=$!

WID=$(timeout 60 xdotool search --sync --onlyvisible --class firefox | head -n 1)
if [ -n "$WID" ]; then
  sleep "$F11_DELAY"
  xdotool windowactivate --sync "$WID" key F11
else
  echo "Firefox window not found, fullscreen not applied."
fi

wait "$FF_PID"
EOF
  } | sudo -u "$TARGET_USER" tee "${KIOSK_DIR}/kiosk.sh" >/dev/null
  chmod +x "${KIOSK_DIR}/kiosk.sh"

  # GNOME autostart (systemd, cron or SSH have no access to the display)
  sudo -u "$TARGET_USER" mkdir -p "${TARGET_HOME}/.config/autostart"
  sudo -u "$TARGET_USER" tee "${TARGET_HOME}/.config/autostart/demo-kiosk.desktop" >/dev/null <<EOF
[Desktop Entry]
Type=Application
Name=Demo kiosk
Exec=${KIOSK_DIR}/kiosk.sh
X-GNOME-Autostart-enabled=true
EOF

  KIOSK_STATUS="Firefox opens ${KIOSK_URL} fullscreen at login. REBOOT to start it."
  echo "Kiosk ready: ${KIOSK_URL} (main UI if the workspace has no custom view)."
fi

echo "=== 10. Configuring Static IP on ${PRIMARY_IFACE} ==="
NM_MANAGED=false
if systemctl is-active --quiet NetworkManager 2>/dev/null \
   && nmcli -t -f DEVICE,STATE device 2>/dev/null | grep -q "^${PRIMARY_IFACE}:" \
   && ! nmcli -t -f DEVICE,STATE device | grep -q "^${PRIMARY_IFACE}:unmanaged"; then
  NM_MANAGED=true
fi

if $NM_MANAGED; then
  # Desktop-style install: a dedicated wired profile that wins over "Wired connection 1"
  CON_NAME="demo-static-${PRIMARY_IFACE}"
  echo "NetworkManager manages ${PRIMARY_IFACE}: writing profile '${CON_NAME}'"
  nmcli connection delete "$CON_NAME" &>/dev/null || true
  nmcli connection add type ethernet ifname "$PRIMARY_IFACE" con-name "$CON_NAME" \
    connection.autoconnect yes connection.autoconnect-priority 100 \
    ipv4.method manual \
    ipv4.addresses "$STATIC_IP_CIDR" \
    ipv4.gateway "$GATEWAY_IP" \
    ipv4.dns "127.0.0.1,${UPSTREAM_DNS_1}" \
    ipv4.ignore-auto-dns yes \
    ipv6.ignore-auto-dns yes
  nmcli connection up "$CON_NAME" \
    || echo "Warning: profile not activated now (cable unplugged?). It will come up with the link."
else
  echo "Using netplan (systemd-networkd) for ${PRIMARY_IFACE}"
  NETPLAN_BACKUP="/root/netplan-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$NETPLAN_BACKUP"
  cp -a /etc/netplan/*.yaml "$NETPLAN_BACKUP"/ 2>/dev/null || true
  echo "Old netplan files backed up to ${NETPLAN_BACKUP}"
  rm -f /etc/netplan/01-static-pihole.yaml   # written by the previous version of this script

  # Stop cloud-init from rewriting the network config on reboot
  if [ -d /etc/cloud/cloud.cfg.d ]; then
    echo 'network: {config: disabled}' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  fi

  # "99-" so it is read last and overrides dhcp4 from 50-cloud-init.yaml & co.
  cat <<EOF > /etc/netplan/99-demo-static.yaml
network:
  version: 2
  ethernets:
    ${PRIMARY_IFACE}:
      renderer: networkd
      dhcp4: false
      dhcp6: false
      addresses:
        - ${STATIC_IP_CIDR}
      routes:
        - to: default
          via: ${GATEWAY_IP}
      nameservers:
        addresses: [127.0.0.1, ${UPSTREAM_DNS_1}]
EOF
  chmod 600 /etc/netplan/99-demo-static.yaml
  netplan generate
  netplan apply
fi

# Host DNS: back to the resolver-managed file (now pointing at Pi-hole first)
if $HAS_RESOLVED; then
  ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
elif ! $NM_MANAGED; then
  printf 'nameserver 127.0.0.1\nnameserver %s\n' "$UPSTREAM_DNS_1" > /etc/resolv.conf
fi

# The DHCP server must start on the new 192.168.0.x address
echo "Restarting Pi-hole on the new address..."
docker restart pihole >/dev/null
wait_for_pihole

echo "=== 11. Verifying ==="
for d in "${CUSTOM_DOMAINS[@]}"; do
  echo "Local record ${d}: $(dig +short @127.0.0.1 "$d" || true)"
done
echo "Internet (google.com):  $(dig +short @127.0.0.1 google.com | head -n1 || true)"
echo "App direct (HTTP code): $(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/" || true)"
echo "App via nginx (HTTP):   $(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "http://127.0.0.1/" || true)"

echo "=========================================================="
echo " Setup Finished!"
echo "- Demo app:       http://${CUSTOM_DOMAIN}   (direct: http://${STATIC_IP_RAW}:${APP_PORT})"
echo "- Local DNS:      ${CUSTOM_DOMAINS[*]} -> ${STATIC_IP_RAW}"
echo "- Pi-hole admin:  http://${STATIC_IP_RAW}:${PIHOLE_WEB_PORT}/admin  (password in docker-compose.yml)"
echo "- DHCP:           ${DHCP_START} - ${DHCP_END}, gateway ${GATEWAY_IP}. Turn the router's DHCP OFF."
echo "- Workspace:      ${WORKSPACE_DIR}  (edit, then RELOAD CODE in Settings > Workspace)"
if $WORKSPACE_NEEDS_REMOTE; then
  echo "- Workspace git:  no remote yet. Create an empty GitHub repo, then add it MANUALLY:"
  echo "      cd ${WORKSPACE_DIR}"
  echo "      git remote add origin <URL of your GitHub repo>"
  echo "      git add -A && git commit -m \"Initial demo workspace\""
  echo "      git push -u origin main"
fi
echo "- Kiosk:          ${KIOSK_STATUS}"
echo "- Compose file:   ${COMPOSE_FILE}"
echo "- Log out and back in for ${TARGET_USER} to use docker without sudo."
echo "=========================================================="