# vpn-exclude

Run selected Linux applications outside a Tailscale exit node while keeping the rest of your system on its usual route.

```bash
vpn-exclude discord
```

This project started with a Discord startup issue on Arch Linux. With a Mullvad exit node enabled in Tailscale, the desktop client received HTTP 403 while the browser worked. Routing the desktop client directly restored both startup and voice chat without disconnecting the rest of the system from Mullvad.

**Experimental · Arch Linux · IPv4 TCP and UDP · One user per host**

> [!WARNING]
> Excluded applications and their child processes can expose your regular public IPv4 address. Any process running as the configured user can use the same exception. Do not rely on this tool as a VPN kill switch.

## Requirements

- A running Tailscale exit node connection through `tailscale0`. The built-in test expects a Mullvad exit node.
- A systemd user session with cgroup v2 and the standard `/user.slice/user-<UID>.slice/user@<UID>.service` hierarchy.
- Kernel and nftables support for `socket cgroupv2`, route chains, masquerading and `destroy table`.
- Bash, sudo, iproute2, nftables, systemd, util-linux, curl and jq.
- An IPv4 route outside Tailscale for packets marked `0x40080000`.

Check both routes before installing. These commands only query the routing table.

```bash
ip -4 route get 1.1.1.1
ip -4 route get 1.1.1.1 mark 0x40080000
```

The first result should show `tailscale0`. The second should show your regular network interface, such as `wlan0` or `enp3s0`. If both use the same interface, check your exit node and `ip -4 rule show` before proceeding.

## Install

Review [vpn-exclude.sh](./vpn-exclude.sh), then run it from the repository directory as your regular user. The installer calls `sudo` for system changes.

```bash
bash vpn-exclude.sh install
```

Installation enables a system service tied to your user manager and immediately tests both IPv4 routes. The test contacts [Mullvad's connection check](https://am.i.mullvad.net/json) twice, once over each route. Mullvad receives both source IP addresses.

Expected output:

```text
Mullvad IPv4 (normal traffic) = true
Mullvad IPv4 (vpn-exclude) = false
```

**A failed connection test leaves the installation in place.** Use the troubleshooting steps below or uninstall. Running the installer again will stop if its files already exist.

## Usage

```bash
vpn-exclude PROGRAM [ARGS...]
```

Fully quit an existing application, including its tray process, before launching it through the wrapper. Otherwise, a new invocation may hand control to an instance that still uses the exit node.

```bash
vpn-exclude discord
vpn-exclude firefox --new-instance
vpn-exclude curl -4 https://am.i.mullvad.net/connected
```

Run these commands without `sudo`. Each invocation gets its own systemd scope. Multiple applications can run at once. To return an application to normal routing, quit it completely and launch it without the wrapper.

To repeat the connection test after logging in again or changing networks, run:

```bash
bash vpn-exclude.sh test
```

The test checks whether Mullvad recognizes the two curl requests. It does not verify every application, protocol or destination. With a non-Mullvad exit node, both results may be `false` even when the routes differ.

## What gets routed directly?

| Traffic | Behavior |
| --- | --- |
| Eligible IPv4 TCP and UDP from sockets in `vpnexclude.slice` | Uses the marked route when the original route points to `tailscale0` |
| IPv6, ICMP and traffic already routed through another interface | Keeps existing routing |
| TCP and UDP to destination port 53 | Keeps existing DNS routing |
| DNS over HTTPS or TLS from an excluded application | Can follow the direct route |
| Private IPv4, loopback, link-local, `100.64.0.0/10`, multicast and other ranges listed in the script | Skips the routing exception |
| Existing processes and services outside the slice | Do not receive the slice's routing mark |

Custom Tailscale subnet routes to public IPv4 addresses can also match the exception. Check the destination ranges in the script if your tailnet advertises public prefixes.

## How it works

1. The system service starts `vpnexclude.slice` in the configured user's systemd manager. It validates the nftables rules with `nft -c` before applying them.
2. The wrapper uses `systemd-run --user --scope` to launch each command inside the slice. Child processes that stay in the slice share the exception.
3. An nftables output chain matches sockets by their cgroup ancestor and marks eligible packets. The existing Tailscale policy rule for `0x80000/0xff0000` selects the main routing table on the intended setup.
4. A postrouting rule uses the extra `0x40000000` bit and masquerades marked packets that still carry a source address from `100.64.0.0/10` when leaving through another interface.

The nftables table is host-wide. The output rule checks the cgroup, while the NAT rule matches the mark, source range and outgoing interface. Review custom firewall or routing rules that use the same mark bits. The installer creates no additional IP routing tables and makes no changes to sudoers or desktop launchers.

## Installed components

| Location | Purpose |
| --- | --- |
| `/usr/local/bin/vpn-exclude` | Command wrapper |
| `/usr/local/lib/vpn-exclude/setup` | Privileged nftables setup script |
| `/usr/local/lib/vpn-exclude/uid` | Numeric UID of the installing user |
| `/etc/systemd/system/vpn-exclude.service` | System service that manages the rules |
| `/etc/systemd/user/vpnexclude.slice` | User slice definition |
| `ip vpn_exclude_<UID>` | Runtime nftables table |

## Troubleshooting

**The service is inactive or setup failed.** Check the unit, its logs and the user slice.

```bash
systemctl status vpn-exclude.service
journalctl -b -u vpn-exclude.service --no-pager
systemctl --user status vpnexclude.slice
```

**Both requests use Mullvad.** Check the marked route again and inspect the nftables counters before and after the test.

```bash
ip -4 rule show
sudo nft list table ip "vpn_exclude_$(id -u)"
bash vpn-exclude.sh test
sudo nft list table ip "vpn_exclude_$(id -u)"
```

A firewall reload can remove the table while systemd still reports the service as active. If the table is missing, restart the service and test again.

```bash
sudo systemctl restart vpn-exclude.service
bash vpn-exclude.sh test
```

**The test passes but an application still uses the VPN.** Check for an existing instance, a separate background service, an application-level proxy or IPv6 traffic. To inspect the scope of a newly launched process, run:

```bash
vpn-exclude cat /proc/self/cgroup
```

The output should contain `vpnexclude.slice`.

## Uninstall

Close applications started through the wrapper. From the same user account that installed the tool, run:

```bash
bash vpn-exclude.sh uninstall
```

This disables and stops the system service, removes the dedicated nftables table and installed files, and reloads the system and user managers. Keep a copy of the installer for this step.
