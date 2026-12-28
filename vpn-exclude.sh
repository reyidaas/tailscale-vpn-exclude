#!/usr/bin/env bash
# Arch Linux, systemd user manager, Tailscale exit node. Public IPv4 TCP/UDP only.
# Run as your regular user. No sudoers changes. One installation per host.
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin
die() { echo "$*" >&2; exit 1; }
(( UID != 0 )) || die "Run this script as your regular user without sudo."
base=/usr/local/lib/vpn-exclude
bin=/usr/local/bin/vpn-exclude
unit=/etc/systemd/system/vpn-exclude.service
slice=/etc/systemd/user/vpnexclude.slice
table=vpn_exclude_$UID
service=vpn-exclude.service
check() {
    local normal direct
    normal=$(curl -4fsS --noproxy '*' --max-time 12 https://am.i.mullvad.net/json | jq -r '.mullvad_exit_ip | tostring') || return 1
    direct=$("$bin" curl -4fsS --noproxy '*' --max-time 12 https://am.i.mullvad.net/json | jq -r '.mullvad_exit_ip | tostring') || return 1
    printf 'Mullvad IPv4 (normal traffic) = %s\nMullvad IPv4 (vpn-exclude) = %s\n' "$normal" "$direct"
    [[ $normal == true && $direct == false ]] || die 'Expected true / false. Check the exit node and routing rules. A failed test does not uninstall vpn-exclude.'
}
remove_files() {
    sudo systemctl disable --now "$service" || true
    sudo nft destroy table ip "$table"
    sudo rm -f -- "$unit" "$bin" "$slice" "$base/setup" "$base/uid"
    sudo rmdir "$base"
    sudo systemctl daemon-reload
    systemctl --user daemon-reload
}
case ${1:-help} in
    test) check; exit ;;
    uninstall)
        [[ -f $base/uid && $(cat "$base/uid") == "$UID" ]] || die 'No installation found for this account.'
        sudo -v
        remove_files
        echo 'Configuration removed. Close any applications started with vpn-exclude.'
        exit ;;
    install) ;;
    *) echo 'bash vpn-exclude.sh install | test | uninstall'; exit 0 ;;
esac
for cmd in sudo nft ip jq curl systemctl systemd-run runuser; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd"
done
[[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] || die 'This script requires cgroup v2.'
[[ $(systemctl show "user@$UID.service" -p ControlGroup --value) == "/user.slice/user-$UID.slice/user@$UID.service" ]] || die 'Unsupported cgroup path.'
ip -4 route get 1.1.1.1 | grep -qw tailscale0 || die 'Enable the Tailscale exit node.'
route=$(ip -4 route get 1.1.1.1 mark 0x40080000)
[[ $route == *" dev "* && $route != *tailscale0* ]] || die 'No direct IPv4 route found.'
for file in "$base" "$unit" "$slice" "$bin"; do
    [[ ! -e $file && ! -L $file ]] || die "Path already exists: $file"
done
sudo -v
if sudo nft list table ip "$table" >/dev/null 2>&1; then die 'The nftables table already exists.'; fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
echo "$UID" > "$tmp/uid"
cat > "$tmp/slice" <<'SLICE'
[Unit]
Description=Applications using direct IPv4
[Slice]
CPUAccounting=yes
SLICE
cat > "$tmp/setup" <<'SETUP'
#!/usr/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin
u=$(cat /usr/local/lib/vpn-exclude/uid)
[[ $u =~ ^[1-9][0-9]*$ ]]
name=$(id -nu "$u")
runuser -u "$name" -- env XDG_RUNTIME_DIR="/run/user/$u" systemctl --user start vpnexclude.slice
cg="user.slice/user-$u.slice/user@$u.service/vpnexclude.slice"
[[ -d /sys/fs/cgroup/$cg ]]
rules=$(cat <<NFT
destroy table ip vpn_exclude_$u
table ip vpn_exclude_$u {
    chain outbound {
        type route hook output priority mangle; policy accept;
        oifname != "tailscale0" return
        ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } return
        meta l4proto { tcp, udp } th dport 53 return
        meta l4proto { tcp, udp } socket cgroupv2 level 4 "$cg" counter meta mark set (meta mark & 0xff00ffff) | 0x40080000
    }
    chain source_nat {
        type nat hook postrouting priority srcnat - 5; policy accept;
        oifname != "tailscale0" ip saddr 100.64.0.0/10 meta mark & 0x40ff0000 == 0x40080000 counter masquerade
    }
}
NFT
)
nft -c -f - <<< "$rules"
nft -f - <<< "$rules"
SETUP
cat > "$tmp/service" <<UNIT
[Unit]
Description=Direct IPv4 for vpnexclude.slice of UID $UID
After=user@$UID.service
PartOf=user@$UID.service
BindsTo=user@$UID.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$base/setup
ExecStop=/usr/bin/nft destroy table ip $table
[Install]
WantedBy=user@$UID.service
UNIT
cat > "$tmp/bin" <<'BIN'
#!/usr/bin/bash
set -euo pipefail
[[ $# -gt 0 ]] || { echo 'vpn-exclude PROGRAM [ARGS...]'; exit 2; }
[[ $(cat /usr/local/lib/vpn-exclude/uid) == "$UID" ]] || exit 1
/usr/bin/systemctl is-active --quiet vpn-exclude.service || { echo 'The vpn-exclude service is inactive.' >&2; exit 1; }
exec /usr/bin/systemd-run --user --scope --quiet --collect --slice=vpnexclude.slice -- "$@"
BIN
sudo install -d -m 755 "$base"
sudo install -m 644 "$tmp/uid" "$base/uid"
trap 'echo "Installation failed. Attempting to roll back changes." >&2; remove_files' ERR
sudo install -m 755 "$tmp/setup" "$base/setup"
sudo install -D -m 755 "$tmp/bin" "$bin"
sudo install -D -m 644 "$tmp/service" "$unit"
sudo install -D -m 644 "$tmp/slice" "$slice"
sudo systemctl daemon-reload
systemctl --user daemon-reload
sudo systemctl enable --now "$service"
trap - ERR
echo 'Installation complete. Checking both IPv4 routes via am.i.mullvad.net.'
check
