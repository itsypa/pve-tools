#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_optimize.sh — 系统优化模块测试
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_setup() {
  # shellcheck source=../modules/optimize.sh
  source "$PROJECT_ROOT/modules/optimize.sh"
}

test_cmdline_merge_add() {
  local out
  out="$(optimize_cmdline_merge "quiet" add "iommu=pt" "intel_iommu=on")"
  assert_eq "quiet iommu=pt intel_iommu=on" "$out" "追加参数"
}

test_cmdline_merge_duplicate() {
  local out
  out="$(optimize_cmdline_merge "quiet iommu=pt" add "iommu=pt")"
  assert_eq "quiet iommu=pt" "$out" "不重复添加"
}

test_cmdline_merge_remove() {
  local out
  out="$(optimize_cmdline_merge "quiet iommu=pt mitigations=off" remove "mitigations=off")"
  assert_eq "quiet iommu=pt" "$out" "移除参数"
}

test_sysctl_vm_content() {
  local out
  out="$(optimize_sysctl_content vm)"
  assert_contains "$out" "vm.swappiness = 10" "swappiness"
  assert_contains "$out" "vm.max_map_count = 262144" "max_map_count"
  assert_not_contains "$out" "tcp_congestion_control" "vm 方案不应含网络参数"
}

test_sysctl_network_content() {
  local out
  out="$(optimize_sysctl_content network 0)"
  assert_contains "$out" "net.core.somaxconn = 4096" "somaxconn"
  assert_not_contains "$out" "bbr" "bbr 不可用时不写入"
  out="$(optimize_sysctl_content network 1)"
  assert_contains "$out" "net.ipv4.tcp_congestion_control = bbr" "bbr 可用时写入"
}

test_sysctl_apply_writes_file() {
  PT_ASSUME_YES=1
  optimize_sysctl_apply vm
  assert_file_contains "$OPT_SYSCTL_FILE" "vm.swappiness = 10" "写入 sysctl 配置"
  assert_eq "vm" "$(state_get sysctl_profile)" "记录方案"
}

test_grub_add_and_remove() {
  mkdir -p "$(dirname "$OPT_GRUB_FILE")"
  printf 'GRUB_DEFAULT=0\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$OPT_GRUB_FILE"
  PT_ASSUME_YES=1
  optimize_grub_set add "iommu=pt" "intel_iommu=on"
  assert_file_contains "$OPT_GRUB_FILE" 'GRUB_CMDLINE_LINUX_DEFAULT="quiet iommu=pt intel_iommu=on"' "内核参数已追加"
  optimize_grub_set remove "intel_iommu=on"
  assert_file_contains "$OPT_GRUB_FILE" 'GRUB_CMDLINE_LINUX_DEFAULT="quiet iommu=pt"' "内核参数已移除"
}

test_grub_status_output() {
  local out
  out="$(optimize_grub_status 2>&1)"
  assert_contains "$out" "内核启动参数" "输出标题"
}

test_journald_apply() {
  PT_ASSUME_YES=1
  optimize_journald_apply 300M
  assert_file_contains "$PVE_TOOLS_ROOT/etc/systemd/journald.conf.d/99-pve-tools.conf" "SystemMaxUse=300M" "journald 上限"
}

test_ulimit_apply() {
  PT_ASSUME_YES=1
  optimize_ulimit_apply 65535
  assert_file_contains "$PVE_TOOLS_ROOT/etc/security/limits.d/99-pve-tools.conf" "nofile 65535" "nofile 配置"
}

test_swap_status_runs() {
  local out
  out="$(optimize_swap_status)"
  [ -n "$out" ] || assert_eq "x" "y" "swap 状态应有输出"
}

test_main
