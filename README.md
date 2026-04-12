# morti

**Forticlient VPN manager for macOS** — auto-reconnects, generates TOTP codes, and runs silently in the background.

![macOS](https://img.shields.io/badge/macOS-Apple_Silicon-black?logo=apple)
![Shell](https://img.shields.io/badge/shell-zsh-informational)
![License](https://img.shields.io/badge/license-MIT-green)

---

## Quick Install

```bash
curl -fsSL https://raw.githubusercontent.com/arastu/morti/main/install.sh | bash
```

That's it. The installer handles dependencies, copies the script, and hooks into your `~/.zshrc`.

> **Then:** edit `~/.morti.conf` with your VPN credentials, reload your shell (`source ~/.zshrc`), and run `morti connect`.

---

## What It Does

- Connects to a **Fortinet VPN** via OpenConnect
- **Auto-generates TOTP codes** from your secret (no manual copy-paste)
- **Monitors the tunnel** every 30 seconds and reconnects on drop
- Sends **macOS notifications** on connect/disconnect
- Runs entirely in the background — one command to connect, one to disconnect

---

## Usage

| Command           | What it does                                      |
| ----------------- | ------------------------------------------------- |
| `morti connect`   | Connect and start the background monitor          |
| `morti disconnect`| Disconnect and kill the monitor                   |
| `morti status`    | Show connection status, PID, uptime, monitor info |
| `morti reconnect` | Stop then reconnect fresh                         |
| `morti debug`     | Connect in the foreground with full verbose output|
| `morti logs`      | Tail `~/.morti.log` in real time                  |
| `morti setup`     | Generate a blank `~/.morti.conf`                  |
| `morti help`      | Print the quick-reference card                    |

---

## Manual Install

If you prefer not to pipe to bash:

```bash
git clone https://github.com/arastu/morti.git
cd morti
bash install.sh
```

Or install manually:

```bash
# 1. Dependencies
brew install openconnect terminal-notifier oath-toolkit

# 2. Install script
cp morti.sh ~/.morti.sh

# 3. Create config
cp morti.conf.example ~/.morti.conf
chmod 600 ~/.morti.conf
nano ~/.morti.conf   # fill in your credentials

# 4. Load in your shell
echo 'source ~/.morti.sh' >> ~/.zshrc
source ~/.zshrc
```

---

## Configuration

The config file lives at `~/.morti.conf`. Fill it in after install:

```bash
nano ~/.morti.conf
```

```bash
# Required
MORTI_SERVER="vpn.yourcompany.com"
MORTI_USERNAME="your.username"
MORTI_PASSWORD="your-password"

# TOTP — pick ONE method:
MORTI_TOTP_SECRET="BASE32SECRETHERE"   # Option A: raw secret (recommended)
# MORTI_TOTP_CMD="totp-cli p account"  # Option B: custom command
```

See [`morti.conf.example`](morti.conf.example) for all options including server cert pinning, realm, custom ping host, and more.

---

## Passwordless sudo

OpenConnect needs root to create a tunnel interface. Grant it once so you never get a password prompt:

```bash
sudo visudo -f /etc/sudoers.d/openconnect
```

Add these lines (replace `yourusername`):

```
yourusername ALL=(ALL) NOPASSWD: /opt/homebrew/bin/openconnect
yourusername ALL=(ALL) NOPASSWD: /bin/kill
```

---

## How It Works

```
morti connect
  │
  ├─ Load & validate ~/.morti.conf
  ├─ Generate fresh TOTP (oathtool → totp-cli → python3 fallback)
  ├─ Kill any existing openconnect process
  ├─ Launch: openconnect --protocol=fortinet
  │    └─ Feeds password + OTP via stdin
  ├─ Verify tunnel (process + utun interface + optional ping)
  │    ├─ Success → macOS notification
  │    └─ Failure → retry up to 5×
  └─ Background monitor (every 30 s)
       └─ Tunnel drop → auto-reconnect
```

---

## Environment Variables

Override in `~/.zshrc` before the `source` line:

| Variable                 | Default                         | Purpose                   |
| ------------------------ | ------------------------------- | ------------------------- |
| `MORTI_CONFIG_FILE`      | `~/.morti.conf`                 | Config file path          |
| `MORTI_LOG_FILE`         | `~/.morti.log`                  | Log file path             |
| `MORTI_MAX_RETRIES`      | `5`                             | Retries on failure        |
| `MORTI_RETRY_DELAY`      | `3`                             | Seconds between retries   |
| `MORTI_MONITOR_INTERVAL` | `30`                            | Health-check interval (s) |
| `MORTI_OPENCONNECT_PATH` | `/opt/homebrew/bin/openconnect` | Binary location           |

---

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/arastu/morti/main/uninstall.sh | bash
```

Or from a cloned repo:

```bash
bash uninstall.sh
```

---

## Troubleshooting

**"Config file not found"**
→ Run `morti setup` or `cp morti.conf.example ~/.morti.conf`

**"Failed to generate OTP"**
→ Ensure `brew install oath-toolkit` succeeded, or check your `MORTI_TOTP_CMD`

**Connection keeps failing**
→ Run `morti debug` to see the full handshake output. Try adding `--servercert sha256:...` or `MORTI_EXTRA_ARGS="--no-dtls"` if UDP is blocked.

**Tunnel up but no traffic**
→ Set `MORTI_PING_HOST` to an internal IP — the monitor will detect the dead tunnel and reconnect.

**`morti disconnect` doesn't kill the monitor**
→ Check `morti status` for the monitor PID, then `kill <PID>`. Remove stale file: `rm ~/.morti.monitor.pid`

---

## License

MIT
