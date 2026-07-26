# Deployed TOR Nodes

Onion (Hidden Service) addresses for SSHD tunnels deployed with `tornode.sh`.

> The `.onion` address **is** the node's public identity — anyone who has it can
> reach the node's `sshd`. Keep access control at the SSH layer (key-only auth).

## node-8

| Field | Value |
|-------|-------|
| **Name** | `node-8` |
| **Host** | `kali@192.168.0.3` — `eth0`; also `192.168.0.9` on `wlan0` (`kali-raspberry-pi`, arm64) |
| **Onion** | `avkmdnitltsrdpbcsn355kx3k2fi6lcx4mmaiokw6fxlbu7zs34frwid.onion` |
| **Port mapping** | onion `:22` → `127.0.0.1:22` (local sshd) |
| **HiddenServiceDir** | `/var/lib/tor/tornode/services/node-8` |
| **Deployed** | 2026-07-26 |
| **Status** | `ok` (Tor up, onion published, sshd listening) |
| **Perf** | 5/5 ok — min 562 ms / avg 1252 ms / max 3798 ms |

> **Address changed 2026-07-26.** The previously documented onion
> (`mjstfstl5…bwqd.onion`, dated 2026-07-08) was lost: `tor` had never been
> installed on this Pi (`dpkg.log` shows no prior install) and
> `/var/lib/tor` did not exist, so no `hs_ed25519_secret_key` survived. A v3
> address is derived from its ed25519 key and cannot be regenerated without it,
> so the node was redeployed under a new identity.
>
> Back up `/var/lib/tor/tornode/services/node-8/hs_ed25519_secret_key`
> (root-readable only, owner `debian-tor`) to keep this address across rebuilds.

### Connect over Tor

```bash
torsocks ssh -p 22 kali@avkmdnitltsrdpbcsn355kx3k2fi6lcx4mmaiokw6fxlbu7zs34frwid.onion
```

Or via the `node-8-tor` alias in `~/.ssh/config` (SOCKS5 `ProxyCommand`, no
`torsocks` needed):

```bash
ssh node-8-tor
```

Or, from a host that has `tornode.sh` and knows this node:

```bash
./tornode.sh connect node-8 --user kali
```
