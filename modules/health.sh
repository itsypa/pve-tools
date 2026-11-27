#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/health.sh — 巡检与健康检查
# 目标：一屏看清宿主机、存储、虚拟机、服务、备份、证书与风险项；支持 JSON 与检查退出码。
# shellcheck shell=bash

declare -gA H=()
HEALTH_ISSUES=()
HEALTH_SERVICES=()

health_threshold() { cfg_get "$1" "$2"; }

health_issue() {
  local level="$1"
  shift
  HEALTH_ISSUES+=("${level}|$*")
}

health_uptime_seconds() {
  awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0
}

health_load1() { awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0; }

health_cpu_model() {
  awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null | sed 's/  */ /g'
}

health_cpu_cores() { nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1; }

health_mem_info() {
  local total avail used pct
  total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
  avail="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
  if [ -z "$avail" ]; then avail="$(awk '/^MemFree:/{print $2}' /proc/meminfo)"; fi
  used=$((total - avail))
  pct=$((total > 0 ? used * 100 / total : 0))
  printf '%s %s %s %s' "$total" "$used" "$pct" "$avail"
}

health_swap_info() {
  local total free used pct
  total="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)"
  free="$(awk '/^SwapFree:/{print $2}' /proc/meminfo)"
  used=$((total - free))
  pct=$((total > 0 ? used * 100 / total : 0))
  printf '%s %s %s' "$total" "$used" "$pct"
}

health_root_info() {
  df -P / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); printf "%s %s %s", $2, $3, $5}'
}

health_root_inode_pct() {
  df -Pi / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}'
}

health_guests_count() {
  local qtotal=0 qrun=0 ctotal=0 crun=0
  if have qm; then
    qtotal="$(qm list 2>/dev/null | tail -n +2 | grep -c . || true)"
    qrun="$(qm list 2>/dev/null | tail -n +2 | awk '$3=="running"' | grep -c . || true)"
  fi
  if have pct; then
    ctotal="$(pct list 2>/dev/null | tail -n +2 | grep -c . || true)"
    crun="$(pct list 2>/dev/null | tail -n +2 | awk '$2=="running"' | grep -c . || true)"
  fi
  printf '%s %s %s %s' "$qtotal" "$qrun" "$ctotal" "$crun"
}

health_services() {
  HEALTH_SERVICES=()
  local -a candidates=(pveproxy pvedaemon pvestatd pve-cluster ssh)
  have systemctl || return 0
  if [ -f "$(pt_path /etc/pve/corosync.conf)" ]; then candidates+=(corosync); fi
  if [ -d "$(pt_path /sys/module/zfs)" ]; then candidates+=(zfs-zed zfs-mount); fi
  local s state
  for s in "${candidates[@]}"; do
    have systemctl || break
    systemctl list-unit-files "${s}.service" >/dev/null 2>&1 || true
    if systemctl list-unit-files "${s}.service" 2>/dev/null | grep -q "^${s}.service"; then
      state="$(systemctl is-active "${s}.service" 2>/dev/null || true)"
      HEALTH_SERVICES+=("${s}:${state:-unknown}")
    fi
  done
}

health_failed_units() {
  have systemctl || { echo 0; return; }
  systemctl --failed --no-legend --no-pager 2>/dev/null | grep -c . || true
}

health_cluster() {
  local conf
  conf="$(pt_path /etc/pve/corosync.conf)"
  if [ ! -f "$conf" ]; then
    printf 'standalone'
    return 0
  fi
  local out quorate nodes
  out="$(pvecm status 2>/dev/null || true)"
  quorate="$(printf '%s' "$out" | sed -n 's/^Quorate:[[:space:]]*//p' | head -n1)"
  nodes="$(printf '%s' "$out" | sed -n 's/^Nodes:[[:space:]]*//p' | head -n1)"
  printf '%s|%s' "${nodes:-?}" "${quorate:-Unknown}"
}

health_updates() {
  local total=0 security=0 line
  if have apt-get; then
    while IFS= read -r line; do
      total=$((total + 1))
      case "$line" in *security*) security=$((security + 1)) ;; esac
    done < <(apt list --upgradable 2>/dev/null | grep -E '^[^ ]+/' || true)
  fi
  printf '%s %s' "$total" "$security"
}

health_backup_dirs() {
  local d
  d="$(cfg_get health_backup_dirs "/var/lib/vz/dump")"
  printf '%s' "$d"
}

# 输出：最新备份距今天数|未备份或过期的 guest 数
health_backup_age() {
  local dirs today newest=-1 d f name vmid age stale=0
  today="$(date +%s)"
  dirs="$(health_backup_dirs)"
  local -a list=()
  IFS=',' read -ra list <<<"$dirs"
  local -A last=()
  for d in "${list[@]}"; do
    [ -d "$d" ] || continue
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      name="$(basename "$f")"
      # vzdump-qemu-100-2024_01_01-00_00_00.vma.zst / vzdump-lxc-101-...
      vmid="$(printf '%s' "$name" | sed -n 's/^vzdump-\(qemu\|lxc\)-\([0-9][0-9]*\)-.*/\2/p')"
      [ -n "$vmid" ] || continue
      age=$(((today - $(stat -c %Y "$f" 2>/dev/null || echo 0)) / 86400))
      if [ -z "${last[$vmid]:-}" ] || [ "$age" -lt "${last[$vmid]}" ]; then
        last[$vmid]="$age"
      fi
    done < <(find "$d" -maxdepth 1 -type f -name 'vzdump-*' 2>/dev/null)
  done
  local max_stale
  max_stale="$(health_threshold health_backup_max_days 14)"
  if ((${#last[@]} > 0)); then
    for age in "${last[@]}"; do
      [ "$age" -gt "$newest" ] && newest="$age"
    done
  fi
  # 未出现在备份中的 guest 数量
  local -a guest_ids=()
  local line
  if have qm; then
    while IFS= read -r line; do
      [ -n "$line" ] && guest_ids+=("$line")
    done < <(qm list 2>/dev/null | tail -n +2 | awk '{print $1}')
  fi
  if have pct; then
    while IFS= read -r line; do
      [ -n "$line" ] && guest_ids+=("$line")
    done < <(pct list 2>/dev/null | tail -n +2 | awk '{print $1}')
  fi
  local id
  for id in "${guest_ids[@]}"; do
    if [ -z "${last[$id]:-}" ]; then
      stale=$((stale + 1))
    elif [ "${last[$id]}" -gt "$max_stale" ]; then
      stale=$((stale + 1))
    fi
  done
  printf '%s %s' "$newest" "$stale"
}

health_cert_days() {
  local cert
  cert="$(pt_path /etc/pve/local/pve-ssl.pem)"
  [ -f "$cert" ] || { printf '%s' "-1"; return; }
  have openssl || { printf '%s' "-1"; return; }
  local end end_s now_s
  end="$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)"
  [ -n "$end" ] || { printf '%s' "-1"; return; }
  end_s="$(date -d "$end" +%s 2>/dev/null || echo 0)"
  now_s="$(date +%s)"
  if [ "$end_s" -eq 0 ]; then printf '%s' "-1"; else printf '%s' $(((end_s - now_s) / 86400)); fi
}

health_zfs_pools() {
  have zpool || return 1
  zpool list -H -o name,size,alloc,free,health 2>/dev/null
}

health_zfs_errors() {
  have zpool || { echo 0; return; }
  zpool status -x 2>/dev/null | grep -vc 'all pools are healthy' || true
}

health_arc_stats() {
  local f
  f="$(pt_path /proc/spl/kstat/zfs/arcstats)"
  [ -r "$f" ] || return 1
  local hit miss size
  hit="$(awk '$1=="hits"{print $3}' "$f")"
  miss="$(awk '$1=="misses"{print $3}' "$f")"
  size="$(awk '$1=="size"{print $3}' "$f")"
  local ratio=0
  if [ $((hit + miss)) -gt 0 ]; then ratio=$((hit * 100 / (hit + miss))); fi
  printf '%s %s' "$size" "$ratio"
}

health_temps_text() {
  if have sensors; then
    sensors 2>/dev/null | grep -E '°C' | sed 's/^[[:space:]]*//' | head -n 20
    return 0
  fi
  local f
  for f in /sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp1_input; do
    [ -r "$f" ] || continue
    printf '%s: %s°C\n' "$f" "$(($(cat "$f") / 1000))"
  done
}

health_max_temp() {
  local max=0 t
  if have sensors; then
    while read -r t; do
      [[ "$t" =~ ^[0-9]+$ ]] || continue
      [ "$t" -gt "$max" ] && max="$t"
    done < <(sensors 2>/dev/null | grep -oE '[+-][0-9]+(\.[0-9]+)?°C' | sed 's/[+°C]//g' | cut -d. -f1)
  else
    local f
    for f in /sys/class/thermal/thermal_zone*/temp; do
      [ -r "$f" ] || continue
      t=$(($(cat "$f") / 1000))
      [ "$t" -gt "$max" ] && max="$t"
    done
  fi
  printf '%s' "$max"
}

health_oom_count() {
  have journalctl || { echo 0; return; }
  journalctl -k --since "7 days ago" --no-pager 2>/dev/null | grep -ci 'out of memory' || true
}

health_dmesg_errors() {
  have dmesg || { echo 0; return; }
  dmesg -l err,crit,alert,emerg --notime 2>/dev/null | grep -c . || true
}

health_subscription() {
  local out
  if have pvesh; then
    out="$(pvesh get /nodes/localhost/subscription --output-format json 2>/dev/null || true)"
    printf '%s' "$out" | grep -o '"status":"[^"]*"' | head -n1 | cut -d'"' -f4
  fi
}

# ---------------------------------------------------------------------------
# 汇总采集
# ---------------------------------------------------------------------------
health_collect() {
  H=()
  local mem swap root guests updates backup cluster temp
  mem="$(health_mem_info)"
  swap="$(health_swap_info)"
  root="$(health_root_info)"
  guests="$(health_guests_count)"
  updates="$(health_updates)"
  backup="$(health_backup_age)"
  cluster="$(health_cluster)"
  temp="$(health_max_temp)"

  H[host]="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown)"
  H[pve]="$(pve_major)"
  H[kernel]="$(uname -r)"
  H[arch]="$(pve_arch)"
  H[uptime]="$(health_uptime_seconds)"
  H[load1]="$(health_load1)"
  H[cpu_model]="$(health_cpu_model)"
  H[cores]="$(health_cpu_cores)"
  H[mem_total]="$(awk '{print $1}' <<<"$mem")"
  H[mem_used]="$(awk '{print $2}' <<<"$mem")"
  H[mem_pct]="$(awk '{print $3}' <<<"$mem")"
  H[swap_total]="$(awk '{print $1}' <<<"$swap")"
  H[swap_used]="$(awk '{print $2}' <<<"$swap")"
  H[swap_pct]="$(awk '{print $3}' <<<"$swap")"
  H[root_size]="$(awk '{print $1}' <<<"$root")"
  H[root_used]="$(awk '{print $2}' <<<"$root")"
  H[root_pct]="$(awk '{print $3}' <<<"$root")"
  H[root_inode_pct]="$(health_root_inode_pct)"
  H[q_total]="$(awk '{print $1}' <<<"$guests")"
  H[q_running]="$(awk '{print $2}' <<<"$guests")"
  H[c_total]="$(awk '{print $3}' <<<"$guests")"
  H[c_running]="$(awk '{print $4}' <<<"$guests")"
  H[updates]="$(awk '{print $1}' <<<"$updates")"
  H[security_updates]="$(awk '{print $2}' <<<"$updates")"
  H[backup_age]="$(awk '{print $1}' <<<"$backup")"
  H[backup_stale]="$(awk '{print $2}' <<<"$backup")"
  H[cluster]="${cluster%%|*}"
  H[quorate]="${cluster##*|}"
  H[cert_days]="$(health_cert_days)"
  H[failed_units]="$(health_failed_units)"
  H[oom]="$(health_oom_count)"
  H[dmesg_err]="$(health_dmesg_errors)"
  H[temp_max]="$temp"
  H[subscription]="$(health_subscription)"
  H[zfs]="$(health_zfs_pools 2>/dev/null | tr '\n' ';')"
  H[arc]="$(health_arc_stats 2>/dev/null || true)"
  H[timestamp]="$(now)"

  health_services
  health_evaluate
}

health_evaluate() {
  HEALTH_ISSUES=()
  local warn_use crit_use
  warn_use="$(health_threshold health_root_warn 85)"
  crit_use="$(health_threshold health_root_crit 95)"
  if [ "${H[root_pct]:-0}" -ge "$crit_use" ]; then
    health_issue crit "根分区使用率 ${H[root_pct]}%（阈值 ${crit_use}%）"
  elif [ "${H[root_pct]:-0}" -ge "$warn_use" ]; then
    health_issue warn "根分区使用率 ${H[root_pct]}%（阈值 ${warn_use}%）"
  fi
  if [ "${H[root_inode_pct]:-0}" -ge 90 ]; then
    health_issue warn "根分区 inode 使用率 ${H[root_inode_pct]}%"
  fi
  if [ "${H[mem_pct]:-0}" -ge 95 ]; then
    health_issue crit "内存使用率 ${H[mem_pct]}%"
  elif [ "${H[mem_pct]:-0}" -ge 85 ]; then
    health_issue warn "内存使用率 ${H[mem_pct]}%"
  fi
  local load_per_core
  load_per_core="$(awk -v l="${H[load1]:-0}" -v c="${H[cores]:-1}" 'BEGIN{printf "%.2f", (c>0? l/c : l)}')"
  if awk -v v="$load_per_core" 'BEGIN{exit !(v >= 2)}'; then
    health_issue warn "1 分钟负载 ${H[load1]}（每核 $load_per_core）"
  fi
  if [ "${H[failed_units]:-0}" -gt 0 ]; then
    health_issue crit "有 ${H[failed_units]} 个 systemd 单元失败（systemctl --failed）"
  fi
  local s name state
  for s in "${HEALTH_SERVICES[@]:-}"; do
    name="${s%%:*}"
    state="${s##*:}"
    if [ "$state" != "active" ]; then
      health_issue crit "服务 ${name} 状态：${state}"
    fi
  done
  if [ "${H[cert_days]:--1}" -ge 0 ] && [ "${H[cert_days]:-0}" -lt 7 ]; then
    health_issue crit "PVE 证书仅剩 ${H[cert_days]} 天"
  elif [ "${H[cert_days]:--1}" -ge 0 ] && [ "${H[cert_days]:-0}" -lt 30 ]; then
    health_issue warn "PVE 证书剩余 ${H[cert_days]} 天"
  fi
  local backup_max
  backup_max="$(health_threshold health_backup_max_days 14)"
  if [ "${H[backup_stale]:-0}" -gt 0 ]; then
    health_issue warn "有 ${H[backup_stale]} 个虚拟机/容器超过 ${backup_max} 天未备份或从未备份"
  fi
  if [ "${H[oom]:-0}" -gt 0 ]; then
    health_issue warn "近 7 天出现 ${H[oom]} 次 OOM 记录"
  fi
  if [ "${H[security_updates]:-0}" -gt 0 ]; then
    health_issue warn "有 ${H[security_updates]} 个安全更新待安装"
  fi
  if [ -n "${H[zfs]:-}" ]; then
    local pool _size _alloc _free pool_state
    while read -r pool _size _alloc _free pool_state; do
      [ -z "$pool" ] && continue
      case "$pool_state" in
        ONLINE) ;;
        DEGRADED) health_issue warn "ZFS 池 ${pool} 处于降级状态" ;;
        *) health_issue crit "ZFS 池 ${pool} 状态异常：${pool_state:-未知}" ;;
      esac
    done < <(printf '%s' "${H[zfs]}" | tr ';' '\n')
  fi
  if [ -n "${H[temp_max]:-}" ] && [ "${H[temp_max]}" -ge 90 ] 2>/dev/null; then
    health_issue crit "检测到高温 ${H[temp_max]}°C"
  elif [ -n "${H[temp_max]:-}" ] && [ "${H[temp_max]}" -ge 80 ] 2>/dev/null; then
    health_issue warn "检测到较高温度 ${H[temp_max]}°C"
  fi
}

# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------
health_issue_icon() {
  case "$1" in
    crit) printf '%s[严重]%s' "$C_RED" "$C_RESET" ;;
    warn) printf '%s[警告]%s' "$C_YELLOW" "$C_RESET" ;;
    *) printf '%s[信息]%s' "$C_CYAN" "$C_RESET" ;;
  esac
}

health_print_issues() {
  if ((${#HEALTH_ISSUES[@]} == 0)); then
    ok "未发现明显问题"
    return 0
  fi
  local i
  for i in "${HEALTH_ISSUES[@]}"; do
    printf '  %s %s\n' "$(health_issue_icon "${i%%|*}")" "${i#*|}"
  done
}

health_report() {
  health_collect
  if ((PT_JSON)); then
    health_json
    return 0
  fi
  ui_section "概览"
  ui_kv "主机" "${H[host]}"
  ui_kv "PVE / 内核" "${H[pve]}.x / ${H[kernel]}"
  ui_kv "运行时长" "$(human_duration "${H[uptime]}")"
  ui_kv "负载" "${H[load1]}（${H[cores]} 核）"
  ui_kv "集群" "$([ "${H[cluster]}" = "standalone" ] && echo 单机 || echo "${H[cluster]} 节点 / Quorum: ${H[quorate]}")"

  ui_section "资源"
  ui_kv "CPU" "${H[cpu_model]}"
  ui_kv "内存" "$(human_bytes $((${H[mem_total]:-0} * 1024))) · 已用 ${H[mem_pct]}%"
  if [ "${H[swap_total]:-0}" -gt 0 ] 2>/dev/null; then
    ui_kv "Swap" "$(human_bytes $((${H[swap_total]:-0} * 1024))) · 已用 ${H[swap_pct]}%"
  else
    ui_kv "Swap" "未启用"
  fi
  ui_kv "根分区" "$(human_bytes $((${H[root_size]:-0} * 1024))) · 已用 ${H[root_pct]}% · inode ${H[root_inode_pct]}%"

  if [ -n "${H[zfs]:-}" ]; then
    ui_section "ZFS"
    printf '%s' "${H[zfs]}" | tr ';' '\n' | {
      printf '  %-16s %10s %10s %10s %s\n' "池" "大小" "已用" "可用" "状态"
      while read -r name size alloc free health; do
        [ -z "$name" ] && continue
        printf '  %-16s %10s %10s %10s %s\n' "$name" "$size" "$alloc" "$free" "$(status_badge "$health")"
      done
    }
    if [ -n "${H[arc]:-}" ]; then
      ui_kv "ARC" "$(human_bytes "${H[arc]%% *}") · 命中率 ${H[arc]##* }%"
    fi
  fi

  ui_section "虚拟机 / 容器"
  ui_kv "虚拟机" "${H[q_running]} 运行 / ${H[q_total]} 总计"
  ui_kv "容器" "${H[c_running]} 运行 / ${H[c_total]} 总计"

  ui_section "服务"
  local s
  for s in "${HEALTH_SERVICES[@]:-}"; do
    [ -z "$s" ] && continue
    printf '  %-14s %s\n' "${s%%:*}" "$(status_badge "${s##*:}")"
  done
  [ "${H[failed_units]:-0}" -gt 0 ] && printf '  %s失败单元：%s 个%s\n' "$C_RED" "${H[failed_units]}" "$C_RESET"

  ui_section "更新与备份"
  ui_kv "待更新" "${H[updates]} 个（安全更新 ${H[security_updates]}）"
  ui_kv "最新备份" "$([ "${H[backup_age]:--1}" -ge 0 ] 2>/dev/null && echo "${H[backup_age]} 天前" || echo 无)"
  ui_kv "备份缺口" "${H[backup_stale]} 个未备份/过期"
  ui_kv "证书剩余" "$([ "${H[cert_days]:--1}" -ge 0 ] && echo "${H[cert_days]} 天" || echo 未知)"
  ui_kv "近期错误" "dmesg ${H[dmesg_err]} 条 · OOM ${H[oom]} 次"
  ui_kv "最高温度" "$([ "${H[temp_max]:-0}" -gt 0 ] && echo "${H[temp_max]}°C" || echo 未检测到)"
  ui_kv "订阅" "${H[subscription]:-未知}"

  ui_section "风险项"
  health_print_issues
}

health_json() {
  printf '{\n'
  printf '  "timestamp": "%s",\n' "$(json_escape "${H[timestamp]}")"
  printf '  "host": {%s, %s, %s, %s, %s, %s},\n' \
    "$(jstr host "${H[host]}")" "$(jstr pve_version "${H[pve]}")" \
    "$(jstr kernel "${H[kernel]}")" "$(jstr arch "${H[arch]}")" \
    "$(jnum uptime_seconds "${H[uptime]}")" "$(jstr cluster "${H[cluster]}")"
  printf '  "resources": {%s, %s, %s, %s, %s, %s, %s},\n' \
    "$(jstr cpu_model "${H[cpu_model]}")" "$(jnum cores "${H[cores]}")" \
    "$(jstr load1 "${H[load1]}")" "$(jnum mem_total_kb "${H[mem_total]}")" \
    "$(jnum mem_used_pct "${H[mem_pct]}")" "$(jnum root_used_pct "${H[root_pct]}")" \
    "$(jnum root_inode_pct "${H[root_inode_pct]}")"
  printf '  "guests": {%s, %s, %s, %s},\n' \
    "$(jnum vms "${H[q_total]}")" "$(jnum vms_running "${H[q_running]}")" \
    "$(jnum containers "${H[c_total]}")" "$(jnum containers_running "${H[c_running]}")"
  printf '  "updates": {%s, %s},\n' \
    "$(jnum total "${H[updates]}")" "$(jnum security "${H[security_updates]}")"
  printf '  "backup": {%s, %s},\n' \
    "$(jnum last_days "${H[backup_age]}")" "$(jnum stale_guests "${H[backup_stale]}")"
  printf '  "certificate": {%s},\n' "$(jnum days_left "${H[cert_days]}")"
  printf '  "temperature_c": %s,\n' "${H[temp_max]:-0}"

  # 服务数组
  printf '  "services": ['
  local first=1 s
  for s in "${HEALTH_SERVICES[@]:-}"; do
    [ -z "$s" ] && continue
    ((first)) || printf ', '
    first=0
    printf '{%s, %s}' "$(jstr name "${s%%:*}")" "$(jstr state "${s##*:}")"
  done
  printf '],\n'

  # ZFS 数组
  printf '  "zfs_pools": ['
  first=1
  if [ -n "${H[zfs]:-}" ]; then
    while read -r name size alloc free state; do
      [ -z "$name" ] && continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s}' "$(jstr name "$name")" "$(jstr health "$state")" "$(jnum size_bytes 0)"
    done < <(printf '%s' "${H[zfs]}" | tr ';' '\n')
  fi
  printf '],\n'

  # 问题数组
  printf '  "issues": ['
  first=1
  local i
  for i in "${HEALTH_ISSUES[@]:-}"; do
    [ -z "$i" ] && continue
    ((first)) || printf ', '
    first=0
    printf '{%s, %s}' "$(jstr severity "${i%%|*}")" "$(jstr message "${i#*|}")"
  done
  printf ']\n'
  printf '}\n'
}

health_check() {
  health_collect
  local crit=0 i
  for i in "${HEALTH_ISSUES[@]:-}"; do
    [ "${i%%|*}" = "crit" ] && crit=$((crit + 1))
  done
  if ((PT_JSON)); then
    health_json
  else
    ui_title "巡检结果：${H[host]}"
    health_print_issues
  fi
  ((crit == 0))
}

# ---------------------------------------------------------------------------
# 专项检查
# ---------------------------------------------------------------------------
health_zfs_detail() {
  have zpool || { error "未安装 ZFS 工具"; return 1; }
  ui_section "ZFS 池"
  zpool list -o name,size,alloc,free,cap,health -H 2>/dev/null | print_table
  echo
  zpool status 2>/dev/null | sed 's/^/  /'
  echo
  ui_section "ARC"
  health_arc_stats 2>/dev/null | awk '{printf "  ARC 大小: %s\n  命中率: %s%%\n", $1, $2}'
}

health_smart() {
  have smartctl || {
    warn "未安装 smartmontools，尝试安装"
    apt_install smartmontools || return 1
  }
  local disk rc=0 out
  ui_section "磁盘 SMART 健康"
  {
    printf '设备\t型号\t健康\t温度\n'
    while read -r disk model; do
      [ -z "$disk" ] && continue
      out="$(smartctl -H -A "/dev/$disk" 2>/dev/null)"
      local health="UNKNOWN" temp="-"
      grep -q 'PASSED' <<<"$out" && health="PASSED"
      grep -q 'FAILED' <<<"$out" && health="FAILED"
      grep -q 'Unable to detect' <<<"$out" && health="UNSUPPORTED"
      temp="$(awk '/Temperature_Celsius|Temperature:/{print $10; exit}' <<<"$out")"
      [ -z "$temp" ] && temp="-"
      printf '%s\t%s\t%s\t%s\n' "$disk" "$model" "$health" "$temp"
      [ "$health" = "FAILED" ] && rc=1
    done < <(lsblk -dno NAME,MODEL 2>/dev/null | awk '{name=$1; $1=""; sub(/^ /,""); print name"\t"$0}')
  } | print_table
  return "$rc"
}

health_smart_test() {
  local mode="${1:-short}"
  case "$mode" in short | long | conveyance) ;; *) die "测试类型：short|long|conveyance" ;; esac
  have smartctl || apt_install smartmontools || return 1
  local disk
  for disk in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}'); do
    info "开始 $mode 测试：/dev/$disk"
    run smartctl -t "$mode" "/dev/$disk" || true
  done
  ok "测试已下发，稍后用 pve-tools health smart 查看结果"
}

health_temps() {
  ui_section "温度与风扇"
  health_temps_text
}

health_oom() {
  have journalctl || die "缺少 journalctl"
  ui_section "近期 OOM 记录（7 天）"
  journalctl -k --since "7 days ago" --no-pager 2>/dev/null | grep -i 'out of memory' | tail -n 30 || ui_note "无记录"
}

health_dmesg() {
  ui_section "内核错误"
  dmesg -T -l err,crit,alert,emerg 2>/dev/null | tail -n 40 || ui_note "无"
}

health_updates_report() {
  ui_section "可升级软件包"
  apt list --upgradable 2>/dev/null | head -n 40
}

health_backups_report() {
  health_collect
  ui_section "备份概况"
  ui_kv "备份目录" "$(health_backup_dirs)"
  ui_kv "最新备份" "$([ "${H[backup_age]:--1}" -ge 0 ] 2>/dev/null && echo "${H[backup_age]} 天前" || echo 无)"
  ui_kv "过期/缺失" "${H[backup_stale]} 个 guest"
}

health_watch() {
  local interval="${1:-5}"
  while :; do
    ui_clear
    health_report
    printf '\n%s每 %s 秒刷新，Ctrl-C 退出%s\n' "$C_DIM" "$interval" "$C_RESET"
    sleep "$interval" || break
  done
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_health_menu() {
  while :; do
    ui_clear
    ui_banner
    menu_choice "巡检与健康" \
      "1|完整巡检报告" \
      "2|风险检查（有严重问题时返回非 0）" \
      "3|ZFS 池与 ARC" \
      "4|磁盘 SMART 健康" \
      "5|发起 SMART 测试" \
      "6|温度与风扇" \
      "7|近期 OOM 记录" \
      "8|内核错误（dmesg）" \
      "9|待更新软件包" \
      "10|备份概况" \
      "11|实时监视（每 5 秒刷新）" \
      "12|导出 JSON 报告"
    case "$MENU_KEY" in
      1) health_report; pause_enter ;;
      2) health_check; pause_enter ;;
      3) health_zfs_detail; pause_enter ;;
      4) health_smart; pause_enter ;;
      5) health_smart_test "$(prompt_text "测试类型 short/long" "short")"; pause_enter ;;
      6) health_temps; pause_enter ;;
      7) health_oom; pause_enter ;;
      8) health_dmesg; pause_enter ;;
      9) health_updates_report; pause_enter ;;
      10) health_backups_report; pause_enter ;;
      11) health_watch 5 ;;
      12)
        PT_JSON=1
        health_report
        PT_JSON=0
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
module_health_run() {
  local action="${1:-summary}"
  shift 2>/dev/null || true
  case "$action" in
    summary | report) health_report ;;
    json)
      PT_JSON=1
      health_collect
      health_json
      ;;
    check) health_check ;;
    zfs) health_zfs_detail ;;
    smart) health_smart ;;
    smart-test) health_smart_test "${1:-short}" ;;
    temps) health_temps ;;
    oom) health_oom ;;
    dmesg) health_dmesg ;;
    updates) health_updates_report ;;
    backups) health_backups_report ;;
    watch) health_watch "${1:-5}" ;;
    *)
      cat <<EOF
用法：pve-tools health <动作>

  summary | report    完整巡检报告
  json                输出 JSON（同 --json）
  check               风险检查：存在严重问题时退出码为 1
  zfs                 ZFS 池状态与 ARC
  smart               磁盘 SMART 健康
  smart-test [类型]   发起 SMART 测试（short/long/conveyance）
  temps               温度与风扇
  oom                 近期 OOM 记录
  dmesg               内核错误
  updates             待更新软件包
  backups             备份概况
  watch [秒]          实时监视
EOF
      return 2
      ;;
  esac
}
