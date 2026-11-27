#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/network.sh — 网络管理
# 覆盖：网桥、VLAN、Bond、MTU、DNS、IPv6、PVE 防火墙，以及带自动回滚的配置应用。
# shellcheck shell=bash

NET_IF_FILE="$(pt_path /etc/network/interfaces)"
NET_FW_FILE="$(pt_path /etc/pve/firewall/cluster.fw)"
NET_PENDING="$(pt_path /run/pve-tools/net-pending)"
NET_BACKUP="$(pt_path /run/pve-tools/net-backup.interfaces)"
NET_ROLLBACK_SCRIPT="$(pt_path /usr/local/lib/pve-tools/net-rollback.sh)"
NET_ROLLBACK_UNIT="pve-tools-net-rollback"

# ---------------------------------------------------------------------------
# 渲染函数（纯函数，便于测试）
# ---------------------------------------------------------------------------
# net_render_bridge 名称 端口 地址(dhcp/none/CIDR) 网关(-) VLAN感知(0/1) MTU(-)
net_render_bridge() {
  local name="$1" ports="$2" addr="$3" gw="$4" vlan="$5" mtu="$6"
  printf 'auto %s\n' "$name"
  case "$addr" in
    dhcp) printf 'iface %s inet dhcp\n' "$name" ;;
    none) printf 'iface %s inet manual\n' "$name" ;;
    *) printf 'iface %s inet static\n    address %s\n' "$name" "$addr" ;;
  esac
  [ "$gw" != "-" ] && [ -n "$gw" ] && printf '    gateway %s\n' "$gw"
  if [ "$ports" != "none" ] && [ -n "$ports" ]; then
    printf '    bridge-ports %s\n' "$ports"
  fi
  printf '    bridge-stp off\n    bridge-fd 0\n'
  if [ "$vlan" = "1" ]; then
    printf '    bridge-vlan-aware yes\n    bridge-vids 2-4094\n'
  fi
  [ "$mtu" != "-" ] && [ -n "$mtu" ] && printf '    mtu %s\n' "$mtu"
  return 0
}

net_render_bond() {
  local name="$1" slaves="$2" mode="$3" hash="$4"
  printf 'auto %s\niface %s inet manual\n    bond-slaves %s\n    bond-miimon 100\n    bond-mode %s\n' \
    "$name" "$name" "$slaves" "$mode"
  [ -n "$hash" ] && [ "$hash" != "-" ] && printf '    bond-xmit-hash-policy %s\n' "$hash"
  return 0
}

net_render_vlan() {
  local parent="$1" vid="$2" addr="$3"
  local name="${parent}.${vid}"
  printf 'auto %s\n' "$name"
  case "$addr" in
    dhcp) printf 'iface %s inet dhcp\n' "$name" ;;
    none | manual) printf 'iface %s inet manual\n' "$name" ;;
    *) printf 'iface %s inet static\n    address %s\n' "$name" "$addr" ;;
  esac
  printf '    vlan-raw-device %s\n' "$parent"
  return 0
}

# ---------------------------------------------------------------------------
# 文件与查询
# ---------------------------------------------------------------------------
net_iface_exists() {
  local iface="$1"
  [ -f "$NET_IF_FILE" ] || return 1
  awk -v n="$iface" '
    $1=="auto" || $1=="iface" || $1 ~ /^allow-/ {
      for (i=2; i<=NF; i++) if ($i==n) found=1
    }
    END { exit(found ? 0 : 1) }
  ' "$NET_IF_FILE"
}

net_iface_stanza() {
  local iface="$1"
  awk -v n="$iface" '
    $0 ~ "^[[:space:]]*iface[[:space:]]+" n "[[:space:]]" {p=1}
    p {print}
    p && /^[[:space:]]*$/ {exit}
  ' "$NET_IF_FILE" 2>/dev/null
}

net_ip_addrs() { ip -br addr show 2>/dev/null; }

net_default_route() { ip route show default 2>/dev/null | head -n1; }

net_dns_servers() {
  [ -f "$(pt_path /etc/resolv.conf)" ] || return 0
  awk '/^nameserver/{print $2}' "$(pt_path /etc/resolv.conf)" | paste -sd' ' -
}

net_bridge_ports() {
  have bridge && bridge link show 2>/dev/null | sed 's/^[0-9]*: //' | cut -d: -f1 | paste -sd' ' -
}

net_apply_cmd() {
  if have ifreload; then
    run ifreload -a
  elif have ifup; then
    run ifup -a --force
  else
    run systemctl restart networking
  fi
}

net_validate() {
  # ifupdown2 的 ifquery --check 在不同版本行为不一致，实际校验交给 ifreload
  return 0
}

net_status() {
  if ((PT_JSON)); then
    printf '{"interfaces_file":"%s","default_route":"%s","dns":"%s","firewall":%s,"pending_changes":%s}\n' \
      "$(json_escape "$NET_IF_FILE")" "$(json_escape "$(net_default_route)")" \
      "$(json_escape "$(net_dns_servers)")" \
      "$(grep -qE '^[[:space:]]*enable:[[:space:]]*1' "$NET_FW_FILE" 2>/dev/null && echo true || echo false)" \
      "$([ -f "${NET_IF_FILE}.new" ] && echo true || echo false)"
    return 0
  fi
  ui_section "接口与地址"
  net_ip_addrs | sed 's/^/  /'
  ui_section "默认路由"
  printf '  %s\n' "$(net_default_route)"
  ui_section "DNS"
  printf '  %s\n' "$(net_dns_servers)"
  ui_section "网桥端口"
  printf '  %s\n' "$(net_bridge_ports)"
  ui_section "防火墙"
  ui_kv "配置文件" "$NET_FW_FILE"
  if [ -f "$NET_FW_FILE" ]; then
    ui_kv "启用" "$(grep -E '^[[:space:]]*enable:' "$NET_FW_FILE" | head -n1 | awk '{print $2}')"
  else
    ui_note "未配置（PVE 防火墙默认关闭）"
  fi
  if [ -f "$NET_IF_FILE" ]; then
    local perm
    perm="$(stat -c '%A' "$NET_IF_FILE" 2>/dev/null)"
    ui_section "$NET_IF_FILE"
    ui_kv "文件权限" "${perm:-未知}"
    case "$perm" in
      ????????r*) ;;
      "") ;;
      *)
        ui_note "注意：www-data 读不到该文件时 PVE 网页「节点 → 网络」会显示为空，可用 chmod 644 修复"
        ;;
    esac
    if [ -f "${NET_IF_FILE}.new" ]; then
      ui_note "注意：存在 ${NET_IF_FILE}.new（网页上有未应用的改动），修改前请先应用或回滚"
    fi
    sed 's/^/  /' "$NET_IF_FILE" | head -n 80
  fi
}

net_show_iface() {
  local iface="${1:-}"
  if [ -n "$iface" ]; then
    printf '  %s\n' "$(net_iface_stanza "$iface")"
    ip addr show "$iface" 2>/dev/null | sed 's/^/  /'
    ethtool "$iface" 2>/dev/null | grep -E 'Speed|Duplex|Link detected' | sed 's/^/  /'
  else
    net_ip_addrs
  fi
}

# ---------------------------------------------------------------------------
# 写配置
# ---------------------------------------------------------------------------
# PVE 网页端由 pveproxy（www-data）读取 interfaces 来渲染「节点 → 网络」面板；
# 文件一旦是 600，Web 端解析出空配置、面板变空，而 root 下的 ifreload/pvesh 一切正常。
net_fix_perm() {
  [ -f "$NET_IF_FILE" ] || return 0
  ((PT_DRY_RUN)) && return 0
  local mode
  mode="$(stat -c '%a' "$NET_IF_FILE" 2>/dev/null || stat -f '%Lp' "$NET_IF_FILE" 2>/dev/null)"
  [ -n "$mode" ] || return 0
  [ "$mode" = "644" ] && return 0
  if chmod 644 "$NET_IF_FILE" 2>/dev/null; then
    debug "已把 $NET_IF_FILE 的权限从 $mode 修正为 644（PVE Web 端需要可读）"
  fi
  return 0
}

# PVE 会把网页上「尚未应用」的网络改动写到 interfaces.new，并优先读取它。
# 此时直接改 interfaces 会被 PVE 忽略，应用/回滚 pending 后还会被整份覆盖。
net_check_pending() {
  [ -f "${NET_IF_FILE}.new" ] || return 0
  error "检测到 ${NET_IF_FILE}.new：PVE 网页上有尚未应用的网络改动"
  ui_note "请先在网页「节点 → 网络」里应用或回滚这些改动，再修改网络配置"
  return 1
}

net_write_stanza() {
  local name="$1" content="$2"
  net_check_pending || return 1
  managed_block "$NET_IF_FILE" "net-${name}" "$content" || return 1
  net_fix_perm
}

net_remove_stanza() {
  local name="$1" tmp
  net_check_pending || return 1
  if ! grep -q "pve-tools:net-${name}" "$NET_IF_FILE" 2>/dev/null; then
    warn "未找到由本工具管理的接口 $name"
    return 1
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")"
  awk -v b="# >>> pve-tools:net-${name} >>>" -v e="# <<< pve-tools:net-${name} <<<" '
    $0==b {skip=1; next} $0==e {skip=0; next} !skip {print}
  ' "$NET_IF_FILE" >"$tmp"
  if ((PT_DRY_RUN)); then
    rm -f "$tmp"
    printf '  %s[dry-run]%s 从 %s 移除 %s\n' "$C_DIM" "$C_RESET" "$NET_IF_FILE" "$name" >&2
    return 0
  fi
  backup_file "$NET_IF_FILE" >/dev/null || true
  mv "$tmp" "$NET_IF_FILE"
  # mktemp 建的是 600，直接 mv 过来会让 PVE Web 端读不到，必须补回 644
  net_fix_perm
  ok "已从配置中移除 $name"
}

net_bridge_add() {
  local name="" ports="none" addr="none" gw="-" vlan=0 mtu="-"
  while (( $# )); do
    case "$1" in
      --ports) shift; ports="${1:-none}" ;;
      --address) shift; addr="${1:-none}" ;;
      --gateway) shift; gw="${1:--}" ;;
      --vlan-aware) vlan=1 ;;
      --mtu) shift; mtu="${1:--}" ;;
      -*) die "未知参数：$1" ;;
      *) name="$1" ;;
    esac
    shift
  done
  if [ -z "$name" ]; then
    name="$(prompt_required "网桥名称" "vmbr1")"
    ports="$(prompt_text "桥接物理端口（空格分隔，none 表示内部桥）" "none")"
    addr="$(prompt_text "IPv4 地址（CIDR / dhcp / none）" "none")"
    if [ "$addr" != "none" ] && [ "$addr" != "dhcp" ]; then
      gw="$(prompt_text "网关（留空跳过）" "")"
      [ -z "$gw" ] && gw="-"
    fi
    confirm "是否启用 VLAN 感知？" y && vlan=1
  fi
  [[ "$name" =~ ^[a-zA-Z][a-zA-Z0-9_.-]{1,14}$ ]] || die "网桥名称不合法：$name"
  if net_iface_exists "$name"; then
    die "接口 $name 已存在，请先移除或换名"
  fi
  local content
  content="$(net_render_bridge "$name" "$ports" "$addr" "$gw" "$vlan" "$mtu")"
  ui_section "将写入的配置"
  printf '%s\n' "$content" | sed 's/^/  /'
  confirm "写入 $NET_IF_FILE？" y || return 0
  net_write_stanza "$name" "$content" || return 1
  ok "已写入 $name（执行 network apply 生效）"
  audit "network bridge add $name ports=$ports addr=$addr"
}

net_bridge_del() {
  local name="$1" risky=0 typed
  [ -n "$name" ] || die "用法：network bridge del <名称>"
  # 管理网桥/默认路由所在的网桥，删除后 apply 会直接失联，要求输入名称确认
  if [ "$name" = "vmbr0" ]; then risky=1; fi
  if ip route show default 2>/dev/null | grep -qE "dev[[:space:]]+${name}([[:space:]]|$)"; then
    risky=1
  fi
  if ((risky)); then
    ui_warn_box "网桥 $name 可能承载默认路由/管理地址，删除并应用后会导致失联"
    typed="$(prompt_required "请输入网桥名称 $name 确认删除" "")" || return 1
    if [ "$typed" != "$name" ]; then
      warn "输入不匹配，已取消"
      return 1
    fi
  fi
  confirm "删除网桥 $name 的配置？" n || return 0
  net_remove_stanza "$name"
  audit "network bridge del $name"
}

net_bond_add() {
  local name="" mode="802.3ad" hash="layer3+4"
  local -a slaves=()
  while (( $# )); do
    case "$1" in
      --mode) shift; mode="${1:-802.3ad}" ;;
      --hash) shift; hash="${1:-}" ;;
      -*) die "未知参数：$1" ;;
      *)
        if [ -z "$name" ]; then name="$1"; else slaves+=("$1"); fi
        ;;
    esac
    shift
  done
  if [ -z "$name" ] || ((${#slaves[@]} == 0)); then
    name="$(prompt_required "Bond 名称" "bond0")"
    read -ra slaves <<<"$(prompt_required "成员网卡（空格分隔）" "eth0 eth1")"
    mode="$(prompt_text "模式（802.3ad/active-backup/balance-rr）" "802.3ad")"
  fi
  local slave
  for slave in "${slaves[@]}"; do
    ip link show "$slave" >/dev/null 2>&1 || warn "系统中未找到网卡 $slave"
  done
  if net_iface_exists "$name"; then die "接口 $name 已存在"; fi
  local content
  content="$(net_render_bond "$name" "${slaves[*]}" "$mode" "$hash")"
  ui_section "将写入的配置"
  printf '%s\n' "$content" | sed 's/^/  /'
  confirm "写入 bond 配置？" y || return 0
  net_write_stanza "$name" "$content" || return 1
  ok "已写入 $name，可再创建网桥并指定 --ports $name"
  audit "network bond add $name slaves=${slaves[*]} mode=$mode"
}

net_vlan_add() {
  local parent="${1:-}" vid="${2:-}" addr="${3:-none}"
  if [ -z "$parent" ] || [ -z "$vid" ]; then
    parent="$(prompt_required "父接口（如 eth0）")"
    vid="$(prompt_required "VLAN ID")"
    addr="$(prompt_text "地址（CIDR/dhcp/none）" "none")"
  fi
  [[ "$vid" =~ ^[0-9]+$ ]] && [ "$vid" -ge 1 ] && [ "$vid" -le 4094 ] || die "VLAN ID 必须在 1-4094"
  local name="${parent}.${vid}"
  if net_iface_exists "$name"; then die "接口 $name 已存在"; fi
  local content
  content="$(net_render_vlan "$parent" "$vid" "$addr")"
  ui_section "将写入的配置"
  printf '%s\n' "$content" | sed 's/^/  /'
  confirm "写入 VLAN 配置？" y || return 0
  net_write_stanza "$name" "$content" || return 1
  ok "已写入 $name"
  audit "network vlan add $name"
}

net_mtu_set() {
  local iface="${1:-}" mtu="${2:-}"
  net_check_pending || return 1
  if [ -z "$iface" ] || [ -z "$mtu" ]; then
    iface="$(prompt_required "接口名称")"
    mtu="$(prompt_required "MTU（如 9000）")"
  fi
  [[ "$mtu" =~ ^[0-9]+$ ]] && [ "$mtu" -ge 576 ] && [ "$mtu" -le 65535 ] || die "MTU 非法"
  local stanza
  stanza="$(net_iface_stanza "$iface")"
  [ -n "$stanza" ] || die "在 $NET_IF_FILE 中找不到 $iface"
  confirm "将 $iface 的 MTU 设置为 $mtu？" y || return 0
  sed_inplace "$NET_IF_FILE" "/^[[:space:]]*iface[[:space:]]\\+${iface}[[:space:]]/,/^[[:space:]]*$/ {/^[[:space:]]*mtu[[:space:]]/d}"
  sed_inplace "$NET_IF_FILE" "/^[[:space:]]*iface[[:space:]]\\+${iface}[[:space:]]/a\\    mtu ${mtu}"
  ok "已更新 $iface 的 MTU（apply 后生效）"
}

# ---------------------------------------------------------------------------
# 应用与自动回滚
# ---------------------------------------------------------------------------
net_schedule_rollback() {
  local timeout="$1"
  mkdir -p "$(dirname "$NET_PENDING")" "$(dirname "$NET_ROLLBACK_SCRIPT")" 2>/dev/null || true
  cp -a "$NET_IF_FILE" "$NET_BACKUP" 2>/dev/null || true
  : >"$NET_PENDING"
  write_file "$NET_ROLLBACK_SCRIPT" "#!/bin/sh
# 由 pve-tools 生成：网络配置超时未确认则回滚
[ -f '$NET_PENDING' ] || exit 0
if [ -f '$NET_BACKUP' ]; then
  cp -a '$NET_BACKUP' '$NET_IF_FILE'
fi
if command -v ifreload >/dev/null 2>&1; then
  ifreload -a >/dev/null 2>&1 || true
else
  systemctl restart networking >/dev/null 2>&1 || true
fi
rm -f '$NET_PENDING' '$NET_BACKUP'
logger -t pve-tools 'network configuration rolled back after ${timeout}s' 2>/dev/null || true
" 755 || true

  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 安排 %s 秒后回滚\n' "$C_DIM" "$C_RESET" "$timeout" >&2
    return 0
  fi
  if have systemd-run; then
    systemctl stop "$NET_ROLLBACK_UNIT.timer" "$NET_ROLLBACK_UNIT.service" >/dev/null 2>&1 || true
    systemd-run --unit="$NET_ROLLBACK_UNIT" --on-active="${timeout}s" --collect \
      /bin/sh "$NET_ROLLBACK_SCRIPT" >/dev/null 2>&1 ||
      warn "无法创建回滚定时器，请手动确认网络可用"
  else
    nohup /bin/sh -c "sleep $timeout; /bin/sh '$NET_ROLLBACK_SCRIPT'" >/dev/null 2>&1 &
  fi
  info "已安排 $timeout 秒后自动回滚（除非确认保留）"
}

net_confirm_keep() {
  rm -f "$NET_PENDING" "$NET_BACKUP"
  if have systemctl; then
    systemctl stop "$NET_ROLLBACK_UNIT.timer" "$NET_ROLLBACK_UNIT.service" >/dev/null 2>&1 || true
  fi
  ok "网络配置已保留"
  audit "network apply keep"
}

net_apply() {
  local timeout=120 keep=0
  while (( $# )); do
    case "$1" in
      --timeout) shift; timeout="${1:-120}" ;;
      --keep) keep=1 ;;
      *) ;;
    esac
    shift
  done
  [ -f "$NET_IF_FILE" ] || die "找不到 $NET_IF_FILE"
  # 有 pending 改动时 ifreload 加载的不是网页上那份配置，先让用户处理掉
  net_check_pending || return 1
  ui_section "应用网络配置"
  ui_note "$NET_IF_FILE 将被重新加载，SSH 连接可能短暂中断"
  confirm "确认应用？" y || return 0
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s ifreload -a\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi

  # 先保留一份可回滚副本
  mkdir -p "$(dirname "$NET_BACKUP")" 2>/dev/null || true
  cp -a "$NET_IF_FILE" "$NET_BACKUP" 2>/dev/null || true

  if net_apply_cmd; then
    net_fix_perm
    ok "网络配置已加载"
  else
    error "应用失败，立即回滚"
    if [ -f "$NET_BACKUP" ]; then
      cp -a "$NET_BACKUP" "$NET_IF_FILE"
      net_fix_perm
      net_apply_cmd || warn "回滚命令也失败，请通过控制台检查"
    fi
    return 1
  fi

  net_schedule_rollback "$timeout"
  if ((keep)) || ((PT_ASSUME_YES)); then
    net_confirm_keep
    return 0
  fi
  if [ -t 0 ]; then
    printf '\n%s网络已切换。请在 %s 秒内按回车确认保留，否则自动回滚。%s\n' "$C_BOLD" "$timeout" "$C_RESET"
    if read -r -t "$timeout" _; then
      net_confirm_keep
      return 0
    fi
    warn "未确认，执行回滚"
    /bin/sh "$NET_ROLLBACK_SCRIPT" || true
    return 1
  fi
  # 非交互且未指定 --keep：保留（回滚定时器仍生效，可再次运行 apply --keep）
  warn "非交互模式：若连接正常请执行 pve-tools network confirm 取消回滚"
}

net_confirm() { net_confirm_keep; }

# ---------------------------------------------------------------------------
# DNS / IPv6
# ---------------------------------------------------------------------------
net_dns_set() {
  local -a servers=("$@")
  if ((${#servers[@]} == 0)); then
    servers=("223.5.5.5" "119.29.29.29")
    local input
    input="$(prompt_text "DNS 服务器（空格分隔）" "${servers[*]}")"
    read -ra servers <<<"$input"
  fi
  local s content="# 由 pve-tools 生成
"
  for s in "${servers[@]}"; do
    [[ "$s" =~ ^[0-9a-fA-F:.]+$ ]] || die "非法 DNS 地址：$s"
    content+="nameserver $s
"
  done
  confirm "写入 DNS 配置：${servers[*]}？" y || return 0
  # systemd-resolved 场景下 resolv.conf 是符号链接，写进去会被运行时状态覆盖
  if [ -L "$(pt_path /etc/resolv.conf)" ]; then
    warn "/etc/resolv.conf 是符号链接（$(readlink "$(pt_path /etc/resolv.conf)" 2>/dev/null)），systemd-resolved 可能覆盖本次写入"
  fi
  write_file "$(pt_path /etc/resolv.conf)" "$content" || return 1
  ok "DNS 已更新"
  audit "network dns ${servers[*]}"
}

net_ipv6_set() {
  local mode="${1:-off}"
  local file
  file="$(pt_path /etc/sysctl.d/99-pve-tools-ipv6.conf)"
  case "$mode" in
    off | on) ;;
    *) die "用法：network ipv6 off|on" ;;
  esac
  if [ "$mode" = "off" ]; then
    write_file "$file" "# 由 pve-tools 生成：禁用 IPv6
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 0
" || return 1
  else
    write_file "$file" "# 由 pve-tools 生成：启用 IPv6
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.default.disable_ipv6 = 0
net.ipv6.conf.lo.disable_ipv6 = 0
" || return 1
  fi
  if ! ((PT_DRY_RUN)); then run sysctl --system >/dev/null 2>&1 || true; fi
  ok "IPv6 已${mode/off/禁用}${mode/on/启用}"
  audit "network ipv6 $mode"
}

# ---------------------------------------------------------------------------
# 防火墙
# ---------------------------------------------------------------------------
net_fw_status() {
  if [ -f "$NET_FW_FILE" ]; then
    grep -E '^[[:space:]]*(enable|policy_in|policy_out):' "$NET_FW_FILE" | sed 's/^/  /'
  else
    ui_note "未创建 $NET_FW_FILE"
  fi
  if have pve-firewall; then
    pve-firewall status 2>/dev/null | sed 's/^/  /'
  fi
}

net_fw_ensure_file() {
  if [ -f "$NET_FW_FILE" ]; then return 0; fi
  write_file "$NET_FW_FILE" "[OPTIONS]
enable: 0
policy_in: DROP
policy_out: ACCEPT

[RULES]
# 由 pve-tools 添加的基础规则
IN ACCEPT -p tcp -dport 22 -log nolog # SSH
IN ACCEPT -p tcp -dport 8006 -log nolog # PVE Web UI
" || return 1
}

net_fw_set_enable() {
  local val="$1"
  net_fw_ensure_file || return 1
  if grep -qE '^[[:space:]]*enable:' "$NET_FW_FILE"; then
    sed_inplace "$NET_FW_FILE" "s/^[[:space:]]*enable:.*/enable: ${val}/"
  else
    sed_inplace "$NET_FW_FILE" "0,/^\[OPTIONS\]/s//[OPTIONS]\nenable: ${val}/"
  fi
  if ! ((PT_DRY_RUN)); then
    run pve-firewall compile >/dev/null 2>&1 || true
    run systemctl restart pve-firewall || return 1
  fi
}

net_fw_enable() {
  ui_warn_box "启用防火墙前请确认 SSH(22) 与 Web(8006) 已放行，否则可能失联"
  confirm "确认启用 PVE 防火墙？" n || return 0
  net_fw_set_enable 1 || return 1
  ok "PVE 防火墙已启用（规则文件：$NET_FW_FILE）"
  audit "network firewall enable"
  net_fw_status
}

net_fw_disable() {
  confirm "确认关闭 PVE 防火墙？" n || return 0
  net_fw_set_enable 0 || return 1
  ok "PVE 防火墙已关闭"
  audit "network firewall disable"
}

net_fw_allow() {
  local port="${1:-}" proto="${2:-tcp}"
  [ -n "$port" ] || port="$(prompt_required "端口")"
  [[ "$port" =~ ^[0-9]+(:[0-9]+)?$ ]] || die "端口格式不正确"
  net_fw_ensure_file || return 1
  if grep -qE "dport ${port}([^0-9]|$)" "$NET_FW_FILE" 2>/dev/null; then
    ok "规则已存在：$proto/$port"
    return 0
  fi
  managed_block "$NET_FW_FILE" "fw-${proto}-${port//:/-}" "IN ACCEPT -p ${proto} -dport ${port} -log nolog # added by pve-tools" || return 1
  if ! ((PT_DRY_RUN)); then run systemctl reload pve-firewall 2>/dev/null || run systemctl restart pve-firewall || true; fi
  ok "已放行 $proto/$port"
  audit "network firewall allow $proto $port"
}

net_fw_rules() {
  ui_section "防火墙规则"
  if [ -f "$NET_FW_FILE" ]; then
    sed 's/^/  /' "$NET_FW_FILE"
  else
    ui_note "未配置"
  fi
}

# ---------------------------------------------------------------------------
# 恢复
# ---------------------------------------------------------------------------
net_restore() {
  if ! confirm "恢复 $NET_IF_FILE 的最近备份并重新加载？" n; then return 0; fi
  restore_file "$NET_IF_FILE" || return 1
  # 旧备份可能带着 600 的权限，恢复后同样会让 Web 面板变空
  net_fix_perm
  net_apply_cmd || warn "重新加载失败，请通过控制台检查"
  audit "network restore"
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_network_menu() {
  while :; do
    ui_clear
    ui_banner
    ui_kv "默认路由" "$(net_default_route)"
    ui_kv "DNS" "$(net_dns_servers)"
    menu_choice "网络管理" \
      "1|查看网络状态" \
      "2|查看接口详情" \
      "3|创建网桥" \
      "4|删除网桥" \
      "5|创建 Bond" \
      "6|创建 VLAN 接口" \
      "7|设置 MTU" \
      "8|设置 DNS" \
      "9|禁用/启用 IPv6" \
      "10|防火墙管理" \
      "11|应用配置（带自动回滚）" \
      "12|确认保留当前配置" \
      "13|恢复 interfaces 备份"
    case "$MENU_KEY" in
      1) net_status; pause_enter ;;
      2) net_show_iface "$(prompt_text "接口名（留空显示全部）" "")"; pause_enter ;;
      3)
        net_bridge_add
        confirm "立即应用配置？" n && net_apply
        pause_enter
        ;;
      4) net_bridge_del "$(prompt_required "网桥名称")"; pause_enter ;;
      5)
        net_bond_add
        pause_enter
        ;;
      6) net_vlan_add; pause_enter ;;
      7) net_mtu_set; pause_enter ;;
      8) net_dns_set; pause_enter ;;
      9) net_ipv6_set "$(prompt_text "off/on" "off")"; pause_enter ;;
      10)
        ui_section "防火墙"
        net_fw_status
        menu_choice "操作" \
          "1|启用防火墙" \
          "2|关闭防火墙" \
          "3|放行端口" \
          "4|查看规则"
        case "$MENU_KEY" in
          1) net_fw_enable ;;
          2) net_fw_disable ;;
          3) net_fw_allow "$(prompt_required "端口")" "$(prompt_text "协议 tcp/udp" "tcp")" ;;
          4) net_fw_rules ;;
        esac
        pause_enter
        ;;
      11) net_apply ;;
      12) net_confirm_keep; pause_enter ;;
      13) net_restore; pause_enter ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
module_network_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    status) net_status ;;
    show) net_show_iface "${1:-}" ;;
    bridge)
      case "${1:-}" in
        add) shift; net_bridge_add "$@" ;;
        del | remove) shift; net_bridge_del "${1:?网桥名称}" ;;
        *) die "用法：network bridge add|del ..." ;;
      esac
      ;;
    bond) net_bond_add "$@" ;;
    vlan) net_vlan_add "$@" ;;
    mtu) net_mtu_set "$@" ;;
    dns) net_dns_set "$@" ;;
    ipv6) net_ipv6_set "${1:-off}" ;;
    firewall)
      case "${1:-status}" in
        status) net_fw_status ;;
        enable) net_fw_enable ;;
        disable) net_fw_disable ;;
        allow) shift; net_fw_allow "$@" ;;
        rules) net_fw_rules ;;
        *) die "用法：network firewall status|enable|disable|allow|rules" ;;
      esac
      ;;
    apply) net_apply "$@" ;;
    confirm) net_confirm ;;
    restore) net_restore ;;
    *)
      cat <<EOF
用法：pve-tools network <动作>

  status                         查看接口/路由/DNS/防火墙
  show [接口]                    查看接口详情
  bridge add <名称> [--ports eth0] [--address CIDR|dhcp|none] [--gateway GW] [--vlan-aware] [--mtu N]
  bridge del <名称>              删除网桥配置
  bond add <名称> <网卡...> [--mode 802.3ad] [--hash layer3+4]
  vlan <父接口> <VLAN ID> [地址]  创建 VLAN 接口
  mtu <接口> <MTU>               设置 MTU
  dns <服务器...>                设置 DNS
  ipv6 off|on                    禁用/启用 IPv6
  firewall status|enable|disable|allow <端口> [协议]|rules
  apply [--timeout 秒] [--keep]  应用配置，超时未确认自动回滚
  confirm                        保留当前配置并取消回滚
  restore                        恢复 interfaces 最近备份
EOF
      return 2
      ;;
  esac
}
