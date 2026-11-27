#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_network.sh — 网络模块测试
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_setup() {
  # shellcheck source=../modules/network.sh
  source "$PROJECT_ROOT/modules/network.sh"
  mock systemd-run 'exit 0'
  mock ip 'echo "lo UNKNOWN 127.0.0.1/8"; echo "vmbr0 UP 192.168.1.10/24"; exit 0'
  mock pve-firewall 'exit 0'
  mock bridge 'exit 0'
  mkdir -p "$(dirname "$NET_IF_FILE")"
  printf 'auto lo\niface lo inet loopback\n\nauto vmbr0\niface vmbr0 inet static\n    address 192.168.1.10/24\n    bridge-ports eth0\n' >"$NET_IF_FILE"
}

test_render_bridge() {
  local out expected
  out="$(net_render_bridge vmbr1 eth1 10.0.0.1/24 10.0.0.254 1 9000)"
  expected='auto vmbr1
iface vmbr1 inet static
    address 10.0.0.1/24
    gateway 10.0.0.254
    bridge-ports eth1
    bridge-stp off
    bridge-fd 0
    bridge-vlan-aware yes
    bridge-vids 2-4094
    mtu 9000'
  assert_eq "$expected" "$out" "网桥配置生成"
}

test_render_bridge_dhcp() {
  local out
  out="$(net_render_bridge vmbr2 none dhcp - 0 -)"
  assert_contains "$out" "iface vmbr2 inet dhcp" "DHCP 模式"
  assert_not_contains "$out" "bridge-ports" "无端口"
  assert_not_contains "$out" "gateway" "无网关"
}

test_render_bond() {
  local out
  out="$(net_render_bond bond0 "eth0 eth1" 802.3ad layer3+4)"
  assert_contains "$out" "bond-slaves eth0 eth1" "bond 成员"
  assert_contains "$out" "bond-mode 802.3ad" "bond 模式"
  assert_contains "$out" "bond-xmit-hash-policy layer3+4" "哈希策略"
}

test_render_vlan() {
  local out
  out="$(net_render_vlan eth0 100 192.168.100.2/24)"
  assert_contains "$out" "iface eth0.100 inet static" "VLAN 接口"
  assert_contains "$out" "vlan-raw-device eth0" "VLAN 父接口"
}

test_bridge_add_writes_file() {
  PT_ASSUME_YES=1
  net_bridge_add testbr --ports eth1 --address 10.10.10.1/24 --gateway 10.10.10.254 --vlan-aware
  assert_file_contains "$NET_IF_FILE" "auto testbr" "写入网桥"
  assert_file_contains "$NET_IF_FILE" "# >>> pve-tools:net-testbr >>>" "受管块标记"
  assert_file_contains "$NET_IF_FILE" "bridge-vlan-aware yes" "VLAN 感知"
}

test_bridge_exists_detection() {
  mkdir -p "$(dirname "$NET_IF_FILE")"
  printf 'auto dupbr\niface dupbr inet manual\n' >"$NET_IF_FILE"
  net_iface_exists dupbr
  assert_eq "0" "$?" "检测到已存在接口"
  net_iface_exists missingbr
  assert_eq "1" "$?" "不存在的接口返回 1"
}

test_apply_keep() {
  PT_ASSUME_YES=1
  net_apply --timeout 5
  assert_file_absent "$NET_PENDING" "确认后清除回滚标记"
  assert_file_exists "$NET_ROLLBACK_SCRIPT" "生成回滚脚本"
  assert_file_contains "$NET_ROLLBACK_SCRIPT" "ifreload" "回滚脚本包含 ifreload"
}

test_firewall_allow() {
  PT_ASSUME_YES=1
  net_fw_allow 2222 tcp
  assert_file_contains "$NET_FW_FILE" "dport 2222" "放行端口规则"
  net_fw_allow 2222 tcp
  assert_eq "1" "$(grep -c 'dport 2222' "$NET_FW_FILE")" "重复放行不产生重复规则"
}

test_firewall_enable() {
  PT_ASSUME_YES=1
  net_fw_enable
  assert_file_contains "$NET_FW_FILE" "enable: 1" "防火墙启用"
  assert_file_contains "$NET_FW_FILE" "dport 22" "SSH 规则"
  assert_file_contains "$NET_FW_FILE" "dport 8006" "Web 规则"
}

test_dns_set() {
  PT_ASSUME_YES=1
  net_dns_set 1.1.1.1 8.8.8.8
  assert_file_contains "$PVE_TOOLS_ROOT/etc/resolv.conf" "nameserver 1.1.1.1" "DNS 1"
  assert_file_contains "$PVE_TOOLS_ROOT/etc/resolv.conf" "nameserver 8.8.8.8" "DNS 2"
}

test_ipv6_off() {
  PT_ASSUME_YES=1
  net_ipv6_set off
  assert_file_contains "$PVE_TOOLS_ROOT/etc/sysctl.d/99-pve-tools-ipv6.conf" "disable_ipv6 = 1" "禁用 IPv6"
}

test_status_json() {
  PT_JSON=1
  local out
  out="$(net_status)"
  PT_JSON=0
  assert_json "$out" "network status JSON 合法"
  assert_contains "$out" '"firewall"' "包含防火墙字段"
}

# 回归：删除网桥用 mktemp+mv 覆盖文件，曾把 interfaces 变成 600，
# 导致 pveproxy(www-data) 读不到、PVE「节点 → 网络」面板显示为空。
test_remove_stanza_fixes_perm() {
  PT_ASSUME_YES=1
  mkdir -p "$(dirname "$NET_IF_FILE")"
  printf 'auto lo\niface lo inet loopback\n' >"$NET_IF_FILE"
  managed_block "$NET_IF_FILE" "net-oldbr" "auto oldbr
iface oldbr inet manual"
  chmod 600 "$NET_IF_FILE"
  net_remove_stanza oldbr
  assert_eq "644" "$(file_mode "$NET_IF_FILE")" "删除后 interfaces 权限恢复 644"
  assert_not_contains "$(cat "$NET_IF_FILE")" "oldbr" "受管块已移除"
}

# 回归：PVE 网页上有未应用改动（interfaces.new）时，直接改 interfaces 会被
# PVE 忽略，应用 pending 后还会被整份覆盖，所以必须拒绝写入。
test_pending_changes_block_write() {
  PT_ASSUME_YES=1
  mkdir -p "$(dirname "$NET_IF_FILE")"
  printf 'auto lo\niface lo inet loopback\n' >"$NET_IF_FILE"
  printf 'auto pendingbr\niface pendingbr inet manual\n' >"${NET_IF_FILE}.new"
  net_write_stanza newbr "auto newbr
iface newbr inet manual"
  local rc=$?
  rm -f "${NET_IF_FILE}.new"
  assert_eq "1" "$rc" "存在 interfaces.new 时拒绝写入"
  assert_not_contains "$(cat "$NET_IF_FILE")" "newbr" "未写入受管块"
}

test_main
