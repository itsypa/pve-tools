#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/core.sh — pve-tools 核心运行时
# 负责：路径/常量、日志、权限、确认交互、命令执行、文件写入与备份、JSON、表格、配置读写。
# 约定：所有系统文件路径一律通过 pt_path 拼接，便于测试时使用 PVE_TOOLS_ROOT 重定向。
# shellcheck shell=bash

PT_NAME="${PT_NAME:-pve-tools}"
PT_VERSION="${PT_VERSION:-1.0.0}"

# 仓库根目录（pve-tools 可执行文件所在目录）
if [ -z "${PT_ROOT_DIR:-}" ]; then
  PT_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

# 运行时目录：均可通过环境变量覆盖（测试/便携场景）
PT_SYSCONF="${PVE_TOOLS_SYSCONF:-/etc/pve-tools}"
PT_LOGDIR="${PVE_TOOLS_LOGDIR:-/var/log/pve-tools}"
PT_BACKUPDIR="${PVE_TOOLS_BACKUPDIR:-/var/backups/pve-tools}"
PT_RUNDIR="${PVE_TOOLS_RUNDIR:-/run/pve-tools}"
PT_CONFIG="${PVE_TOOLS_CONFIG:-$PT_SYSCONF/config.conf}"
PT_STATE="${PVE_TOOLS_STATE:-$PT_SYSCONF/state.conf}"
PT_AUDIT_LOG="$PT_SYSCONF/audit.log"
PT_ROOT="${PVE_TOOLS_ROOT:-}"

# 运行开关（由入口脚本解析命令行后赋值）
PT_ASSUME_YES="${PT_ASSUME_YES:-0}"
PT_DRY_RUN="${PT_DRY_RUN:-0}"
PT_JSON="${PT_JSON:-0}"
PT_VERBOSE="${PT_VERBOSE:-0}"
PT_QUIET="${PT_QUIET:-0}"
PT_NO_COLOR="${PVE_TOOLS_NO_COLOR:-0}"
PT_OFFLINE="${PVE_TOOLS_OFFLINE:-0}"

PT_RUN_ID="${PT_RUN_ID:-}"
_pt_log_file=""
_pt_log_enabled=0
_pt_dirs_ready=0
_pt_tmpfiles=()

# ---------------------------------------------------------------------------
# 颜色（仅在 stderr 为终端时启用，避免污染管道与日志）
# ---------------------------------------------------------------------------
if [ -t 2 ] && [ "$PT_NO_COLOR" != "1" ] && [ "${TERM:-dumb}" != "dumb" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_MAGENTA=$'\033[35m'
  C_CYAN=$'\033[36m'
  C_WHITE=$'\033[97m'
  C_BG_RED=$'\033[41;97m'
else
  C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW=""
  C_BLUE="" C_MAGENTA="" C_CYAN="" C_WHITE="" C_BG_RED=""
fi

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
pt_path() { printf '%s%s' "$PT_ROOT" "$1"; }

have() { command -v "$1" >/dev/null 2>&1; }

is_tty() { [ -t 0 ] && [ -t 1 ]; }

now() { date '+%F %T'; }

# 生成短随机串
rand_id() {
  if have openssl; then openssl rand -hex 4; else
    printf '%04x%04x' "$RANDOM" "$RANDOM"
  fi
}

# 人类可读字节数
human_bytes() {
  local bytes=${1:-0}
  awk -v b="$bytes" 'BEGIN{
    split("B KB MB GB TB PB",u," "); i=1;
    while (b>=1024 && i<6) { b/=1024; i++ }
    printf (i==1 ? "%.0f%s" : "%.1f%s"), b, u[i]
  }'
}

# 秒 -> 人类可读
human_duration() {
  local s=${1:-0} d h m
  d=$((s / 86400)); s=$((s % 86400))
  h=$((s / 3600)); s=$((s % 3600))
  m=$((s / 60)); s=$((s % 60))
  if ((d > 0)); then printf '%dd%dh' "$d" "$h"
  elif ((h > 0)); then printf '%dh%dm' "$h" "$m"
  elif ((m > 0)); then printf '%dm%ds' "$m" "$s"
  else printf '%ds' "$s"; fi
}

# ---------------------------------------------------------------------------
# 目录与日志
# ---------------------------------------------------------------------------
ensure_dirs() {
  ((_pt_dirs_ready)) && return 0
  # 非 root 且目录不可写时保持静默，让调用方决定是否报错
  mkdir -p "$PT_SYSCONF" "$PT_LOGDIR" "$PT_BACKUPDIR" "$PT_RUNDIR" 2>/dev/null || true
  chmod 700 "$PT_SYSCONF" "$PT_BACKUPDIR" 2>/dev/null || true
  _pt_dirs_ready=1
}

log_init() {
  ((_pt_log_enabled)) && return 0
  ensure_dirs
  [ -n "$PT_RUN_ID" ] || PT_RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
  _pt_log_file="$PT_LOGDIR/$PT_RUN_ID.log"
  if : >"$_pt_log_file" 2>/dev/null; then
    _pt_log_enabled=1
  else
    _pt_log_file=""
  fi
}

_log() {
  local level="$1" color="$2"
  shift 2
  local msg="$*" line
  line="$(date '+%F %T') [$level] $msg"
  if ((_pt_log_enabled)) && [ -n "$_pt_log_file" ]; then
    printf '%s\n' "$line" >>"$_pt_log_file" 2>/dev/null || true
  fi
  if [ "$level" = "DEBUG" ] && ((!PT_VERBOSE)); then return 0; fi
  ((PT_QUIET)) && [ "$level" != "ERROR" ] && [ "$level" != "WARN" ] && return 0
  printf '%s%s%s\n' "$color" "$msg" "$C_RESET" >&2
}

info() { _log "INFO" "$C_CYAN" "[*] $*"; }
ok() {
  if ((PT_DRY_RUN)); then
    _log "OK" "$C_YELLOW" "[dry-run] $*"
  else
    _log "OK" "$C_GREEN" "[+] $*"
  fi
}
warn() { _log "WARN" "$C_YELLOW" "[!] $*"; }
error() { _log "ERROR" "$C_RED" "[x] $*"; }
debug() { _log "DEBUG" "$C_DIM" "[.] $*"; }
die() {
  error "$*"
  exit "${PT_EXIT_CODE:-1}"
}

# 审计：记录所有变更类操作，供事后追溯
audit() {
  local msg="$*"
  # 演练模式不写入审计记录（审计代表真实变更）
  if ((PT_DRY_RUN)); then
    debug "audit(dry-run 跳过): $msg"
    return 0
  fi
  ensure_dirs
  printf '%s\t%s\t%s\n' "$(now)" "${SUDO_USER:-root}" "$msg" >>"$PT_AUDIT_LOG" 2>/dev/null || true
  debug "audit: $msg"
}

# 初始化运行时（在真正执行命令前调用）
pt_init() {
  log_init
  ensure_dirs
  audit "run ${PT_NAME} ${PT_CMDLINE:-}"
}

# ---------------------------------------------------------------------------
# 权限与依赖
# ---------------------------------------------------------------------------
require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    die "需要 root 权限。请使用 root 登录，或执行：sudo -i 后重新运行。"
  fi
}

require_cmd() {
  local cmd="$1" hint="${2:-}"
  if ! have "$cmd"; then
    error "缺少命令：$cmd${hint:+（$hint）}"
    return 1
  fi
}

have_pve() { have pveversion || [ -f "$(pt_path /usr/share/perl5/PVE/API2/Nodes.pm)" ]; }

require_pve() {
  if ! have_pve; then
    die "未检测到 Proxmox VE 环境。本工具面向 PVE 7/8/9 宿主机运行。"
  fi
}

# 主要版本号：7 / 8 / 9
pve_major() {
  local v=""
  if have pveversion; then
    v="$(pveversion 2>/dev/null | head -n1 | sed -n 's#^pve-manager/\([0-9][0-9]*\)\..*#\1#p')"
  fi
  if [ -z "$v" ]; then
    v="$(debian_version_id | cut -d. -f1)"
  fi
  case "$v" in
    7 | 8 | 9) printf '%s' "$v" ;;
    *) printf '0' ;;
  esac
}

# 读取 os-release 字段
os_release_field() {
  local key="$1" file
  file="$(pt_path /etc/os-release)"
  [ -r "$file" ] || return 0
  awk -F= -v k="$key" '$1==k { gsub(/^"|"$/, "", $2); print $2; exit }' "$file"
}

debian_version_id() { os_release_field VERSION_ID; }

debian_codename() {
  local c
  c="$(os_release_field VERSION_CODENAME)"
  if [ -z "$c" ]; then
    case "$(pve_major)" in
      7) c="bullseye" ;;
      8) c="bookworm" ;;
      9) c="trixie" ;;
    esac
  fi
  printf '%s' "$c"
}

pve_arch() { dpkg --print-architecture 2>/dev/null || uname -m; }

# ---------------------------------------------------------------------------
# 交互
# ---------------------------------------------------------------------------
confirm() {
  local prompt="$1" default="${2:-n}" ans suffix
  if ((PT_ASSUME_YES)); then
    info "已自动确认：$prompt"
    return 0
  fi
  # 演练模式不做任何变更，无需确认
  if ((PT_DRY_RUN)); then return 0; fi
  if [ ! -t 0 ]; then
    warn "非交互模式（未使用 --yes），跳过：$prompt"
    return 1
  fi
  case "$default" in
    y | Y) suffix="[Y/n]" ;;
    *) suffix="[y/N]" ;;
  esac
  printf '%s%s%s %s ' "$C_BOLD" "$prompt" "$C_RESET" "$suffix" >&2
  read -r ans || ans=""
  ans="${ans:-$default}"
  case "$ans" in
    y | Y | yes | YES | Yes | 是 | 确定 | 好) return 0 ;;
    *) return 1 ;;
  esac
}

prompt_text() {
  local prompt="$1" default="${2:-}" ans
  if [ ! -t 0 ]; then
    printf '%s' "$default"
    return 0
  fi
  if [ -n "$default" ]; then
    printf '%s%s%s [%s]: ' "$C_BOLD" "$prompt" "$C_RESET" "$default" >&2
  else
    printf '%s%s%s: ' "$C_BOLD" "$prompt" "$C_RESET" >&2
  fi
  read -r ans || ans=""
  printf '%s' "${ans:-$default}"
}

prompt_required() {
  local prompt="$1" default="${2:-}" ans=""
  while [ -z "$ans" ]; do
    ans="$(prompt_text "$prompt" "$default")"
    if [ -z "$ans" ]; then
      warn "该项不能为空"
      [ -t 0 ] || return 1
    fi
  done
  printf '%s' "$ans"
}

prompt_secret() {
  local prompt="$1" ans=""
  if [ ! -t 0 ]; then return 1; fi
  printf '%s%s%s: ' "$C_BOLD" "$prompt" "$C_RESET" >&2
  read -rs ans || ans=""
  printf '\n' >&2
  printf '%s' "$ans"
}

# 非交互确认（用于 --yes 场景下的危险操作）
require_yes() {
  local what="$1"
  if ((PT_ASSUME_YES)) || [ -t 0 ]; then
    confirm "确认$what？" n
  else
    return 1
  fi
}

pause_enter() {
  if [ -t 0 ]; then
    printf '\n%s按回车返回菜单...%s' "$C_DIM" "$C_RESET" >&2
    read -r _ || true
    printf '\n' >&2
  fi
}

# ---------------------------------------------------------------------------
# 命令执行
# ---------------------------------------------------------------------------
# run：静默执行，失败时打印尾部输出；受 --dry-run 控制
run() {
  (( $# )) || return 0
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s %s\n' "$C_DIM" "$C_RESET" "$*" >&2
    return 0
  fi
  debug "exec: $*"
  local tmp rc
  tmp="$(mktemp "${TMPDIR:-/tmp}/$PT_NAME.XXXXXX" 2>/dev/null)" || tmp=""
  if [ -z "$tmp" ]; then
    "$@"
    return $?
  fi
  _pt_tmpfiles+=("$tmp")
  if "$@" >"$tmp" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  if [ -n "$_pt_log_file" ]; then cat "$tmp" >>"$_pt_log_file" 2>/dev/null || true; fi
  if ((rc != 0)); then
    error "命令失败（退出码 $rc）：$*"
    tail -n 15 "$tmp" >&2 2>/dev/null || true
  fi
  rm -f "$tmp"
  return "$rc"
}

# run_live：实时输出（用于 apt 等长任务），同时写日志
run_live() {
  (( $# )) || return 0
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s %s\n' "$C_DIM" "$C_RESET" "$*" >&2
    return 0
  fi
  debug "exec(live): $*"
  if [ -n "$_pt_log_file" ]; then
    "$@" 2>&1 | tee -a "$_pt_log_file"
    return "${PIPESTATUS[0]}"
  fi
  "$@"
}

# capture：执行命令并返回标准输出（自动写日志）
capture() {
  local out
  out="$("$@" 2>>"${_pt_log_file:-/dev/null}")"
  printf '%s' "$out"
}

# 判断命令是否存在并可执行
need_tool() {
  local cmd="$1" pkg="${2:-$1}"
  if have "$cmd"; then return 0; fi
  warn "缺少 $cmd"
  if confirm "是否安装软件包 $pkg？" y; then
    apt_install "$pkg" || return 1
    have "$cmd"
  else
    return 1
  fi
}

# ---------------------------------------------------------------------------
# APT / systemd
# ---------------------------------------------------------------------------
_pkg_installed() {
  have dpkg-query || return 1
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

apt_update() {
  run env DEBIAN_FRONTEND=noninteractive apt-get update -qq
}

apt_install() {
  (( $# )) || return 0
  local pkg missing=()
  for pkg in "$@"; do
    if _pkg_installed "$pkg"; then continue; fi
    if have "$pkg"; then continue; fi
    missing+=("$pkg")
  done
  if ((${#missing[@]} == 0)); then
    debug "依赖已满足：$*"
    return 0
  fi
  info "安装软件包：${missing[*]}"
  if ! run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"; then
    warn "直接安装失败，尝试先更新索引"
    apt_update || true
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || return 1
  fi
}

apt_remove() {
  (( $# )) || return 0
  info "卸载软件包：$*"
  run env DEBIAN_FRONTEND=noninteractive apt-get purge -y "$@"
}

service_active() { have systemctl && systemctl is-active --quiet "$1" 2>/dev/null; }

service_enabled() { have systemctl && systemctl is-enabled --quiet "$1" 2>/dev/null; }

service_restart() {
  have systemctl || return 0
  run systemctl restart "$1"
}

service_enable() {
  have systemctl || return 0
  run systemctl enable --now "$1"
}

systemd_available() { have systemctl && [ -d "$(pt_path /etc/systemd/system)" ]; }

# ---------------------------------------------------------------------------
# 文件操作（全部带备份 + dry-run）
# ---------------------------------------------------------------------------
backup_file() {
  local path="$1" dest
  [ -e "$path" ] || return 0
  ((PT_DRY_RUN)) && return 0
  ensure_dirs
  [ -n "$PT_RUN_ID" ] || PT_RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
  # 同一运行期内同一文件可能被多次备份，用序号目录避免覆盖
  _pt_backup_seq=$((${_pt_backup_seq:-0} + 1))
  dest="$PT_BACKUPDIR/$PT_RUN_ID/$_pt_backup_seq/${path#/}"
  if ! mkdir -p "$(dirname "$dest")" 2>/dev/null || ! cp -a "$path" "$dest" 2>/dev/null; then
    warn "无法备份 $path（继续操作，请自行留意）"
    return 1
  fi
  printf '%s\t%s\t%s\n' "$(now)" "$path" "$dest" >>"$PT_BACKUPDIR/$PT_RUN_ID/manifest.tsv"
  debug "备份 $path -> $dest"
}

# 列出当前运行期或历史备份
list_backups() {
  ensure_dirs
  local manifest
  for manifest in "$PT_BACKUPDIR"/*/manifest.tsv; do
    [ -f "$manifest" ] || continue
    awk -F'\t' -v d="$(basename "$(dirname "$manifest")")" '{printf "%s\t%s\n", d, $2}' "$manifest"
  done
}

# 恢复某个文件最近一次备份
restore_file() {
  local path="$1" manifest dest
  ensure_dirs
  dest=""
  # 倒序查找最后一次备份（按运行目录名排序）
  while IFS= read -r manifest; do
    [ -f "$manifest" ] || continue
    dest="$(awk -F'\t' -v p="$path" '$2==p {print $3}' "$manifest" | tail -n1)"
    if [ -n "$dest" ]; then break; fi
  done < <(ls -1d "$PT_BACKUPDIR"/*/manifest.tsv 2>/dev/null | sort -r)
  if [ -z "$dest" ] || [ ! -e "$dest" ]; then
    error "找不到 $path 的备份"
    return 1
  fi
  backup_file "$path" >/dev/null 2>&1 || true
  run cp -a "$dest" "$path" || return 1
  ok "已恢复 $path（来自 $dest）"
}

# 记录本次运行中“新建”的文件，恢复时按需删除
_pt_record_created() {
  local path="$1" dir
  [ -n "$PT_RUN_ID" ] || PT_RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
  dir="$PT_BACKUPDIR/$PT_RUN_ID"
  mkdir -p "$dir" 2>/dev/null || return 0
  # 即使本次只新建文件，也保留一个运行目录/清单，便于 restore 找到
  [ -f "$dir/manifest.tsv" ] || : >"$dir/manifest.tsv" 2>/dev/null || true
  printf '%s\n' "$path" >>"$dir/created.tsv" 2>/dev/null || true
}

write_file() {
  local path="$1" content="$2" mode="${3:-}" existed=0
  [ -e "$path" ] && existed=1
  if [ -f "$path" ]; then
    # 用哨兵 x 保留末尾换行，避免 $() 去尾导致误判
    if [ "$(cat "$path" 2>/dev/null; printf 'x')" = "${content}x" ]; then
      debug "内容无变化：$path"
      return 0
    fi
  fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 写入 %s（%s 字节）\n' "$C_DIM" "$C_RESET" "$path" "${#content}" >&2
    return 0
  fi
  if [ -e "$path" ]; then backup_file "$path" >/dev/null || true; fi
  mkdir -p "$(dirname "$path")" || {
    error "无法创建目录：$(dirname "$path")"
    return 1
  }
  if ! printf '%s' "$content" >"$path"; then
    error "写入失败：$path"
    return 1
  fi
  [ -n "$mode" ] && chmod "$mode" "$path" 2>/dev/null
  # 新建文件按系统惯例给 644：root 的 umask 若是 077，systemd/apt/www-data 等
  # 非 root 读者会直接读不到，故障表现往往与写入无关（如网页某个面板空白）
  if [ -z "$mode" ] && ((existed == 0)); then
    chmod 644 "$path" 2>/dev/null || true
  fi
  if ((existed == 0)); then
    _pt_record_created "$path"
  fi
  ok "已写入 $path"
}

# 确保文件中存在某整行（不存在则追加）
ensure_line() {
  local path="$1" line="$2"
  if [ -f "$path" ] && grep -qxF -- "$line" "$path" 2>/dev/null; then return 0; fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 向 %s 追加：%s\n' "$C_DIM" "$C_RESET" "$path" "$line" >&2
    return 0
  fi
  [ -e "$path" ] && backup_file "$path" >/dev/null || true
  mkdir -p "$(dirname "$path")" || return 1
  # 文件末尾无换行时先补一个
  if [ -s "$path" ] && [ -n "$(tail -c1 "$path" 2>/dev/null)" ]; then
    printf '\n' >>"$path"
  fi
  printf '%s\n' "$line" >>"$path" || return 1
  debug "追加行到 $path：$line"
}

# 删除匹配行（扩展正则）
remove_lines() {
  local path="$1" pattern="$2" tmp
  [ -f "$path" ] || return 0
  grep -qE -- "$pattern" "$path" 2>/dev/null || return 0
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 从 %s 删除匹配 /%s/\n' "$C_DIM" "$C_RESET" "$path" "$pattern" >&2
    return 0
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")" || return 1
  grep -vE -- "$pattern" "$path" >"$tmp" 2>/dev/null
  backup_file "$path" >/dev/null || true
  cat "$tmp" >"$path"
  rm -f "$tmp"
  ok "已更新 $path"
}

# sed -i 的安全包装
sed_inplace() {
  local path="$1" expr="$2"
  [ -f "$path" ] || return 1
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s sed -i %s %s\n' "$C_DIM" "$C_RESET" "$expr" "$path" >&2
    return 0
  fi
  backup_file "$path" >/dev/null || true
  sed -i -- "$expr" "$path"
}

# 受管块：在文件中用标记包裹一段内容，重复执行只保留一份
# managed_block <file> <name> <content>
managed_block() {
  local path="$1" name="$2" content="$3" begin end tmp mode owner
  begin="# >>> pve-tools:$name >>>"
  end="# <<< pve-tools:$name <<<"
  mkdir -p "$(dirname "$path")" || return 1
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")" || return 1
  if [ -f "$path" ]; then
    awk -v b="$begin" -v e="$end" '
      $0==b {skip=1; next}
      $0==e {skip=0; next}
      !skip {print}
    ' "$path" >"$tmp"
  fi
  {
    cat "$tmp"
    # 原文件末尾无换行时先补一个，避免块标记拼到上一行
    if [ -s "$tmp" ] && [ -n "$(tail -c1 "$tmp" 2>/dev/null)" ]; then
      printf '\n'
    fi
    printf '%s\n%s\n%s\n' "$begin" "$content" "$end"
  } >"$tmp.new" 2>/dev/null || {
    rm -f "$tmp" "$tmp.new"
    error "写入失败：$path"
    return 1
  }
  if [ -f "$path" ] && cmp -s "$tmp.new" "$path"; then
    rm -f "$tmp" "$tmp.new"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 更新受管块 %s（%s）\n' "$C_DIM" "$C_RESET" "$name" "$path" >&2
    rm -f "$tmp" "$tmp.new"
    return 0
  fi
  # 临时文件在 /tmp 按 umask 创建，直接覆盖会把原文件的 640/600 改掉
  # （PVE 网页端等以非 root 运行的服务会因此读不到配置）
  mode=""
  owner=""
  if [ -e "$path" ]; then
    mode="$(stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path" 2>/dev/null)"
    owner="$(stat -c '%u:%g' "$path" 2>/dev/null || stat -f '%u:%g' "$path" 2>/dev/null)"
    backup_file "$path" >/dev/null || true
  fi
  if ! mv -f "$tmp.new" "$path" 2>/dev/null; then
    # pmxcfs 或跨文件系统不支持 rename 时退回原地写入，保留 inode 与权限
    if ! cat "$tmp.new" >"$path"; then
      rm -f "$tmp" "$tmp.new"
      error "写入失败：$path"
      return 1
    fi
    rm -f "$tmp.new"
  fi
  # /etc/pve 下的文件是 root:www-data，/tmp 临时文件是 root:root，必须补回属主
  if [ -n "$owner" ]; then
    chown "$owner" "$path" 2>/dev/null || true
  fi
  if [ -n "$mode" ]; then
    chmod "$mode" "$path" 2>/dev/null || true
  else
    chmod 644 "$path" 2>/dev/null || true
  fi
  rm -f "$tmp"
  ok "已更新 $path（块 $name）"
}

# ---------------------------------------------------------------------------
# JSON
# ---------------------------------------------------------------------------
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

jstr() { printf '"%s": "%s"' "$(json_escape "$1")" "$(json_escape "$2")"; }
jnum() { printf '"%s": %s' "$(json_escape "$1")" "${2:-0}"; }
jbool() {
  local v="false"
  case "${2:-}" in 1 | true | yes | on) v="true" ;; esac
  printf '"%s": %s' "$(json_escape "$1")" "$v"
}

# ---------------------------------------------------------------------------
# 输出表格：输入为 TSV，首行为表头
# ---------------------------------------------------------------------------
print_table() {
  local data
  data="$(cat)"
  if [ -z "$data" ]; then return 0; fi
  if have column; then
    printf '%s\n' "$data" | column -t -s $'\t'
    return 0
  fi
  # 退化实现：按字节宽度对齐（中文可能略宽）
  printf '%s\n' "$data" | awk -F'\t' '
    { for (i=1; i<=NF; i++) { if (length($i) > w[i]) w[i]=length($i) } ; rows[NR]=$0; n=NF }
    END { for (r=1; r<=NR; r++) {
            split(rows[r], f, "\t"); line=""
            for (i=1; i<=n; i++) { line = line sprintf("%-" w[i] "s", f[i]); if (i<n) line = line "  " }
            print line } }'
}

# ---------------------------------------------------------------------------
# 配置/状态读写（key=value 纯文本，不 source，避免执行任意代码）
# config.conf：用户可调参数（阈值、目录、告警渠道等）
# state.conf ：工具自身运行状态（当前镜像、方案、SSH 加固状态等）
# ---------------------------------------------------------------------------
# 从指定文件读取键值；不存在的键返回默认值
kv_get() {
  local file="$1" key="$2" def="${3:-}" val=""
  if [ -f "$file" ]; then
    val="$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | tail -n1)"
  fi
  printf '%s' "${val:-$def}"
}

# 写入指定文件；保留其他键，值中的特殊字符不会破坏文件
kv_set() {
  local file="$1" key="$2" val="${3:-}" tmp
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 更新 %s：%s=%s\n' "$C_DIM" "$C_RESET" "$file" "$key" "$val" >&2
    return 0
  fi
  ensure_dirs
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  [ -f "$file" ] || : >"$file" 2>/dev/null || return 1
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")" || return 1
  # 用 awk 而非 sed：避免值中的 & | \ 被当成 sed 替换语法
  awk -v k="$key" -v v="$val" '
    $0 ~ ("^" k "=") { print k "=" v; found = 1; next }
    { print }
    END { if (!found) print k "=" v }
  ' "$file" >"$tmp" || {
    rm -f "$tmp"
    return 1
  }
  cat "$tmp" >"$file" || {
    rm -f "$tmp"
    return 1
  }
  chmod 600 "$file" 2>/dev/null || true
  rm -f "$tmp"
}

cfg_get() { kv_get "$PT_CONFIG" "$1" "${2:-}"; }

cfg_set() { kv_set "$PT_CONFIG" "$1" "${2:-}"; }

# 状态优先读 state.conf；兼容旧版本把状态写在 config.conf 的情况
state_get() {
  local key="$1" def="${2:-}" val=""
  val="$(kv_get "$PT_STATE" "$key" "")"
  if [ -z "$val" ]; then
    val="$(kv_get "$PT_CONFIG" "$key" "")"
  fi
  printf '%s' "${val:-$def}"
}

state_set() { kv_set "$PT_STATE" "$1" "${2:-}"; }

# ---------------------------------------------------------------------------
# 杂项
# ---------------------------------------------------------------------------
cleanup_tmp() {
  local f
  for f in "${_pt_tmpfiles[@]:-}"; do
    [ -n "$f" ] && rm -f "$f" 2>/dev/null || true
  done
  _pt_tmpfiles=()
}

pt_cleanup() {
  cleanup_tmp
}

# 以 root 运行时加进程锁，避免两个实例同时改配置
pt_lock() {
  ensure_dirs
  have flock || return 0
  exec 9>"$PT_RUNDIR/lock" 2>/dev/null || return 0
  if ! flock -n 9; then
    die "已有另一个 pve-tools 实例正在运行（锁：$PT_RUNDIR/lock）"
  fi
}

# 判断字符串是否在列表中
in_list() {
  local needle="$1" item
  shift
  for item in "$@"; do [ "$item" = "$needle" ] && return 0; done
  return 1
}

# 读取命令的第一行输出
first_line() {
  "$@" 2>/dev/null | head -n1
}

# 在 root shell 中执行（用于 hooks/定时任务）
quote_cmd() {
  local out="" a
  for a in "$@"; do out+=" $(printf '%q' "$a")"; done
  printf '%s' "${out# }"
}
