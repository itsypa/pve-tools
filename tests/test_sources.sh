#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_sources.sh — 软件源模块测试
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_setup() {
  # shellcheck source=../modules/sources.sh
  source "$PROJECT_ROOT/modules/sources.sh"
  mock ceph 'echo "ceph version 18.2.4 (e7b3a3c) reef (stable)"'
}

APT_DIR_REL="etc/apt/sources.list.d"

test_render_pve_list() {
  local out
  out="$(sources_render_pve_list tuna bookworm)"
  assert_contains "$out" "deb https://mirrors.tuna.tsinghua.edu.cn/proxmox/debian/pve bookworm pve-no-subscription" "PVE 源地址"
  assert_contains "$out" "pve-tools" "包含生成标记"
}

test_render_pve_sources() {
  local out
  out="$(sources_render_pve_sources ustc bookworm)"
  assert_contains "$out" "Types: deb" "deb822 类型"
  assert_contains "$out" "Suites: bookworm" "deb822 suite"
  assert_contains "$out" "Components: pve-no-subscription" "deb822 组件"
}

test_render_debian_sources() {
  local out
  out="$(sources_render_debian_sources tuna trixie)"
  assert_contains "$out" "URIs: https://mirrors.tuna.tsinghua.edu.cn/debian" "Debian 主源"
  assert_contains "$out" "URIs: https://mirrors.tuna.tsinghua.edu.cn/debian-security" "安全源"
  assert_contains "$out" "Suites: trixie-security" "安全套件"
  assert_contains "$out" "non-free-firmware" "trixie 组件"
}

test_render_debian_list_components() {
  local out
  out="$(sources_render_debian_list aliyun bullseye)"
  assert_contains "$out" "deb https://mirrors.aliyun.com/debian bullseye main contrib non-free" "bullseye 组件"
  assert_not_contains "$out" "non-free-firmware" "bullseye 不应包含 non-free-firmware"
}

test_render_ceph() {
  local out
  out="$(sources_render_ceph_list nju bookworm reef)"
  assert_contains "$out" "ceph-reef bookworm main" "Ceph 源"
  out="$(sources_render_ceph_sources huawei bookworm squid)"
  assert_contains "$out" "URIs: https://repo.huaweicloud.com/proxmox/debian/ceph-squid" "Ceph deb822"
}

test_apply_pve_deb822() {
  local dir="$PVE_TOOLS_ROOT/$APT_DIR_REL"
  rm -f "$dir"/pve-* "$dir"/debian.sources
  printf 'Types: deb\nURIs: http://deb.debian.org/debian\n' >"$dir/debian.sources"
  printf 'deb https://enterprise.proxmox.com/debian/pve bookworm pve-enterprise\n' >"$dir/pve-enterprise.list"
  PT_ASSUME_YES=1
  sources_apply_pve tuna
  assert_file_contains "$dir/pve-no-subscription.sources" "URIs: https://mirrors.tuna.tsinghua.edu.cn/proxmox/debian/pve" "写入 deb822 PVE 源"
  assert_file_exists "$dir/pve-enterprise.list.disabled" "企业源被禁用"
  assert_file_absent "$dir/pve-enterprise.list" "企业源已改名"
  assert_eq "tuna" "$(state_get mirror)" "记录镜像选择"
}

test_apply_pve_legacy() {
  local dir="$PVE_TOOLS_ROOT/$APT_DIR_REL"
  rm -f "$dir"/pve-* "$dir/debian.sources"
  PT_ASSUME_YES=1
  sources_apply_pve ustc
  assert_file_contains "$dir/pve-no-subscription.list" "deb https://mirrors.ustc.edu.cn/proxmox/debian/pve bookworm pve-no-subscription" "写入 legacy PVE 源"
}

test_apply_debian_legacy() {
  local dir="$PVE_TOOLS_ROOT/$APT_DIR_REL"
  rm -f "$dir/debian.sources"
  printf 'deb http://deb.debian.org/debian bookworm main\n' >"$PVE_TOOLS_ROOT/etc/apt/sources.list"
  PT_ASSUME_YES=1
  sources_apply_debian ustc
  assert_file_contains "$PVE_TOOLS_ROOT/etc/apt/sources.list" "deb https://mirrors.ustc.edu.cn/debian bookworm main contrib non-free non-free-firmware" "Debian 主源"
  assert_file_contains "$PVE_TOOLS_ROOT/etc/apt/sources.list" "bookworm-security" "Debian 安全源"
}

test_apply_debian_deb822() {
  local dir="$PVE_TOOLS_ROOT/$APT_DIR_REL"
  printf 'Types: deb\nURIs: http://deb.debian.org/debian\n' >"$dir/debian.sources"
  printf 'deb http://deb.debian.org/debian bookworm main\n' >"$PVE_TOOLS_ROOT/etc/apt/sources.list"
  PT_ASSUME_YES=1
  sources_apply_debian tuna
  assert_file_contains "$dir/debian.sources" "URIs: https://mirrors.tuna.tsinghua.edu.cn/debian" "deb822 Debian 源"
  assert_not_contains "$(cat "$PVE_TOOLS_ROOT/etc/apt/sources.list")" "deb http" "旧 sources.list 的 deb 行被清理"
}

test_nag_patch() {
  local js="$PVE_TOOLS_ROOT/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js"
  mkdir -p "$(dirname "$js")"
  printf 'if (data.status.toLowerCase() !== %s) { nag(); }\nagain(data.status.toLowerCase() !== %s);\n' "'active'" "'active'" >"$js"
  PT_ASSUME_YES=1
  sources_nag_apply
  assert_eq "0" "$(grep -cF "data.status.toLowerCase() !== 'active'" "$js" || true)" "弹窗判断已移除"
  assert_contains "$(cat "$js")" "if (false)" "替换为 false"
  assert_file_exists "$PVE_TOOLS_ROOT/usr/local/lib/pve-tools/nag-refresh.sh" "自动重放脚本"
  assert_file_exists "$PVE_TOOLS_ROOT/etc/apt/apt.conf.d/99pve-tools-nag" "APT 钩子"
  # 幂等
  sources_nag_apply >/dev/null 2>&1
  assert_eq "0" "$(grep -cF "data.status.toLowerCase() !== 'active'" "$js" || true)" "重复执行保持幂等"
}

test_status_json() {
  PT_JSON=1
  local out
  out="$(sources_status)"
  PT_JSON=0
  assert_json "$out" "sources status JSON 合法"
  assert_contains "$out" '"nag_removed"' "包含弹窗状态字段"
}

test_render_official_mirror() {
  local out
  out="$(sources_render_pve_list official bookworm)"
  assert_contains "$out" "http://download.proxmox.com/debian/pve bookworm pve-no-subscription" "官方 PVE 源路径"
  out="$(sources_render_pve_sources official bookworm)"
  assert_contains "$out" "URIs: http://download.proxmox.com/debian/pve" "官方 deb822 路径"
  out="$(sources_render_debian_sources official bookworm)"
  assert_contains "$out" "URIs: http://deb.debian.org/debian" "官方 Debian 源"
  assert_contains "$out" "URIs: http://security.debian.org/debian-security" "官方安全源"
  out="$(sources_render_ceph_list official bookworm reef)"
  assert_contains "$out" "http://download.proxmox.com/debian/ceph-reef" "官方 Ceph 源"
}

test_ceph_release_detection() {
  assert_eq "reef" "$(sources_default_ceph_release)" "从 ceph --version 识别代号"
}

test_restore_removes_created_source_file() {
  local dir="$PVE_TOOLS_ROOT/etc/apt/sources.list.d"
  rm -f "$dir"/pve-no-subscription.*
  PT_ASSUME_YES=1
  sources_apply_pve tuna
  local created
  created="$(ls -1 "$dir"/pve-no-subscription.* 2>/dev/null | head -n1)"
  assert_contains "$created" "pve-no-subscription" "换源创建了新文件"
  sources_restore
  assert_file_absent "$created" "restore 移除了本次新建文件"
}
test_mirror_picker_uses_numbers() {
  local out="$T_TMP/mirror-menu.txt"
  sources_pick_mirror >"$out" 2>/dev/null <<<"1"
  assert_contains "$(cat "$out")" "1) 清华大学" "菜单显示序号"
  assert_eq "tuna" "$PICKED_MIRROR" "按序号选择镜像"
  sources_pick_mirror >/dev/null 2>&1 <<<"tuna"
  assert_eq "tuna" "$PICKED_MIRROR" "仍兼容输入简称"
}

test_main
