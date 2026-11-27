#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_install.sh — 安装器目录布局测试（不写入系统路径）
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_setup() {
  # 模拟 root（安装器只调用 id -u 判断），其余参数交给真实 id
  mock id 'if [ "${1:-}" = "-u" ]; then echo 0; else exec /usr/bin/id "$@"; fi'
}

test_install_layout() {
  local dest="$T_TMP/inst/lib/pve-tools"
  local bins="$T_TMP/inst/bin"
  local conf="$T_TMP/inst/etc/pve-tools"
  local out rc
  out="$(PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    bash "$PROJECT_ROOT/install.sh" 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "安装退出码"
  assert_file_exists "$dest/pve-tools" "入口文件"
  assert_file_exists "$dest/lib/core.sh" "核心库"
  assert_file_exists "$dest/modules/sources.sh" "模块文件"
  assert_file_exists "$conf/config.conf" "默认配置"
  assert_file_exists "$bins/pve-tools" "可执行入口"
  out="$(bash "$dest/pve-tools" --version 2>&1)"
  assert_contains "$out" "pve-tools" "安装后可运行"
}

test_install_status() {
  local dest="$T_TMP/inst/lib/pve-tools"
  local bins="$T_TMP/inst/bin"
  local conf="$T_TMP/inst/etc/pve-tools"
  local out
  out="$(PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    bash "$PROJECT_ROOT/install.sh" --status 2>&1)"
  assert_contains "$out" "$dest" "状态显示安装目录"
}

test_main
