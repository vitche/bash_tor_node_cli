# tornode

A single-file Bash CLI for running **SSH over Tor**. It turns the machine it runs
on into a *TOR node*: a Tor v3 **Onion (Hidden) Service** whose virtual port is
forwarded to the local `sshd`. The result is a self-authenticating
`<56-chars>.onion` address that reaches this box's shell **without opening any
public port** or punching a hole in a firewall/NAT.

```
   your laptop                Tor network                 the node
 ┌────────────┐   SOCKS   ┌───────────────┐   onion   ┌──────────────┐
 │ ssh client │──────────▶│  9050 relay   │──────────▶│ sshd :22     │
 │ (torsocks) │           │  (3 hops)     │           │ onion service│
 └────────────┘           └───────────────┘           └──────────────┘
```

## What it does

| # | Capability | Command |
|---|------------|---------|
| 1 | **Deploy** a Tor tunnel that exposes the local SSHD as an onion service | `tornode.sh deploy` |
| 2 | **Connect** to a node's shell over the Tor tunnel | `tornode.sh connect` |
| 3 | **List all** Tor hidden services configured on the machine | `tornode.sh services` |
| 4 | **List the nodes** (SSHD tunnels) this tool created, with status | `tornode.sh nodes` |
| 5 | **Measure performance** (latency / reachability) to a node over Tor | `tornode.sh perf` |
|  + | Tear a node down (bonus) | `tornode.sh remove` |

## Requirements

- **`tor`** — the Tor daemon (`sudo apt install tor`).
- **`openssh-server`** — the `sshd` being exposed (`sudo apt install openssh-server`).
- **`torsocks`** *(recommended)* — used for `connect` and `perf`. Without it the
  tool falls back to `nc` (netcat-openbsd) SOCKS5 proxying.
- **root / sudo** — required for `deploy`, `remove`, and to read hidden-service
  key directories (they are owned by the `debian-tor` user, mode `0700`).

Tested on Debian/Kali (Tor multi-instance `tor@default`). It also works on
distros where Tor runs as `tor`/`_tor`.

## Install

```bash
chmod +x tornode.sh
sudo cp tornode.sh /usr/local/bin/tornode   # optional: put it on PATH
```

## Usage

### 1. Deploy a node (expose this machine's SSHD over Tor)

```bash
sudo ./tornode.sh deploy -n node-8
```

Options:

| Flag | Meaning | Default |
|------|---------|---------|
| `-n, --name NAME` | Node name (used for the state dir and listings) | `node-<hostname>` |
| `--onion-port P` | Virtual port advertised on the onion address | `22` |
| `-p, --local-port P` | Local `sshd` port to forward to | `22` |

On success it prints the `.onion` address and the exact commands to connect.
Deploying is **idempotent** — re-running with the same name keeps the existing
address.

### 2. Connect over Tor

```bash
./tornode.sh connect node-8 --user kali        # by node name (looked up locally)
./tornode.sh connect abcd…xyz.onion -u kali -p 22   # by raw .onion address
```

Internally this runs `torsocks ssh -p <port> <user>@<onion>` (or an
`ssh ProxyCommand` through the SOCKS proxy if `torsocks` is absent).

### 3. List every hidden service on the machine

```bash
./tornode.sh services
```

Scans `/etc/tor/torrc` and `/etc/tor/torrc.d/*.conf`, then prints each
`HiddenServiceDir`, its published `.onion`, and its port mappings — including
services **not** created by this tool.

### 4. List the tool's nodes and their status

```bash
./tornode.sh nodes
```

Shows only tornode-managed SSHD tunnels. Status column:

| Status | Meaning |
|--------|---------|
| `ok` | Onion published, Tor up, target port is listening |
| `tor-down` | Tor daemon is not running |
| `no-onion` | Service configured but no `hostname` published yet |
| `sshd?` | Onion published but nothing is listening on the forwarded port |

### 5. Check performance

```bash
./tornode.sh perf node-8 -c 10
```

Opens `COUNT` timed TCP connections to the node's onion:port over Tor and
reports success rate plus min/avg/max latency (ms). If `torsocks` is present it
also grabs the SSH banner as a liveness check. Expect Tor latencies in the
hundreds of ms to a few seconds — that's normal for onion circuits.

### Remove a node

```bash
sudo ./tornode.sh remove node-8            # keep the key (same .onion if re-added)
sudo ./tornode.sh remove node-8 --purge    # also delete the key material
```

## How it works

- Each node gets a `HiddenServiceDir` at `${TORNODE_STATE_DIR}/services/<name>`
  (default `/var/lib/tor/tornode/services/<name>`), owned by the Tor user, `0700`.
  It lives **under `/var/lib/tor`** on purpose: the Debian/Kali `tor@default`
  systemd unit is sandboxed (`ProtectSystem=strict`, `ReadWritePaths=/var/lib/tor`),
  so a `HiddenServiceDir` anywhere else is read-only to Tor and key generation
  fails with `Read-only file system`.
- Service definitions live in a single managed drop-in,
  `/etc/tor/torrc.d/tornode.conf`, delimited by
  `### tornode BEGIN <name>` / `### tornode END <name>` markers so they can be
  listed and removed surgically.
- The main `torrc` gets a one-line `%include` of that drop-in (added once,
  idempotently) — your existing `torrc` is otherwise untouched.
- Tor is restarted to generate the onion key and publish the descriptor.

## Configuration (environment variables)

| Variable | Default | Purpose |
|----------|---------|---------|
| `TORNODE_STATE_DIR` | `/var/lib/tor/tornode` | Where per-node `HiddenServiceDir`s live (keep under `/var/lib/tor`) |
| `TORNODE_TORRC` | `/etc/tor/torrc` | Main Tor config file |
| `TORNODE_TORRC_D` | `/etc/tor/torrc.d` | Drop-in directory for the managed config |
| `TORNODE_SOCKS` | `127.0.0.1:9050` | Tor SOCKS proxy for `connect`/`perf` |

These also make the tool testable against a throwaway config tree.

## Security notes

- The onion address **is** the node's public identity — anyone who has it can
  *reach* your `sshd`. Access control is still your SSH layer's job: use key-only
  auth (`PasswordAuthentication no`), and consider Tor **client authorization**
  (`HiddenServiceAuthorizeClient`) if the address should not be world-reachable.
- Losing/leaking `${STATE_DIR}/services/<name>/hs_ed25519_secret_key` means
  losing/leaking the node's identity. Back it up if you want a stable `.onion`.
- This is a legitimate remote-administration pattern (reach a NAT'd/firewalled
  box without inbound ports). Only deploy it on machines you are authorized to
  administer.

## License

Provided as-is, no warranty. Use on systems you own or are authorized to manage.
