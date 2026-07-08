# Deployed TOR Nodes

Onion (Hidden Service) addresses for SSHD tunnels deployed with `tornode.sh`.

> The `.onion` address **is** the node's public identity — anyone who has it can
> reach the node's `sshd`. Keep access control at the SSH layer (key-only auth).

## node-8

| Field | Value |
|-------|-------|
| **Name** | `node-8` |
| **Host** | `kali@192.168.0.8` (`kali-raspberry-pi`, arm64) |
| **Onion** | `mjstfstl5ip3na25lhgohxusuweab4iycxvh5ymumuk3k5wxukqubwqd.onion` |
| **Port mapping** | onion `:22` → `127.0.0.1:22` (local sshd) |
| **HiddenServiceDir** | `/var/lib/tor/tornode/services/node-8` |
| **Deployed** | 2026-07-08 |
| **Status** | `ok` (Tor up, onion published, sshd listening) |

### Connect over Tor

```bash
torsocks ssh -p 22 kali@mjstfstl5ip3na25lhgohxusuweab4iycxvh5ymumuk3k5wxukqubwqd.onion
```

Or, from a host that has `tornode.sh` and knows this node:

```bash
./tornode.sh connect node-8 --user kali
```
