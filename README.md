# RPi5 Red-Lab Hub — runbook

Turns a Raspberry Pi 5 into the hub for a 4-device red-team lab (the Pi + 3 ESP32
boards) running three services at once:

1. **ESP32 tooling** — flash + serial-monitor the 3 boards (operate-only; firmware
   is still built on the main machine).
2. **NAS** — a Samba/SMB share (microSD placeholder, drive-ready).
3. **DNS adblocker** — AdGuard Home, network-wide.

> **AUTHORIZED LAB USE ONLY.** The ESP32 Wi-Fi tools inject real 802.11 frames.
> Point them only at networks you own. Confirm the LAN is yours before the
> Stage 3 DNS cutover.

This repo is the **source of truth**: clone it onto the Pi and follow the stages.
Each stage ends with a single pass/fail **gate** — don't start the next until it passes.

## The three gotchas (why this repo exists)

- **Port 53 is taken** by `systemd-resolved`'s stub listener → AdGuard can't bind it. Free it (Stage 3).
- **Serial group is `dialout`** on Raspberry Pi OS (not `uucp`, which is Omarchy-only).
- **CP2102 USB link drops mid-flash** → `--no-stub`, 115200, retry ≤5×, 2 s after reset. `scripts/esp-flash.sh` does this; never `idf.py flash`.

## Hardware / addresses

- Pi 5, 8 GB · 128 GB microSD · wired Ethernet.
- Fixed at `192.168.<sub>.200` on `eth0` (DHCP reservation in the router). Replace `<sub>`
  with your actual subnet octet (read it off the router).
- 3 boards on the Pi's onboard USB + the 45 W USB-C PSU (no hub; see Stage 1 fallback).
- Board 0 = `wifi-tools` multi-tool · Board 1 = evil-twin AP · Board 2 = ESP32 Marauder.

---

## Stage 0 — Prep & base OS  *(gates everything)*

1. Flash **Raspberry Pi OS Lite 64-bit** with Raspberry Pi Imager. In the imager's
   settings preset: hostname `redlab`, your **SSH public key**, locale/timezone.
2. Boot wired, then SSH in and update:
   ```sh
   sudo apt update && sudo apt full-upgrade -y
   ```
3. Reserve `192.168.<sub>.200` for the Pi's `eth0` MAC in the router (DHCP reservation).
   A DNS server must not move. (Static on the Pi is the fallback.)
4. Base packages + Docker:
   ```sh
   sudo apt install -y git curl
   curl -fsSL https://get.docker.com -o get-docker.sh
   less get-docker.sh          # READ it before running (don't pipe curl|sh blind)
   sudo sh get-docker.sh
   sudo usermod -aG docker "$USER"   # log out/in for this to take effect
   ```
5. Clone this repo onto the Pi:
   ```sh
   git clone <this-repo-url> ~/rpi5-redlab && cd ~/rpi5-redlab
   ```

**Gate:** `ssh redlab` reaches the Pi at `.200` over Ethernet after a reboot ·
`docker run hello-world` succeeds · `apt` has nothing left to upgrade.

---

## Stage 1 — ESP32 tooling (operate the 3 boards)

**USB power (no hub) — fallback ladder.** The Pi 5 caps peripheral USB current unless
it has a true 5 V/5 A supply. If your 45 W PSU negotiates 5 V/5 A:
```sh
echo 'usb_max_current_enable=1' | sudo tee -a /boot/firmware/config.txt   # raises budget to 1.6 A; reboot
```
Then plug **all 3 boards** into the onboard ports and watch for brownout, especially
during `wifi-tools` transmit bursts (deauth/flood spike current):
```sh
vcgencmd get_throttled     # want 0x0; bit 0 / bit 16 set = undervoltage
dmesg | grep -i -E 'under-voltage|voltage'
```
If it browns out → drop to **2 on the Pi + 1 on the desktop**, then **all 3 on the desktop**.
The udev symlinks make any split behave the same.

**Tooling:**
```sh
sudo apt install -y pipx tio
pipx install esptool
sudo usermod -aG dialout "$USER"   # NOT uucp on RPi OS; re-login or reboot
```

**Stable board names:** fill the serials into `udev/99-esp-boards.rules` (plug one board
at a time; `udevadm info -a -n /dev/ttyUSB0 | grep '{serial}'`). If the serials collide
(cheap clones all report `0001`), use the by-port fallback block in that file. Then:
```sh
sudo cp udev/99-esp-boards.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger
```

**Flash Board 0** (copy `build/` over from the build machine first):
```sh
scripts/esp-flash.sh /dev/esp-board0 ./build
tio /dev/esp-board0 -b 115200       # console; type `help`
```

**Gate:** after a reboot the `/dev/esp-*` symlinks exist for every board on the Pi ·
each board's console opens at 115200 · Board 0 reflashes with `esp-flash.sh` · Marauder
UI reachable · `vcgencmd get_throttled` shows no undervoltage during a transmit burst.

---

## Stage 2 — NAS (Samba on the microSD placeholder)

```sh
sudo apt install -y samba
sudo groupadd -f nas
sudo useradd -M -s /usr/sbin/nologin -g nas nasuser
sudo mkdir -p /srv/nas && sudo chgrp nas /srv/nas && sudo chmod 2775 /srv/nas
sudo tee -a /etc/samba/smb.conf < samba/smb.conf.snippet
sudo smbpasswd -a nasuser
sudo systemctl enable --now smbd
```
`/srv/nas` is on the SD for now. When a real drive arrives, mount it at the **same**
`/srv/nas` via `/etc/fstab` — clients keep using `//redlab/nas` unchanged. Keep churn
low on the SD placeholder.

**Gate:** from another machine mount `//redlab/nas`, write a file, power-cycle the Pi;
the share auto-remounts and the file persists.

---

## Stage 3 — DNS adblocker (AdGuard Home)

> Confirm the LAN is yours before the cutover in step 4.

1. **Free port 53** (the classic gotcha):
   ```sh
   sudo sed -i 's/^#\?DNSStubListener=.*/DNSStubListener=no/' /etc/systemd/resolved.conf
   sudo ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
   sudo systemctl restart systemd-resolved
   sudo ss -ulpn 'sport = :53'      # expect nothing listening now
   ```
2. **Start AdGuard Home:**
   ```sh
   cd compose && docker compose -f adguardhome.yml up -d
   ```
3. **Setup wizard:** open `http://192.168.<sub>.200:3000`, set the admin login, keep the
   web UI on 3000, choose an **encrypted upstream** (DoH to Cloudflare `https://cloudflare-dns.com/dns-query`
   or Quad9), and enable the default blocklists.
4. **Cutover (reversible).** Prove it on one client, then flip the whole LAN —
   and write down the rollback value *before* you touch the router.

   a. **Record the rollback.** On the router's DHCP page, note the DNS server it
      currently hands out (usually the router's own IP or the ISP's). That value
      is what you restore to if anything goes wrong.
   b. **Prove one client first.** On a single laptop/phone, set DNS manually to
      `192.168.<sub>.200` and confirm both resolution and blocking:
      ```sh
      dig @192.168.<sub>.200 example.com    +short   # resolves to a real IP
      dig @192.168.<sub>.200 doubleclick.net +short   # blocked: 0.0.0.0 or empty
      ```
      Browse a few minutes and watch that client appear in AdGuard's Query Log.
   c. **Flip the LAN.** In the router's DHCP settings, set the DNS server it hands
      out (DHCP **option 6**) to `192.168.<sub>.200`. Save, then renew one client's
      lease and confirm it now uses the Pi *without* the `@`:
      ```sh
      sudo dhclient -r && sudo dhclient     # or just reconnect Wi-Fi
      dig doubleclick.net +short            # still blocked via the pushed server
      ```
   d. **Don't orphan DNS.** With host networking AdGuard is now the LAN's only
      resolver — if the Pi is down, the LAN loses DNS. Either keep the Pi as a
      known single point of failure (rollback handy), or add a second resolver in
      DHCP (note: clients may then bypass blocking).

   **Rollback:** set the router's DHCP DNS back to the step-4a value and renew
   leases. To also hand port 53 back to the Pi, re-enable the stub listener
   (`DNSStubListener=yes` in `/etc/systemd/resolved.conf`, then
   `sudo systemctl restart systemd-resolved`).

**Gate:** `dig @192.168.<sub>.200 doubleclick.net` returns a block (`0.0.0.0`/NXDOMAIN) and
`dig @192.168.<sub>.200 example.com` resolves · a client on the Pi's DNS shows ads gone ·
reboot the Pi and DNS resolves again within ~30 s.

---

## Stage 4 — Coexistence (cold-boot all three)

```sh
systemctl is-enabled docker smbd              # both "enabled"
docker ps                                     # adguardhome "Up"
free -h                                        # plenty free on 8 GB
docker stats --no-stream
vcgencmd measure_temp
sudo ss -tulpn | grep -E ':53|:445|:139|:3000'  # no port fighting
```
Ports in play: 53 (AdGuard), 445/139 (Samba), 3000 (AdGuard UI), serial (no network port).

**Gate:** power-cycle the Pi; within a few minutes the Stage 1/2/3 gates all pass with **no
manual step**.

---

## End-to-end verification

1. Cold-boot the Pi (full power cycle, nothing pre-warmed).
2. From a second machine: mount `//redlab/nas` and read the test file (Stage 2).
3. `dig @192.168.<sub>.200 doubleclick.net` → blocked; `… example.com` → resolves (Stage 3).
4. On the Pi: the `/dev/esp-*` symlinks present; open each console; reflash Board 0 (Stage 1).
5. `free -h` + `docker stats` show headroom; nothing needed a manual start (Stage 4).

## Repo layout

```
compose/adguardhome.yml   AdGuard Home service (host networking)
udev/99-esp-boards.rules  stable per-board symlinks
scripts/esp-flash.sh      flaky-link flash recipe (retry ≤5×)
samba/smb.conf.snippet    the [nas] share
```

## Ignored files (`.gitignore`)

Build artifacts stay out of the repo. The firmware you copy over to flash Board 0
(`build/` and any `*.bin`) is gitignored: it's rebuilt on the main machine, never
committed here. Also ignored is AdGuard Home's runtime data (`compose/work/`,
`compose/conf/`), because its config holds the admin password hash.
