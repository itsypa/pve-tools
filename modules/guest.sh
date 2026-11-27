#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/guest.sh — 虚拟机 / 容器管理
# 覆盖：统一列表与状态、启停/关机/重启、快照、克隆、迁移、配置查看与安全键修改、
#       磁盘扩容与新增、Guest Agent 安装指引、解锁、转模板。
# 类型识别：先 qm status <id>，失败再 pct status <id>，因此对 VM 与 CT 使用同一套 ID。
# shellcheck shell=bash

GUEST_SHUTDOWN_TIMEOUT="${GUEST_SHUTDOWN_TIMEOUT:-60}"

# ---------------------------------------------------------------------------
# 类型识别
# ---------------------------------------------------------------------------
guest_kind() {
  local id="${1:-}"
  [ -n "$id" ] || return 1
  if have qm && qm status "$id" >/dev/null 2>&1; then
    printf 'qemu'
    return 0
  fi
  if have pct && pct status "$id" >/dev/null 2>&1; then
    printf 'lxc'
    return 0
  fi
  return 1
}

# 解析 ID：输出 qemu/lxc，失败时打印中文错误
guest_resolve() {
  local id="${1:-}" kind=""
  if [ -z "$id" ]; then
    error "缺少 guest ID"
    return 1
  fi
  if [[ ! "$id" =~ ^[0-9]+$ ]]; then
    error "guest ID 必须是数字：$id"
    return 1
  fi
  if ! have qm && ! have pct; then
    error "缺少 qm / pct 命令（本工具需要在 Proxmox VE 宿主机上运行）"
    return 1
  fi
  kind="$(guest_kind "$id")" || {
    error "未找到 ID ${id}（既不是虚拟机也不是容器）"
    return 1
  }
  printf '%s' "$kind"
}

guest_exists() { guest_kind "${1:-}" >/dev/null 2>&1; }

guest_node_name() { hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown; }

guest_conf_path() {
  local id="$1" kind="$2"
  case "$kind" in
    qemu) pt_path "/etc/pve/qemu-server/${id}.conf" ;;
    lxc) pt_path "/etc/pve/lxc/${id}.conf" ;;
    *) return 1 ;;
  esac
}

guest_config_text() {
  local id="$1" kind="$2"
  if [ "$kind" = "qemu" ]; then
    qm config "$id" 2>/dev/null
  else
    pct config "$id" 2>/dev/null
  fi
}

guest_status_word() {
  local id="$1" kind="$2" out=""
  if [ "$kind" = "qemu" ]; then
    out="$(qm status "$id" 2>/dev/null)"
  else
    out="$(pct status "$id" 2>/dev/null)"
  fi
  printf '%s' "$out" | sed -n 's/^status: //p' | head -n1
}

# 从配置文本中读取单个键的值
guest_cfg_field() {
  local cfg="$1" key="$2"
  printf '%s\n' "$cfg" | awk -v k="$key" '
    index($0, k ":") == 1 {
      v = substr($0, length(k) + 2)
      sub(/^[ \t]+/, "", v)
      print v
      exit
    }'
}

# 从配置文本中按正则提取 “键<TAB>值”
guest_cfg_pairs() {
  local cfg="$1" re="$2"
  printf '%s\n' "$cfg" | awk -v re="$re" '
    $0 ~ re {
      i = index($0, ":")
      if (i < 2) next
      k = substr($0, 1, i - 1)
      v = substr($0, i + 1)
      sub(/^[ \t]+/, "", v)
      printf "%s\t%s\n", k, v
    }'
}

guest_cfg_disks() {
  local cfg="$1" kind="$2"
  if [ "$kind" = "qemu" ]; then
    guest_cfg_pairs "$cfg" '^(scsi|virtio|sata|ide|efidisk|tpmstate)[0-9]+:'
  else
    guest_cfg_pairs "$cfg" '^(rootfs|mp[0-9]+):'
  fi
}

guest_cfg_nets() {
  guest_cfg_pairs "$1" '^net[0-9]+:'
}

guest_snapshot_lines() {
  local id="$1" kind="$2"
  if [ "$kind" = "qemu" ]; then
    qm listsnapshot "$id" 2>/dev/null
  else
    pct listsnapshot "$id" 2>/dev/null
  fi
}

guest_snapshot_count() {
  local id="$1" kind="$2" line n=0
  while IFS= read -r line; do
    case "$line" in
      *current*) continue ;;
    esac
    [ -n "${line//[[:space:]]/}" ] || continue
    n=$((n + 1))
  done < <(guest_snapshot_lines "$id" "$kind")
  printf '%s' "$n"
}

guest_snapshot_exists() {
  local id="$1" kind="$2" name="${3:-}"
  [ -n "$name" ] || return 1
  guest_snapshot_lines "$id" "$kind" | awk -v n="$name" '
    { for (i = 1; i <= NF; i++) if ($i == n) { found = 1; exit } }
    END { exit !found }'
}

# ---------------------------------------------------------------------------
# 列表数据：优先 pvesh /cluster/resources（带 uptime），失败回落到 qm/pct list
# ---------------------------------------------------------------------------
guest_pvesh_json() {
  have pvesh || return 1
  local out
  out="$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null)" || return 1
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# 从单个 JSON 对象中取字段（字符串或数字），取不到返回 1
guest_json_field() {
  local obj="$1" key="$2" seg=""
  seg="$(printf '%s' "$obj" | grep -o "\"${key}\":[^,}]*" | head -n1)" || true
  [ -n "$seg" ] || return 1
  seg="${seg#*:}"
  if [[ "$seg" == \"*\" ]]; then
    seg="${seg#\"}"
    seg="${seg%\"}"
  fi
  printf '%s' "$seg"
}

# 输出 TSV：类型 ID 名称 状态 内存字节 磁盘字节 运行秒 节点 模板
guest_rows_pvesh() {
  local json node obj
  json="$(guest_pvesh_json)" || return 1
  node="$(guest_node_name)"
  # 末尾补换行：read 在最后一行无换行时不会进入循环体，会丢掉最后一个对象
  {
    printf '%s' "$json" | tr -d '\n\r' | sed 's/},{/}\n{/g'
    printf '\n'
  } | while IFS= read -r obj; do
    local rid kind id name status mem disk up tpl gnode
    rid="$(guest_json_field "$obj" id)" || continue
    kind="${rid%%/*}"
    id="${rid##*/}"
    case "$kind" in
      qemu | lxc) ;;
      *) continue ;;
    esac
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    name="$(guest_json_field "$obj" name || true)"
    status="$(guest_json_field "$obj" status || true)"
    mem="$(guest_json_field "$obj" maxmem || true)"
    disk="$(guest_json_field "$obj" maxdisk || true)"
    up="$(guest_json_field "$obj" uptime || true)"
    tpl="$(guest_json_field "$obj" template || true)"
    gnode="$(guest_json_field "$obj" node || true)"
    [[ "$mem" =~ ^[0-9]+$ ]] || mem=0
    [[ "$disk" =~ ^[0-9]+$ ]] || disk=0
    [[ "$up" =~ ^[0-9]+$ ]] || up=0
    [[ "$tpl" =~ ^[0-9]+$ ]] || tpl=0
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$kind" "$id" "${name:-?}" "${status:-unknown}" "$mem" "$disk" "$up" "${gnode:-$node}" "$tpl"
  done
}

# 回落方案：qm list / pct list（pct 无 uptime，显示为 -）
guest_rows_fallback() {
  local node id name status mem disk pid up mem_b disk_b
  node="$(guest_node_name)"
  if have qm; then
    while IFS=$'\t' read -r id name status mem disk pid; do
      [[ "$id" =~ ^[0-9]+$ ]] || continue
      up=0
      if [ "$status" = "running" ] && [[ "$pid" =~ ^[0-9]+$ ]]; then
        up="$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')"
        [[ "$up" =~ ^[0-9]+$ ]] || up=0
      fi
      mem_b=0
      [[ "$mem" =~ ^[0-9]+$ ]] && mem_b=$((mem * 1048576))
      disk_b="$(awk -v g="$disk" 'BEGIN { if (g ~ /^[0-9]+(\.[0-9]+)?$/) printf "%d", g * 1073741824; else print 0 }')"
      printf 'qemu\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\n' \
        "$id" "${name:-?}" "$status" "$mem_b" "$disk_b" "$up" "$node"
    done < <(qm list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ {
      printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $5, ($6 ~ /^[0-9]+$/ ? $6 : 0)
    }')
  fi
  if have pct; then
    while IFS=$'\t' read -r id name status; do
      [[ "$id" =~ ^[0-9]+$ ]] || continue
      printf 'lxc\t%s\t%s\t%s\t0\t0\t0\t%s\t0\n' "$id" "${name:-?}" "$status" "$node"
    done < <(pct list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { printf "%s\t%s\t%s\n", $1, $NF, $2 }')
  fi
}

guest_rows() {
  if guest_rows_pvesh 2>/dev/null; then
    return 0
  fi
  guest_rows_fallback
}

# ---------------------------------------------------------------------------
# 列表
# ---------------------------------------------------------------------------
guest_list() {
  local rows
  rows="$(guest_rows)"
  local vm_t=0 vm_r=0 ct_t=0 ct_r=0 tpl=0
  read -r vm_t vm_r ct_t ct_r tpl <<<"$(printf '%s\n' "$rows" | awk -F'\t' '
    $1 == "qemu" { vt++; if ($4 == "running") vr++ }
    $1 == "lxc" { ct++; if ($4 == "running") cr++ }
    $9 == "1" { tp++ }
    END { printf "%d %d %d %d %d\n", vt, vr, ct, cr, tp }')"

  if ((PT_JSON)); then
    local first=1 kind id name status mem disk up node tpl_flag
    printf '{"guests": ['
    while IFS=$'\t' read -r kind id name status mem disk up node tpl_flag; do
      [ -n "${id:-}" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s, %s, %s, %s, %s}' \
        "$(jnum id "$id")" "$(jstr type "$kind")" "$(jstr name "$name")" \
        "$(jstr status "$status")" "$(jnum memory_bytes "$mem")" \
        "$(jnum disk_bytes "$disk")" "$(jnum uptime_seconds "$up")" \
        "$(jstr node "$node")" "$(jbool template "$tpl_flag")"
    done <<<"$rows"
    printf '], "summary": {%s, %s, %s, %s, %s, %s}, %s}\n' \
      "$(jnum total "$((vm_t + ct_t))")" "$(jnum vms "$vm_t")" \
      "$(jnum vms_running "$vm_r")" "$(jnum containers "$ct_t")" \
      "$(jnum containers_running "$ct_r")" "$(jnum templates "$tpl")" \
      "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_title "虚拟机与容器"
  local kind id name status mem disk up node tpl_flag label up_s table_rows
  table_rows=""
  while IFS=$'\t' read -r kind id name status mem disk up node tpl_flag; do
    [ -n "${id:-}" ] || continue
    label="VM"
    [ "$kind" = "lxc" ] && label="CT"
    [ "$tpl_flag" = "1" ] && label="${label}·模板"
    up_s="-"
    if [ "$status" = "running" ] && [[ "$up" =~ ^[0-9]+$ ]] && ((up > 0)); then
      up_s="$(human_duration "$up")"
    fi
    table_rows+="$id"$'\t'"$label"$'\t'"${name:--}"$'\t'"$status"$'\t'"$(human_bytes "$mem")"$'\t'"$(human_bytes "$disk")"$'\t'"$up_s"$'\t'"${node:--}"$'\n'
  done <<<"$rows"

  {
    printf 'ID\t类型\t名称\t状态\t内存\t磁盘\t运行时长\t节点\n'
    printf '%s' "$table_rows"
  } | print_table

  ui_section "统计"
  ui_kv "虚拟机" "${vm_t} 台（运行 ${vm_r}）"
  ui_kv "容器" "${ct_t} 个（运行 ${ct_r}）"
  ui_kv "模板" "${tpl} 个"
  if ((vm_t + ct_t == 0)); then
    ui_note "未发现任何虚拟机或容器"
  fi
}

# ---------------------------------------------------------------------------
# 状态详情
# ---------------------------------------------------------------------------
guest_status() {
  local id="${1:-}" kind="" cfg="" path="" name status lock mem cores sockets onboot agent
  kind="$(guest_resolve "$id")" || return 1
  cfg="$(guest_config_text "$id" "$kind")"
  path="$(guest_conf_path "$id" "$kind")"
  if [ "$kind" = "qemu" ]; then
    name="$(guest_cfg_field "$cfg" name)"
  else
    name="$(guest_cfg_field "$cfg" hostname)"
  fi
  status="$(guest_status_word "$id" "$kind")"
  [ -n "$status" ] || status="unknown"
  lock="$(guest_cfg_field "$cfg" lock)"
  mem="$(guest_cfg_field "$cfg" memory)"
  cores="$(guest_cfg_field "$cfg" cores)"
  sockets="$(guest_cfg_field "$cfg" sockets)"
  onboot="$(guest_cfg_field "$cfg" onboot)"
  agent="$(guest_cfg_field "$cfg" agent)"

  local snap_n
  snap_n="$(guest_snapshot_count "$id" "$kind")"

  if ((PT_JSON)); then
    local mem_b=0 first=1 k v
    [[ "$mem" =~ ^[0-9]+$ ]] && mem_b=$((mem * 1048576))
    printf '{%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, ' \
      "$(jnum id "$id")" "$(jstr type "$kind")" "$(jstr name "$name")" \
      "$(jstr status "$status")" "$(jstr config_path "$path")" \
      "$(jbool config_exists "$([ -f "$path" ] && echo 1 || echo 0)")" \
      "$(jnum memory_mb "${mem:-0}")" "$(jnum memory_bytes "$mem_b")" \
      "$(jnum cores "${cores:-0}")" "$(jnum snapshots "$snap_n")" \
      "$(jstr lock "$lock")"
    printf '"disks": ['
    while IFS=$'\t' read -r k v; do
      [ -n "${k:-}" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s}' "$(jstr device "$k")" "$(jstr config "$v")"
    done < <(guest_cfg_disks "$cfg" "$kind")
    printf '], "networks": ['
    first=1
    while IFS=$'\t' read -r k v; do
      [ -n "${k:-}" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s}' "$(jstr device "$k")" "$(jstr config "$v")"
    done < <(guest_cfg_nets "$cfg")
    printf '], %s, %s}\n' "$(jstr agent "$agent")" "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_title "Guest ${id}"
  ui_kv "类型" "$([ "$kind" = "qemu" ] && echo '虚拟机 (qemu)' || echo '容器 (lxc)')"
  ui_kv "名称" "${name:-?}"
  ui_kv "状态" "$(status_badge "$status")"
  ui_kv "节点" "$(guest_node_name)"
  if [ -f "$path" ]; then
    ui_kv "配置文件" "$path"
  else
    ui_kv "配置文件" "$path（不存在，可能位于其他集群节点）"
  fi
  if [[ "$mem" =~ ^[0-9]+$ ]]; then
    ui_kv "内存" "${mem} MB"
  else
    ui_kv "内存" "未设置"
  fi
  ui_kv "CPU" "${cores:-1} 核 / ${sockets:-1} 路"
  ui_kv "开机自启" "${onboot:-0}"
  ui_kv "锁" "${lock:-无}"
  ui_kv "Guest Agent" "${agent:-未配置}"

  ui_section "磁盘"
  local disk_rows
  disk_rows="$(guest_cfg_disks "$cfg" "$kind")"
  if [ -n "$disk_rows" ]; then
    {
      printf '设备\t配置\n'
      printf '%s\n' "$disk_rows"
    } | print_table
  else
    ui_note "配置中未解析到磁盘条目"
  fi

  ui_section "网络"
  local net_rows
  net_rows="$(guest_cfg_nets "$cfg")"
  if [ -n "$net_rows" ]; then
    {
      printf '网卡\t配置\n'
      printf '%s\n' "$net_rows"
    } | print_table
  else
    ui_note "配置中未发现 netN 条目"
  fi

  ui_section "快照"
  ui_kv "快照数量" "${snap_n}"
  if ((snap_n > 0)); then
    guest_snapshot_lines "$id" "$kind" | sed 's/^/  /'
  else
    ui_note "无快照（或存储不支持快照）"
  fi
}

# ---------------------------------------------------------------------------
# 启停
# ---------------------------------------------------------------------------
guest_start() {
  local id="${1:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  info "启动 ${kind} ${id}"
  if [ "$kind" = "qemu" ]; then
    run qm start "$id" || return 1
  else
    run pct start "$id" || return 1
  fi
  ok "已下发启动（状态：$(guest_status_word "$id" "$kind")）"
  audit "guest start id=$id kind=$kind"
}

guest_stop() {
  local id="${1:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  if ! confirm "强制停止 ${kind} ${id}？相当于直接断电，未保存的数据会丢失" n; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm stop "$id" || return 1
  else
    run pct stop "$id" || return 1
  fi
  ok "已强制停止 ${id}"
  audit "guest stop id=$id kind=$kind"
}

guest_shutdown() {
  local id="${1:-}" kind timeout="${2:-$GUEST_SHUTDOWN_TIMEOUT}"
  kind="$(guest_resolve "$id")" || return 1
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout="$GUEST_SHUTDOWN_TIMEOUT"
  if ! confirm "优雅关机 ${kind} ${id}（最多等待 ${timeout}s）？" y; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm shutdown "$id" --timeout "$timeout" || return 1
  else
    run pct shutdown "$id" --timeout "$timeout" || return 1
  fi
  ok "关机指令已下发（超时 ${timeout}s 后由系统决定是否强制）"
  audit "guest shutdown id=$id kind=$kind timeout=$timeout"
}

guest_reboot() {
  local id="${1:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  if ! confirm "重启 ${kind} ${id}？" y; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm reboot "$id" || return 1
  else
    run pct reboot "$id" || return 1
  fi
  ok "重启指令已下发"
  audit "guest reboot id=$id kind=$kind"
}

# ---------------------------------------------------------------------------
# 快照
# ---------------------------------------------------------------------------
guest_snapshot_list() {
  local id="${1:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  ui_section "快照：${id}"
  local lines
  lines="$(guest_snapshot_lines "$id" "$kind")"
  if [ -n "$lines" ]; then
    printf '%s\n' "$lines" | sed 's/^/  /'
    ui_kv "数量" "$(guest_snapshot_count "$id" "$kind")"
  else
    ui_note "无快照（LXC 快照需要支持快照的存储，如 ZFS/LVM-thin/Ceph）"
  fi
}

guest_snapshot_create() {
  local id="${1:-}" name="${2:-}" desc="${3:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  [ -n "$name" ] || {
    error "用法：guest snapshot create <id> <名称> [描述]"
    return 2
  }
  if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    error "快照名称不合法：$name（字母数字开头，仅含字母/数字/_ . -）"
    return 2
  fi
  if guest_snapshot_exists "$id" "$kind" "$name"; then
    error "快照已存在：$name"
    return 1
  fi
  local -a cmd
  if [ "$kind" = "qemu" ]; then
    cmd=(qm snapshot "$id" "$name")
  else
    cmd=(pct snapshot "$id" "$name")
  fi
  [ -n "$desc" ] && cmd+=(--description "$desc")
  if ! confirm "为 ${kind} ${id} 创建快照 ${name}？" y; then
    info "已取消"
    return 0
  fi
  run "${cmd[@]}" || return 1
  ok "快照 ${name} 已创建"
  audit "guest snapshot create id=$id kind=$kind name=$name"
}

guest_snapshot_rollback() {
  local id="${1:-}" name="${2:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  [ -n "$name" ] || {
    error "用法：guest snapshot rollback <id> <名称>"
    return 2
  }
  guest_snapshot_exists "$id" "$kind" "$name" || {
    error "快照不存在：$name"
    return 1
  }
  ui_warn_box "回滚会丢弃快照之后的所有变更，且不可撤销"
  if ! confirm "回滚 ${kind} ${id} 到快照 ${name}？" n; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm rollback "$id" "$name" || return 1
  else
    run pct rollback "$id" "$name" || return 1
  fi
  ok "已回滚到 ${name}"
  audit "guest snapshot rollback id=$id kind=$kind name=$name"
}

guest_snapshot_delete() {
  local id="${1:-}" name="${2:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  [ -n "$name" ] || {
    error "用法：guest snapshot delete <id> <名称>"
    return 2
  }
  guest_snapshot_exists "$id" "$kind" "$name" || {
    error "快照不存在：$name"
    return 1
  }
  if ! confirm "删除快照 ${name}（guest ${id}）？删除后无法恢复" n; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm delsnapshot "$id" "$name" || return 1
  else
    run pct delsnapshot "$id" "$name" || return 1
  fi
  ok "快照 ${name} 已删除"
  audit "guest snapshot delete id=$id kind=$kind name=$name"
}

guest_snapshot() {
  local sub="${1:-list}" id="${2:-}"
  case "$sub" in
    list | ls) guest_snapshot_list "$id" ;;
    create | add) guest_snapshot_create "$id" "${3:-}" "${4:-}" ;;
    rollback | undo) guest_snapshot_rollback "$id" "${3:-}" ;;
    delete | del | rm) guest_snapshot_delete "$id" "${3:-}" ;;
    *)
      cat >&2 <<'EOF'
用法：pve-tools guest snapshot <子动作> <id> [名称]

  list <id>                   列出快照
  create <id> <名称> [描述]   创建快照
  rollback <id> <名称>        回滚到快照（需确认）
  delete <id> <名称>          删除快照（需确认）
EOF
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 克隆 / 迁移
# ---------------------------------------------------------------------------
guest_clone() {
  local id="${1:-}" newid="${2:-}"
  if (( $# >= 2 )); then shift 2; else shift $#; fi
  local name="" full=0 storage="" kind key val
  while (( $# )); do
    case "$1" in
      --name) shift; name="${1:-}" ;;
      --name=*) name="${1#*=}" ;;
      --full) full=1 ;;
      --storage) shift; storage="${1:-}" ;;
      --storage=*) storage="${1#*=}" ;;
      --dry-run | -n) : ;;
      *=*)
        key="${1%%=*}"
        val="${1#*=}"
        case "$key" in
          name) name="$val" ;;
          full)
            case "$val" in
              1 | true | yes | on) full=1 ;;
              *) full=0 ;;
            esac
            ;;
          storage) storage="$val" ;;
          *)
            error "未知参数：$1"
            return 2
            ;;
        esac
        ;;
      *)
        error "未知参数：$1"
        return 2
        ;;
    esac
    shift
  done
  kind="$(guest_resolve "$id")" || return 1
  [ -n "$newid" ] || {
    error "用法：guest clone <id> <新id> [--name 名称] [--full]"
    return 2
  }
  [[ "$newid" =~ ^[0-9]+$ ]] || {
    error "新 ID 必须是数字：$newid"
    return 2
  }
  if [ "$newid" = "$id" ]; then
    error "新 ID 不能与原 ID 相同"
    return 2
  fi
  if guest_exists "$newid"; then
    error "目标 ID ${newid} 已被占用"
    return 1
  fi

  local -a cmd
  if [ "$kind" = "qemu" ]; then
    cmd=(qm clone "$id" "$newid")
    if [ -n "$name" ]; then cmd+=(--name "$name"); fi
  else
    cmd=(pct clone "$id" "$newid")
    # pct clone 用 --hostname 指定容器主机名
    if [ -n "$name" ]; then cmd+=(--hostname "$name"); fi
  fi
  if ((full)); then cmd+=(--full); fi
  if [ -n "$storage" ]; then cmd+=(--storage "$storage"); fi

  ui_section "克隆"
  ui_kv "源 / 目标" "${id} -> ${newid}"
  ui_kv "类型" "$kind"
  ui_kv "名称" "${name:-沿用源配置}"
  ui_kv "方式" "$([ "$full" = "1" ] && echo '完整克隆' || echo '链接克隆（默认）')"
  [ -n "$storage" ] && ui_kv "目标存储" "$storage"
  if ! confirm "确认克隆？" y; then
    info "已取消"
    return 0
  fi
  run "${cmd[@]}" || return 1
  ok "已克隆为 ${newid}（配置可能仍在生成，稍后用 guest status 查看）"
  audit "guest clone src=$id dst=$newid kind=$kind full=$full storage=$storage"
}

guest_migrate() {
  local id="${1:-}" target="${2:-}"
  if (( $# >= 2 )); then shift 2; else shift $#; fi
  local online=0 with_disks=0 targetstorage="" force=0 kind key val
  while (( $# )); do
    case "$1" in
      --online) online=1 ;;
      --with-local-disks) with_disks=1 ;;
      --targetstorage) shift; targetstorage="${1:-}" ;;
      --targetstorage=*) targetstorage="${1#*=}" ;;
      --force) force=1 ;;
      --dry-run | -n) : ;;
      *=*)
        key="${1%%=*}"
        val="${1#*=}"
        case "$key" in
          online)
            case "$val" in
              1 | true | yes | on) online=1 ;;
              *) online=0 ;;
            esac
            ;;
          with-local-disks | with_local_disks)
            case "$val" in
              1 | true | yes | on) with_disks=1 ;;
              *) with_disks=0 ;;
            esac
            ;;
          targetstorage) targetstorage="$val" ;;
          force)
            case "$val" in
              1 | true | yes | on) force=1 ;;
              *) force=0 ;;
            esac
            ;;
          *)
            error "未知参数：$1"
            return 2
            ;;
        esac
        ;;
      *)
        error "未知参数：$1"
        return 2
        ;;
    esac
    shift
  done
  kind="$(guest_resolve "$id")" || return 1
  [ -n "$target" ] || {
    error "用法：guest migrate <id> <目标节点> [--online]"
    return 2
  }
  if [ ! -d "$(pt_path "/etc/pve/nodes/${target}")" ]; then
    warn "集群中未找到节点目录 /etc/pve/nodes/${target}（单机或名称有误？）"
  fi
  if [ "$target" = "$(guest_node_name)" ]; then
    warn "目标节点就是当前节点，迁移可能无意义"
  fi

  local -a cmd
  if [ "$kind" = "qemu" ]; then
    cmd=(qm migrate "$id" "$target")
    if ((online)); then cmd+=(--online); fi
    if ((with_disks)); then cmd+=(--with-local-disks); fi
    if [ -n "$targetstorage" ]; then cmd+=(--targetstorage "$targetstorage"); fi
    if ((force)); then cmd+=(--force); fi
  else
    cmd=(pct migrate "$id" "$target")
    # 容器在线迁移：较新版本支持 --online；若报未知选项请去掉该参数改为离线迁移
    if ((online)); then cmd+=(--online); fi
    if [ -n "$targetstorage" ]; then cmd+=(--targetstorage "$targetstorage"); fi
    if ((force)); then cmd+=(--force); fi
  fi

  ui_section "迁移"
  ui_kv "Guest" "${id}（${kind}）"
  ui_kv "目标节点" "$target"
  ui_kv "方式" "$([ "$online" = "1" ] && echo '在线迁移' || echo '离线迁移')"
  [ -n "$targetstorage" ] && ui_kv "目标存储" "$targetstorage"
  if ! confirm "确认迁移？" y; then
    info "已取消"
    return 0
  fi
  run "${cmd[@]}" || {
    warn "迁移失败：请检查集群状态（pvecm status）、目标节点容量与存储可用性"
    if [ "$kind" = "lxc" ] && ((online)); then
      ui_note "若提示未知选项 --online，请去掉该参数执行离线迁移"
    fi
    return 1
  }
  ok "迁移完成"
  audit "guest migrate id=$id kind=$kind target=$target online=$online"
}

# ---------------------------------------------------------------------------
# 配置
# ---------------------------------------------------------------------------
guest_config() {
  local id="${1:-}" kind cfg
  kind="$(guest_resolve "$id")" || return 1
  cfg="$(guest_config_text "$id" "$kind")"
  if [ -z "$cfg" ]; then
    error "读取配置失败（${id}）"
    return 1
  fi
  ui_title "配置：${id}（${kind}）"
  printf '%s\n' "$cfg" | sed 's/^/  /'
  ui_note "修改请使用：pve-tools guest set ${id} key=value（仅允许安全键）"
}

# 允许通过本工具修改的键（避免误改直通设备/磁盘等关键配置）
guest_set_key_allowed() {
  local key="$1" kind="$2"
  case "$key" in
    name | description | memory | cores | sockets | cpuunits | cpulimit | balloon | \
      onboot | ostype | boot | bootorder | agent | protection | tags | startup | order)
      return 0
      ;;
    net[0-9]) return 0 ;;
    nameserver | searchdomain | swap)
      [ "$kind" = "lxc" ] && return 0
      ;;
  esac
  return 1
}

guest_set_key_sensitive() {
  case "$1" in
    hostpci[0-9]* | usb[0-9]* | serial[0-9]* | ide[0-9]* | sata[0-9]* | scsi[0-9]* | \
      virtio[0-9]* | efidisk[0-9]* | tpmstate[0-9]* | mp[0-9]* | unused[0-9]* | \
      args | hookscript | rootfs | digest | lock | parent | snapshot | vmgenid | meta*)
      return 0
      ;;
  esac
  return 1
}

guest_set() {
  local id="${1:-}"
  shift || true
  if (( $# == 0 )); then
    error "用法：guest set <id> key=value [key=value ...]"
    return 2
  fi
  local kind
  kind="$(guest_resolve "$id")" || return 1

  local -a args=(set "$id")
  local pair key value shown=""
  for pair in "$@"; do
    case "$pair" in
      *=*) ;;
      *)
        error "参数格式应为 key=value：$pair"
        return 2
        ;;
    esac
    key="${pair%%=*}"
    value="${pair#*=}"
    key="${key,,}"
    if ! guest_set_key_allowed "$key" "$kind"; then
      if guest_set_key_sensitive "$key"; then
        error "拒绝修改敏感配置：${key}（涉及硬件直通/磁盘/内部状态，请使用 Web UI 或专用子命令）"
      else
        error "不允许的配置键：${key}"
        ui_note "允许：name description memory cores sockets cpuunits cpulimit balloon onboot ostype boot bootorder agent protection tags startup order net0-9"
      fi
      return 2
    fi
    args+=(--"$key" "$value")
    shown+="${key}=${value} "
  done

  ui_section "修改配置"
  ui_kv "Guest" "${id}（${kind}）"
  ui_kv "变更" "${shown}"
  if ! confirm "应用以上配置？" y; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm "${args[@]}" || return 1
  else
    run pct "${args[@]}" || return 1
  fi
  ok "配置已更新"
  audit "guest set id=$id kind=$kind $shown"
}

# ---------------------------------------------------------------------------
# 磁盘
# ---------------------------------------------------------------------------
guest_resize() {
  local id="${1:-}" disk="${2:-}" size="${3:-}" kind
  kind="$(guest_resolve "$id")" || return 1
  if [ -z "$disk" ] || [ -z "$size" ]; then
    error "用法：guest resize <id> <磁盘> <大小>（如 scsi0 +10G / rootfs 20G）"
    return 2
  fi
  if [ "$kind" = "qemu" ]; then
    [[ "$disk" =~ ^(scsi|virtio|sata|ide)[0-9]+$ ]] || {
      error "VM 磁盘名不合法：$disk（如 scsi0、virtio0）"
      return 2
    }
  else
    [[ "$disk" =~ ^(rootfs|mp[0-9]+)$ ]] || {
      error "容器磁盘名不合法：$disk（如 rootfs、mp0）"
      return 2
    }
  fi
  if [[ ! "$size" =~ ^\+?[0-9]+(\.[0-9]+)?[KMGTkmgt]?$ ]]; then
    error "大小格式不合法：$size（示例：+10G、20G、1.5T）"
    return 2
  fi
  case "$size" in
    +*) ;;
    *) ui_note "PVE 只支持扩容；不带 + 号时表示目标绝对大小，收缩会被拒绝" ;;
  esac

  ui_section "磁盘扩容"
  ui_kv "Guest" "${id}（${kind}）"
  ui_kv "磁盘 / 目标" "${disk} -> ${size}"
  if ! confirm "确认调整磁盘容量？" y; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm resize "$id" "$disk" "$size" || return 1
  else
    run pct resize "$id" "$disk" "$size" || return 1
  fi
  ok "已调整 ${disk} 容量为 ${size}"
  audit "guest resize id=$id kind=$kind disk=$disk size=$size"
}

guest_storage_exists() {
  local name="$1"
  have pvesm || return 0
  pvesm status 2>/dev/null | awk -v n="$name" 'NR > 1 && $1 == n { f = 1 } END { exit !f }'
}

guest_storage_candidates() {
  have pvesm || return 1
  pvesm status --content images 2>/dev/null | awk 'NR > 1 && $1 != "" { print $1 }'
}

guest_disk_add() {
  local id="${1:-}" storage="${2:-}" size="${3:-}" kind
  if (( $# >= 3 )); then shift 3; else shift $#; fi
  local slot="" format="" key val
  while (( $# )); do
    case "$1" in
      --slot) shift; slot="${1:-}" ;;
      --slot=*) slot="${1#*=}" ;;
      --format) shift; format="${1:-}" ;;
      --format=*) format="${1#*=}" ;;
      --dry-run | -n) : ;;
      *=*)
        key="${1%%=*}"
        val="${1#*=}"
        case "$key" in
          slot) slot="$val" ;;
          format) format="$val" ;;
          *)
            error "未知参数：$1"
            return 2
            ;;
        esac
        ;;
      *)
        error "未知参数：$1"
        return 2
        ;;
    esac
    shift
  done
  kind="$(guest_resolve "$id")" || return 1
  if [ "$kind" = "lxc" ]; then
    error "容器挂载新磁盘请使用：pct set ${id} --mp0 <存储>:<大小>"
    ui_note "本工具的 disk add 只处理虚拟机的 scsi 控制器"
    return 1
  fi
  if [ -z "$storage" ] || [ -z "$size" ]; then
    error "用法：guest disk add <id> <存储> <大小>（如 local-lvm 32G）"
    return 2
  fi
  if ! guest_storage_exists "$storage"; then
    error "存储不存在：$storage"
    local cands
    cands="$(guest_storage_candidates || true)"
    [ -n "$cands" ] && ui_note "可用于镜像的存储：$(printf '%s' "$cands" | tr '\n' ' ')"
    return 1
  fi
  if [[ ! "$size" =~ ^[0-9]+(\.[0-9]+)?[KMGT]$ ]]; then
    error "大小格式不合法：$size（需带单位，如 32G、500G）"
    return 2
  fi
  if [ -n "$format" ]; then
    case "$format" in
      raw | qcow2 | vmdk) ;;
      *)
        error "--format 仅支持 raw|qcow2|vmdk"
        return 2
        ;;
    esac
  fi

  local cfg i
  cfg="$(guest_config_text "$id" qemu)"
  if [ -z "$cfg" ]; then
    error "读取 ${id} 配置失败"
    return 1
  fi
  if [ -z "$slot" ]; then
    for ((i = 0; i <= 30; i++)); do
      if ! printf '%s\n' "$cfg" | grep -qE "^scsi${i}:"; then
        slot="scsi${i}"
        break
      fi
    done
  else
    [[ "$slot" =~ ^scsi[0-9]+$ ]] || {
      error "--slot 只接受 scsi0..scsi30"
      return 2
    }
    if printf '%s\n' "$cfg" | grep -qE "^${slot}:"; then
      error "槽位已被占用：${slot}"
      return 1
    fi
  fi
  if [ -z "$slot" ]; then
    error "scsi0-30 已全部占用，无法自动分配槽位"
    return 1
  fi

  local vol="${storage}:${size}"
  [ -n "$format" ] && vol="${vol},format=${format}"

  ui_section "新增磁盘"
  ui_kv "Guest" "${id}（qemu）"
  ui_kv "槽位" "$slot"
  ui_kv "卷" "$vol"
  if ! confirm "确认添加磁盘？" y; then
    info "已取消"
    return 0
  fi
  run qm set "$id" --"$slot" "$vol" || return 1
  ok "已添加 ${slot}（${vol}）"
  audit "guest disk add id=$id slot=$slot volume=$vol"
}

guest_disk() {
  local sub="${1:-add}"
  shift || true
  case "$sub" in
    add | create) guest_disk_add "$@" ;;
    *)
      cat >&2 <<'EOF'
用法：pve-tools guest disk add <id> <存储> <大小> [--slot scsiN] [--format raw|qcow2]

说明：自动在 scsi0-scsi30 中寻找空闲槽位；容器请使用 pct set <id> --mpX。
EOF
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Guest Agent
# ---------------------------------------------------------------------------
guest_agent_install() {
  local id="${1:-}" kind cfg agent enabled=0
  kind="$(guest_resolve "$id")" || return 1
  if [ "$kind" != "qemu" ]; then
    error "容器（LXC）不需要 QEMU Guest Agent"
    return 1
  fi
  cfg="$(guest_config_text "$id" "$kind")"
  agent="$(guest_cfg_field "$cfg" agent)"
  case "$agent" in
    *1*) enabled=1 ;;
  esac

  ui_section "Guest Agent：${id}"
  if ((enabled)); then
    ok "VM 配置已启用 agent（当前值：${agent}）"
  else
    warn "VM 配置未启用 agent（当前值：${agent:-空}）"
    ui_note "启用命令：qm set ${id} --agent 1"
  fi

  ui_section "在 guest 内安装 qemu-guest-agent"
  {
    printf '系统\t安装命令\n'
    printf 'Debian/Ubuntu\tapt install -y qemu-guest-agent\n'
    printf 'RHEL/Rocky/Alma\tdnf install -y qemu-guest-agent\n'
    printf 'CentOS 7\tyum install -y qemu-guest-agent\n'
    printf 'Fedora\tdnf install -y qemu-guest-agent\n'
    printf 'openSUSE\tzypper install -y qemu-guest-agent\n'
    printf 'Alpine\tapk add qemu-guest-agent\n'
    printf 'Arch\tpacman -S qemu-guest-agent\n'
    printf 'Windows\t安装 virtio-win 中的 qemu-ga-x86_64.msi\n'
  } | print_table
  ui_note "Linux 安装后执行：systemctl enable --now qemu-guest-agent（Alpine：rc-update add qemu-guest-agent）"
  ui_note "Windows 安装后服务名称为 QEMU Guest Agent VSS Provider / QEMU Guest Agent，需重启或手动启动服务"
  ui_note "宿主机侧验证：qm agent ${id} ping"

  if ((enabled == 0)); then
    if confirm "现在为 ${id} 启用 agent（qm set --agent 1）？" y; then
      if run qm set "$id" --agent 1; then
        ok "已启用；guest 内安装并启动服务后即可通信"
        audit "guest agent enable id=$id"
      fi
    fi
  else
    if qm agent "$id" ping >/dev/null 2>&1; then
      ok "Agent 通信正常"
    else
      warn "Agent 未响应：请确认 guest 内已安装并启动 qemu-guest-agent"
    fi
  fi
}

guest_agent() {
  local sub="${1:-install}"
  shift || true
  case "$sub" in
    install | setup) guest_agent_install "${1:-}" ;;
    *)
      cat >&2 <<'EOF'
用法：pve-tools guest agent install <id>

说明：无法从宿主机自动进入 guest 安装，本命令会给出各系统的安装命令，
      并检查/设置 VM 配置中的 agent 开关。
EOF
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 解锁 / 模板
# ---------------------------------------------------------------------------
guest_unlock() {
  local id="${1:-}" kind lock
  kind="$(guest_resolve "$id")" || return 1
  lock="$(guest_config_text "$id" "$kind" | sed -n 's/^lock: //p' | head -n1)"
  ui_kv "当前锁" "${lock:-无}"
  if [ -z "$lock" ]; then
    info "${id} 没有锁，无需解锁"
    return 0
  fi
  ui_warn_box "只有确认没有正在进行的任务（备份/迁移/快照）时才应解锁"
  if ! confirm "解除 ${kind} ${id} 的锁（${lock}）？" n; then
    info "已取消"
    return 0
  fi
  if [ "$kind" = "qemu" ]; then
    run qm unlock "$id" || return 1
  else
    run pct unlock "$id" || return 1
  fi
  ok "已解除锁"
  audit "guest unlock id=$id kind=$kind lock=$lock"
}

guest_template() {
  local id="${1:-}" kind status
  kind="$(guest_resolve "$id")" || return 1
  if [ "$kind" != "qemu" ]; then
    error "pct 没有 template 子命令：容器模板通常由 pveam 提供的 LXC 模板创建"
    ui_note "可改用：pct clone <id> <新id> 复制容器，或把备份导出为模板 tar 包后由 pveam 管理"
    return 1
  fi
  status="$(guest_status_word "$id" "$kind")"
  if [ "$status" = "running" ]; then
    error "请先关机再转换为模板（当前状态：running）"
    return 1
  fi
  ui_warn_box "转为模板后该 VM 不能再直接启动；转回需要手动操作（qm template 无反向命令）"
  if ! confirm "将 VM ${id} 转换为模板？" n; then
    info "已取消"
    return 0
  fi
  run qm template "$id" || return 1
  ok "已转换为模板"
  audit "guest template id=$id"
}

# ---------------------------------------------------------------------------
# 交互菜单
# ---------------------------------------------------------------------------
guest_snapshot_menu() {
  while :; do
    ui_section "快照管理"
    menu_choice "快照操作" \
      "1|列出快照" \
      "2|创建快照" \
      "3|回滚到快照" \
      "4|删除快照"
    case "$MENU_KEY" in
      1)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_snapshot list "$id"
        ;;
      2)
        local id name desc
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        name="$(prompt_required "快照名称" "snap$(date +%Y%m%d-%H%M)")" || {
          pause_enter
          continue
        }
        desc="$(prompt_text "描述（可留空）" "")"
        guest_snapshot create "$id" "$name" "$desc"
        ;;
      3)
        local id name
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        name="$(prompt_required "要回滚的快照名称")" || {
          pause_enter
          continue
        }
        guest_snapshot rollback "$id" "$name"
        ;;
      4)
        local id name
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        name="$(prompt_required "要删除的快照名称")" || {
          pause_enter
          continue
        }
        guest_snapshot delete "$id" "$name"
        ;;
      q | Q) return 0 ;;
    esac
    pause_enter
  done
}

guest_usage_help() {
  cat <<'EOF'
用法：pve-tools guest <动作>

  list [--json]                  VM 与 CT 合并列表（含统计）
  status <id>                    状态、配置路径、磁盘、网络、快照（支持 --json）
  start <id>                     启动
  stop <id>                      强制停止（需确认）
  shutdown <id>                  优雅关机（qm/pct shutdown）
  reboot <id>                    重启
  snapshot list <id>             列出快照
  snapshot create <id> <名称>    创建快照 [描述]
  snapshot rollback <id> <名称>  回滚（需确认）
  snapshot delete <id> <名称>    删除快照（需确认）
  clone <id> <新id> [--name N] [--full] [--storage S]   克隆
  migrate <id> <目标节点> [--online] [--with-local-disks] 迁移
  config <id>                    查看配置
  set <id> key=value ...         修改安全键（拒绝 hostpci 等敏感键）
  resize <id> <磁盘> <大小>      扩容（如 scsi0 +10G）
  disk add <id> <存储> <大小>    新增磁盘（自动分配 scsiN）
  agent install <id>             Guest Agent 安装指引与开关检查
  unlock <id>                    解除锁
  template <id>                  转为模板（仅 VM，需确认）

说明：clone / migrate / disk add 的选项同时支持 key=value 形式
      （如 clone 100 200 name=test full=1、migrate 100 pve2 online=1），便于脚本调用。

示例：
  pve-tools guest list --json
  pve-tools guest snapshot create 100 before-upgrade "升级前"
  pve-tools guest clone 100 200 --full --name test-copy
  pve-tools guest migrate 100 pve2 --online
EOF
}

module_guest_menu() {
  while :; do
    ui_clear
    ui_banner
    ui_kv "本机节点" "$(guest_node_name)"
    ui_kv "虚拟机 / 容器" "$(guest_rows 2>/dev/null | awk -F'\t' '$1=="qemu"{v++} $1=="lxc"{c++} END{printf "%d / %d", v, c}')"
    menu_choice "虚拟机与容器" \
      "1|列出全部 VM / CT（含统计）" \
      "2|查看状态详情" \
      "3|启动" \
      "4|强制停止" \
      "5|优雅关机" \
      "6|重启" \
      "7|快照管理（子菜单）" \
      "8|克隆" \
      "9|迁移到其他节点" \
      "10|查看配置" \
      "11|修改配置（安全键）" \
      "12|磁盘扩容" \
      "13|添加磁盘" \
      "14|Guest Agent 安装指引" \
      "15|解除锁" \
      "16|转换为模板"
    case "$MENU_KEY" in
      1) guest_list; pause_enter ;;
      2)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_status "$id"
        pause_enter
        ;;
      3)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_start "$id"
        pause_enter
        ;;
      4)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_stop "$id"
        pause_enter
        ;;
      5)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_shutdown "$id" "$(prompt_text "等待秒数" "$GUEST_SHUTDOWN_TIMEOUT")"
        pause_enter
        ;;
      6)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_reboot "$id"
        pause_enter
        ;;
      7) guest_snapshot_menu ;;
      8)
        local id newid name
        id="$(prompt_required "源 guest ID")" || {
          pause_enter
          continue
        }
        newid="$(prompt_required "新 guest ID")" || {
          pause_enter
          continue
        }
        name="$(prompt_text "新名称（留空=沿用）" "")"
        if [ -n "$name" ]; then
          guest_clone "$id" "$newid" --name "$name"
        else
          guest_clone "$id" "$newid"
        fi
        pause_enter
        ;;
      9)
        local id target
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        target="$(prompt_required "目标节点名")" || {
          pause_enter
          continue
        }
        if confirm "是否在线迁移？" y; then
          guest_migrate "$id" "$target" --online
        else
          guest_migrate "$id" "$target"
        fi
        pause_enter
        ;;
      10)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_config "$id"
        pause_enter
        ;;
      11)
        local id kv_str
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        kv_str="$(prompt_required "配置项（空格分隔，如 memory=4096 cores=4）")" || {
          pause_enter
          continue
        }
        local -a kvs=()
        read -r -a kvs <<<"$kv_str"
        guest_set "$id" "${kvs[@]}"
        pause_enter
        ;;
      12)
        local id disk size
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        disk="$(prompt_required "磁盘名（如 scsi0 或 rootfs）")" || {
          pause_enter
          continue
        }
        size="$(prompt_required "目标大小（如 +10G）")" || {
          pause_enter
          continue
        }
        guest_resize "$id" "$disk" "$size"
        pause_enter
        ;;
      13)
        local id storage size cands
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        cands="$(guest_storage_candidates 2>/dev/null || true)"
        [ -n "$cands" ] && ui_note "可选存储：$(printf '%s' "$cands" | tr '\n' ' ')"
        storage="$(prompt_required "目标存储 ID")" || {
          pause_enter
          continue
        }
        size="$(prompt_required "大小（带单位，如 32G）")" || {
          pause_enter
          continue
        }
        guest_disk add "$id" "$storage" "$size"
        pause_enter
        ;;
      14)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_agent install "$id"
        pause_enter
        ;;
      15)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_unlock "$id"
        pause_enter
        ;;
      16)
        local id
        id="$(prompt_required "guest ID")" || {
          pause_enter
          continue
        }
        guest_template "$id"
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
module_guest_run() {
  local action="${1:-}"
  shift || true
  case "$action" in
    list | ls) guest_list ;;
    status | info) guest_status "${1:-}" ;;
    start) guest_start "${1:-}" ;;
    stop) guest_stop "${1:-}" ;;
    shutdown) guest_shutdown "${1:-}" "${2:-}" ;;
    reboot) guest_reboot "${1:-}" ;;
    snapshot | snap) guest_snapshot "$@" ;;
    clone) guest_clone "$@" ;;
    migrate) guest_migrate "$@" ;;
    config) guest_config "${1:-}" ;;
    set) guest_set "$@" ;;
    resize) guest_resize "${1:-}" "${2:-}" "${3:-}" ;;
    disk) guest_disk "$@" ;;
    agent) guest_agent "$@" ;;
    unlock) guest_unlock "${1:-}" ;;
    template) guest_template "${1:-}" ;;
    *)
      guest_usage_help >&2
      return 2
      ;;
  esac
}
