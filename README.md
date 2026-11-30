# Mecademic demo cell setup

`setup.bash` turns a fresh Ubuntu or Debian machine into a self-contained demo cell. It installs Docker and starts three containers from a single compose file: the [Mecademic demo app](https://github.com/maximeriera/mecademic_demo_app), an nginx reverse proxy in front of it, and Pi-hole. Pi-hole is the network's DNS and DHCP server, so any laptop or tablet plugged into the demo network can open the app at `http://mecademo.link`. On a desktop install, the machine also boots straight into a fullscreen Firefox showing the workspace's custom view. The script then gives the machine a static IP on its first wired interface.

## Before you start

| Requirement | Why |
|---|---|
| Ubuntu or Debian (or a derivative such as Pop!_OS), **x86-64** | The app's Docker image installs an amd64-only camera package, so the build fails on a Raspberry Pi or other ARM board. |
| A wired Ethernet port on the `192.168.0.x` demo network, with the router at `192.168.0.1` | The script configures the first wired interface. Wi-Fi is never touched. |
| Internet access during setup | It downloads Docker, the app, the container images and, if you choose so, your workspace repository. |
| A user account with `sudo` | Everything is installed for the user who runs `sudo`. |
| For the kiosk screen: Ubuntu **24.04 LTS desktop** (GNOME) | The kiosk needs the "Ubuntu on Xorg" session, which Ubuntu 25.10 and later are phasing out. On a server install without a desktop, the kiosk step is skipped. |
| The router's **DHCP server turned off** | Pi-hole becomes the DHCP server. Two DHCP servers on one network hand out conflicting leases. |
| GitHub access, for an existing workspace | Your SSH key, or a personal access token for a private HTTPS repository. |

If you are connected over SSH through the wired interface, run the script inside `tmux` or `screen`. The connection drops when the static IP is applied at the end.

## Quick start

```bash
chmod +x setup.bash
sudo ./setup.bash
```

The script asks one question as soon as it starts, then runs unattended:

```
=== 0. Demo Workspace ===
Is this a new demo workspace? [Y/n]
```

Answer **y** to start a new workspace from the app's template, or **n** to clone an existing one. In that case it asks for the workspace's GitHub URL. See [The demo workspace](#the-demo-workspace) for details.

When it finishes, it prints a summary and checks that DNS and the app answer. **Reboot** to start the kiosk screen; this also lets your user run `docker` without `sudo`.

## What you get

| Service | Address | Notes |
|---|---|---|
| Demo app | `http://mecademo.link` or `http://meca.demo` | Through nginx on port 80 |
| Demo app, direct | `http://192.168.0.50:5000` | Bypasses nginx, useful when DNS is not set up on a client |
| Pi-hole admin | `http://192.168.0.50:8080/admin` | Password: `Mecademic!` |
| DNS | `192.168.0.50` | `mecademo.link`, `meca.demo` and `mecademo.app` resolve to `192.168.0.50` |
| DHCP | leases `192.168.0.200` to `192.168.0.254` | Gateway `192.168.0.1`, DNS `192.168.0.50` |
| Kiosk screen | Firefox fullscreen on `http://localhost/view/` | Starts at every boot on the demo machine's own screen |

`mecademo.app` resolves correctly but **does not open in a browser over plain HTTP**. `.app` is a real top-level domain, and Chrome, Firefox and Safari force HTTPS on every `.app` address. Use `mecademo.link` or `meca.demo` for the demo.

## Folder layout

Everything lives in the home folder of the user who ran `sudo`:

```
~/demo_ws/
├── docker-compose.yml       the only compose file: app + nginx + Pi-hole
├── mecademic_demo_app/      the app's source, cloned from GitHub (Docker build context)
│   └── logs/                app and device logs
├── demo_workspace/          the cell's workspace: config.yaml and task modules
│   └── backups/             robot backups made from the app (not committed to git)
├── kiosk/kiosk.sh           opens Firefox fullscreen at login (desktop installs)
├── nginx/default.conf       reverse proxy to the app
└── pihole/etc-pihole/       Pi-hole data
```

All three containers use host networking. The app reaches robots and cameras on the cell network directly, including the UDP broadcasts used by GigE Vision camera discovery.

## The demo workspace

The workspace holds the cell's `config.yaml`, its task modules (`prod.py`, `home.py`, …) and its optional custom view. The app always starts on `~/demo_ws/demo_workspace`.

**New workspace.** The script copies the app's `app_logic/` template into `demo_workspace`, runs `git init` on branch `main` and adds a `.gitignore` for the files the app writes at runtime. It does **not** add a remote. Create an empty repository on GitHub, then connect it yourself:

```bash
cd ~/demo_ws/demo_workspace
git remote add origin <URL of your GitHub repo>
git add -A && git commit -m "Initial demo workspace"
git push -u origin main
```

**Existing workspace.** The script clones the GitHub URL you give into `demo_workspace`, whatever the repository is called. It warns you if the repository has no `config.yaml` (or `app_logic/config.yaml`).

**Editing.** Change `config.yaml` or the task modules in `~/demo_ws/demo_workspace`, then press **RELOAD CODE** under Settings > Workspace in the app. No rebuild or restart is needed. Any other folder in `~/demo_ws` that holds a `config.yaml` also appears in the app's workspace picker.

## Configuration

The settings sit at the top of `setup.bash`. Edit them before running it.

| Variable | Default | Meaning |
|---|---|---|
| `STATIC_IP_CIDR` | `192.168.0.50/24` | Static address of the demo machine |
| `GATEWAY_IP` | `192.168.0.1` | Router; also handed out by DHCP as the gateway |
| `UPSTREAM_DNS_1`, `UPSTREAM_DNS_2` | `1.1.1.1`, `8.8.8.8` | Where Pi-hole forwards internet lookups |
| `CUSTOM_DOMAINS` | `mecademo.link meca.demo mecademo.app` | Local names pointing at the demo machine; the first is the main address |
| `REPO_URL` | the demo app on GitHub | Source of the app |
| `WORKSPACE_MODE` | empty (ask) | `new` or `existing`, to run without the question |
| `WORKSPACE_NAME` | `demo_workspace` | Workspace folder name |
| `WORKSPACE_REPO_URL` | empty (ask) | Workspace repository, when `WORKSPACE_MODE="existing"` |
| `WIRED_IFACE` | empty (auto) | Force an interface, e.g. `enp3s0`, instead of the first wired one |
| `PIHOLE_WEB_PORT` | `8080` | Pi-hole admin UI port |
| `APP_PORT` | `5000` | App port |
| `PIHOLE_PASSWORD` | `Mecademic!` | Pi-hole admin password |
| `DHCP_START`, `DHCP_END` | `192.168.0.200`, `192.168.0.254` | DHCP lease range; keep the static IP outside it |
| `KIOSK_ENABLE` | `true` | Set up the fullscreen Firefox at boot; `false` to skip it |
| `KIOSK_PATH` | `/view/` | Page the kiosk opens; `/` for the app's main UI |

For an unattended install, preset `WORKSPACE_MODE` (and `WORKSPACE_REPO_URL` for `existing`). Otherwise the script stops when it has no terminal to ask on.

Pi-hole's password, local DNS records, upstream DNS and DHCP settings come from `docker-compose.yml`. Changes made to them in the Pi-hole web UI are reset when the container restarts. To change them for good, edit `docker-compose.yml` and run `docker compose up -d pihole`.

## What the script does

1. Asks about the demo workspace.
2. Finds the first wired Ethernet interface (physical, not Wi-Fi), in name order.
3. Installs the prerequisites and Docker from Docker's official repository.
4. Stops `systemd-resolved` from listening on port 53, so Pi-hole can.
5. Clones the app into `~/demo_ws/mecademic_demo_app`.
6. Creates or clones `~/demo_ws/demo_workspace`.
7. Writes the nginx configuration and `docker-compose.yml`.
8. Builds the app image and starts the three containers, then waits for Pi-hole to answer.
9. Sets up the kiosk screen, if the machine has a GNOME desktop (see [The kiosk screen](#the-kiosk-screen)).
10. Applies the static IP and restarts Pi-hole so its DHCP server starts on the new address:
   - With NetworkManager (desktop installs), it adds a high-priority connection profile `demo-static-<interface>`.
   - Otherwise, it writes `/etc/netplan/99-demo-static.yaml`, backs up the previous netplan files to `/root/netplan-backup-<date>/` and stops cloud-init from rewriting the network configuration.
11. Checks the local DNS records, internet resolution and the app.

The script can be run again safely. It never overwrites an existing app clone, workspace or Pi-hole data, and it replaces its own network configuration rather than adding a second one.

## The kiosk screen

On a GNOME desktop, the demo machine boots straight into Firefox, fullscreen, on the workspace's custom view at `http://localhost/view/`. If the workspace has no custom view, it opens the app's main UI instead. To set it up, the script:

- Switches GDM to the Xorg session and logs the user in automatically, in `/etc/gdm3/custom.conf`. The original file is kept as `custom.conf.before-demo-setup`. Under Wayland, Firefox in fullscreen kiosk mode shows a black screen.
- Creates a dedicated Firefox profile with no popups, banners, permission prompts or "Press Esc" message. With the Firefox snap, it lives in `~/snap/firefox/common/kiosk-profile`, because of snap confinement. The script also holds Firefox snap updates, so Firefox doesn't change during a demo. Update it by hand with `sudo snap refresh firefox`.
- Adds `~/demo_ws/kiosk/kiosk.sh` to the GNOME autostart (`~/.config/autostart/demo-kiosk.desktop`).

At each login, `kiosk.sh` turns off notification banners, screen blanking, screen lock and sleep, and waits up to three minutes for the app to answer. It then opens Firefox and presses F11 with `xdotool`. Its log is `~/.cache/demo-kiosk.log`.

The fullscreen is not locked: F11 leaves it, Ctrl+L and Ctrl+T still open the address bar and new tabs, and Alt+F4 closes Firefox. To bring the kiosk back, run `~/demo_ws/kiosk/kiosk.sh` from a terminal on the machine, or log out and back in. It can't be started over SSH, which has no access to the screen.

To turn the kiosk off, delete `~/.config/autostart/demo-kiosk.desktop`. To also bring back the login screen and Wayland, restore the original GDM file and reboot:

```bash
sudo cp /etc/gdm3/custom.conf.before-demo-setup /etc/gdm3/custom.conf
```

## Day-to-day use

```bash
cd ~/demo_ws
docker compose ps                      # state and health of the three containers
docker compose logs -f mecademic-demo  # follow the app (also: nginx, pihole)
docker compose restart mecademic-demo
docker compose down                    # stop everything
docker compose up -d                   # start everything
```

The containers restart on their own after a crash or a reboot, unless you stopped them with `docker compose stop` or `down`.

Update the app:

```bash
cd ~/demo_ws/mecademic_demo_app && git pull
cd ~/demo_ws && docker compose up -d --build mecademic-demo
```

Update Pi-hole:

```bash
cd ~/demo_ws && docker compose pull pihole && docker compose up -d pihole
```

## Troubleshooting

**A client can't open `mecademo.link`.** Check that the client got an address between `.200` and `.254` and uses `192.168.0.50` as its DNS server. If it got another address, the router's DHCP is still on. Renew the client's lease after turning it off. In the meantime, `http://192.168.0.50:5000` always works.

**Pi-hole doesn't answer.** Run `docker logs pihole`. A message about port 53 or 67 already in use means another DNS or DHCP server runs on the machine (dnsmasq, libvirt, another resolver). Stop it and run `docker compose up -d pihole`.

**The app page doesn't load.** Run `docker compose ps`. If the app is unhealthy, `docker compose logs mecademic-demo` shows why, usually an error in the workspace's `config.yaml`. If only nginx is down, check that nothing else uses port 80.

**I lost the SSH connection during setup.** That's expected when the IP changes. Reconnect to `192.168.0.50`. If the script was not in `tmux`, it stopped there: run it again to finish the last steps.

**The kiosk shows a black screen, or Firefox isn't fullscreen.** Open a terminal on the machine and run `echo $XDG_SESSION_TYPE`. It must print `x11`; if it prints `wayland`, check `/etc/gdm3/custom.conf` and reboot. If the page appears but F11 is pressed too early, raise `F11_DELAY` at the top of `~/demo_ws/kiosk/kiosk.sh`. Rerunning the setup rewrites that file, so make the same change in `setup.bash`. The log is `~/.cache/demo-kiosk.log`.

**Undo the network changes.**

With NetworkManager:

```bash
sudo nmcli connection delete demo-static-<interface>
```

With netplan:

```bash
sudo rm /etc/netplan/99-demo-static.yaml
sudo cp /root/netplan-backup-<date>/*.yaml /etc/netplan/
sudo rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
sudo netplan apply
```

To give port 53 back to `systemd-resolved`, stop Pi-hole first, then:

```bash
sudo rm /etc/systemd/resolved.conf.d/pihole-port53.conf
sudo systemctl restart systemd-resolved
sudo ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
```

## Security notes

The Pi-hole password is stored in plain text in `setup.bash` and `docker-compose.yml`. Change it if the demo machine goes on a network you don't control.

With the kiosk, the machine logs in automatically without a password and its screen never locks. Anyone with physical access to it has the user's session, including `sudo` if they know the password and `docker` without one. Pi-hole also answers DNS queries from any network the machine is connected to, which is fine on an isolated demo network but not on a shared one.