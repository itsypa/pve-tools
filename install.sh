#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# install.sh — pve-tools 安装/卸载脚本（在 PVE 宿主机以 root 运行）
set -uo pipefail

APP_NAME="pve-tools"
VERSION="1.0.0"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST_DIR="${PVE_TOOLS_INSTALL_DIR:-/usr/local/lib/pve-tools}"
BIN_DIR="${PVE_TOOLS_BIN_DIR:-/usr/local/sbin}"
CONF_DIR="${PVE_TOOLS_CONF_DIR:-/etc/pve-tools}"

color() {
  if [ -t 1 ]; then printf '\033[%sm' "$1"; fi
}
c_red="$(color 31)"
c_green="$(color 32)"
c_yellow="$(color 33)"
c_cyan="$(color 36)"
c_bold="$(color 1)"
c_off="$(color 0)"

msg() { printf '%s[*]%s %s\n' "$c_cyan" "$c_off" "$*"; }
ok() { printf '%s[+]%s %s\n' "$c_green" "$c_off" "$*"; }
warn() { printf '%s[!]%s %s\n' "$c_yellow" "$c_off" "$*" >&2; }
die() {
  printf '%s[x]%s %s\n' "$c_red" "$c_off" "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
$APP_NAME 安装器 v$VERSION

用法:
  sudo ./install.sh                 安装到 $DEST_DIR（符号链接 $BIN_DIR/$APP_NAME）
  sudo ./install.sh --prefix /opt   自定义安装根目录
  sudo ./install.sh --uninstall     卸载（保留 /etc/pve-tools 与备份）
  sudo ./install.sh --status        查看安装状态

环境变量:
  PVE_TOOLS_INSTALL_DIR  安装目录
  PVE_TOOLS_BIN_DIR      可执行链接目录
  PVE_TOOLS_CONF_DIR     配置目录（默认 /etc/pve-tools，便于测试/便携）
EOF
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "请使用 root 运行（sudo -i）"
}

check_sources() {
  [ -f "$SRC_DIR/pve-tools" ] || die "安装包不完整：缺少 pve-tools"
  [ -d "$SRC_DIR/lib" ] || die "安装包不完整：缺少 lib/"
  [ -d "$SRC_DIR/modules" ] || die "安装包不完整：缺少 modules/"
  local f
  for f in "$SRC_DIR/pve-tools" "$SRC_DIR"/lib/*.sh "$SRC_DIR"/modules/*.sh; do
    [ -f "$f" ] || continue
    bash -n "$f" 2>/dev/null || die "语法错误：$f"
  done
}

do_install() {
  require_root
  check_sources

  if ! bash -c '[[ ${BASH_VERSINFO[0]} -gt 4 || (${BASH_VERSINFO[0]} -eq 4 && ${BASH_VERSINFO[1]} -ge 4) ]]'; then
    die "需要 bash >= 4.4"
  fi

  if [ -d "$DEST_DIR" ]; then
    local bak
    msg "检测到旧版本，备份到 $bak"
    bak="${DEST_DIR}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a "$DEST_DIR" "$bak" || die "备份旧版本失败"
  fi

  msg "安装到 $DEST_DIR"
  install -d -m 755 "$DEST_DIR" "$DEST_DIR/lib" "$DEST_DIR/modules" "$BIN_DIR" "$CONF_DIR" || die "创建目录失败"
  install -m 755 "$SRC_DIR/pve-tools" "$DEST_DIR/pve-tools"
  install -m 644 "$SRC_DIR"/lib/*.sh "$DEST_DIR/lib/"
  install -m 644 "$SRC_DIR"/modules/*.sh "$DEST_DIR/modules/"

  # 配置文件（保留已有）
  if [ ! -f "$CONF_DIR/config.conf" ] && [ -f "$SRC_DIR/config.example.conf" ]; then
    install -m 600 "$SRC_DIR/config.example.conf" "$CONF_DIR/config.conf"
    ok "已创建默认配置 $CONF_DIR/config.conf"
  fi

  ln -sfn "$DEST_DIR/pve-tools" "$BIN_DIR/$APP_NAME" || die "创建符号链接失败：$BIN_DIR/$APP_NAME"
  chmod 700 "$CONF_DIR" 2>/dev/null || true

  ok "安装完成"
  printf '\n  运行：%s%s%s\n' "$c_bold" "$APP_NAME" "$c_off"
  printf '  帮助：pve-tools --help\n'
  printf '  自检：pve-tools doctor\n'
  printf '  卸载：%s/install.sh --uninstall%s\n' "$SRC_DIR" ""
}

do_uninstall() {
  require_root
  local removed=0
  if [ -e "$BIN_DIR/$APP_NAME" ] || [ -L "$BIN_DIR/$APP_NAME" ]; then
    rm -f "$BIN_DIR/$APP_NAME" && removed=1
  fi
  if [ -d "$DEST_DIR" ]; then
    rm -rf "$DEST_DIR" && removed=1
  fi
  # systemd 定时任务（仅删除本工具命名的单元）
  local unit
  for unit in $(systemctl list-unit-files 'pve-tools-*' --no-legend 2>/dev/null | awk '{print $1}'); do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$unit"
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
  rm -f /etc/apt/apt.conf.d/99pve-tools* 2>/dev/null || true
  [ "$removed" -eq 1 ] && ok "已卸载 $APP_NAME" || warn "未发现安装"
  printf '  配置目录 %s 与备份 /var/backups/pve-tools 已保留，如需彻底清理请手动删除。\n' "$CONF_DIR"
}

do_status() {
  local target=""
  if [ -e "$BIN_DIR/$APP_NAME" ]; then
    target="$(readlink -f "$BIN_DIR/$APP_NAME" 2>/dev/null || readlink "$BIN_DIR/$APP_NAME" 2>/dev/null || true)"
    printf '  可执行：%s -> %s\n' "$BIN_DIR/$APP_NAME" "${target:-未知}"
  else
    printf '  可执行：未安装\n'
  fi
  printf '  安装目录：%s %s\n' "$DEST_DIR" "$([ -d "$DEST_DIR" ] && echo '(存在)' || echo '(不存在)')"
  printf '  配置目录：%s\n' "$CONF_DIR"
  if [ -x "$BIN_DIR/$APP_NAME" ]; then
    printf '  版本：%s\n' "$("$BIN_DIR/$APP_NAME" --version 2>/dev/null || echo unknown)"
  fi
}

ACTION="install"
while (( $# )); do
  case "$1" in
    --uninstall) ACTION="uninstall" ;;
    --status) ACTION="status" ;;
    --prefix)
      shift
      [ -n "${1:-}" ] || die "--prefix 需要一个非空目录，例如 --prefix /opt"
      DEST_DIR="${1%/}/lib/pve-tools"
      BIN_DIR="${1%/}/sbin"
      ;;
    -h | --help) usage; exit 0 ;;
    *) die "未知参数：$1（--help 查看帮助）" ;;
  esac
  shift
done

case "$ACTION" in
  install) do_install ;;
  uninstall) do_uninstall ;;
  status) do_status ;;
esac
