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

test_online_install_with_archive() {
  local stage="$T_TMP/only-installer"
  local dest="$T_TMP/online/lib/pve-tools"
  local bins="$T_TMP/online/bin"
  local conf="$T_TMP/online/etc"
  local sysd="$T_TMP/online/systemd"
  local aptd="$T_TMP/online/apt"
  local tar="$T_TMP/pkg.tar.gz"
  mkdir -p "$stage" "$sysd" "$aptd"
  cp "$PROJECT_ROOT/install.sh" "$stage/install.sh"
  tar -czf "$tar" -C "$PROJECT_ROOT" --exclude=.git --exclude=dist . || return 1

  local out rc
  out="$(PVE_TOOLS_ARCHIVE_URL="$tar" \
    PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    PVE_TOOLS_SYSTEMD_DIR="$sysd" PVE_TOOLS_APT_DIR="$aptd" \
    bash "$stage/install.sh" 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "在线安装退出码"
  assert_file_exists "$dest/pve-tools" "在线安装入口"
  assert_file_exists "$dest/lib/core.sh" "在线安装核心库"
  assert_file_exists "$dest/modules/sources.sh" "在线安装模块"
  assert_file_exists "$dest/install.sh" "安装器随包安装"
  assert_file_exists "$conf/config.conf" "在线安装配置"

  PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    PVE_TOOLS_SYSTEMD_DIR="$sysd" PVE_TOOLS_APT_DIR="$aptd" \
    bash "$dest/install.sh" --uninstall >/dev/null 2>&1
  assert_file_absent "$dest/pve-tools" "卸载移除程序"
  assert_file_absent "$bins/pve-tools" "卸载移除链接"
  assert_file_exists "$conf/config.conf" "卸载保留配置"
}

test_online_install_piped() {
  local tar="$T_TMP/pkg-piped.tar.gz"
  local dest="$T_TMP/piped/lib/pve-tools"
  local bins="$T_TMP/piped/bin"
  local conf="$T_TMP/piped/etc"
  local sysd="$T_TMP/piped/systemd"
  local aptd="$T_TMP/piped/apt"
  mkdir -p "$sysd" "$aptd"
  tar -czf "$tar" -C "$PROJECT_ROOT" --exclude=.git --exclude=dist . || return 1

  local out rc
  out="$(cat "$PROJECT_ROOT/install.sh" | PVE_TOOLS_ARCHIVE_URL="$tar" \
    PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    PVE_TOOLS_SYSTEMD_DIR="$sysd" PVE_TOOLS_APT_DIR="$aptd" \
    bash 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "管道在线安装退出码"
  assert_file_exists "$dest/pve-tools" "管道安装入口"
  assert_file_exists "$dest/modules/health.sh" "管道安装模块"
  assert_file_exists "$conf/config.conf" "管道安装配置"
}


test_manifest_complete() {
  local f missing=""
  while IFS= read -r f; do
    if ! grep -qxF "$f" "$PROJECT_ROOT/MANIFEST"; then
      missing+="$f "
    fi
  done < <(cd "$PROJECT_ROOT" && { echo pve-tools; echo install.sh; echo config.example.conf; find lib modules -name '*.sh'; })
  assert_eq "" "$missing" "MANIFEST 覆盖所有运行时文件"
}

test_raw_fallback_install() {
  local stage="$T_TMP/raw-stage"
  local rawsrc="$T_TMP/rawsrc"
  local dest="$T_TMP/raw/lib/pve-tools"
  local bins="$T_TMP/raw/bin"
  local conf="$T_TMP/raw/etc"
  local sysd="$T_TMP/raw/systemd"
  local aptd="$T_TMP/raw/apt"
  mkdir -p "$stage" "$rawsrc/lib" "$rawsrc/modules" "$sysd" "$aptd"
  cp "$PROJECT_ROOT/install.sh" "$stage/install.sh"
  cp "$PROJECT_ROOT/pve-tools" "$PROJECT_ROOT/install.sh" "$PROJECT_ROOT/config.example.conf" "$PROJECT_ROOT/MANIFEST" "$rawsrc/"
  cp "$PROJECT_ROOT"/lib/*.sh "$rawsrc/lib/"
  cp "$PROJECT_ROOT"/modules/*.sh "$rawsrc/modules/"

  local out rc
  out="$(PVE_TOOLS_ARCHIVE_URL="$T_TMP/missing.tar.gz" PVE_TOOLS_RAW_BASE="file://$rawsrc" \
    PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    PVE_TOOLS_SYSTEMD_DIR="$sysd" PVE_TOOLS_APT_DIR="$aptd" \
    bash "$stage/install.sh" 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "raw 回退安装退出码"
  assert_file_exists "$dest/pve-tools" "raw 回退入口"
  assert_file_exists "$dest/lib/core.sh" "raw 回退核心库"
  assert_file_exists "$dest/modules/health.sh" "raw 回退模块"
}


# 安装/更新只保留最近 2 份 .bak，避免每次更新堆积 ~0.5M 的副本
test_install_prunes_old_backups() {
  local dest="$T_TMP/prune/lib/pve-tools"
  local bins="$T_TMP/prune/bin"
  local conf="$T_TMP/prune/etc"
  mkdir -p "$dest" "$bins"
  printf 'old\n' >"$dest/pve-tools"
  local i
  for i in 1 2 3 4; do
    mkdir -p "${dest}.bak.20200101-00000${i}"
  done
  PVE_TOOLS_INSTALL_DIR="$dest" PVE_TOOLS_BIN_DIR="$bins" PVE_TOOLS_CONF_DIR="$conf" \
    bash "$PROJECT_ROOT/install.sh" >/dev/null 2>&1
  local n
  n="$(ls -1d "${dest}.bak."* 2>/dev/null | wc -l)"
  assert_eq "2" "$n" "安装后只保留最近 2 份安装备份"
}

test_main
