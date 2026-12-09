# Cloudflare Manager

Desktop GUI, headless daemon, CLI, and Web Dashboard for creating, binding, and monitoring Cloudflare Tunnels (`http://`, `https://`, `ssh://`, `tcp://`, `rdp://`).

---

## Prerequisites

1. **`cloudflared`** installed on the machine:
   - **macOS:** `brew install cloudflared`
   - **Linux:** See [Cloudflare Downloads](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/) (`apt` / `dnf` / binary).
2. **Cloudflare API Token & Account ID**:
   - Create an API Token in the Cloudflare Dashboard with:
     - `Account` → `Cloudflare Tunnel` → `Edit`
     - `Zone` → `DNS` → `Edit`
     - *(Optional, for traffic analytics)* `Account` → `Account Analytics` → `Read`

---

## Installation — macOS

### Option 1: Desktop GUI App (`.dmg`)

1. Download `cloudflare_manager_<version>_macos_<arch>.dmg`.
2. Double-click the `.dmg` and drag **Cloudflare Manager.app** into **Applications**.
3. **First launch (Gatekeeper bypass for ad-hoc signed builds):**
   - **Method A (UI):** Open **Applications**, **Control-click (Right-click)** `Cloudflare Manager.app` → click **Open** → click **Open** again in the confirmation dialog.
   - **Method B (Terminal):** Strip the quarantine flag and launch normally:
     ```bash
     xattr -cr "/Applications/Cloudflare Manager.app"
     open "/Applications/Cloudflare Manager.app"
     ```
4. Open **Settings** inside the app to enter your **Cloudflare API Token** and **Account ID**.
5. In the left sidebar, click **Install / Start Daemon** if you want tunnels to stay running in the background and auto-start on login.

### Option 2: Headless Server / CLI Only (No GUI)

Use the standalone server binary (`cloudflare-manager-server`) on a Mac mini / server without opening the Flutter GUI:

```bash
# Extract release tarball (or build locally with ./scripts/build_server.sh tarball)
tar -xzf cloudflare-manager-server-*-darwin-arm64.tar.gz

# Start daemon + Web Dashboard (http://localhost:9845)
./cloudflare-manager-server
```

Open `http://localhost:9845` in your browser to complete initial setup, or check your API key:
```bash
./cloudflare-manager-server api-key
```

---

## Installation — Linux

### Option 1: Desktop GUI App + CLI

- **Debian / Ubuntu (`.deb`):**
  ```bash
  sudo dpkg -i cloudflare-manager_*_amd64.deb
  sudo apt-get install -f   # if any dependencies are missing
  ```
- **Fedora / RHEL / openSUSE (`.rpm`):**
  ```bash
  sudo dnf install cloudflare-manager-*.x86_64.rpm
  ```
- **Generic Linux (`.tar.gz`):**
  ```bash
  tar -xzf cloudflare-manager_*_linux_x64.tar.gz
  ./cloudflare_manager
  ```

### Option 2: Headless Server / CLI Only (`.deb`, `.rpm`, `.tar.gz`)

Built via `scripts/build_server.sh` (no Flutter or GTK dependencies required):

```bash
# Debian / Ubuntu
sudo dpkg -i cloudflare-manager-server_*_amd64.deb
systemctl --user enable --now cloudflare-manager-server

# Generic Linux tarball
tar -xzf cloudflare-manager-server-*-linux-amd64.tar.gz
./cloudflare-manager-server
```

> **Tip:** To keep user-level systemd services running after logging out on Linux:
> ```bash
> loginctl enable-linger $USER
> ```

---

## Usage (GUI, Web Dashboard & CLI)

### Web Dashboard & API
When the daemon is running, the Web Dashboard is available at:
- **Dashboard:** `http://localhost:9845`
- **Swagger / OpenAPI Docs:** `http://localhost:9845/docs`

Get your Bearer API key for CLI/API calls:
```bash
cloudflare-manager api-key
# or on headless server:
cloudflare-manager-server api-key
```

### CLI Commands

```bash
# Show daemon & tunnel status
cloudflare-manager status

# Manage background daemon
cloudflare-manager daemon start
cloudflare-manager daemon stop
cloudflare-manager daemon status

# List tunnels & view logs
cloudflare-manager tunnel list
cloudflare-manager tunnel logs <tunnel-id>

# Install/uninstall background auto-start service (LaunchAgent on macOS, systemd --user on Linux)
cloudflare-manager service install
cloudflare-manager service status
cloudflare-manager service uninstall

# Start/stop HTTP API & Web Dashboard
cloudflare-manager api start
cloudflare-manager api stop
```

---

## Building from Source

```bash
# macOS .app + .dmg (builds Angular Web UI + Flutter macOS Release + DMG)
./scripts/build_macos.sh

# Fast incremental macOS DMG build
./scripts/build_macos.sh --no-clean

# Linux .deb / .rpm
./scripts/build_deb.sh
./scripts/build_rpm.sh

# Headless server binary only (macOS or Linux: tarball | deb | rpm)
./scripts/build_server.sh tarball
```
