#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/storage.sh — 存储管理
# 覆盖：pvesm 存储状态与 content 类型、物理磁盘清单、SMART 健康、ZFS 池（scrub/TRIM/创建/销毁）、
#       LVM 摘要、使用率告警，以及 NFS/CIFS/dir/zfspool 存储的添加与移除。
# 约定：只读查询优先使用 pvesm/lsblk/zpool 的原生输出；变更类操作一律 confirm + audit。
# shellcheck shell=bash

STORAGE_CFG="$(pt_path /etc/pve/storage.cfg)"

# ---------------------------------------------------------------------------
# 基础查询
# ---------------------------------------------------------------------------
storage_warn_pct() { cfg_get storage_warn 85; }

storage_require_pvesm() {
  if have pvesm; then return 0; fi
  error "缺少 pvesm 命令（本工具需要在 Proxmox VE 宿主机上运行）"
  return 1
}

# 读取 /etc/pve/storage.cfg 中某个存储声明的 content（未声明时输出空）
storage_content_of() {
  local name="$1"
  [ -r "$STORAGE_CFG" ] || return 0
  awk -v want="$name" '
    function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
    /^[ \t]*#/ { next }
    /^[ \t]*$/ { next }
    /^[^ \t]/ {
      i = index($0, ":")
      cur = (i > 0) ? trim(substr($0, i + 1)) : ""
      next
    }
    /^[ \t]+content[ \t]/ {
      if (cur == want) {
        line = trim($0)
        sub(/^content[ \t]+/, "", line)
        print line
        exit
      }
    }
  ' "$STORAGE_CFG"
}

# 读取存储类型（storage.cfg 优先，失败回落到 pvesm status）
storage_type_of() {
  local name="$1" type=""
  if [ -r "$STORAGE_CFG" ]; then
    type="$(awk -v n="$name" '
      function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
      /^[ \t]*#/ { next }
      /^[^ \t]/ {
        i = index($0, ":")
        if (i > 0) {
          t = trim(substr($0, 1, i - 1))
          c = trim(substr($0, i + 1))
          if (c == n) { print t; exit }
        }
      }
    ' "$STORAGE_CFG")"
  fi
  if [ -z "$type" ] && have pvesm; then
    type="$(pvesm status 2>/dev/null | awk -v n="$name" '$1==n {print $2; exit}')"
  fi
  printf '%s' "$type"
}

storage_exists() {
  local name="$1" found=""
  if [ -r "$STORAGE_CFG" ]; then
    found="$(awk -v n="$name" '
      function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
      /^[ \t]*#/ { next }
      /^[^ \t]/ {
        i = index($0, ":")
        if (i > 0 && trim(substr($0, i + 1)) == n) { print "yes"; exit }
      }
    ' "$STORAGE_CFG")"
  fi
  [ "$found" = "yes" ] && return 0
  have pvesm || return 1
  pvesm status 2>/dev/null | awk -v n="$name" 'NR > 1 && $1 == n { f = 1 } END { exit !f }'
}

# pvesm status -> TSV：名称 类型 状态 总量 已用 可用 使用率
storage_rows() {
  storage_require_pvesm || return 1
  local out
  out="$(pvesm status 2>/dev/null)" || {
    error "pvesm status 执行失败（pve-cluster 是否正常？）"
    return 1
  }
  printf '%s\n' "$out" | awk '
    NR == 1 { next }
    NF >= 3 {
      name = $1; type = $2; status = $3
      # pvesm status 的容量列单位是 KiB（表头 Total (KiB)），换算为字节
      total = ($4 + 0) * 1024; used = ($5 + 0) * 1024; avail = ($6 + 0) * 1024
      pct = $7
      gsub(/%/, "", pct)
      if (pct !~ /^[0-9]+$/) { pct = (total > 0) ? int(used * 100 / total) : 0 }
      printf "%s\t%s\t%s\t%d\t%d\t%d\t%s\n", name, type, status, total, used, avail, pct
    }'
}

# 解析 lsblk -P 的输出（键="值" 形式），便于处理含空格的 MODEL/SERIAL
storage_lsblk_rows() {
  have lsblk || return 1
  local line rest nm
  local -A kv=() seen=()
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    kv=()
    rest="$line"
    while [[ "$rest" =~ ^[[:space:]]*([A-Z_]+)=\"([^\"]*)\"[[:space:]]*(.*)$ ]]; do
      kv["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
      rest="${BASH_REMATCH[3]}"
    done
    [ -n "${kv[NAME]:-}" ] || continue
    # 同一设备可能因 thin-pool 层叠出现多次（pve-data），按名称去重
    nm="${kv[NAME]}"
    [ -n "${seen[$nm]:-}" ] && continue
    seen[$nm]=1
    # 用 ASCII 单元分隔符：空字段在 IFS 为空白（tab）时会被 read 合并丢失
    printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' \
      "${kv[NAME]:-}" "${kv[SIZE]:-}" "${kv[TYPE]:-}" "${kv[MODEL]:-}" \
      "${kv[SERIAL]:-}" "${kv[MOUNTPOINT]:-}" "${kv[ROTA]:-}"
  done < <(lsblk -P -o NAME,SIZE,TYPE,MODEL,SERIAL,MOUNTPOINT,ROTA 2>/dev/null)
}

# 磁盘统计：总数 SSD HDD 未知 总字节
storage_disk_stats() {
  have lsblk || return 1
  lsblk -bdno NAME,SIZE,TYPE,ROTA 2>/dev/null | awk '
    $3 == "disk" {
      n++; total += $2
      if ($4 == "1") { hdd++ } else if ($4 == "0") { ssd++ } else { unk++ }
    }
    END { printf "%d %d %d %d %d\n", n, ssd, hdd, unk, total }'
}

storage_media_label() {
  case "$1" in
    1) printf 'HDD' ;;
    0) printf 'SSD' ;;
    *) printf '-' ;;
  esac
}

# ---------------------------------------------------------------------------
# status / usage
# ---------------------------------------------------------------------------
storage_status() {
  local rows name type status total used avail pct content count first
  rows="$(storage_rows)" || return 1

  if ((PT_JSON)); then
    first=1
    printf '{"storages": ['
    while IFS=$'\t' read -r name type status total used avail pct; do
      [ -n "${name:-}" ] || continue
      content="$(storage_content_of "$name")"
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s, %s, %s, %s}' \
        "$(jstr name "$name")" "$(jstr type "$type")" "$(jstr status "$status")" \
        "$(jnum total_bytes "$total")" "$(jnum used_bytes "$used")" \
        "$(jnum available_bytes "$avail")" "$(jnum used_pct "$pct")" \
        "$(jstr content "$content")"
    done <<<"$rows"
    count="$(printf '%s\n' "$rows" | grep -c . || true)"
    printf '], %s, %s}\n' "$(jnum count "$count")" "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_section "存储状态（pvesm status）"
  {
    printf '名称\t类型\t状态\t总量\t可用\t使用率\tcontent\n'
    while IFS=$'\t' read -r name type status total used avail pct; do
      [ -n "${name:-}" ] || continue
      content="$(storage_content_of "$name")"
      printf '%s\t%s\t%s\t%s\t%s\t%s%%\t%s\n' \
        "$name" "$type" "$status" "$(human_bytes "$total")" \
        "$(human_bytes "$avail")" "$pct" "${content:--}"
    done <<<"$rows"
  } | print_table
  ui_note "content 取自 /etc/pve/storage.cfg；显示 - 表示未显式声明（由 PVE 按类型默认处理）"
  ui_kv "存储数量" "$(printf '%s\n' "$rows" | grep -c . || true)"
}

storage_usage() {
  local rows warn_pct crit_pct
  rows="$(storage_rows)" || return 1
  warn_pct="$(storage_warn_pct)"
  [[ "$warn_pct" =~ ^[0-9]+$ ]] || warn_pct=85
  crit_pct=$((warn_pct + 10))
  ((crit_pct > 100)) && crit_pct=100

  local alerts=0 crits=0
  local name type status total used avail pct level
  local table_rows=""

  if ((PT_JSON)); then
    local first=1
    printf '{"storages": ['
    while IFS=$'\t' read -r name type status total used avail pct; do
      [ -n "${name:-}" ] || continue
      level="ok"
      ((pct >= warn_pct)) && level="warn"
      ((pct >= crit_pct)) && level="crit"
      ((pct >= warn_pct)) && alerts=$((alerts + 1))
      ((pct >= crit_pct)) && crits=$((crits + 1))
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s, %s}' \
        "$(jstr name "$name")" "$(jstr type "$type")" "$(jnum used_pct "$pct")" \
        "$(jnum used_bytes "$used")" "$(jnum available_bytes "$avail")" \
        "$(jstr level "$level")"
    done <<<"$rows"
    printf '], %s, %s, %s, %s}\n' \
      "$(jnum warn_pct "$warn_pct")" "$(jnum alert_count "$alerts")" \
      "$(jnum critical_count "$crits")" "$(jstr timestamp "$(now)")"
    ((crits == 0)) && return 0
    return 1
  fi

  # 先在本 shell 内统计，再统一输出表格：管道会起子 shell，计数必须放在管道外
  while IFS=$'\t' read -r name type status total used avail pct; do
    [ -n "${name:-}" ] || continue
    level="正常"
    if ((pct >= crit_pct)); then
      level="严重"
      crits=$((crits + 1))
      alerts=$((alerts + 1))
    elif ((pct >= warn_pct)); then
      level="警告"
      alerts=$((alerts + 1))
    fi
    table_rows+="$name"$'\t'"$type"$'\t'"$pct%"$'\t'"$(human_bytes "$used")"$'\t'"$(human_bytes "$avail")"$'\t'"$level"$'\n'
  done <<<"$rows"

  ui_section "存储使用率（告警阈值 ${warn_pct}%）"
  {
    printf '名称\t类型\t使用率\t已用\t可用\t状态\n'
    printf '%s' "$table_rows"
  } | print_table

  if ((alerts > 0)); then
    warn "有 ${alerts} 个存储使用率超过 ${warn_pct}%（其中 ${crits} 个超过 ${crit_pct}%）"
    ui_note "建议：清理旧备份（pve-tools backup prune）、迁移磁盘，或扩容存储"
    ((crits > 0)) && return 1
  else
    ok "所有存储使用率正常（阈值 ${warn_pct}%）"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 物理磁盘
# ---------------------------------------------------------------------------
storage_disks() {
  local rows
  rows="$(storage_lsblk_rows)" || {
    error "缺少 lsblk 命令（util-linux）"
    return 1
  }
  local stats disk_n ssd_n hdd_n unk_n total_b
  stats="$(storage_disk_stats 2>/dev/null || echo '0 0 0 0 0')"
  read -r disk_n ssd_n hdd_n unk_n total_b <<<"$stats"

  if ((PT_JSON)); then
    local first=1 name size type model serial mp rota
    printf '{"disks": ['
    while IFS=$'\x1f' read -r name size type model serial mp rota; do
      [ -n "${name:-}" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s, %s, %s}' \
        "$(jstr name "$name")" "$(jstr size "$size")" "$(jstr type "$type")" \
        "$(jstr model "$model")" "$(jstr serial "$serial")" \
        "$(jstr mountpoint "$mp")" "$(jnum rota "${rota:-0}")"
    done <<<"$rows"
    printf '], %s, %s, %s, %s, %s, %s}\n' \
      "$(jnum count "$disk_n")" "$(jnum ssd "$ssd_n")" "$(jnum hdd "$hdd_n")" \
      "$(jnum unknown "$unk_n")" "$(jnum total_bytes "$total_b")" \
      "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_section "块设备（lsblk）"
  {
    printf '设备\t大小\t类型\t型号\t序列号\t挂载点\t介质\n'
    local name size type model serial mp rota
    while IFS=$'\x1f' read -r name size type model serial mp rota; do
      [ -n "${name:-}" ] || continue
      case "$type" in
        loop | rom | zram) continue ;;
      esac
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$name" "$size" "$type" "${model:--}" "${serial:--}" "${mp:--}" \
        "$(storage_media_label "${rota:-}")"
    done <<<"$rows"
  } | print_table

  ui_section "磁盘统计"
  ui_kv "物理磁盘" "${disk_n} 块"
  ui_kv "SSD / HDD" "${ssd_n} / ${hdd_n}（未知 ${unk_n}）"
  ui_kv "总容量" "$(human_bytes "$total_b")"
  ui_note "ROTA=0 判定为 SSD（NVMe 也属于此类）；RAID 卡后的磁盘可能显示为未知"
}

# ---------------------------------------------------------------------------
# SMART
# ---------------------------------------------------------------------------
# 读取单盘 SMART 摘要，输出 “健康|温度|备注”
storage_smart_summary() {
  local dev="$1" out health="N/A" temp="-" note="-"
  out="$(smartctl -H -A "/dev/$dev" 2>/dev/null)"
  if [ -z "$out" ]; then
    printf '不可用|-|请确认设备名与权限（RAID 卡可能需 -d megaraid）'
    return 0
  fi
  case "$out" in
    *PASSED*) health="PASSED" ;;
    *FAILED*) health="FAILED" ;;
    *"Unable to detect"*) health="不支持" ;;
  esac
  temp="$(printf '%s\n' "$out" | awk '
    /^Temperature:/ { print $2; exit }
    /Temperature_Celsius/ { print $10; exit }')"
  [ -n "$temp" ] || temp="-"
  case "$health" in
    PASSED) note="-" ;;
    FAILED) note="请立即备份并更换磁盘" ;;
    不支持) note="尝试 smartctl -d sat /dev/$dev" ;;
    不可用) note="请确认设备名与权限" ;;
    *) note="状态未知" ;;
  esac
  printf '%s|%s|%s' "$health" "$temp" "$note"
}

storage_smart() {
  local dev="${1:-}"
  if ! have smartctl; then
    warn "未安装 smartctl，尝试安装 smartmontools"
    apt_install smartmontools || {
      error "安装失败，请手动执行：apt-get install -y smartmontools"
      return 1
    }
  fi
  if ! have smartctl; then
    error "smartctl 仍不可用"
    return 1
  fi

  if [ -n "$dev" ]; then
    dev="${dev#/dev/}"
    ui_section "SMART：/dev/$dev"
    run_live smartctl -H -A "/dev/$dev"
    local rc=$?
    if ((rc & 8)); then
      error "smartctl 报告该磁盘自检失败（退出码 $rc），请立即备份并准备更换"
      return 1
    fi
    if ((rc != 0)); then
      warn "smartctl 退出码 $rc：部分属性不可读。若为 USB/RAID 桥接，可尝试 -d sat /dev/$dev"
    fi
    return 0
  fi

  local rows
  rows="$(storage_lsblk_rows)" || return 1
  local name size type model serial mp rota
  local -a devs=() models=()
  while IFS=$'\x1f' read -r name size type model serial mp rota; do
    [ -n "${name:-}" ] || continue
    [ "$type" = "disk" ] || continue
    devs+=("$name")
    models+=("${model:--}")
  done <<<"$rows"

  if ((${#devs[@]} == 0)); then
    warn "未发现物理磁盘"
    return 1
  fi

  ui_section "磁盘 SMART 健康"
  local i failed=0 table_rows="" line health temp note temp_disp
  for i in "${!devs[@]}"; do
    name="${devs[$i]}"
    model="${models[$i]}"
    line="$(storage_smart_summary "$name")"
    health="${line%%|*}"
    line="${line#*|}"
    temp="${line%%|*}"
    note="${line#*|}"
    [ "$health" = "FAILED" ] && failed=$((failed + 1))
    temp_disp="-"
    [ -n "$temp" ] && [ "$temp" != "-" ] && temp_disp="${temp}°C"
    table_rows+="$name"$'\t'"$model"$'\t'"$health"$'\t'"$temp_disp"$'\t'"$note"$'\n'
  done
  {
    printf '设备\t型号\t健康\t温度\t备注\n'
    printf '%s' "$table_rows"
  } | print_table

  if ((failed > 0)); then
    error "有 ${failed} 块磁盘 SMART 自检失败"
    return 1
  fi
  ok "SMART 检查完成（${#devs[@]} 块磁盘）"
  return 0
}

# ---------------------------------------------------------------------------
# ZFS
# ---------------------------------------------------------------------------
storage_zfs_require() {
  if have zpool; then return 0; fi
  error "未安装 ZFS 工具（apt_install zfsutils-linux）"
  return 1
}

storage_zfs_pools() {
  have zpool || return 1
  zpool list -H -o name 2>/dev/null
}

storage_zfs_pool_exists() {
  local pool="${1:-}"
  [ -n "$pool" ] || return 1
  storage_zfs_pools | awk -v p="$pool" '$1==p {f=1} END {exit !f}'
}

storage_zfs_status() {
  storage_zfs_require || return 1
  local rows
  rows="$(zpool list -H -o name,size,alloc,free,cap,health,frag 2>/dev/null)"

  if ((PT_JSON)); then
    local first=1 name size alloc free cap health frag
    local count
    printf '{"pools": ['
    while IFS=$'\t' read -r name size alloc free cap health frag; do
      [ -n "${name:-}" ] || continue
      cap="${cap%\%}"
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s, %s, %s}' \
        "$(jstr name "$name")" "$(jstr size "$size")" "$(jstr allocated "$alloc")" \
        "$(jstr free "$free")" "$(jnum capacity_pct "${cap:-0}")" \
        "$(jstr health "$health")" "$(jstr fragmentation "${frag:--}")"
    done <<<"$rows"
    count="$(printf '%s\n' "$rows" | grep -c . || true)"
    printf '], %s, %s}\n' "$(jnum count "$count")" "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_section "ZFS 池"
  {
    printf '池\t大小\t已用\t可用\t使用率\t状态\t碎片\n'
    local name size alloc free cap health frag
    while IFS=$'\t' read -r name size alloc free cap health frag; do
      [ -n "${name:-}" ] || continue
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$name" "$size" "$alloc" "$free" "$cap" "$health" "${frag:--}"
    done <<<"$rows"
  } | print_table
  ui_section "池详情（zpool status）"
  zpool status 2>/dev/null | sed 's/^/  /'
  ui_section "数据集（zfs list）"
  zfs list -o name,used,avail,refer,mountpoint 2>/dev/null | head -n 40 | sed 's/^/  /'
}

storage_zfs_scrub() {
  local pool="${1:-}" p=""
  storage_zfs_require || return 1
  local -a pools=()
  if [ -n "$pool" ]; then
    storage_zfs_pool_exists "$pool" || {
      error "ZFS 池不存在：$pool"
      return 1
    }
    pools=("$pool")
  else
    while IFS= read -r p; do
      [ -n "$p" ] && pools+=("$p")
    done < <(storage_zfs_pools)
  fi
  if ((${#pools[@]} == 0)); then
    warn "没有可校验的 ZFS 池"
    return 1
  fi
  ui_section "发起 scrub"
  ui_kv "目标池" "${pools[*]}"
  ui_note "scrub 会完整读取池中数据，持续期间 I/O 压力上升，但线程优先级较低"
  if ! confirm "开始 scrub？" y; then
    info "已取消"
    return 0
  fi
  local rc=0
  for p in "${pools[@]}"; do
    info "scrub：$p"
    run zpool scrub "$p" || rc=1
  done
  ((rc == 0)) && audit "storage zfs scrub pools=${pools[*]}"
  ok "已下发（无 -w 时后台执行），查看进度：zpool status"
  return "$rc"
}

storage_zfs_trim() {
  local pool="${1:-}" p=""
  local -a pools=()
  if have zpool; then
    if [ -n "$pool" ]; then
      storage_zfs_pool_exists "$pool" || {
        error "ZFS 池不存在：$pool"
        return 1
      }
      pools=("$pool")
    else
      while IFS= read -r p; do
        [ -n "$p" ] && pools+=("$p")
      done < <(storage_zfs_pools)
    fi
  fi
  if ((${#pools[@]} == 0)); then
    if have fstrim; then
      ui_section "TRIM（fstrim）"
      run fstrim -av || return 1
      audit "storage zfs trim fstrim=all"
      ok "已对可 TRIM 的文件系统执行 fstrim"
      return 0
    fi
    error "既没有 ZFS 池也没有 fstrim（util-linux）"
    return 1
  fi

  ui_section "TRIM：${pools[*]}"
  ui_note "zpool trim 会立即回收已释放块；autotrim=on 的池可跳过此步"
  if ! confirm "开始 TRIM？" y; then
    info "已取消"
    return 0
  fi
  local any_fail=0
  for p in "${pools[@]}"; do
    info "TRIM：$p"
    if ! run zpool trim "$p"; then
      any_fail=1
    fi
  done
  if ((any_fail)); then
    warn "zpool trim 不可用（旧版 ZFS 或池不支持），改用 fstrim"
    if have fstrim; then
      run fstrim -av || return 1
    else
      warn "缺少 fstrim，无法回退"
    fi
  fi
  audit "storage zfs trim pools=${pools[*]}"
  ok "TRIM 已执行（zpool trim 默认异步，加 -w 可等待完成）"
}

storage_zfs_create() {
  local pool="${1:-}"
  shift || true
  local -a disks=("$@")
  storage_zfs_require || return 1

  [ -n "$pool" ] || {
    error "用法：storage zfs create <池名> <磁盘...>"
    return 2
  }
  if ((${#disks[@]} == 0)); then
    error "至少需要一个磁盘，例如：storage zfs create tank sdb sdc"
    return 2
  fi
  if [[ ! "$pool" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]]; then
    error "池名不合法：$pool（需字母开头，仅含字母/数字/_ . -）"
    return 2
  fi
  if storage_zfs_pool_exists "$pool"; then
    error "ZFS 池已存在：$pool"
    return 1
  fi

  local -a devs=()
  local d dev
  for d in "${disks[@]}"; do
    case "$d" in
      /dev/*) dev="$d" ;;
      *) dev="/dev/$d" ;;
    esac
    if [ ! -e "$dev" ]; then
      error "磁盘设备不存在：$dev"
      return 1
    fi
    devs+=("$dev")
  done

  ui_section "创建 ZFS 池"
  ui_kv "池名" "$pool"
  ui_kv "设备" "${devs[*]}"
  ui_warn_box "警告：zpool create -f 会覆盖磁盘上已有的分区表与文件系统签名，数据将不可恢复"
  if ! confirm "确认在这些磁盘上创建池 $pool？" n; then
    info "已取消"
    return 0
  fi
  if ! run zpool create -f "$pool" "${devs[@]}"; then
    error "创建失败，请检查磁盘是否被占用（zpool status / lsblk / dmesg）"
    return 1
  fi
  ok "已创建 ZFS 池 $pool"
  ui_note "后续可用：zpool status $pool · zfs create ${pool}/data · pvesm add zfspool <名称> --pool ${pool}/data"
  audit "storage zfs create pool=$pool disks=${devs[*]}"
}

storage_zfs_destroy() {
  local pool="${1:-}"
  storage_zfs_require || return 1
  [ -n "$pool" ] || {
    error "用法：storage zfs destroy <池名>"
    return 2
  }
  storage_zfs_pool_exists "$pool" || {
    error "ZFS 池不存在：$pool"
    return 1
  }

  ui_section "销毁 ZFS 池"
  ui_warn_box "警告：zpool destroy 会删除池及其所有数据集，数据不可恢复"
  zpool list -H -o name,size,alloc,free,health "$pool" 2>/dev/null | sed 's/^/  /'
  local typed
  typed="$(prompt_required "请输入池名 $pool 以确认")" || return 1
  if [ "$typed" != "$pool" ]; then
    warn "输入不匹配（$typed），已取消"
    return 1
  fi
  if ! confirm "最终确认销毁 $pool？" n; then
    info "已取消"
    return 0
  fi
  run zpool destroy "$pool" || return 1
  ok "已销毁 ZFS 池 $pool"
  audit "storage zfs destroy pool=$pool"
}

storage_zfs_usage() {
  cat <<'EOF'
用法：pve-tools storage zfs <子动作>

  status            池列表 + zpool status + 数据集
  scrub [池]        发起 scrub 校验（不指定池则全部）
  trim [池]         zpool trim；不支持时回退 fstrim
  create <池> <盘...>  创建池（zpool create -f，危险）
  destroy <池>      销毁池（需输入池名确认）
EOF
}

storage_zfs() {
  local sub="${1:-status}"
  shift || true
  case "$sub" in
    status | list) storage_zfs_status ;;
    scrub) storage_zfs_scrub "${1:-}" ;;
    trim) storage_zfs_trim "${1:-}" ;;
    create) storage_zfs_create "$@" ;;
    destroy | rm | remove) storage_zfs_destroy "${1:-}" ;;
    *)
      storage_zfs_usage >&2
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# LVM
# ---------------------------------------------------------------------------
storage_lvm() {
  local missing=()
  have pvs || missing+=(pvs)
  have vgs || missing+=(vgs)
  have lvs || missing+=(lvs)
  if ((${#missing[@]} > 0)); then
    warn "缺少 LVM 命令：${missing[*]}"
    if confirm "安装 lvm2？" y; then
      apt_install lvm2 || warn "安装失败，请手动执行：apt-get install -y lvm2"
    fi
  fi
  if ! have pvs && ! have vgs && ! have lvs; then
    error "LVM 工具不可用，无法查看 LVM 信息"
    return 1
  fi

  if have pvs; then
    ui_section "物理卷（pvs）"
    pvs 2>/dev/null | sed 's/^/  /'
  fi
  if have vgs; then
    ui_section "卷组（vgs）"
    vgs 2>/dev/null | sed 's/^/  /'
  fi
  if have lvs; then
    ui_section "逻辑卷（lvs）"
    lvs 2>/dev/null | sed 's/^/  /'
    ui_note "thin 池使用率可用：lvs -o lv_name,vg_name,data_percent,metadata_percent"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 添加 / 移除存储
# ---------------------------------------------------------------------------
storage_validate_content() {
  local list="${1:-}" tok
  ((${#list} > 0)) || return 0
  local IFS=','
  for tok in $list; do
    case "$tok" in
      images | rootdir | vztmpl | iso | backup | snippets) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

storage_add_usage() {
  cat <<'EOF'
用法：pve-tools storage add <nfs|cifs|dir|zfspool> <名称> [选项]

公共选项：
  --content <类型列表>   images,rootdir,vztmpl,iso,backup,snippets（逗号分隔）
  --nodes <节点列表>     仅在这些节点可用（逗号分隔）
  --disable              添加后先禁用

nfs    --server <地址> --export <导出路径> [--options <挂载选项>]
cifs   --server <地址> --share <共享名> [--username u] [--password p]
       [--domain 域] [--smbversion 3.0]
dir    --path <本地目录> [--shared] [--mkdir] [--is-mountpoint]
zfspool --pool <池/数据集> [--mountpoint <路径>]

说明：模块参数可直接传递；同时兼容 key=value 形式（如 server=10.0.0.5），
      便于脚本拼接参数。

示例：
  pve-tools storage add nfs nfs-backup --server 10.0.0.5 --export /data/backup --content backup
  pve-tools storage add dir usb-disk --path /mnt/usb --content backup,iso
EOF
}

storage_add() {
  local type="${1:-}" name="${2:-}"
  if [ -z "$type" ] || [ -z "$name" ]; then
    storage_add_usage >&2
    return 2
  fi
  shift 2 || true

  local server="" export_path="" share="" path="" content="" nodes="" options=""
  local pool="" mountpoint="" username="" password="" domain="" smbversion=""
  local shared=0 disable=0 mkdir=0 is_mountpoint=0
  local key val

  while (( $# )); do
    case "$1" in
      --server) shift; server="${1:-}" ;;
      --server=*) server="${1#*=}" ;;
      --export) shift; export_path="${1:-}" ;;
      --export=*) export_path="${1#*=}" ;;
      --share) shift; share="${1:-}" ;;
      --share=*) share="${1#*=}" ;;
      --path) shift; path="${1:-}" ;;
      --path=*) path="${1#*=}" ;;
      --content) shift; content="${1:-}" ;;
      --content=*) content="${1#*=}" ;;
      --nodes) shift; nodes="${1:-}" ;;
      --nodes=*) nodes="${1#*=}" ;;
      --options) shift; options="${1:-}" ;;
      --options=*) options="${1#*=}" ;;
      --pool) shift; pool="${1:-}" ;;
      --pool=*) pool="${1#*=}" ;;
      --mountpoint) shift; mountpoint="${1:-}" ;;
      --mountpoint=*) mountpoint="${1#*=}" ;;
      --username) shift; username="${1:-}" ;;
      --username=*) username="${1#*=}" ;;
      --password) shift; password="${1:-}" ;;
      --password=*) password="${1#*=}" ;;
      --domain) shift; domain="${1:-}" ;;
      --domain=*) domain="${1#*=}" ;;
      --smbversion) shift; smbversion="${1:-}" ;;
      --smbversion=*) smbversion="${1#*=}" ;;
      --shared) shared=1 ;;
      --disable) disable=1 ;;
      --mkdir) mkdir=1 ;;
      --is-mountpoint) is_mountpoint=1 ;;
      --dry-run | -n) : ;;
      *=*)
        # 兼容 key=value 形式，便于脚本拼接参数
        key="${1%%=*}"
        val="${1#*=}"
        case "$key" in
          server) server="$val" ;;
          export) export_path="$val" ;;
          share) share="$val" ;;
          path) path="$val" ;;
          content) content="$val" ;;
          nodes) nodes="$val" ;;
          options) options="$val" ;;
          pool) pool="$val" ;;
          mountpoint) mountpoint="$val" ;;
          username) username="$val" ;;
          password) password="$val" ;;
          domain) domain="$val" ;;
          smbversion) smbversion="$val" ;;
          *)
            error "未知参数：$1"
            storage_add_usage >&2
            return 2
            ;;
        esac
        ;;
      *)
        error "未知参数：$1"
        storage_add_usage >&2
        return 2
        ;;
    esac
    shift
  done

  case "$type" in
    nfs | cifs | dir | zfspool) ;;
    *)
      error "不支持的存储类型：$type（可选 nfs|cifs|dir|zfspool）"
      return 2
      ;;
  esac

  if [[ ! "$name" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]]; then
    error "存储 ID 不合法：$name（需字母开头，仅含字母/数字/_ . -）"
    return 2
  fi

  case "$type" in
    nfs)
      [ -n "$server" ] || die "nfs 需要 --server <地址>"
      [ -n "$export_path" ] || die "nfs 需要 --export <导出路径>"
      ;;
    cifs)
      [ -n "$server" ] || die "cifs 需要 --server <地址>"
      [ -n "$share" ] || die "cifs 需要 --share <共享名>"
      ;;
    dir)
      [ -n "$path" ] || die "dir 需要 --path <本地目录>"
      ;;
    zfspool)
      [ -n "$pool" ] || die "zfspool 需要 --pool <池/数据集>"
      ;;
  esac

  if [ -n "$content" ] && ! storage_validate_content "$content"; then
    error "content 含非法类型：$content"
    ui_note "允许：images,rootdir,vztmpl,iso,backup,snippets（逗号分隔）"
    return 2
  fi

  storage_require_pvesm || return 1
  if storage_exists "$name"; then
    error "存储 ID 已存在：$name"
    return 1
  fi

  local -a cmd=(pvesm add "$type" "$name")
  case "$type" in
    nfs)
      cmd+=(--server "$server" --export "$export_path")
      [ -n "$options" ] && cmd+=(--options "$options")
      ;;
    cifs)
      cmd+=(--server "$server" --share "$share")
      [ -n "$username" ] && cmd+=(--username "$username")
      [ -n "$password" ] && cmd+=(--password "$password")
      [ -n "$domain" ] && cmd+=(--domain "$domain")
      [ -n "$smbversion" ] && cmd+=(--smbversion "$smbversion")
      ;;
    dir)
      cmd+=(--path "$path")
      ((shared)) && cmd+=(--shared 1)
      ((mkdir)) && cmd+=(--mkdir 1)
      ((is_mountpoint)) && cmd+=(--is_mountpoint 1)
      ;;
    zfspool)
      cmd+=(--pool "$pool")
      [ -n "$mountpoint" ] && cmd+=(--mountpoint "$mountpoint")
      ;;
  esac
  [ -n "$content" ] && cmd+=(--content "$content")
  [ -n "$nodes" ] && cmd+=(--nodes "$nodes")
  ((disable)) && cmd+=(--disable 1)

  ui_section "添加存储"
  ui_kv "类型 / ID" "${type} / ${name}"
  case "$type" in
    nfs) ui_kv "服务器" "$server"; ui_kv "导出" "$export_path" ;;
    cifs) ui_kv "服务器" "$server"; ui_kv "共享" "$share" ;;
    dir) ui_kv "目录" "$path" ;;
    zfspool) ui_kv "池" "$pool" ;;
  esac
  ui_kv "content" "${content:-按 PVE 类型默认}"
  [ -n "$nodes" ] && ui_kv "节点" "$nodes"
  if [ -n "$password" ]; then
    ui_note "密码将通过命令行传给 pvesm，可能残留在 shell 历史中"
  fi
  if ! confirm "确认添加该存储？" y; then
    info "已取消"
    return 0
  fi

  run "${cmd[@]}" || {
    error "pvesm add 失败，请检查网络/路径/权限"
    return 1
  }
  ok "已添加存储 ${name}"
  ui_note "验证：pvesm status --storage ${name} · 内容：pvesm list ${name}"
  audit "storage add type=$type name=$name content=$content nodes=$nodes"
}

storage_add_wizard() {
  menu_choice "选择存储类型" \
    "1|NFS 共享" \
    "2|SMB/CIFS 共享" \
    "3|本地目录（dir）" \
    "4|ZFS 池（zfspool）"
  local type="$MENU_KEY"
  [ "$type" = "q" ] && return 0
  case "$type" in
    1) type="nfs" ;;
    2) type="cifs" ;;
    3) type="dir" ;;
    4) type="zfspool" ;;
  esac

  local name
  name="$(prompt_required "存储 ID（如 nfs-backup）")" || return 1

  local -a args=("$type" "$name")
  case "$type" in
    nfs)
      local server export_path
      server="$(prompt_required "服务器地址（IP 或域名）")" || return 1
      export_path="$(prompt_required "导出路径（如 /data/backup）")" || return 1
      args+=(--server "$server" --export "$export_path")
      ;;
    cifs)
      local server share username
      server="$(prompt_required "服务器地址")" || return 1
      share="$(prompt_required "共享名")" || return 1
      username="$(prompt_text "用户名（留空=匿名）" "")"
      args+=(--server "$server" --share "$share")
      [ -n "$username" ] && args+=(--username "$username")
      ;;
    dir)
      local path
      path="$(prompt_required "本地目录（如 /mnt/backup）")" || return 1
      args+=(--path "$path")
      ;;
    zfspool)
      local pool
      pool="$(prompt_required "ZFS 池或数据集（如 rpool/data）")" || return 1
      args+=(--pool "$pool")
      ;;
  esac

  local content nodes
  content="$(prompt_text "content 类型（逗号分隔）" "backup")"
  nodes="$(prompt_text "限制节点（留空=全部）" "")"
  [ -n "$content" ] && args+=(--content "$content")
  [ -n "$nodes" ] && args+=(--nodes "$nodes")
  storage_add "${args[@]}"
}

storage_remove() {
  local name="${1:-}"
  if [ -z "$name" ]; then
    error "用法：pve-tools storage remove <存储 ID>"
    return 2
  fi
  storage_require_pvesm || return 1
  if ! storage_exists "$name"; then
    error "存储不存在：$name"
    return 1
  fi

  local vols=0
  vols="$(pvesm list "$name" 2>/dev/null | tail -n +2 | grep -c . || true)"

  ui_section "移除存储"
  ui_kv "存储 ID" "$name"
  ui_kv "类型" "$(storage_type_of "$name")"
  ui_kv "卷数量" "$vols"
  if ((vols > 0)); then
    warn "该存储上仍有 ${vols} 个卷，PVE 会拒绝移除；请先迁移或删除这些卷"
  fi
  ui_note "移除只删除 PVE 的存储配置，不会删除 NFS/CIFS 服务端或磁盘上的数据"
  if ! confirm "确认移除存储 ${name}？" n; then
    info "已取消"
    return 0
  fi
  run pvesm remove "$name" || {
    error "移除失败（若提示存储在使用中，请先清理上面的卷）"
    return 1
  }
  ok "已移除存储 ${name}"
  audit "storage remove name=$name"
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
storage_zfs_menu() {
  while :; do
    ui_section "ZFS 管理"
    menu_choice "ZFS 操作" \
      "1|查看池状态与数据集" \
      "2|发起 scrub 校验" \
      "3|TRIM（回收 SSD 空间）" \
      "4|创建池（会清空磁盘）" \
      "5|销毁池"
    case "$MENU_KEY" in
      1) storage_zfs status ;;
      2)
        local p
        p="$(prompt_text "池名（留空=全部池）" "")"
        storage_zfs scrub "$p"
        ;;
      3)
        local pt
        pt="$(prompt_text "池名（留空=全部池）" "")"
        storage_zfs trim "$pt"
        ;;
      4)
        local pool disks_str
        pool="$(prompt_required "新池名称（如 tank）")" || {
          pause_enter
          continue
        }
        disks_str="$(prompt_required "磁盘列表（空格分隔，如 sdb sdc）")" || {
          pause_enter
          continue
        }
        local -a darr=()
        read -r -a darr <<<"$disks_str"
        storage_zfs create "$pool" "${darr[@]}"
        ;;
      5)
        local dpool
        dpool="$(prompt_required "要销毁的池名")" || {
          pause_enter
          continue
        }
        storage_zfs destroy "$dpool"
        ;;
      q | Q) return 0 ;;
    esac
    pause_enter
  done
}

module_storage_menu() {
  while :; do
    ui_clear
    ui_banner
    ui_kv "存储配置" "$STORAGE_CFG"
    ui_kv "告警阈值" "$(storage_warn_pct)%"
    ui_kv "ZFS" "$(if have zpool; then storage_zfs_pools | tr '\n' ' '; else echo '未安装'; fi)"
    menu_choice "存储管理" \
      "1|存储状态（pvesm status + content）" \
      "2|使用率与告警" \
      "3|物理磁盘与 SSD/HDD 统计" \
      "4|磁盘 SMART 健康" \
      "5|ZFS 管理（子菜单）" \
      "6|LVM 摘要（pvs/vgs/lvs）" \
      "7|添加存储（nfs/cifs/dir/zfspool）" \
      "8|移除存储"
    case "$MENU_KEY" in
      1) storage_status; pause_enter ;;
      2) storage_usage; pause_enter ;;
      3) storage_disks; pause_enter ;;
      4) storage_smart; pause_enter ;;
      5) storage_zfs_menu ;;
      6) storage_lvm; pause_enter ;;
      7) storage_add_wizard; pause_enter ;;
      8)
        local rname
        rname="$(prompt_text "要移除的存储 ID" "")"
        [ -n "$rname" ] && storage_remove "$rname"
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
storage_usage_help() {
  cat <<'EOF'
用法：pve-tools storage <动作>

  status | list           存储状态（名称/类型/状态/总量/可用/使用率/content，支持 --json）
  usage                   使用率告警（超过阈值退出码 1，支持 --json）
  disks                   物理磁盘清单与 SSD/HDD 统计（支持 --json）
  smart [设备]            磁盘 SMART；不指定设备时汇总全部磁盘
  zfs status              池列表 + zpool status + 数据集
  zfs scrub [池]          发起 scrub 校验
  zfs trim [池]           zpool trim（回退 fstrim）
  zfs create <池> <盘...>  创建池（zpool create -f）
  zfs destroy <池>         销毁池（需输入池名确认）
  lvm                     pvs/vgs/lvs 摘要
  add <类型> <名称> [选项]  添加存储（nfs|cifs|dir|zfspool，详见 storage add --help）
  remove <名称>            移除存储配置（需确认）

示例：
  pve-tools storage status --json
  pve-tools storage smart sda
  pve-tools storage zfs scrub tank
  pve-tools storage add nfs nfs-bak --server 10.0.0.5 --export /data/bak --content backup
EOF
}

module_storage_run() {
  local action="${1:-}"
  shift || true
  case "$action" in
    status | list | show) storage_status ;;
    usage | check | usage-check) storage_usage ;;
    disks | disk-list | lsblk) storage_disks ;;
    smart) storage_smart "${1:-}" ;;
    zfs) storage_zfs "$@" ;;
    lvm) storage_lvm ;;
    add)
      if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
        storage_add_usage
        return 0
      fi
      storage_add "$@"
      ;;
    remove | rm | delete | del) storage_remove "${1:-}" ;;
    *)
      storage_usage_help >&2
      return 2
      ;;
  esac
}
