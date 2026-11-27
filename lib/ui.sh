#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/ui.sh — 终端界面组件与菜单
# shellcheck shell=bash

ui_clear() {
  if [ -t 1 ] && [ -z "${PVE_TOOLS_NO_CLEAR:-}" ]; then
    printf '\033[H\033[2J'
  fi
}

ui_banner() {
  local ver="${1:-$PT_VERSION}"
  printf '\n%s  pve-tools v%s  ·  Proxmox VE 全能运维工具箱%s\n' \
    "${C_BOLD}${C_CYAN}" "$ver" "$C_RESET"
  printf '%s  ------------------------------------------------------------%s\n' "$C_DIM" "$C_RESET"
}

ui_title() {
  printf '\n%s== %s ==%s\n' "${C_BOLD}${C_CYAN}" "$*" "$C_RESET"
}

ui_section() {
  printf '\n%s-- %s --%s\n' "${C_BOLD}${C_WHITE}" "$*" "$C_RESET"
}

ui_hr() { printf '%s------------------------------------------------------------%s\n' "$C_DIM" "$C_RESET"; }

ui_kv() {
  local key="$1" val="$2"
  printf '  %s%-14s%s %s\n' "$C_DIM" "$key" "$C_RESET" "$val"
}

ui_note() {
  printf '  %s%s%s\n' "$C_DIM" "$*" "$C_RESET"
}

ui_warn_box() {
  printf '\n%s %s %s\n' "$C_BG_RED" "$*" "$C_RESET" >&2
}

status_badge() {
  case "$1" in
    running | online | active | OK | PASS | ok | up) printf '%s%s%s' "$C_GREEN" "${1}" "$C_RESET" ;;
    stopped | offline | inactive | FAIL | failed | down | dead) printf '%s%s%s' "$C_RED" "${1}" "$C_RESET" ;;
    paused | degraded | WARN | warning | unknown) printf '%s%s%s' "$C_YELLOW" "${1}" "$C_RESET" ;;
    *) printf '%s%s%s' "$C_DIM" "${1:-?}" "$C_RESET" ;;
  esac
}

# 菜单：menu_choice "标题" "key|标签" "key|标签" ...
# 结果写入 MENU_KEY、MENU_LABEL；直接回车返回 q
menu_choice() {
  local title="$1"
  shift
  local -a specs=("$@")
  local i=1 spec key label ans choice=""
  MENU_KEY="q"
  MENU_LABEL="返回"
  printf '\n%s%s%s\n' "${C_BOLD}${C_CYAN}" "$title" "$C_RESET"
  for spec in "${specs[@]}"; do
    key="${spec%%|*}"
    label="${spec#*|}"
    # 统一显示序号，避免镜像站等非数字键显示为 tuna/ustc 这类简称
    printf '  %s%2s)%s %s\n' "$C_BOLD$C_WHITE" "$i" "$C_RESET" "$label"
    i=$((i + 1))
  done
  printf '  %s%2s)%s %s\n' "$C_BOLD$C_WHITE" "q" "$C_RESET" "返回上一级"
  printf '\n请选择: '
  if ! read -r ans; then ans="q"; fi
  ans="$(printf '%s' "$ans" | tr -d '[:space:]')"
  if [ -z "$ans" ]; then ans="q"; fi
  # 支持顺序号与键值
  i=1
  for spec in "${specs[@]}"; do
    key="${spec%%|*}"
    label="${spec#*|}"
    if [ "$ans" = "$key" ] || [ "$ans" = "$i" ]; then
      choice="$key"
      MENU_LABEL="$label"
      break
    fi
    i=$((i + 1))
  done
  if [ -z "$choice" ]; then
    case "$ans" in
      q | Q | quit | exit | 返回 | 0) MENU_KEY="q" ;;
      *)
        warn "无效选择：$ans"
        MENU_KEY=""
        MENU_LABEL=""
        ;;
    esac
    return 0
  fi
  MENU_KEY="$choice"
}

# 子菜单循环封装：run_menu_loop <module> <title> <handler...>
# 每个 handler 是一个函数名，接收 key 作为 $1，返回 0 继续，返回 1 结束循环
# 这里仅提供通用循环，具体菜单仍由各模块实现，以保留自定义性。

# 读取多选（逗号/空格分隔），结果写入 SELECTED 数组
ui_multiselect() {
  local prompt="$1" ans
  SELECTED=()
  ans="$(prompt_text "$prompt（空格或逗号分隔，回车取消）" "")"
  [ -z "$ans" ] && return 1
  ans="${ans//,/ }"
  # shellcheck disable=SC2206
  SELECTED=($ans)
  ((${#SELECTED[@]} > 0))
}

# 分区/进度提示
ui_step() { printf '\n%s>>> %s%s\n' "${C_BOLD}${C_BLUE}" "$*" "$C_RESET"; }

ui_done() { printf '%s[完成]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }

