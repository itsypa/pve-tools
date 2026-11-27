#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# install.sh — pve-tools 安装器（支持本地安装与在线安装）
set -uo pipefail

APP_NAME="pve-tools"
VERSION="1.2.0"

# 在线安装来源（可通过环境变量覆盖）
REPO_OWNER="${PVE_TOOLS_REPO_OWNER:-itsypa}"
REPO_NAME="${PVE_TOOLS_REPO_NAME:-pve-tools}"
REPO_BRANCH="${PVE_TOOLS_BRANCH:-main}"
ARCHIVE_URL="${PVE_TOOLS_ARCHIVE_URL:-}"
GH_PROXY="${PVE_TOOLS_GH_PROXY:-}"
ARCHIVE_SHA256="${PVE_TOOLS_ARCHIVE_SHA256:-}"
RAW_BASE="${PVE_TOOLS_RAW_BASE:-}"

DEST_DIR="${PVE_TOOLS_INSTALL_DIR:-/usr/local/lib/pve-tools}"
BIN_DIR="${PVE_TOOLS_BIN_DIR:-/usr/local/sbin}"
CONF_DIR="${PVE_TOOLS_CONF_DIR:-/etc/pve-tools}"
SYSTEMD_DIR="${PVE_TOOLS_SYSTEMD_DIR:-/etc/systemd/system}"
APT_HOOK_DIR="${PVE_TOOLS_APT_DIR:-/etc/apt/apt.conf.d}"

# 本地安装包目录；通过 <(curl ...) 或管道运行时为空，稍后自动下载
SRC_DIR=""
_script="${BASH_SOURCE[0]:-}"
if [ -n "$_script" ] && [ -f "$_script" ]; then
  SRC_DIR="$(cd "$(dirname "$_script")" && pwd)"
fi
_ONLINE_TMP=""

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

cleanup() {
  [ -n "$_ONLINE_TMP" ] && rm -rf "$_ONLINE_TMP" 2>/dev/null || true
}
trap cleanup EXIT

have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<EOF
$APP_NAME 安装器 v$VERSION

本地安装（以 root 执行）:
  ./install.sh                      安装到 $DEST_DIR（链接 $BIN_DIR/$APP_NAME）
  ./install.sh --prefix /opt        自定义安装根目录
  ./install.sh --uninstall          卸载（保留配置与备份）
  ./install.sh --status             查看安装状态

在线安装（以 root 执行，不下载仓库）:
  bash <(curl -fsSL https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_BRANCH/install.sh)
  curl -fsSL https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_BRANCH/install.sh | bash
  非 root 且系统有 sudo 时，可把 bash 换成 sudo bash

环境变量:
  PVE_TOOLS_INSTALL_DIR   安装目录
  PVE_TOOLS_BIN_DIR       可执行链接目录
  PVE_TOOLS_CONF_DIR      配置目录（默认 /etc/pve-tools）
  PVE_TOOLS_REPO_OWNER    在线仓库 owner（默认 $REPO_OWNER）
  PVE_TOOLS_REPO_NAME     在线仓库名（默认 $REPO_NAME）
  PVE_TOOLS_BRANCH        分支（默认 $REPO_BRANCH）
  PVE_TOOLS_ARCHIVE_URL   直接指定压缩包 URL 或本地路径（跳过 GitHub 拼接）
  PVE_TOOLS_RAW_BASE      逐文件下载的 raw 基地址（默认 GitHub raw）
  PVE_TOOLS_GH_PROXY      GitHub 加速前缀，如 https://ghfast.top/
  PVE_TOOLS_ARCHIVE_SHA256  可选，校验压缩包 SHA-256

示例:
  PVE_TOOLS_GH_PROXY=https://ghfast.top/ \\
    bash <(curl -fsSL https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_BRANCH/install.sh)
EOF
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "请使用 root 运行（sudo -i）"
}

# 下载到指定文件；支持 http(s)、本地路径、file://
download() {
  local url="$1" out="$2"
  if [ -f "$url" ]; then
    cp -f "$url" "$out" && return 0
  fi
  case "$url" in
    file://*)
      cp -f "${url#file://}" "$out" && return 0
      ;;
  esac
  if have curl; then
    curl -fsSL --connect-timeout 8 --max-time 45 --retry 1 -o "$out" "$url"
  elif have wget; then
    wget -q -T 20 -t 2 -O "$out" "$url"
  else
    return 1
  fi
}

verify_sha256() {
  local file="$1" actual="" tool=""
  [ -n "$ARCHIVE_SHA256" ] || return 0
  if have sha256sum; then
    actual="$(sha256sum "$file" | awk '{print $1}')"
  elif have shasum; then
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  else
    die "需要 sha256sum 或 shasum 才能校验 PVE_TOOLS_ARCHIVE_SHA256"
  fi
  [ "$actual" = "$ARCHIVE_SHA256" ] || die "压缩包 SHA-256 不匹配（期望 $ARCHIVE_SHA256，实际 $actual）"
  ok "压缩包校验通过"
}

# 无本地安装包时自动下载并解压，设置 SRC_DIR
# 从 raw.githubusercontent.com 逐文件下载（GitHub 归档被阻断时的回退）
download_raw_tree() {
  local base="${1%/}" dest="$2" manifest="$2/MANIFEST" line count=0
  download "$base/MANIFEST" "$manifest" || return 1
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
      '' | '#'*) continue ;;
    esac
    mkdir -p "$dest/$(dirname "$line")" || return 1
    if ! download "$base/$line" "$dest/$line"; then
      warn "逐文件下载失败：$line"
      return 1
    fi
    count=$((count + 1))
  done <"$manifest"
  rm -f "$manifest"
  [ "$count" -gt 0 ]
}

ensure_source() {
  if [ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/pve-tools" ] && [ -d "$SRC_DIR/lib" ]; then
    return 0
  fi
  if [ "$ACTION" != "install" ]; then
    die "在线模式仅支持安装；卸载/状态请使用已安装的 $APP_NAME config uninstall，或下载仓库后运行 install.sh"
  fi
  if [ ! -d "$ARCHIVE_URL" ] && ! have curl && ! have wget; then
    die "需要 curl 或 wget 下载安装包"
  fi

  _ONLINE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/$APP_NAME-install.XXXXXX")" || die "无法创建临时目录"
  local tarball="$_ONLINE_TMP/pkg.tar.gz" srcroot="" ok=0 raw_dest="$_ONLINE_TMP/raw"
  local base="https://github.com/$REPO_OWNER/$REPO_NAME/archive/refs/heads/$REPO_BRANCH.tar.gz"
  local -a urls=()
  if [ -n "$ARCHIVE_URL" ]; then
    urls=("$ARCHIVE_URL")
  elif [ -n "$GH_PROXY" ]; then
    urls=("${GH_PROXY%/}/$base" "$base")
  else
    urls=("$base")
  fi

  # 本地目录：直接作为安装源
  if [ -n "$ARCHIVE_URL" ] && [ -d "$ARCHIVE_URL" ]; then
    SRC_DIR="$(cd "$ARCHIVE_URL" && pwd)"
    return 0
  fi

  msg "未检测到本地安装包，开始在线安装"

  # 显式指定 raw 源时直接逐文件下载，避免无谓的归档超时（在线更新会传入此变量）
  if [ -z "$ARCHIVE_URL" ] && [ -n "$RAW_BASE" ]; then
    msg "使用 raw 源：$RAW_BASE"
    rm -rf "$raw_dest"
    if mkdir -p "$raw_dest" && download_raw_tree "$RAW_BASE" "$raw_dest"; then
      SRC_DIR="$raw_dest"
      ok=1
    fi
  fi

  local url
  if ((ok == 0)); then
    for url in "${urls[@]}"; do
      msg "下载：$url"
      if download "$url" "$tarball" && [ -s "$tarball" ]; then
        ok "下载完成（$(wc -c <"$tarball") 字节）"
        verify_sha256 "$tarball"
        ok=1
        break
      fi
      rm -f "$tarball"
    done
  fi

  # GitHub 归档被阻断时，回退到 raw 文件逐个下载
  if ((ok == 0)); then
    local raw_base rb
    local -a raws=()
    if [ -n "$RAW_BASE" ]; then
      raws=("$RAW_BASE")
    else
      raw_base="https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_BRANCH"
      raws=("$raw_base")
      if [ -n "$GH_PROXY" ]; then
        raws=("${GH_PROXY%/}/$raw_base" "$raw_base")
      fi
    fi
    for rb in "${raws[@]}"; do
      msg "归档下载不可用，尝试逐文件下载：$rb"
      rm -rf "$raw_dest"
      mkdir -p "$raw_dest" || continue
      if download_raw_tree "$rb" "$raw_dest"; then
        SRC_DIR="$raw_dest"
        ok=1
        break
      fi
    done
  fi
  ((ok == 1)) || die "下载失败：GitHub 归档与 raw 文件均不可达。可设置 PVE_TOOLS_GH_PROXY（如 https://ghfast.top/）或 PVE_TOOLS_ARCHIVE_URL 后重试"

  if [ -s "$tarball" ]; then
    have tar || die "需要 tar 解压安装包"
    mkdir -p "$_ONLINE_TMP/src" || die "无法创建解压目录"
    tar -xzf "$tarball" -C "$_ONLINE_TMP/src" || die "解压失败（不是有效的 tar.gz）"
    srcroot="$(find "$_ONLINE_TMP/src" -maxdepth 2 -type f -name pve-tools | head -n1)"
    [ -n "$srcroot" ] || die "安装包中未找到 pve-tools 入口"
    SRC_DIR="$(dirname "$srcroot")"
  fi
  [ -d "$SRC_DIR/modules" ] && [ -d "$SRC_DIR/lib" ] || die "安装包结构不完整（缺少 lib/ 或 modules/）"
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
  ensure_source
  check_sources

  if ! bash -c '[[ ${BASH_VERSINFO[0]} -gt 4 || (${BASH_VERSINFO[0]} -eq 4 && ${BASH_VERSINFO[1]} -ge 4) ]]'; then
    die "需要 bash >= 4.4"
  fi

  if [ -d "$DEST_DIR" ]; then
    local bak
    bak="${DEST_DIR}.bak.$(date +%Y%m%d-%H%M%S)"
    msg "检测到旧版本，备份到 $bak"
    cp -a "$DEST_DIR" "$bak" || die "备份旧版本失败"
    # 只保留最近 2 份安装备份：每次更新一份约 0.5M，不清理会无意义堆积
    local -a olds=()
    local old i
    while IFS= read -r old; do
      [ -n "$old" ] && olds+=("$old")
    done < <(ls -1d "${DEST_DIR}.bak."* 2>/dev/null | sort)
    if ((${#olds[@]} > 2)); then
      for ((i = 0; i < ${#olds[@]} - 2; i++)); do
        if rm -rf "${olds[$i]}" 2>/dev/null; then
          msg "已清理旧安装备份 ${olds[$i]}"
        fi
      done
    fi
  fi

  msg "安装到 $DEST_DIR"
  install -d -m 755 "$DEST_DIR" "$DEST_DIR/lib" "$DEST_DIR/modules" "$BIN_DIR" "$CONF_DIR" || die "创建目录失败"
  if [ "$SRC_DIR" = "$DEST_DIR" ]; then
    msg "安装源与目标相同，跳过文件复制"
  else
    install -m 755 "$SRC_DIR/pve-tools" "$DEST_DIR/pve-tools"
    install -m 644 "$SRC_DIR"/lib/*.sh "$DEST_DIR/lib/"
    install -m 644 "$SRC_DIR"/modules/*.sh "$DEST_DIR/modules/"
    [ -f "$SRC_DIR/install.sh" ] && install -m 755 "$SRC_DIR/install.sh" "$DEST_DIR/install.sh"
  fi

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
  if [ "$(id -u)" -eq 0 ]; then
    if [ -f "$DEST_DIR/install.sh" ]; then
      printf '  卸载：%s/install.sh --uninstall\n' "$DEST_DIR"
    else
      printf '  卸载：pve-tools config uninstall\n'
    fi
  else
    if [ -f "$DEST_DIR/install.sh" ]; then
      printf '  卸载：sudo %s/install.sh --uninstall\n' "$DEST_DIR"
    else
      printf '  卸载：sudo pve-tools config uninstall\n'
    fi
  fi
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
  # 仅删除本工具命名的 systemd 单元与 APT 钩子
  local unit
  for unit in $(systemctl list-unit-files 'pve-tools-*' --no-legend 2>/dev/null | awk '{print $1}'); do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "$SYSTEMD_DIR/$unit"
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
  rm -f "$APT_HOOK_DIR"/99pve-tools* 2>/dev/null || true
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
