#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/backup.sh — 备份与恢复
# 覆盖：备份文件清单、任务配置（/etc/pve-tools/backup.conf）、立即备份（vzdump）、
#       systemd timer 计划任务、保留策略清理、备份时效、恢复（qmrestore / pct restore）、
#       Proxmox Backup Server 接入引导。
# shellcheck shell=bash

BACKUP_CONF="$(pt_path /etc/pve-tools/backup.conf)"
BACKUP_UNIT_DIR="$(pt_path /etc/systemd/system)"
BACKUP_SERVICE="pve-tools-backup.service"
BACKUP_TIMER="pve-tools-backup.timer"

# 任务字段（顺序不可变）：name|vmid|storage|mode|compress|keep|schedule
BACKUP_CONF_FIELDS="name|vmid|storage|mode|compress|keep|schedule"

# ---------------------------------------------------------------------------
# 配置读取路径
# ---------------------------------------------------------------------------
backup_dir() { cfg_get backup_dir /var/lib/vz/dump; }

backup_default_storage() { cfg_get backup_storage local; }

backup_default_mode() { cfg_get backup_mode snapshot; }

backup_default_compress() { cfg_get backup_compress zstd; }

backup_default_keep() { cfg_get backup_keep 7; }

backup_max_age() {
  local v
  v="$(cfg_get backup_max_age 14)"
  [[ "$v" =~ ^[0-9]+$ ]] || v=14
  printf '%s' "$v"
}

backup_conf_header() {
  cat <<'EOF'
# /etc/pve-tools/backup.conf —— pve-tools 备份任务表（工具读写，也可手工编辑）
# 每行一个任务，字段用 | 分隔，顺序固定：
#   name|vmid|storage|mode|compress|keep|schedule
#
#   name      任务名，唯一；字母数字开头，可含 _ . -
#   vmid      guest ID 或 all
#   storage   pvesm 存储 ID（需启用 backup 内容）
#   mode      snapshot | stop | suspend
#   compress  zstd | gzip | lzo | 0
#   keep      保留份数（prune 的默认值，正整数）
#   schedule  计划描述，仅作备注（真正触发靠 systemd timer / cron）
#
# 示例（去掉行首 # 即可启用）：
# daily-all|all|local|snapshot|zstd|7|daily 03:00
# web-100|100|local|snapshot|zstd|14|daily 03:30
EOF
}

backup_conf_init() {
  [ -f "$BACKUP_CONF" ] && return 0
  write_file "$BACKUP_CONF" "$(backup_conf_header)" 600
}

backup_jobs_raw() {
  [ -f "$BACKUP_CONF" ] || return 0
  awk '/^[[:space:]]*#/ { next } /^[[:space:]]*$/ { next } { print }' "$BACKUP_CONF"
}

# 删除指定任务行，保留注释与空行
backup_conf_without() {
  local name="$1"
  [ -f "$BACKUP_CONF" ] || return 0
  awk -v n="$name" '
    /^[[:space:]]*#/ { print; next }
    /^[[:space:]]*$/ { print; next }
    { split($0, f, "|"); if (f[1] != n) print }' "$BACKUP_CONF"
}

backup_job_exists() {
  [ -n "${1:-}" ] || return 1
  backup_jobs_raw | awk -F'|' -v n="$1" '$1 == n { f = 1 } END { exit !f }'
}

# 按 vmid 查任务名（用于 run <vmid> 时沿用任务参数）
backup_job_by_vmid() {
  local vmid="$1"
  backup_jobs_raw | awk -F'|' -v v="$vmid" '$2 == v { print $1; exit }'
}

# 载入任务到 BJ_* 变量（含默认值补齐）
backup_job_apply_defaults() {
  [ -n "$BJ_STORAGE" ] || BJ_STORAGE="$(backup_default_storage)"
  [ -n "$BJ_MODE" ] || BJ_MODE="$(backup_default_mode)"
  [ -n "$BJ_COMPRESS" ] || BJ_COMPRESS="$(backup_default_compress)"
  [ -n "$BJ_KEEP" ] || BJ_KEEP="$(backup_default_keep)"
}

backup_job_load() {
  local name="${1:-}" line=""
  BJ_NAME="" BJ_VMID="" BJ_STORAGE="" BJ_MODE="" BJ_COMPRESS="" BJ_KEEP="" BJ_SCHEDULE=""
  [ -n "$name" ] || return 1
  line="$(backup_jobs_raw | awk -F'|' -v n="$name" '$1 == n { print; exit }')"
  [ -n "$line" ] || return 1
  IFS='|' read -r BJ_NAME BJ_VMID BJ_STORAGE BJ_MODE BJ_COMPRESS BJ_KEEP BJ_SCHEDULE <<<"$line"
  backup_job_apply_defaults
  return 0
}

backup_job_load_for_vmid() {
  local vmid="$1" name
  name="$(backup_job_by_vmid "$vmid")"
  [ -n "$name" ] || return 1
  backup_job_load "$name"
}

backup_job_upsert() {
  local name="$1" vmid="$2" storage="$3" mode="$4" compress="$5" keep="$6" schedule="$7"
  local line content
  backup_conf_init
  line="${name}|${vmid}|${storage}|${mode}|${compress}|${keep}|${schedule}"
  content="$(backup_conf_without "$name")"
  content="${content%$'\n'}"
  if [ -n "$content" ]; then
    content="${content}"$'\n'
  fi
  content="${content}${line}"$'\n'
  write_file "$BACKUP_CONF" "$content" 600
}

backup_job_remove() {
  local name="$1" content
  [ -f "$BACKUP_CONF" ] || return 0
  content="$(backup_conf_without "$name")"
  content="${content%$'\n'}"
  if [ -n "$content" ]; then
    content="${content}"$'\n'
  fi
  write_file "$BACKUP_CONF" "$content" 600
}

# pvesm status 的 --content 过滤在旧版本可能不支持，失败时回退到全量列表
backup_pvesm_status() {
  have pvesm || return 1
  local out
  out="$(pvesm status --content backup 2>/dev/null)" || out=""
  if [ -z "$out" ]; then
    out="$(pvesm status 2>/dev/null)" || return 1
  fi
  printf '%s' "$out"
}

backup_storage_exists() {
  local name="$1" out
  out="$(backup_pvesm_status)" || return 0
  printf '%s\n' "$out" | awk -v n="$name" 'NR > 1 && $1 == n { f = 1 } END { exit !f }'
}

backup_storage_names() {
  local out
  out="$(backup_pvesm_status)" || return 0
  printf '%s\n' "$out" | awk 'NR > 1 && $1 != "" { print $1 }'
}

# ---------------------------------------------------------------------------
# 备份文件解析
# ---------------------------------------------------------------------------
# vzdump-qemu-100-2024_01_01-00_00_00.vma.zst -> qemu|100|2024-01-01 00:00:00
backup_parse_name() {
  local base="${1:-}"
  base="$(basename "$base")"
  if [[ "$base" =~ ^vzdump-(qemu|lxc)-([0-9]+)-([0-9]{4})_([0-9]{2})_([0-9]{2})-([0-9]{2})_([0-9]{2})_([0-9]{2}) ]]; then
    printf '%s|%s|%s-%s-%s %s:%s:%s' \
      "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" \
      "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}" \
      "${BASH_REMATCH[6]}" "${BASH_REMATCH[7]}" "${BASH_REMATCH[8]}"
    return 0
  fi
  return 1
}

# 输出 TSV（按修改时间倒序）：时间戳 大小 类型 ID 时间字符串 基名
backup_files_rows() {
  local dir ts size file parsed type vmid rest ds base
  dir="$(backup_dir)"
  [ -d "$dir" ] || return 1
  while IFS=$'\t' read -r ts size file; do
    [ -n "${file:-}" ] || continue
    base="$(basename "$file")"
    case "$base" in
      *.log | *.notes | *.tmp) continue ;;
    esac
    parsed="$(backup_parse_name "$base")" || continue
    type="${parsed%%|*}"
    rest="${parsed#*|}"
    vmid="${rest%%|*}"
    ds="${rest#*|}"
    ts="${ts%%.*}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ts" "${size:-0}" "$type" "$vmid" "$ds" "$base"
  done < <(find "$dir" -maxdepth 1 -type f -name 'vzdump-*' -printf '%T@\t%s\t%p\n' 2>/dev/null | sort -rn)
}

backup_all_ids() {
  {
    if have qm; then
      qm list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1 }' | while IFS= read -r id; do
        # 模板不能直接 vzdump，跳过（template: 1）；< /dev/null 避免抢走循环的 stdin
        if qm config "$id" </dev/null 2>/dev/null | grep -q '^template: 1'; then continue; fi
        printf '%s\n' "$id"
      done
    fi
    if have pct; then
      pct list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1 }'
    fi
  } | sort -n -u
}

backup_guest_rows() {
  local id name
  if have qm; then
    qm list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { printf "qemu\t%s\t%s\n", $1, $2 }'
  fi
  if have pct; then
    while IFS= read -r id; do
      name="$(pct config "$id" 2>/dev/null | sed -n 's/^hostname: //p' | head -n1)"
      printf 'lxc\t%s\t%s\n' "$id" "${name:--}"
    done < <(pct list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1 }')
  fi
}

backup_guest_in_use() {
  local id="$1"
  if have qm && qm status "$id" >/dev/null 2>&1; then return 0; fi
  if have pct && pct status "$id" >/dev/null 2>&1; then return 0; fi
  return 1
}

# ---------------------------------------------------------------------------
# 列表
# ---------------------------------------------------------------------------
backup_jobs_json() {
  local line name vmid storage mode compress keep schedule first=1
  printf '['
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS='|' read -r name vmid storage mode compress keep schedule <<<"$line"
    [[ "$keep" =~ ^[0-9]+$ ]] || keep=0
    ((first)) || printf ', '
    first=0
    printf '{%s, %s, %s, %s, %s, %s, %s}' \
      "$(jstr name "$name")" "$(jstr vmid "$vmid")" "$(jstr storage "$storage")" \
      "$(jstr mode "$mode")" "$(jstr compress "$compress")" \
      "$(jnum keep "$keep")" "$(jstr schedule "$schedule")"
  done < <(backup_jobs_raw)
  printf ']'
}

backup_jobs() {
  if ((PT_JSON)); then
    printf '{"jobs": '
    backup_jobs_json
    printf '}\n'
    return 0
  fi
  ui_section "备份任务（${BACKUP_CONF}）"
  ui_note "字段格式：${BACKUP_CONF_FIELDS}"
  local line name vmid storage mode compress keep schedule n=0 rows=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS='|' read -r name vmid storage mode compress keep schedule <<<"$line"
    n=$((n + 1))
    rows+="${name:--}"$'\t'"${vmid:--}"$'\t'"${storage:--}"$'\t'"${mode:--}"$'\t'"${compress:--}"$'\t'"${keep:--}"$'\t'"${schedule:--}"$'\n'
  done < <(backup_jobs_raw)
  if ((n == 0)); then
    ui_note "尚无任务。可用 pve-tools backup job add 添加，或直接编辑该文件"
    return 0
  fi
  {
    printf '名称\tVMID\t存储\t模式\t压缩\t保留\t计划\n'
    printf '%s' "$rows"
  } | print_table
}

backup_list() {
  local dir rows count=0 total=0
  dir="$(backup_dir)"
  rows="$(backup_files_rows)"
  read -r count total <<<"$(printf '%s\n' "$rows" | awk -F'\t' 'NF { n++; t += $2 } END { printf "%d %d\n", n, t }')"

  if ((PT_JSON)); then
    local first=1 ts size type vmid ds base
    printf '{"backup_dir": "%s", "backups": [' "$(json_escape "$dir")"
    while IFS=$'\t' read -r ts size type vmid ds base; do
      [ -n "${base:-}" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s, %s, %s}' \
        "$(jstr file "$base")" "$(jstr type "$type")" "$(jnum vmid "$vmid")" \
        "$(jnum size_bytes "${size:-0}")" "$(jnum mtime "$ts")" \
        "$(jstr datetime "$ds")" "$(jstr path "${dir}/${base}")"
    done <<<"$rows"
    printf '], %s, %s, "jobs": ' "$(jnum count "$count")" "$(jnum total_bytes "$total")"
    backup_jobs_json
    printf ', %s}\n' "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_section "备份文件（${dir}）"
  if ((count == 0)); then
    ui_note "未发现 vzdump-* 备份文件（目录不存在或无备份）"
  else
    {
      printf '时间\t大小\t类型\tID\t文件\n'
      local ts size type vmid ds base
      while IFS=$'\t' read -r ts size type vmid ds base; do
        [ -n "${base:-}" ] || continue
        printf '%s\t%s\t%s\t%s\t%s\n' "$ds" "$(human_bytes "${size:-0}")" "$type" "$vmid" "$base"
      done <<<"$rows"
    } | print_table
    ui_kv "备份数量" "$count"
    ui_kv "总大小" "$(human_bytes "$total")"
  fi
  backup_jobs
}

# ---------------------------------------------------------------------------
# 任务增删
# ---------------------------------------------------------------------------
backup_job_usage() {
  cat <<'EOF'
用法：pve-tools backup job <add|del> ...

  job add <名称> <vmid|all> <存储> [选项]
      --mode snapshot|stop|suspend      备份模式（默认 snapshot）
      --compress zstd|gzip|lzo|0        压缩方式（默认 zstd）
      --keep N                          保留份数（默认 7）
      --schedule "daily 03:00"          计划描述（仅备注）

  job del <名称>                        删除任务（需确认）

说明：模块参数可直接传递；同时兼容 key=value 形式（如 mode=snapshot、keep=7），
      便于脚本拼接参数。

示例：
  pve-tools backup job add daily-all all local --mode snapshot --compress zstd --keep 7
  pve-tools backup job add web-100 100 local --keep 14 --schedule "daily 03:30"
  pve-tools backup job add daily-all all local mode=snapshot compress=zstd keep=7
EOF
}

backup_job_add() {
  local name="${1:-}" vmid="${2:-}" storage="${3:-}"
  if (( $# >= 3 )); then shift 3; else shift $#; fi
  local mode="" compress="" keep="" schedule="" key val
  while (( $# )); do
    case "$1" in
      --mode) shift; mode="${1:-}" ;;
      --mode=*) mode="${1#*=}" ;;
      --compress) shift; compress="${1:-}" ;;
      --compress=*) compress="${1#*=}" ;;
      --keep) shift; keep="${1:-}" ;;
      --keep=*) keep="${1#*=}" ;;
      --schedule) shift; schedule="${1:-}" ;;
      --schedule=*) schedule="${1#*=}" ;;
      --dry-run | -n) : ;;
      *=*)
        key="${1%%=*}"
        val="${1#*=}"
        case "$key" in
          mode) mode="$val" ;;
          compress) compress="$val" ;;
          keep) keep="$val" ;;
          schedule) schedule="$val" ;;
          *)
            error "未知参数：$1"
            backup_job_usage >&2
            return 2
            ;;
        esac
        ;;
      *)
        error "未知参数：$1"
        backup_job_usage >&2
        return 2
        ;;
    esac
    shift
  done

  if [ -z "$name" ] || [ -z "$vmid" ] || [ -z "$storage" ]; then
    backup_job_usage >&2
    return 2
  fi
  if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    error "任务名不合法：${name}（字母数字开头，仅含字母/数字/_ . -）"
    return 2
  fi
  case "$vmid" in
    all) ;;
    *)
      [[ "$vmid" =~ ^[0-9]+$ ]] || {
        error "vmid 必须是数字或 all：${vmid}"
        return 2
      }
      ;;
  esac

  [ -n "$mode" ] || mode="$(backup_default_mode)"
  case "$mode" in
    snapshot | stop | suspend) ;;
    *)
      error "mode 只支持 snapshot|stop|suspend：${mode}"
      return 2
      ;;
  esac

  [ -n "$compress" ] || compress="$(backup_default_compress)"
  case "$compress" in
    zstd | gzip | lzo | 0) ;;
    none | no) compress="0" ;;
    *)
      error "compress 只支持 zstd|gzip|lzo|0：${compress}"
      return 2
      ;;
  esac

  [ -n "$keep" ] || keep="$(backup_default_keep)"
  if [[ ! "$keep" =~ ^[0-9]+$ ]] || ((keep < 1)); then
    error "--keep 需为正整数：${keep}"
    return 2
  fi
  [ -n "$schedule" ] || schedule="manual"

  if ! backup_storage_exists "$storage"; then
    error "存储 ${storage} 不存在，或未启用 backup 内容"
    local cands
    cands="$(backup_storage_names || true)"
    [ -n "$cands" ] && ui_note "可用存储：$(printf '%s' "$cands" | tr '\n' ' ')"
    return 1
  fi
  if backup_job_exists "$name"; then
    warn "任务 ${name} 已存在，将被覆盖"
  fi

  ui_section "写入备份任务"
  ui_kv "名称" "$name"
  ui_kv "vmid" "$vmid"
  ui_kv "存储" "$storage"
  ui_kv "模式 / 压缩" "${mode} / ${compress}"
  ui_kv "保留份数" "$keep"
  ui_kv "计划（备注）" "$schedule"
  if ! confirm "确认写入 ${BACKUP_CONF}？" y; then
    info "已取消"
    return 0
  fi
  backup_job_upsert "$name" "$vmid" "$storage" "$mode" "$compress" "$keep" "$schedule" || return 1
  ok "任务 ${name} 已保存"
  ui_note "立即执行：pve-tools backup run ${name} · 计划任务：pve-tools backup schedule install"
  audit "backup job add name=$name vmid=$vmid storage=$storage mode=$mode compress=$compress keep=$keep"
}

backup_job_del() {
  local name="${1:-}"
  if [ -z "$name" ]; then
    error "用法：pve-tools backup job del <名称>"
    return 2
  fi
  backup_conf_init
  if ! backup_job_exists "$name"; then
    error "任务不存在：${name}"
    return 1
  fi
  if ! confirm "删除任务 ${name}（不会删除已有备份文件）？" n; then
    info "已取消"
    return 0
  fi
  backup_job_remove "$name" || return 1
  ok "任务 ${name} 已删除"
  audit "backup job del name=$name"
}

# ---------------------------------------------------------------------------
# 执行备份
# ---------------------------------------------------------------------------
backup_run() {
  local target="${1:-}"
  if [ -z "$target" ]; then
    error "用法：pve-tools backup run <任务名|vmid|all>"
    return 2
  fi
  if ! have vzdump; then
    error "缺少 vzdump 命令（pve-manager 未安装或不完整）"
    return 1
  fi
  backup_conf_init
  BJ_NAME="" BJ_VMID="" BJ_STORAGE="" BJ_MODE="" BJ_COMPRESS="" BJ_KEEP="" BJ_SCHEDULE=""

  local expand_all=0 label="" id
  local -a ids=()
  if [ "$target" = "all" ]; then
    expand_all=1
    label="全部 guest"
    if backup_job_load_for_vmid all; then
      label="任务 $(backup_job_by_vmid all)（vmid=all）"
    fi
  elif backup_job_load "$target"; then
    label="任务 ${target}"
    if [ "$BJ_VMID" = "all" ]; then
      expand_all=1
    else
      ids=("$BJ_VMID")
    fi
  elif [[ "$target" =~ ^[0-9]+$ ]]; then
    label="guest ${target}"
    if backup_job_load_for_vmid "$target"; then
      label="任务 $(backup_job_by_vmid "$target")（vmid=${target}）"
    fi
    ids=("$target")
  else
    error "找不到任务或非法目标：${target}（可用任务名、数字 vmid 或 all）"
    backup_jobs
    return 2
  fi

  if ((expand_all)); then
    ids=()
    while IFS= read -r id; do
      [ -n "$id" ] && ids+=("$id")
    done < <(backup_all_ids)
  fi
  if ((${#ids[@]} == 0)); then
    warn "没有可备份的虚拟机/容器"
    return 1
  fi

  local storage mode compress keep
  storage="${BJ_STORAGE:-$(backup_default_storage)}"
  mode="${BJ_MODE:-$(backup_default_mode)}"
  compress="${BJ_COMPRESS:-$(backup_default_compress)}"
  keep="${BJ_KEEP:-$(backup_default_keep)}"

  if ! backup_storage_exists "$storage"; then
    error "存储 ${storage} 不存在或未启用 backup 内容（检查：pvesm status --content backup）"
    return 1
  fi

  ui_section "备份计划"
  ui_kv "来源" "$label"
  ui_kv "目标存储" "$storage"
  ui_kv "模式 / 压缩" "${mode} / ${compress}"
  ui_kv "保留份数" "$keep"
  ui_kv "guest 数量" "${#ids[@]}"
  ui_kv "guest 列表" "${ids[*]}"

  # 数字目标先确认 guest 存在，避免 vzdump 执行到一半才失败
  if ((!expand_all)); then
    local -a present=()
    for id in "${ids[@]}"; do
      if qm status "$id" >/dev/null 2>&1 || pct status "$id" >/dev/null 2>&1; then
        present+=("$id")
      else
        warn "guest ${id} 不存在，已跳过"
      fi
    done
    ids=("${present[@]}")
    if ((${#ids[@]} == 0)); then
      error "没有可备份的 guest"
      return 1
    fi
  fi

  local ok_n=0 fail_n=0
  local -a failed=()
  for id in "${ids[@]}"; do
    info "备份 guest ${id} -> ${storage}（mode=${mode}, compress=${compress}）"
    if run_live vzdump "$id" --storage "$storage" --mode "$mode" --compress "$compress" \
      --notes-template "{{guestname}}"; then
      ok_n=$((ok_n + 1))
      audit "backup run vmid=$id storage=$storage mode=$mode compress=$compress"
    else
      fail_n=$((fail_n + 1))
      failed+=("$id")
      warn "guest ${id} 备份失败，继续处理下一个"
    fi
  done

  if ((PT_DRY_RUN)); then
    ui_section "备份结果（演练）"
    ui_kv "计划备份" "${#ids[@]} 台"
    ui_note "未执行实际备份，以上仅为命令预览"
    return 0
  fi

  ui_section "备份结果"
  ui_kv "成功" "$ok_n"
  ui_kv "失败" "$fail_n"
  if ((fail_n > 0)); then
    error "失败的 guest：${failed[*]}（请查看 /var/log/pve/tasks 或 vzdump 输出）"
    return 1
  fi
  ok "全部备份完成（备份目录：$(backup_dir)，实际位置取决于存储类型）"
}

# ---------------------------------------------------------------------------
# 计划任务（systemd timer）
# ---------------------------------------------------------------------------
backup_schedule_bin() {
  local bin=""
  bin="$(command -v pve-tools 2>/dev/null || true)"
  [ -n "$bin" ] || bin="/usr/local/sbin/pve-tools"
  printf '%s' "$bin"
}

backup_service_unit() {
  local bin="$1"
  cat <<EOF
[Unit]
Description=pve-tools 每日备份（自动生成，请勿手工编辑）
After=pve-cluster.service pvestatd.service

[Service]
Type=oneshot
ExecStart=${bin} backup run-all
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
EOF
}

backup_timer_unit() {
  local time="$1"
  cat <<EOF
[Unit]
Description=pve-tools 每日备份定时器（自动生成）

[Timer]
OnCalendar=*-*-* ${time}:00
Persistent=true
RandomizedDelaySec=300
Unit=${BACKUP_SERVICE}

[Install]
WantedBy=timers.target
EOF
}

backup_schedule_install() {
  local time="" bin
  while (( $# )); do
    case "$1" in
      --time) shift; time="${1:-}" ;;
      --time=*) time="${1#*=}" ;;
      time=*) time="${1#*=}" ;;
      --dry-run | -n) : ;;
      -*) error "未知参数：$1"; return 2 ;;
      *)
        if [ -z "$time" ]; then
          time="$1"
        fi
        ;;
    esac
    shift
  done
  if ! have systemctl; then
    error "未检测到 systemd，无法安装计划任务；请改用 cron"
    return 1
  fi
  [ -n "$time" ] || time="$(cfg_get backup_time 03:30)"
  if [[ ! "$time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    error "时间格式应为 HH:MM（24 小时制）：${time}"
    return 2
  fi
  bin="$(backup_schedule_bin)"
  if [ ! -x "$bin" ]; then
    warn "未找到可执行文件 ${bin}；请先安装 pve-tools（安装脚本通常放到 /usr/local/sbin）"
  fi

  ui_section "安装计划任务"
  ui_kv "执行时间" "每天 ${time}"
  ui_kv "执行命令" "${bin} backup run-all"
  ui_kv "单元文件" "${BACKUP_UNIT_DIR}/${BACKUP_SERVICE}、${BACKUP_TIMER}"
  ui_note "备份任务来自 ${BACKUP_CONF} 中 vmid=all 的任务，否则使用默认存储"
  if ! confirm "写入并启用 systemd timer？" y; then
    info "已取消"
    return 0
  fi
  write_file "${BACKUP_UNIT_DIR}/${BACKUP_SERVICE}" "$(backup_service_unit "$bin")" 644 || return 1
  write_file "${BACKUP_UNIT_DIR}/${BACKUP_TIMER}" "$(backup_timer_unit "$time")" 644 || return 1
  run systemctl daemon-reload || return 1
  run systemctl enable --now "$BACKUP_TIMER" || return 1
  if ((PT_DRY_RUN == 0)); then
    cfg_set backup_time "$time" 2>/dev/null || true
  fi
  ok "已启用 ${BACKUP_TIMER}（每天 ${time}）"
  ui_note "查看：systemctl list-timers ${BACKUP_TIMER} · 日志：journalctl -u ${BACKUP_SERVICE}"
  audit "backup schedule install time=$time bin=$bin"
}

backup_schedule_remove() {
  ui_section "移除计划任务"
  if ! confirm "停用并删除 pve-tools 备份定时器？" n; then
    info "已取消"
    return 0
  fi
  if have systemctl; then
    run systemctl disable --now "$BACKUP_TIMER" || true
  fi
  local f
  for f in "${BACKUP_UNIT_DIR}/${BACKUP_SERVICE}" "${BACKUP_UNIT_DIR}/${BACKUP_TIMER}"; do
    [ -f "$f" ] || continue
    backup_file "$f" >/dev/null 2>&1 || true
    run rm -f "$f" || true
  done
  if have systemctl; then
    run systemctl daemon-reload || true
  fi
  ok "已移除计划任务（备份文件与任务配置保留）"
  audit "backup schedule remove"
}

backup_schedule_status() {
  local f time=""
  ui_section "定时单元"
  for f in "${BACKUP_UNIT_DIR}/${BACKUP_SERVICE}" "${BACKUP_UNIT_DIR}/${BACKUP_TIMER}"; do
    if [ -f "$f" ]; then
      ui_kv "$(basename "$f")" "已安装"
    else
      ui_kv "$(basename "$f")" "未安装"
    fi
  done
  if [ -f "${BACKUP_UNIT_DIR}/${BACKUP_TIMER}" ]; then
    time="$(sed -n 's/^OnCalendar=\*-\*-\* \(.*\)$/\1/p' "${BACKUP_UNIT_DIR}/${BACKUP_TIMER}" | head -n1)"
    time="${time%:00}"
    [ -n "$time" ] && ui_kv "计划时间" "每天 ${time}"
  fi
  if have systemctl; then
    ui_kv "启用状态" "$(systemctl is-enabled "$BACKUP_TIMER" 2>/dev/null || echo unknown)"
    ui_kv "运行状态" "$(systemctl is-active "$BACKUP_TIMER" 2>/dev/null || echo unknown)"
    ui_section "下次 / 上次触发"
    systemctl list-timers "$BACKUP_TIMER" --no-pager 2>/dev/null | sed 's/^/  /'
  fi
  if have journalctl; then
    ui_section "最近日志（${BACKUP_SERVICE}）"
    journalctl -u "$BACKUP_SERVICE" -n 15 --no-pager 2>/dev/null | sed 's/^/  /' ||
      ui_note "暂无日志"
  fi
}

# ---------------------------------------------------------------------------
# 保留策略
# ---------------------------------------------------------------------------
backup_prune() {
  local keep=""
  while (( $# )); do
    case "$1" in
      --keep) shift; keep="${1:-}" ;;
      --keep=*) keep="${1#*=}" ;;
      --dry-run | -n) : ;;
      *)
        error "未知参数：$1"
        return 2
        ;;
    esac
    shift
  done
  [ -n "$keep" ] || keep="$(backup_default_keep)"
  if [[ ! "$keep" =~ ^[0-9]+$ ]] || ((keep < 1)); then
    error "--keep 需为正整数：${keep}"
    return 2
  fi
  local dir
  dir="$(backup_dir)"
  if [ ! -d "$dir" ]; then
    warn "备份目录不存在：${dir}"
    return 1
  fi

  local -A seen=()
  local -a to_del=()
  local ts size type vmid ds base key idx
  while IFS=$'\t' read -r ts size type vmid ds base; do
    [ -n "${base:-}" ] || continue
    key="${type}|${vmid}"
    idx="${seen[$key]:-0}"
    idx=$((idx + 1))
    seen["$key"]="$idx"
    if ((idx > keep)); then
      to_del+=("${dir}/${base}"$'\t'"${size:-0}")
    fi
  done < <(backup_files_rows)

  if ((${#to_del[@]} == 0)); then
    ok "每个 guest 保留最近 ${keep} 份，当前无需清理"
    return 0
  fi

  local item f sz total_del=0 rows=""
  for item in "${to_del[@]}"; do
    f="${item%%$'\t'*}"
    sz="${item#*$'\t'}"
    [[ "$sz" =~ ^[0-9]+$ ]] || sz=0
    total_del=$((total_del + sz))
    rows+="$(basename "$f")"$'\t'"$(human_bytes "$sz")"$'\n'
  done

  ui_section "清理计划（每个 guest 保留最近 ${keep} 份）"
  {
    printf '待删除文件\t大小\n'
    printf '%s' "$rows"
  } | print_table
  ui_kv "删除数量" "${#to_del[@]}"
  ui_kv "释放空间" "$(human_bytes "$total_del")"
  ui_note "删除的是整个备份文件；同一 guest 较新的备份不会被删除"

  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 将删除 %s 个备份文件\n' "$C_DIM" "$C_RESET" "${#to_del[@]}" >&2
    return 0
  fi
  if ! confirm "确认删除以上 ${#to_del[@]} 个备份文件？不可恢复" n; then
    info "已取消"
    return 0
  fi

  local rc=0 stem
  for item in "${to_del[@]}"; do
    f="${item%%$'\t'*}"
    run rm -f -- "$f" || rc=1
    # 同名的 .notes 与 .log 属派生物，存在的才删除
    if [ -f "${f}.notes" ]; then
      run rm -f -- "${f}.notes" || true
    fi
    case "$f" in
      *.vma.zst | *.vma.lzo | *.vma.gz | *.tar.zst | *.tar.lzo | *.tar.gz)
        stem="${f%.*}"
        stem="${stem%.*}"
        if [ -f "${stem}.log" ]; then
          run rm -f -- "${stem}.log" || true
        fi
        ;;
    esac
  done
  ((rc == 0)) && audit "backup prune keep=$keep deleted=${#to_del[@]} dir=$dir"
  ok "清理完成（释放 $(human_bytes "$total_del")）"
  return "$rc"
}

# ---------------------------------------------------------------------------
# 备份时效
# ---------------------------------------------------------------------------
backup_age() {
  local dir
  dir="$(backup_dir)"
  local max_age
  max_age="$(backup_max_age)"
  local -A last=()
  local now_s ts size type vmid ds base key age
  now_s="$(date +%s)"
  if [ -d "$dir" ]; then
    while IFS=$'\t' read -r ts size type vmid ds base; do
      [ -n "${base:-}" ] || continue
      [[ "$ts" =~ ^[0-9]+$ ]] || continue
      age=$(((now_s - ts) / 86400))
      ((age < 0)) && age=0
      key="${type}|${vmid}"
      if [ -z "${last[$key]:-}" ] || ((age < ${last[$key]})); then
        last["$key"]="$age"
      fi
    done < <(backup_files_rows)
  fi

  local kind id name k rows="" stale=0 total=0
  while IFS=$'\t' read -r kind id name; do
    [ -n "${id:-}" ] || continue
    total=$((total + 1))
    k="${kind}|${id}"
    if [ -n "${last[$k]:-}" ]; then
      age="${last[$k]}"
      if ((age > max_age)); then
        stale=$((stale + 1))
        rows+="$id"$'\t'"$kind"$'\t'"${name:--}"$'\t'"${age} 天前"$'\t'"过期"$'\n'
      else
        rows+="$id"$'\t'"$kind"$'\t'"${name:--}"$'\t'"${age} 天前"$'\t'"正常"$'\n'
      fi
    else
      stale=$((stale + 1))
      rows+="$id"$'\t'"$kind"$'\t'"${name:--}"$'\t'"无备份"$'\t'"缺失"$'\n'
    fi
  done < <(backup_guest_rows)

  if ((PT_JSON)); then
    local first=1 r_id r_kind r_name r_age r_state
    printf '{"backup_dir": "%s", "max_age_days": %s, "guests": [' \
      "$(json_escape "$dir")" "$max_age"
    while IFS=$'\t' read -r r_id r_kind r_name r_age r_state; do
      [ -n "${r_id:-}" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s, %s}' \
        "$(jnum id "$r_id")" "$(jstr type "$r_kind")" "$(jstr name "$r_name")" \
        "$(jstr last_backup "$r_age")" "$(jstr state "$r_state")"
    done <<<"$rows"
    printf '], %s, %s, %s}\n' "$(jnum total "$total")" "$(jnum stale "$stale")" \
      "$(jstr timestamp "$(now)")"
    return 0
  fi

  ui_section "备份时效（阈值 ${max_age} 天，目录 ${dir}）"
  if ((total == 0)); then
    ui_note "未发现任何虚拟机或容器"
    return 0
  fi
  {
    printf 'ID\t类型\t名称\t最近备份\t状态\n'
    printf '%s' "$rows"
  } | print_table

  if ((stale > 0)); then
    local -a overdue=()
    while IFS=$'\t' read -r id kind name age k; do
      [ -n "${id:-}" ] || continue
      if [ "$k" = "过期" ] || [ "$k" = "缺失" ]; then
        overdue+=("${id}(${age})")
      fi
    done <<<"$rows"
    printf '%s[!] %s 个 guest 超过 %s 天未备份或从未备份：%s%s\n' \
      "$C_RED" "$stale" "$max_age" "${overdue[*]}" "$C_RESET" >&2
  else
    ok "所有 guest 均在 ${max_age} 天内有备份"
  fi
}

# ---------------------------------------------------------------------------
# 恢复
# ---------------------------------------------------------------------------
backup_restore() {
  local file="${1:-}" vmid="${2:-}"
  if (( $# >= 2 )); then shift 2; else shift $#; fi
  local storage="" type=""
  while (( $# )); do
    case "$1" in
      --storage) shift; storage="${1:-}" ;;
      --storage=*) storage="${1#*=}" ;;
      --type) shift; type="${1:-}" ;;
      --type=*) type="${1#*=}" ;;
      --dry-run | -n) : ;;
      *)
        error "未知参数：$1"
        return 2
        ;;
    esac
    shift
  done
  if [ -z "$file" ] || [ -z "$vmid" ]; then
    error "用法：pve-tools backup restore <文件> <vmid> [--storage 存储] [--type qemu|lxc]"
    return 2
  fi
  case "$file" in
    /*) ;;
    *) file="$(backup_dir)/$file" ;;
  esac
  if [ ! -f "$file" ]; then
    error "找不到备份文件：${file}"
    return 1
  fi
  if [ -z "$type" ]; then
    type="$(backup_parse_name "$file" | cut -d'|' -f1)"
  fi
  case "$type" in
    qemu | lxc) ;;
    *)
      error "无法从文件名识别备份类型，请用 --type qemu|lxc 指定"
      return 1
      ;;
  esac
  if [[ ! "$vmid" =~ ^[0-9]+$ ]]; then
    error "目标 vmid 必须是数字：${vmid}"
    return 1
  fi
  if backup_guest_in_use "$vmid"; then
    error "目标 vmid ${vmid} 已存在（配置或运行中），请换一个未使用的 ID"
    return 1
  fi

  local -a cmd
  if [ "$type" = "qemu" ]; then
    cmd=(qmrestore "$file" "$vmid")
    [ -n "$storage" ] && cmd+=(--storage "$storage")
  else
    # pct restore 的参数顺序为：vmid 文件
    cmd=(pct restore "$vmid" "$file")
    [ -n "$storage" ] && cmd+=(--storage "$storage")
  fi

  ui_section "恢复备份"
  ui_kv "备份文件" "$file"
  ui_kv "类型 / 目标 ID" "${type} / ${vmid}"
  ui_kv "目标存储" "${storage:-沿用备份中的存储}"
  ui_warn_box "恢复会创建新的 guest（ID ${vmid}），不会覆盖已有 guest"
  if ! confirm "确认开始恢复？" n; then
    info "已取消"
    return 0
  fi
  run "${cmd[@]}" || {
    error "恢复失败：请检查目标存储容量与备份文件完整性"
    return 1
  }
  ok "恢复完成：guest ${vmid}"
  ui_note "检查配置后启动：pve-tools guest start ${vmid}"
  audit "backup restore file=$file vmid=$vmid type=$type storage=$storage"
}

# ---------------------------------------------------------------------------
# Proxmox Backup Server
# ---------------------------------------------------------------------------
backup_pbs_guide() {
  cat <<'EOF'
Proxmox Backup Server（PBS）接入指引
================================================================
1. 准备（在 PBS 主机上）
   - 创建 datastore，例如 store1
   - 创建用户/令牌，例如 backup@pbs（建议使用 API Token）
   - 记下 PBS 证书指纹：proxmox-backup-manager cert info | grep Fingerprint

2. 在 PVE 添加 PBS 存储
   pvesm add pbs pbs-main \
     --server 10.0.0.9 \
     --datastore store1 \
     --username backup@pbs \
     --password '你的密码或令牌' \
     --fingerprint 'AA:BB:CC:...' \
     --content backup

   验证：
     pvesm status --storage pbs-main
     pvesm list pbs-main

3. 用本工具做备份
   pve-tools backup job add daily-pbs all pbs-main --mode snapshot --compress zstd --keep 14
   pve-tools backup run daily-pbs
   或直接：
   vzdump 100 --storage pbs-main --mode snapshot --compress zstd

4. 从 PBS 恢复
   # 先列出可用快照
   proxmox-backup-client snapshot list --repository backup@pbs@10.0.0.9:store1
   # 恢复到新的 vmid（PBS 卷标识形如 pbs-main:backup/vm/100/2024-01-01T00:00:00Z）
   qmrestore pbs-main:backup/vm/100/2024-01-01T00:00:00Z 200 --storage local-lvm

5. 加密（可选但推荐）
   - 备份加密密钥一旦丢失，备份无法恢复，请离线保存
   - 客户端密钥：proxmox-backup-client key create /root/pbs.key
   - PVE 存储可加 --encryption-key 或在 Web UI 配置

注意：
  - PBS 存储只能存放 backup 内容，不能放 ISO/磁盘镜像
  - PBS 去重对同名 guest 的连续备份效果最好，不要频繁改名
EOF
}

backup_pbs_status() {
  if ! have pvesm; then
    error "缺少 pvesm 命令"
    return 1
  fi
  local out
  out="$(backup_pvesm_status)" || {
    error "pvesm status 执行失败"
    return 1
  }
  ui_section "可用备份存储（pvesm status）"
  if [ -z "$out" ] || [ "$(printf '%s\n' "$out" | grep -c .)" -le 1 ]; then
    warn "没有启用 backup 内容的存储"
    ui_note "可先用 pve-tools backup pbs 查看接入指引"
    return 1
  fi
  local name type status total used avail pct rows=""
  while IFS=$'\t' read -r name type status total used avail pct; do
    [ -n "${name:-}" ] || continue
    rows+="$name"$'\t'"$type"$'\t'"$status"$'\t'"$(human_bytes "${total:-0}")"$'\t'"$(human_bytes "${avail:-0}")"$'\t'"${pct}%"$'\n'
  done < <(printf '%s\n' "$out" | awk '
    NR == 1 { next }
    NF >= 3 {
      pct = $7
      gsub(/%/, "", pct)
      if (pct !~ /^[0-9]+$/) { pct = ($4 + 0 > 0) ? int(($5 + 0) * 100 / ($4 + 0)) : 0 }
      printf "%s\t%s\t%s\t%d\t%d\t%d\t%s\n", $1, $2, $3, $4 + 0, $5 + 0, $6 + 0, pct
    }')
  {
    printf '名称\t类型\t状态\t总量\t可用\t使用率\n'
    printf '%s' "$rows"
  } | print_table

  local pbs_n
  pbs_n="$(printf '%s\n' "$out" | awk 'NR > 1 && $2 == "pbs" { n++ } END { print n + 0 }')"
  ui_kv "PBS 存储数量" "$pbs_n"
  if ((pbs_n == 0)); then
    ui_note "当前没有 pbs 类型存储；执行 pve-tools backup pbs 查看添加命令"
  fi
}

backup_pbs() {
  local sub="${1:-guide}"
  case "$sub" in
    guide | help | "") backup_pbs_guide ;;
    status) backup_pbs_status ;;
    *)
      error "用法：pve-tools backup pbs [guide|status]"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_backup_menu() {
  while :; do
    ui_clear
    ui_banner
    ui_kv "备份目录" "$(backup_dir)"
    ui_kv "任务配置" "$BACKUP_CONF"
    ui_kv "计划任务" "$(if [ -f "${BACKUP_UNIT_DIR}/${BACKUP_TIMER}" ]; then echo 已安装; else echo 未安装; fi)"
    menu_choice "备份与恢复" \
      "1|备份文件列表" \
      "2|查看备份任务" \
      "3|新增备份任务" \
      "4|删除备份任务" \
      "5|立即执行备份" \
      "6|安装计划任务（systemd timer）" \
      "7|移除计划任务" \
      "8|计划任务状态" \
      "9|清理旧备份（保留策略）" \
      "10|备份时效检查" \
      "11|从备份恢复" \
      "12|Proxmox Backup Server"
    case "$MENU_KEY" in
      1) backup_list; pause_enter ;;
      2) backup_jobs; pause_enter ;;
      3)
        local name vmid storage mode compress keep schedule cands
        cands="$(backup_storage_names 2>/dev/null || true)"
        [ -n "$cands" ] && ui_note "可选存储：$(printf '%s' "$cands" | tr '\n' ' ')"
        name="$(prompt_required "任务名（如 daily-all）")" || {
          pause_enter
          continue
        }
        vmid="$(prompt_required "vmid 或 all")" || {
          pause_enter
          continue
        }
        storage="$(prompt_required "目标存储 ID" "$(backup_default_storage)")" || {
          pause_enter
          continue
        }
        mode="$(prompt_text "模式 snapshot/stop/suspend" "$(backup_default_mode)")"
        compress="$(prompt_text "压缩 zstd/gzip/lzo/0" "$(backup_default_compress)")"
        keep="$(prompt_text "保留份数" "$(backup_default_keep)")"
        schedule="$(prompt_text "计划描述（仅备注）" "manual")"
        backup_job_add "$name" "$vmid" "$storage" --mode "$mode" --compress "$compress" --keep "$keep" --schedule "$schedule"
        pause_enter
        ;;
      4)
        local name
        name="$(prompt_text "要删除的任务名" "")"
        [ -n "$name" ] && backup_job_del "$name"
        pause_enter
        ;;
      5)
        local target
        target="$(prompt_text "任务名 / vmid / all" "all")"
        [ -n "$target" ] && backup_run "$target"
        pause_enter
        ;;
      6)
        local time
        time="$(prompt_text "每日执行时间（HH:MM）" "$(cfg_get backup_time 03:30)")"
        backup_schedule_install "$time"
        pause_enter
        ;;
      7) backup_schedule_remove; pause_enter ;;
      8) backup_schedule_status; pause_enter ;;
      9)
        local keep
        keep="$(prompt_text "每个 guest 保留份数" "$(backup_default_keep)")"
        backup_prune --keep "$keep"
        pause_enter
        ;;
      10) backup_age; pause_enter ;;
      11)
        local file vmid storage
        backup_list
        file="$(prompt_required "备份文件名（可只写文件名）")" || {
          pause_enter
          continue
        }
        vmid="$(prompt_required "目标 vmid（必须是未使用的 ID）")" || {
          pause_enter
          continue
        }
        storage="$(prompt_text "目标存储（留空=沿用原存储）" "")"
        if [ -n "$storage" ]; then
          backup_restore "$file" "$vmid" --storage "$storage"
        else
          backup_restore "$file" "$vmid"
        fi
        pause_enter
        ;;
      12)
        menu_choice "Proxmox Backup Server" \
          "1|接入指引（含 pvesm add pbs 命令）" \
          "2|查看支持 backup 的存储"
        case "$MENU_KEY" in
          1) backup_pbs guide ;;
          2) backup_pbs status ;;
        esac
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
backup_usage_help() {
  cat <<'EOF'
用法：pve-tools backup <动作>

  list | ls                     备份文件清单 + 已配置任务（支持 --json）
  jobs                          列出任务（支持 --json）
  job add <名称> <vmid|all> <存储> [选项]   写入任务
  job del <名称>                删除任务
  run <任务名|vmid|all>         立即备份（逐台执行，失败继续并汇总）
  run-all                       备份全部 guest（供 systemd timer 调用）
  schedule install [--time HH:MM]  安装每日定时任务（systemd timer）
  schedule remove               移除定时任务
  schedule status               查看定时任务状态与最近日志
  prune [--keep N]              按 guest 保留最近 N 份（默认 7）
  age                           每个 guest 最近备份距今天数
  restore <文件> <vmid> [--storage S]   恢复为新 guest（需确认）
  pbs [guide|status]            PBS 接入指引 / backup 存储状态

配置文件：/etc/pve-tools/backup.conf
  字段：name|vmid|storage|mode|compress|keep|schedule

示例：
  pve-tools backup list --json
  pve-tools backup job add daily-all all local --compress zstd --keep 7
  pve-tools backup run daily-all
  pve-tools backup schedule install 03:30
  pve-tools backup prune --keep 5
  pve-tools backup restore vzdump-qemu-100-2024_01_01-00_00_00.vma.zst 200
EOF
}

module_backup_run() {
  local action="${1:-}"
  shift || true
  case "$action" in
    list | ls | files) backup_list ;;
    jobs) backup_jobs ;;
    job)
      local sub="${1:-}"
      shift || true
      case "$sub" in
        add | set) backup_job_add "$@" ;;
        del | rm | delete | remove) backup_job_del "${1:-}" ;;
        list | ls) backup_jobs ;;
        *)
          backup_job_usage >&2
          return 2
          ;;
      esac
      ;;
    run) backup_run "${1:-}" ;;
    run-all | all) backup_run all ;;
    schedule | timer | systemd)
      local sub="${1:-status}"
      shift || true
      case "$sub" in
        install | enable) backup_schedule_install "$@" ;;
        remove | rm | disable) backup_schedule_remove ;;
        status | show) backup_schedule_status ;;
        *)
          error "用法：pve-tools backup schedule install [--time HH:MM] | remove | status"
          return 2
          ;;
      esac
      ;;
    prune | cleanup) backup_prune "$@" ;;
    age) backup_age ;;
    restore) backup_restore "${1:-}" "${2:-}" "${@:3}" ;;
    pbs) backup_pbs "${1:-guide}" ;;
    *)
      backup_usage_help >&2
      return 2
      ;;
  esac
}
