#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# modules/config.sh — 配置与自更新
# 覆盖：配置查看（支持 --json）、单键读写（白名单）、路径与可写性、默认镜像、自更新（git/发布页）、
#       依赖自检、日志查看与清理、卸载。
# 约定：配置/状态文件写入统一走 core 的 write_file（自动备份 + dry-run）；不允许写入含换行的值。

# ---------------------------------------------------------------------------
# 键白名单（键=值纯文本，不 source）
# 显式键 + monitor_/health_/backup_ 命名空间前缀
# ---------------------------------------------------------------------------
config_whitelist_keys() {
  cat <<'EOF'
mirror
debian_mirror
ceph_mirror
ceph_release
suite
lxc_url
gh_proxy
health_backup_dirs
health_backup_max_days
health_root_warn
health_root_crit
backup_dir
EOF
}

# sources / optimize 模块通过 state_get 读取的键，必须写入 state.conf
config_state_keys() {
  cat <<'EOF'
mirror
debian_mirror
ceph_mirror
ceph_release
suite
lxc_url
EOF
}

config_is_state_key() {
  local key="$1" k
  [ -n "$key" ] || return 1
  while IFS= read -r k; do
    [ "$k" = "$key" ] && return 0
  done < <(config_state_keys)
  return 1
}

config_key_allowed() {
  local key="$1" k p
  [ -n "$key" ] || return 1
  while IFS= read -r k; do
    [ "$k" = "$key" ] && return 0
  done < <(config_whitelist_keys)
  for p in monitor_ health_ backup_; do
    case "$key" in
      "$p"*)
        [ "${#key}" -gt "${#p}" ] && return 0
        ;;
    esac
  done
  return 1
}

# 展示用键列表：白名单键（即使未设置）+ monitor 阈值键 + 各配置文件里实际出现的键
config_keys() {
  local f k sub
  {
    config_whitelist_keys
    # monitor 模块的常用阈值（映射为 monitor_* 命名空间）
    for k in cpu_warn mem_warn disk_warn temp_warn backup_max_days; do
      printf 'monitor_%s\n' "$k"
    done
    for f in "$PT_CONFIG" "$PT_STATE"; do
      [ -f "$f" ] || continue
      sed -n 's/^\([a-z][a-z0-9_]*\)=.*/\1/p' "$f" 2>/dev/null
    done
    # monitor.conf 中已有的键，暴露为 monitor_* 形式
    f="$(config_monitor_conf)"
    if [ -f "$f" ]; then
      while IFS= read -r sub; do
        [ -n "$sub" ] || continue
        printf 'monitor_%s\n' "$sub"
      done < <(sed -n 's/^\([a-z][a-z0-9_]*\)=.*/\1/p' "$f" 2>/dev/null)
    fi
  } | awk 'NF && !seen[$0]++'
}

# 内置默认值（仅列出各模块代码中确实使用的默认，避免凭空编造）
config_default_for() {
  case "$1" in
    health_backup_dirs) printf '/var/lib/vz/dump' ;;
    health_backup_max_days) printf '14' ;;
    health_root_warn) printf '85' ;;
    health_root_crit) printf '95' ;;
    backup_dir) printf '/var/lib/vz/dump' ;;
    backup_storage) printf 'local' ;;
    backup_mode) printf 'snapshot' ;;
    backup_compress) printf 'zstd' ;;
    backup_keep) printf '7' ;;
    backup_max_age) printf '14' ;;
    backup_time) printf '03:30' ;;
    monitor_cpu_warn) printf '85' ;;
    monitor_mem_warn) printf '90' ;;
    monitor_disk_warn) printf '85' ;;
    monitor_temp_warn) printf '85' ;;
    monitor_backup_max_days) printf '14' ;;
    *) printf '' ;;
  esac
}

# ---------------------------------------------------------------------------
# 读写
# ---------------------------------------------------------------------------

# 读某个 key=value 文件中的键（monitor.conf 等外部配置复用）
config_read_key() {
  local file="$1" key="$2"
  [ -n "$file" ] && [ -n "$key" ] || return 0
  [ -f "$file" ] || return 0
  case "$key" in
    '' | *[!a-z0-9_]*) return 0 ;;
  esac
  sed -n "s/^${key}=//p" "$file" 2>/dev/null | tail -n1
}

# monitor 模块使用独立配置文件（与 modules/monitor.sh 的 MON_CONF 保持一致）
config_monitor_conf() {
  printf '%s' "${PVE_TOOLS_MONITOR_CONF:-$PT_SYSCONF/monitor.conf}"
}

# monitor_xxx 命名空间：映射到 monitor.conf 的 xxx 键
config_is_monitor_key() {
  case "${1:-}" in
    monitor_?*) return 0 ;;
  esac
  return 1
}

config_monitor_subkey() { printf '%s' "${1#monitor_}"; }

# 批量输出时隐藏敏感值（token/密码/webhook 等），单键 get 不做隐藏
config_is_secret_key() {
  case "${1:-}" in
    *token* | *secret* | *password* | *passwd* | *webhook* | *api_key* | *apikey*) return 0 ;;
  esac
  return 1
}

# 有效值：monitor_* -> monitor.conf；其余 state.conf 优先，其次 config.conf，最后默认值
config_value() {
  local key="$1" def="${2:-}" v=""
  if config_is_monitor_key "$key"; then
    v="$(config_read_key "$(config_monitor_conf)" "$(config_monitor_subkey "$key")")"
    printf '%s' "${v:-$def}"
    return 0
  fi
  v="$(state_get "$key" "")"
  printf '%s' "${v:-$def}"
}

config_source_of() {
  local key="$1" sub
  if config_is_monitor_key "$key"; then
    sub="$(config_monitor_subkey "$key")"
    if grep -q "^${sub}=" "$(config_monitor_conf)" 2>/dev/null; then
      printf 'monitor'
    else
      printf 'default'
    fi
    return 0
  fi
  if [ -f "$PT_STATE" ] && grep -q "^${key}=" "$PT_STATE" 2>/dev/null; then
    printf 'state'
  elif [ -f "$PT_CONFIG" ] && grep -q "^${key}=" "$PT_CONFIG" 2>/dev/null; then
    printf 'config'
  else
    printf 'default'
  fi
}

# 生成更新后的文件内容（原样保留其它行与注释）
config_upsert() {
  local file="$1" key="$2" val="$3" line found=0
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key="*)
          printf '%s=%s\n' "$key" "$val"
          found=1
          ;;
        *)
          printf '%s\n' "$line"
          ;;
      esac
    done <"$file"
  fi
  if ((found == 0)); then
    printf '%s=%s\n' "$key" "$val"
  fi
}

config_write_key() {
  local key="$1" val="$2" file content sub
  if config_is_monitor_key "$key"; then
    sub="$(config_monitor_subkey "$key")"
    file="$(config_monitor_conf)"
  elif config_is_state_key "$key"; then
    file="$PT_STATE"
    sub="$key"
  else
    file="$PT_CONFIG"
    sub="$key"
  fi
  # 文件存在但不可读时必须中止，否则重建内容会丢掉其它键（monitor.conf 里可能有 token）
  if [ -f "$file" ] && [ ! -r "$file" ]; then
    error "无法读取现有配置（权限不足）：$file"
    return 1
  fi
  content="$(config_upsert "$file" "$sub" "$val")" || {
    error "读取现有配置失败：$file"
    return 1
  }
  write_file "$file" "$content" 600 || return 1
}

config_impact_hint() {
  case "$1" in
    mirror) printf 'sources 模块换源时使用的默认镜像站；不改动现有 APT 源文件。' ;;
    debian_mirror) printf 'Debian 源的默认镜像；下次换源或恢复备份时生效。' ;;
    ceph_mirror) printf 'Ceph 仓库的默认镜像；下次配置 Ceph 源时生效。' ;;
    ceph_release) printf 'Ceph 仓库版本（如 reef / squid）；配置 Ceph 源时使用。' ;;
    suite) printf 'Debian 代号（bullseye/bookworm/trixie）；通常由系统自动检测，不建议手改。' ;;
    lxc_url) printf 'LXC 模板源地址；pveam update 时生效。' ;;
    health_backup_dirs) printf 'health 模块扫描备份的目录列表（逗号分隔）。' ;;
    health_backup_max_days) printf '备份过期阈值（天），超过即计为备份缺口。' ;;
    health_root_warn) printf '根分区使用率告警阈值（百分比）。' ;;
    health_root_crit) printf '根分区使用率严重告警阈值（百分比）。' ;;
    backup_dir) printf 'backup 模块默认备份输出目录。' ;;
    monitor_*) printf '写入 monitor.conf（去掉 monitor_ 前缀），monitor 模块下次巡检时读取。' ;;
    health_*) printf 'health 模块的巡检参数，下次巡检生效。' ;;
    backup_*) printf 'backup 模块的备份参数，下次备份任务生效。' ;;
    *) printf '该键由对应模块读取，修改后下次运行生效。' ;;
  esac
}

# ---------------------------------------------------------------------------
# 校验：键名白名单 + 值合法性
# ---------------------------------------------------------------------------
config_validate_key() {
  local key="$1"
  case "$key" in
    '')
      error "键不能为空"
      return 2
      ;;
    [a-z]*)
      ;;
    *)
      error "非法键名：$key（须以小写字母开头）"
      return 2
      ;;
  esac
  case "$key" in
    *[!a-z0-9_]*)
      error "非法键名：$key（只允许小写字母、数字与下划线）"
      return 2
      ;;
  esac
  if ! config_key_allowed "$key"; then
    error "不允许修改键：$key"
    ui_note "允许的键（monitor_/health_/backup_ 前缀亦可）：$(config_whitelist_keys | tr '\n' ' ')"
    return 2
  fi
  return 0
}

config_validate_value() {
  local val="$1"
  case "$val" in
    *$'\n'* | *$'\r'*)
      error "值不能包含换行符"
      return 2
      ;;
  esac
  case "$val" in
    *'|'*)
      error "值不能包含竖线 '|'（会破坏 key=value 解析）"
      return 2
      ;;
  esac
  if [ "${#val}" -gt 512 ]; then
    error "值过长（上限 512 字符）"
    return 2
  fi
  return 0
}

config_set_key() {
  local key="$1" val="$2" target
  config_validate_key "$key" || return $?
  config_validate_value "$val" || return $?
  if [ "$key" = "gh_proxy" ] && [ -n "$val" ]; then
    case "$val" in
      http://* | https://*) ;;
      *)
        error "gh_proxy 必须以 http:// 或 https:// 开头（留空表示不使用代理）"
        return 2
        ;;
    esac
  fi
  if config_is_monitor_key "$key"; then
    target="$(config_monitor_conf)"
  elif config_is_state_key "$key"; then
    target="$PT_STATE"
  else
    target="$PT_CONFIG"
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将写入 $target：$key=$val"
    return 0
  fi
  config_write_key "$key" "$val" || return 1
  audit "config set $key=$val target=$target"
  ok "已设置 $key=$val"
  ui_note "写入文件：$target（如需回滚，可从 $PT_BACKUPDIR 恢复）"
  ui_note "影响范围：$(config_impact_hint "$key")"
  # monitor 对非数字阈值会静默回退默认值，这里提前提醒
  case "$key" in
    monitor_*_warn | monitor_*_days)
      case "$val" in
        '' | *[!0-9]*) warn "monitor 对非数字值会回退到默认值，请确认 $val 是否符合预期" ;;
      esac
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 输出辅助
# ---------------------------------------------------------------------------
config_path_status() {
  local p="$1" parent
  if [ -e "$p" ]; then
    if [ -w "$p" ]; then
      printf '存在且可写'
    else
      printf '存在但不可写'
    fi
    return 0
  fi
  parent="$(dirname "$p")"
  if [ -w "$parent" ] 2>/dev/null; then
    printf '不存在（可创建）'
  else
    printf '不存在（父目录不可写）'
  fi
}

config_paths_json() {
  printf '%s, %s, %s, %s, %s, %s' \
    "$(jstr sysconf "$PT_SYSCONF")" \
    "$(jstr logdir "$PT_LOGDIR")" \
    "$(jstr backupdir "$PT_BACKUPDIR")" \
    "$(jstr rundir "$PT_RUNDIR")" \
    "$(jstr config "$PT_CONFIG")" \
    "$(jstr state "$PT_STATE")"
}

config_json_pairs() {
  local file="$1" line k v first=1
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '' | '#'*) continue ;;
    esac
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    k="${line%%=*}"
    v="${line#*=}"
    if ((first)); then first=0; else printf ', '; fi
    printf '%s' "$(jstr "$k" "$v")"
  done <"$file"
}

# ---------------------------------------------------------------------------
# show
# ---------------------------------------------------------------------------
config_show() {
  local k v src dflt
  if ((PT_JSON)); then
    printf '{%s, %s, %s, "paths": {%s}, "config": {%s}, "state": {%s}}\n' \
      "$(jstr version "$PT_VERSION")" \
      "$(jstr root "$PT_ROOT_DIR")" \
      "$(jstr monitor_conf "$(config_monitor_conf)")" \
      "$(config_paths_json)" \
      "$(config_json_pairs "$PT_CONFIG")" \
      "$(config_json_pairs "$PT_STATE")"
    return 0
  fi

  ui_title "pve-tools 配置"
  ui_kv "版本" "$PT_VERSION"
  ui_kv "安装目录" "$PT_ROOT_DIR"
  ui_kv "配置文件" "$PT_CONFIG"
  ui_kv "状态文件" "$PT_STATE"
  ui_kv "监控配置" "$(config_monitor_conf)"

  ui_section "配置项"
  {
    printf '键\t当前值\t来源\n'
    while IFS= read -r k; do
      [ -n "$k" ] || continue
      v="$(config_value "$k")"
      src="$(config_source_of "$k")"
      dflt="$(config_default_for "$k")"
      case "$src" in
        config) src="config.conf" ;;
        state) src="state.conf" ;;
        monitor) src="monitor.conf" ;;
        default)
          if [ -n "$dflt" ]; then
            [ -n "$v" ] || v="$dflt"
            src="内置默认"
          else
            src="未设置"
          fi
          ;;
      esac
      [ -n "$v" ] || v="-"
      if config_is_secret_key "$k" && [ "$v" != "-" ]; then
        v="********（已隐藏，可用 config get $k 查看）"
      fi
      printf '%s\t%s\t%s\n' "$k" "$v" "$src"
    done < <(config_keys)
  } | print_table

  ui_section "运行路径"
  ui_kv "SYSCONF" "$PT_SYSCONF"
  ui_kv "LOGDIR" "$PT_LOGDIR"
  ui_kv "BACKUPDIR" "$PT_BACKUPDIR"
  ui_kv "RUNDIR" "$PT_RUNDIR"
  ui_note "monitor_* 键写入 $(config_monitor_conf)（monitor 模块读取），其余写入 config.conf/state.conf"
  ui_note "修改配置：pve-tools config set <键> <值>；写前自动备份到 $PT_BACKUPDIR"
}

# ---------------------------------------------------------------------------
# get / set
# ---------------------------------------------------------------------------
config_cmd_get() {
  local key="${1:-}" v src
  if [ -z "$key" ]; then
    error "用法：pve-tools config get <键>"
    return 2
  fi
  v="$(config_value "$key")"
  src="$(config_source_of "$key")"
  if [ -z "$v" ]; then
    v="$(config_default_for "$key")"
    [ -n "$v" ] && src="default"
  fi
  if ((PT_JSON)); then
    printf '{%s, %s, %s}\n' \
      "$(jstr key "$key")" "$(jstr value "$v")" "$(jstr source "$src")"
    return 0
  fi
  printf '%s=%s\n' "$key" "$v"
}

config_cmd_set() {
  local key="${1:-}" val="${2:-}"
  if [ -z "$key" ] || [ "$#" -lt 2 ]; then
    error "用法：pve-tools config set <键> <值>"
    ui_note "可用键：$(config_whitelist_keys | tr '\n' ' ')"
    return 2
  fi
  config_set_key "$key" "$val"
}

# ---------------------------------------------------------------------------
# paths
# ---------------------------------------------------------------------------
config_paths() {
  local -a names=(SYSCONF LOGDIR BACKUPDIR RUNDIR CONFIG STATE)
  local -a vals=("$PT_SYSCONF" "$PT_LOGDIR" "$PT_BACKUPDIR" "$PT_RUNDIR" "$PT_CONFIG" "$PT_STATE")
  local i first=1
  if ((PT_JSON)); then
    printf '{"paths": {'
    for i in "${!names[@]}"; do
      if ((first)); then first=0; else printf ', '; fi
      printf '"%s": {%s, %s}' "${names[$i],,}" \
        "$(jstr path "${vals[$i]}")" \
        "$(jstr status "$(config_path_status "${vals[$i]}")")"
    done
    printf '}}\n'
    return 0
  fi
  ui_title "运行路径"
  {
    printf '名称\t路径\t状态\n'
    for i in "${!names[@]}"; do
      printf '%s\t%s\t%s\n' "${names[$i]}" "${vals[$i]}" "$(config_path_status "${vals[$i]}")"
    done
  } | print_table
  ui_note "可通过环境变量覆盖（如 PVE_TOOLS_SYSCONF），便于测试或便携部署。"
}

# ---------------------------------------------------------------------------
# mirror
# ---------------------------------------------------------------------------
# 在函数作用域内加载 sources 的镜像表：sources.sh 使用 declare -gA，
# 数组在函数返回后仍然有效；这里统一以 TSV 输出，避免依赖调用方的可见性。
config_mirror_available() {
  local f="$PT_ROOT_DIR/modules/sources.sh" m
  [ -f "$f" ] || return 1
  # shellcheck source=/dev/null
  source "$f"
  if [ -z "${SOURCES_MIRROR_ORDER[*]:-}" ]; then
    return 1
  fi
  for m in "${SOURCES_MIRROR_ORDER[@]}"; do
    printf '%s\t%s\t%s\n' "$m" "${MIRROR_NAME[$m]:-$m}" "${MIRROR_BASE[$m]:-}"
  done
}

config_mirror_valid() {
  local want="$1" id rest
  [ -n "$want" ] || return 1
  while IFS=$'\t' read -r id rest; do
    [ "$id" = "$want" ] && return 0
  done < <(config_mirror_available)
  return 1
}

config_cmd_mirror() {
  local want="${1:-}" cur avail id name base first=1
  cur="$(config_value mirror)"
  if ! avail="$(config_mirror_available)"; then
    error "无法加载镜像表（$PT_ROOT_DIR/modules/sources.sh 缺失或损坏）"
    return 1
  fi

  if [ -z "$want" ]; then
    if ((PT_JSON)); then
      printf '{"current": "%s", "mirrors": [' "$(json_escape "$cur")"
      while IFS=$'\t' read -r id name base; do
        [ -n "$id" ] || continue
        if ((first)); then first=0; else printf ', '; fi
        printf '{%s, %s, %s}' "$(jstr id "$id")" "$(jstr name "$name")" "$(jstr base "$base")"
      done <<<"$avail"
      printf ']}\n'
      return 0
    fi
    if is_tty; then
      local -a specs=()
      while IFS=$'\t' read -r id name base; do
        [ -n "$id" ] || continue
        specs+=("$id|$name  (${base#*://})")
      done <<<"$avail"
      menu_choice "选择默认镜像站" "${specs[@]}"
      if [ "$MENU_KEY" = "q" ]; then
        return 0
      fi
      want="$MENU_KEY"
    else
      ui_section "可用镜像站（当前：${cur:-未设置}）"
      {
        printf 'ID\t名称\t地址\t当前\n'
        while IFS=$'\t' read -r id name base; do
          [ -n "$id" ] || continue
          printf '%s\t%s\t%s\t%s\n' "$id" "$name" "$base" "$([ "$id" = "$cur" ] && echo '*' || echo '')"
        done <<<"$avail"
      } | print_table
      ui_note "用法：pve-tools config mirror <镜像ID>"
      return 0
    fi
  fi

  if ! config_mirror_valid "$want"; then
    error "未知镜像站：$want"
    ui_note "可用镜像：$(printf '%s\n' "$avail" | cut -f1 | tr '\n' ' ')"
    return 2
  fi

  if [ "$want" = "$cur" ]; then
    ok "默认镜像已经是 $want，无需修改"
    return 0
  fi

  ui_section "设置默认镜像"
  ui_kv "当前" "${cur:-未设置}"
  ui_kv "目标" "$want"
  if ! confirm "确认切换默认镜像为 $want？" y; then
    info "已取消"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将写入 $PT_STATE：mirror=$want"
    return 0
  fi
  config_write_key mirror "$want" || return 1
  audit "config mirror mirror=$want"
  ok "默认镜像已设为 $want"
  ui_note "此处只记录默认镜像；如需立即改写 APT 源文件，请执行：pve-tools sources set $want"
}

# ---------------------------------------------------------------------------
# 自更新
# ---------------------------------------------------------------------------
config_local_version() {
  local f="$PT_ROOT_DIR/pve-tools" v=""
  if [ -f "$f" ]; then
    v="$(sed -n 's/^PT_VERSION=//p' "$f" 2>/dev/null | tr -d '"' | head -n1)"
  fi
  printf '%s' "${v:-$PT_VERSION}"
}

config_is_git() {
  [ -d "$PT_ROOT_DIR/.git" ] && have git
}

config_parse_version() {
  sed -n 's/^PT_VERSION=//p' "$1" 2>/dev/null | tr -d '"' | head -n1
}

config_download_file() {
  local url="$1" out="$2"
  if [ -f "$url" ]; then
    cp -f "$url" "$out"
    return $?
  fi
  case "$url" in
    file://*)
      cp -f "${url#file://}" "$out"
      return $?
      ;;
  esac
  if have curl; then
    curl -fsSL --connect-timeout 8 --max-time 30 --retry 2 --retry-delay 1 -o "$out" "$url"
  elif have wget; then
    wget -q -T 20 -t 1 -O "$out" "$url"
  else
    return 1
  fi
}

# 在线更新：从 raw 拉取版本与安装器，再由安装器完成原地替换
# GitHub 加速前缀：环境变量优先，其次 config.conf 的 gh_proxy
config_gh_proxy() {
  local v="${PVE_TOOLS_GH_PROXY:-}"
  [ -n "$v" ] || v="$(cfg_get gh_proxy "")"
  printf '%s' "$v"
}

config_update_online() {
  local check="$1" force="$2" offline="$3" cur tmp base remote installer="" selected_base=""
  cur="$(config_local_version)"
  if ((offline || PT_OFFLINE)); then
    warn "离线模式，跳过在线更新"
    return 0
  fi
  local rawbase="${PVE_TOOLS_RAW_BASE:-https://raw.githubusercontent.com/${PVE_TOOLS_REPO_OWNER:-itsypa}/${PVE_TOOLS_REPO_NAME:-pve-tools}/${PVE_TOOLS_BRANCH:-main}}"
  local gh_proxy
  gh_proxy="$(config_gh_proxy)"
  local -a bases=()
  if [ -n "$gh_proxy" ] && [ -z "${PVE_TOOLS_RAW_BASE:-}" ]; then
    bases=("${gh_proxy%/}/$rawbase" "$rawbase")
  else
    bases=("$rawbase")
  fi

  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pve-tools-update.XXXXXX")" || {
    error "无法创建临时目录"
    return 1
  }
  for base in "${bases[@]}"; do
    if config_download_file "$base/pve-tools" "$tmp/pve-tools" && [ -s "$tmp/pve-tools" ]; then
      remote="$(config_parse_version "$tmp/pve-tools")"
      if [ -n "$remote" ]; then
        selected_base="$base"
        break
      fi
    fi
  done
  if [ -z "${selected_base:-}" ]; then
    rm -rf "$tmp"
    error "无法获取远端版本：请检查网络，或设置 PVE_TOOLS_GH_PROXY / PVE_TOOLS_RAW_BASE"
    ui_note "国内网络建议持久化加速前缀：pve-tools config set gh_proxy https://ghfast.top/"
    ui_note "或临时使用：PVE_TOOLS_GH_PROXY=https://ghfast.top/ pve-tools update --check"
    return 1
  fi

  ui_section "在线版本"
  ui_kv "当前版本" "$cur"
  ui_kv "最新版本" "$remote"
  if ((check)); then
    if [ "$cur" = "$remote" ]; then
      ui_note "已是最新版本（$cur）"
    else
      ui_note "发现新版本：$cur -> $remote"
      ui_note "执行更新：pve-tools config update"
    fi
    rm -rf "$tmp"
    return 0
  fi

  if [ "$cur" = "$remote" ] && ((!force)); then
    info "已是最新版本（$cur）"
    if ! confirm "仍要重新下载并覆盖安装当前版本？" n; then
      rm -rf "$tmp"
      return 0
    fi
  fi

  if ! config_download_file "$selected_base/install.sh" "$tmp/install.sh" || [ ! -s "$tmp/install.sh" ]; then
    rm -rf "$tmp"
    error "下载安装器失败：$selected_base/install.sh"
    return 1
  fi

  local bindir
  bindir="$(dirname "$(command -v pve-tools 2>/dev/null || echo /usr/local/sbin/pve-tools)")"
  ui_kv "安装目录" "$PT_ROOT_DIR"
  ui_kv "可执行目录" "$bindir"
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将执行 $tmp/install.sh（版本 $cur -> $remote）"
    rm -rf "$tmp"
    return 0
  fi
  if ! confirm "确认在线更新到 $remote？" y; then
    rm -rf "$tmp"
    return 0
  fi

  local after
  if run_live env     PVE_TOOLS_INSTALL_DIR="$PT_ROOT_DIR"     PVE_TOOLS_BIN_DIR="$bindir"     PVE_TOOLS_CONF_DIR="$PT_SYSCONF"     PVE_TOOLS_RAW_BASE="$selected_base"     PVE_TOOLS_GH_PROXY="$gh_proxy"     bash "$tmp/install.sh"; then
    after="$(config_local_version)"
    ok "在线更新完成：$cur -> ${after:-$remote}"
    ui_note "请退出并重新运行 pve-tools，使新版本代码生效。"
    audit "config update online $cur -> ${after:-$remote}"
    rm -rf "$tmp"
    return 0
  fi
  rm -rf "$tmp"
  error "在线更新失败，原安装未被替换（安装器会先备份）"
  return 1
}

config_cmd_update() {
  local offline=0 check=0 force=0
  while (($# > 0)); do
    case "$1" in
      --check) check=1; shift ;;
      --force) force=1; shift ;;
      --offline)
        offline=1
        shift
        ;;
      -h | --help)
        config_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        shift
        ;;
    esac
  done

  local cur after head_before head_after branch
  cur="$(config_local_version)"
  ui_section "当前安装"
  ui_kv "版本" "$cur"
  ui_kv "目录" "$PT_ROOT_DIR"

  # 非 git 安装（在线安装/解压安装）走在线更新；--check 也走在线版本检查
  if ((check)) || ! config_is_git; then
    config_update_online "$check" "$force" "$offline"
    return $?
  fi

  if ! config_is_git; then
    warn "当前安装不是 git 仓库（缺少 .git 或 git 命令）"
    ui_note "请从项目发布页重新下载最新版本并覆盖安装："
    ui_note "  1) 下载发布包（tar.gz）并解压到临时目录"
    ui_note "  2) 覆盖 $PT_ROOT_DIR（或解压到新目录后切换入口）"
    ui_note "  3) 若仓库内有 install.sh，重新执行它并重启本工具"
    return 0
  fi

  branch="$(git -C "$PT_ROOT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  head_before="$(git -C "$PT_ROOT_DIR" rev-parse --short HEAD 2>/dev/null)"
  ui_kv "分支" "${branch:-unknown}"
  ui_kv "提交" "${head_before:-unknown}"

  if ((offline || PT_OFFLINE)); then
    warn "离线模式（--offline），跳过自更新"
    ui_note "稍后可在联网状态执行：pve-tools config update"
    return 0
  fi

  if ! confirm "从远端拉取更新（git pull --ff-only）？" y; then
    info "已取消"
    return 0
  fi

  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] git -C $PT_ROOT_DIR pull --ff-only"
    return 0
  fi

  if ! run git -C "$PT_ROOT_DIR" pull --ff-only; then
    error "更新失败：可能是本地有未提交改动、未配置上游分支或网络不可达"
    ui_note "排查命令："
    ui_note "  git -C $PT_ROOT_DIR status"
    ui_note "  git -C $PT_ROOT_DIR remote -v"
    ui_note "  git -C $PT_ROOT_DIR branch --set-upstream-to=origin/\$分支"
    return 1
  fi

  after="$(config_local_version)"
  head_after="$(git -C "$PT_ROOT_DIR" rev-parse --short HEAD 2>/dev/null)"
  ok "更新完成：提交 ${head_before:-?} -> ${head_after:-?}"
  if [ "$cur" != "$after" ]; then
    ok "版本变化：$cur -> $after"
    ui_note "请退出并重新启动 pve-tools，使新版本代码生效。"
  else
    ui_note "版本号未变化（$after），代码可能已更新到同一版本的最新提交；同样建议重启本工具。"
  fi
  if [ -f "$PT_ROOT_DIR/install.sh" ]; then
    ui_note "若本次更新涉及安装布局变化，请重新执行：bash $PT_ROOT_DIR/install.sh"
  fi
  audit "config update $cur -> $after"
}

# ---------------------------------------------------------------------------
# 自检
# ---------------------------------------------------------------------------
config_check() {
  local out="" row st detail failures=0 warns=0 c d bad

  # bash 版本（依赖 4.4+ 的空数组展开与关联数组行为）
  if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))); then
    st="ok"
    detail="$BASH_VERSION"
  else
    st="fail"
    detail="$BASH_VERSION（需要 4.4+）"
    failures=$((failures + 1))
  fi
  printf -v row '%s\t%s\t%s' "bash 版本" "$st" "$detail"
  out+="$row"$'\n'

  # 运行身份 / PVE 环境
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    st="ok"
    detail="root"
  else
    st="fail"
    detail="非 root"
    failures=$((failures + 1))
  fi
  printf -v row '%s\t%s\t%s' "运行身份" "$st" "$detail"
  out+="$row"$'\n'

  if have_pve; then
    st="ok"
    detail="PVE $(pve_major).x / $(debian_codename)"
  else
    st="fail"
    detail="未检测到 Proxmox VE"
    failures=$((failures + 1))
  fi
  printf -v row '%s\t%s\t%s' "PVE 环境" "$st" "$detail"
  out+="$row"$'\n'

  # 必需命令
  for c in pveversion pvesh qm pct pvesm; do
    if have "$c"; then
      st="ok"
      detail="已安装"
    else
      st="fail"
      detail="缺失（PVE 环境异常）"
      failures=$((failures + 1))
    fi
    printf -v row '%s\t%s\t%s' "命令 $c" "$st" "$detail"
    out+="$row"$'\n'
  done

  # 可选命令
  for c in zpool smartctl curl git; do
    if have "$c"; then
      st="ok"
      detail="已安装"
    else
      st="warn"
      detail="未安装（相关功能不可用）"
      warns=$((warns + 1))
    fi
    printf -v row '%s\t%s\t%s' "可选 $c" "$st" "$detail"
    out+="$row"$'\n'
  done

  # 目录可写性
  for d in "$PT_SYSCONF" "$PT_LOGDIR" "$PT_BACKUPDIR" "$PT_RUNDIR"; do
    if [ -d "$d" ] && [ -w "$d" ]; then
      st="ok"
      detail="可写"
    elif [ -d "$d" ]; then
      st="fail"
      detail="存在但不可写"
      failures=$((failures + 1))
    else
      st="warn"
      detail="不存在（首次运行会创建）"
      warns=$((warns + 1))
    fi
    printf -v row '%s\t%s\t%s' "目录 $d" "$st" "$detail"
    out+="$row"$'\n'
  done

  # 配置文件可解析
  if [ -f "$PT_CONFIG" ]; then
    bad="$(awk 'NF && $0 !~ /^[[:space:]]*#/ && $0 !~ /^[a-z][a-z0-9_]*=/' "$PT_CONFIG" 2>/dev/null | wc -l | tr -d ' ')"
    if [ "${bad:-0}" -gt 0 ]; then
      st="warn"
      detail="有 $bad 行格式异常（非 key=value）"
      warns=$((warns + 1))
    else
      st="ok"
      detail="$PT_CONFIG"
    fi
  else
    st="warn"
    detail="尚未创建（当前使用内置默认值）"
    warns=$((warns + 1))
  fi
  printf -v row '%s\t%s\t%s' "配置文件" "$st" "$detail"
  out+="$row"$'\n'

  if ((PT_JSON)); then
    local okjson="false" first=1 n s t
    [ "$failures" -eq 0 ] && okjson="true"
    printf '{"ok": %s, "failures": %s, "warnings": %s, "checks": [' "$okjson" "$failures" "$warns"
    while IFS=$'\t' read -r n s t; do
      [ -n "$n" ] || continue
      if ((first)); then first=0; else printf ', '; fi
      printf '{%s, %s, %s}' "$(jstr name "$n")" "$(jstr status "$s")" "$(jstr detail "$t")"
    done <<<"$out"
    printf ']}\n'
    [ "$failures" -eq 0 ]
    return $?
  fi

  ui_title "配置与依赖自检"
  printf '%s' "$out" | print_table
  if [ "$failures" -eq 0 ]; then
    ok "自检通过（$warns 项提醒）"
  else
    error "自检发现 $failures 个问题（$warns 项提醒）"
  fi
  [ "$failures" -eq 0 ]
}

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------
config_log_show() {
  local latest size mtime
  latest="$(ls -1t "$PT_LOGDIR"/*.log 2>/dev/null | head -n1)"
  if [ -z "$latest" ]; then
    warn "暂无日志（$PT_LOGDIR 为空）"
    return 1
  fi
  size="$(stat -c %s "$latest" 2>/dev/null || echo 0)"
  mtime="$(stat -c %y "$latest" 2>/dev/null | cut -d. -f1)"
  ui_section "最近一次运行日志"
  ui_kv "文件" "$latest"
  ui_kv "大小" "$(human_bytes "$size")"
  ui_kv "修改时间" "${mtime:-未知}"
  printf '\n'
  tail -n 50 "$latest" 2>/dev/null || warn "读取日志失败"
  ui_note "完整日志目录：$PT_LOGDIR"
}

config_log_clean() {
  local days=30
  while (($# > 0)); do
    case "$1" in
      --days)
        days="${2:-30}"
        shift 2 2>/dev/null || shift
        ;;
      -h | --help)
        config_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        days="$1"
        shift
        ;;
    esac
  done

  case "$days" in
    '' | *[!0-9]*)
      error "--days 需要整数天数"
      return 2
      ;;
  esac
  [ "$days" -ge 1 ] || days=1

  local -a files=()
  local f n=0 removed=0
  if [ -d "$PT_LOGDIR" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && files+=("$f")
    done < <(find "$PT_LOGDIR" -maxdepth 1 -type f -name '*.log' -mtime +"$days" 2>/dev/null | sort)
  fi

  if ((${#files[@]} == 0)); then
    ok "没有超过 ${days} 天的日志需要清理"
    return 0
  fi

  ui_section "待清理日志（超过 ${days} 天）"
  for f in "${files[@]}"; do
    n=$((n + 1))
    if [ "$n" -le 10 ]; then
      printf '  %s（%s）\n' "$f" "$(human_bytes "$(stat -c %s "$f" 2>/dev/null || echo 0)")"
    fi
  done
  if [ "$n" -gt 10 ]; then
    ui_note "... 另有 $((n - 10)) 个文件未列出"
  fi

  if ! confirm "确认删除以上 $n 个日志文件？" n; then
    info "已取消"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将删除 $n 个日志文件"
    return 0
  fi
  for f in "${files[@]}"; do
    if rm -f "$f" 2>/dev/null; then
      removed=$((removed + 1))
    fi
  done
  audit "config log clean days=$days removed=$removed"
  ok "已删除 $removed 个日志文件"
}

config_cmd_log() {
  case "${1:-show}" in
    show | tail)
      config_log_show
      ;;
    clean)
      shift
      config_log_clean "$@"
      ;;
    *)
      error "用法：pve-tools config log [show|clean [--days N]]"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 变更备份（/var/backups/pve-tools/<run-id>/）
# ---------------------------------------------------------------------------
config_dir_kb() {
  local kb
  kb="$(du -sk "$1" 2>/dev/null | awk '{print $1}')"
  case "$kb" in
    '' | *[!0-9]*) kb=0 ;;
  esac
  printf '%s' "$kb"
}

config_backup_show() {
  if [ ! -d "$PT_BACKUPDIR" ]; then
    ui_note "没有变更备份目录（$PT_BACKUPDIR）"
    return 0
  fi
  local n total d
  n="$(find "$PT_BACKUPDIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
  total="$(du -sh "$PT_BACKUPDIR" 2>/dev/null | awk '{print $1}')"
  ui_section "变更备份"
  ui_kv "目录" "$PT_BACKUPDIR"
  ui_kv "份数" "$n"
  ui_kv "占用" "${total:-0}"
  if [ "$n" -gt 0 ]; then
    ui_note "最近 10 份："
    find "$PT_BACKUPDIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null |
      sort | tail -n 10 | while IFS= read -r d; do
        printf '  %s  %s\n' "$d" "$(du -sh "$PT_BACKUPDIR/$d" 2>/dev/null | awk '{print $1}')"
      done
  fi
}

# 保留“最近 keep 份”，其余仅在超过 days 天时删除；当前运行目录永不删除
config_backup_clean() {
  local days=30 keep=5
  while (($# > 0)); do
    case "$1" in
      --days)
        days="${2:-30}"
        shift 2 2>/dev/null || shift
        ;;
      --keep)
        keep="${2:-5}"
        shift 2 2>/dev/null || shift
        ;;
      --days=*) days="${1#*=}"; shift ;;
      --keep=*) keep="${1#*=}"; shift ;;
      -h | --help)
        config_usage
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *)
        days="$1"
        shift
        ;;
    esac
  done

  case "$days" in
    '' | *[!0-9]*)
      error "--days 需要整数天数"
      return 2
      ;;
  esac
  case "$keep" in
    '' | *[!0-9]*)
      error "--keep 需要整数份数"
      return 2
      ;;
  esac
  [ "$days" -ge 1 ] || days=1
  [ "$keep" -ge 1 ] || keep=1

  if [ ! -d "$PT_BACKUPDIR" ]; then
    ok "没有变更备份目录（$PT_BACKUPDIR）"
    return 0
  fi

  local -a runs=()
  local d
  while IFS= read -r d; do
    [ -n "$d" ] && runs+=("$d")
  done < <(find "$PT_BACKUPDIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort)

  local total=${#runs[@]}
  if ((total == 0)); then
    ok "没有变更备份"
    return 0
  fi

  local start=$((total - keep))
  ((start < 0)) && start=0

  local -a victims=()
  local i=0 p kb=0 sz
  for d in "${runs[@]}"; do
    i=$((i + 1))
    ((i > start)) && break
    p="$PT_BACKUPDIR/$d"
    [ "$d" = "${PT_RUN_ID:-}" ] && continue
    if [ -n "$(find "$p" -maxdepth 0 -mtime +"$days" 2>/dev/null)" ]; then
      victims+=("$p")
      sz="$(config_dir_kb "$p")"
      kb=$((kb + sz))
    fi
  done

  if ((${#victims[@]} == 0)); then
    ok "没有需要清理的备份（保留最近 ${keep} 份，其余均未超过 ${days} 天）"
    return 0
  fi

  ui_section "待清理变更备份（超过 ${days} 天，且不在最近 ${keep} 份内）"
  local n=0
  for p in "${victims[@]}"; do
    n=$((n + 1))
    if [ "$n" -le 10 ]; then
      printf '  %s（%s）\n' "$p" "$(human_bytes "$(( $(config_dir_kb "$p") * 1024 ))")"
    fi
  done
  if [ "$n" -gt 10 ]; then
    ui_note "... 另有 $((n - 10)) 份未列出"
  fi
  ui_kv "可释放" "$(human_bytes "$((kb * 1024))")"

  if ! confirm "确认删除以上 $n 份备份？" n; then
    info "已取消"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将删除 $n 份备份（$PT_BACKUPDIR）"
    return 0
  fi
  local removed=0
  for p in "${victims[@]}"; do
    if rm -rf "$p" 2>/dev/null; then
      removed=$((removed + 1))
    fi
  done
  audit "config backup clean days=$days keep=$keep removed=$removed"
  ok "已删除 $removed 份备份，释放 $(human_bytes "$((kb * 1024))")"
}

config_cmd_backup() {
  case "${1:-show}" in
    show | list | "")
      config_backup_show
      ;;
    clean)
      shift
      config_backup_clean "$@"
      ;;
    *)
      error "用法：pve-tools config backup [show|clean [--days N] [--keep K]]"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 卸载（高危）
# ---------------------------------------------------------------------------
config_uninstall() {
  local ans
  ui_warn_box "高危操作：卸载 pve-tools"
  ui_title "卸载范围"
  ui_kv "将删除" "/etc/pve-tools、/usr/local/lib/pve-tools、/run/pve-tools"
  ui_kv "将删除" "pve-tools-*.service / pve-tools-*.timer 单元文件"
  ui_kv "将删除" "/etc/apt/apt.conf.d/99pve-tools* 钩子"
  ui_kv "将保留" "$PT_BACKUPDIR（变更备份）"
  ui_kv "将保留" "$PT_LOGDIR（运行日志）"
  ui_kv "可选" "/usr/local/sbin/pve-tools 可执行入口"
  echo
  if ! confirm "确认开始卸载？" n; then
    info "已取消"
    return 0
  fi

  ans="$(prompt_text "该操作不可撤销，请输入 REMOVE 确认" "")"
  if [ "$ans" != "REMOVE" ]; then
    error "确认字符串不匹配（需输入大写 REMOVE），已取消"
    return 1
  fi

  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将按上述清单执行卸载，本次未做任何改动。"
    return 0
  fi

  audit "config uninstall start user=${SUDO_USER:-root}"
  # 审计日志位于 /etc/pve-tools，删除前另存一份
  if [ -f "$PT_AUDIT_LOG" ]; then
    local dest
    dest="$PT_BACKUPDIR/audit-$(date +%Y%m%d-%H%M%S).log"
    mkdir -p "$PT_BACKUPDIR" 2>/dev/null || true
    if cp -a "$PT_AUDIT_LOG" "$dest" 2>/dev/null; then
      info "审计日志已另存：$dest"
    fi
  fi

  local u f p d
  local -a units=() unit_files=() hooks=()

  if have systemctl; then
    while IFS= read -r u; do
      [ -n "$u" ] && units+=("$u")
    done < <(systemctl list-unit-files --no-legend --no-pager \
      'pve-tools-*.service' 'pve-tools-*.timer' 2>/dev/null | awk '{print $1}')
    if ((${#units[@]} > 0)); then
      ui_section "停止并禁用 systemd 单元"
      for u in "${units[@]}"; do
        info "systemctl disable --now $u"
        run systemctl disable --now "$u" || warn "停止 $u 失败，继续"
      done
    fi
  fi

  for f in "$(pt_path /etc/systemd/system)"/pve-tools-*.service \
    "$(pt_path /etc/systemd/system)"/pve-tools-*.timer; do
    [ -f "$f" ] && unit_files+=("$f")
  done
  if ((${#unit_files[@]} > 0)); then
    ui_section "删除单元文件"
    for f in "${unit_files[@]}"; do
      backup_file "$f" >/dev/null 2>&1 || true
      run rm -f "$f"
    done
    have systemctl && run systemctl daemon-reload
  fi

  for f in "$(pt_path /etc/apt/apt.conf.d)"/99pve-tools*; do
    [ -f "$f" ] && hooks+=("$f")
  done
  if ((${#hooks[@]} > 0)); then
    ui_section "删除 APT 钩子"
    for f in "${hooks[@]}"; do
      backup_file "$f" >/dev/null 2>&1 || true
      run rm -f "$f"
    done
  fi

  ui_section "删除数据目录"
  for d in /etc/pve-tools /usr/local/lib/pve-tools /run/pve-tools; do
    p="$(pt_path "$d")"
    if [ -e "$p" ]; then
      info "删除 $p"
      run rm -rf "$p"
    fi
  done

  local bin
  for bin in /usr/local/sbin/pve-tools /usr/local/bin/pve-tools; do
    p="$(pt_path "$bin")"
    [ -e "$p" ] || continue
    if confirm "同时删除可执行入口 $p？" n; then
      run rm -f "$p"
    else
      info "保留 $p"
    fi
  done

  ui_section "卸载完成"
  ok "已移除 pve-tools 程序、配置与集成项"
  ui_note "变更备份保留在 $PT_BACKUPDIR；确认无误后可手动删除：rm -rf $PT_BACKUPDIR"
  ui_note "运行日志保留在 $PT_LOGDIR；可手动删除：rm -rf $PT_LOGDIR"
  ui_note "审计记录已另存到 $PT_BACKUPDIR/audit-*.log"
}

# ---------------------------------------------------------------------------
# 用法与菜单
# ---------------------------------------------------------------------------
config_usage() {
  cat <<EOF
用法：pve-tools config <动作> [参数]

  show                显示全部键值、目录与版本信息（--json 可用）
  get <键>            读取单个配置项（--json 可用）
  set <键> <值>       修改配置项（白名单 + 值校验，写前自动备份）
  keys                列出可用键
  paths               显示 SYSCONF/LOGDIR/BACKUPDIR/RUNDIR/CONFIG/STATE 路径与可写性
  mirror [镜像]       设置默认镜像站；不带参数时列出可用镜像
  update [--check] [--force] [--offline]  在线更新：检查版本并原地覆盖安装（git 仓库仍用 git pull）
  check               检查依赖与目录可写性；不健康时返回码为 1
  log [show]          显示最近一次日志与末尾 50 行
  log clean [N]       删除 N 天前的日志（默认 30 天，需确认）
  backup [show]       查看变更备份的份数与占用
  backup clean [--days N] [--keep K]  清理变更备份（默认 30 天 / 保留最近 5 份，需确认）
  uninstall           卸载（需输入 REMOVE 确认；保留备份与日志）
  menu                交互菜单

键与落盘位置：
  mirror / debian_mirror / ceph_mirror / ceph_release / suite / lxc_url -> state.conf（sources 模块读取）
  health_* / backup_*                                                  -> config.conf（health/backup 模块读取）
  monitor_*                                                            -> monitor.conf（去掉 monitor_ 前缀）
  gh_proxy                                                             -> config.conf（update 的 GitHub 加速前缀）

配置文件：$PT_CONFIG
状态文件：$PT_STATE
监控配置：$(config_monitor_conf)

示例：
  pve-tools config log clean --days 7
  pve-tools config log clean 7
  pve-tools config backup clean --days 30 --keep 5
  pve-tools config set gh_proxy https://ghfast.top/
  pve-tools config update --offline
EOF
}

module_config_menu() {
  local choice k v
  while :; do
    ui_clear
    ui_banner
    ui_kv "配置文件" "$PT_CONFIG"
    ui_kv "版本" "$PT_VERSION"
    ui_kv "默认镜像" "$(config_value mirror)"
    menu_choice "配置与更新" \
      "1|查看全部配置" \
      "2|读取单个键" \
      "3|修改配置项" \
      "4|路径与可写性" \
      "5|设置默认镜像" \
      "6|依赖与目录自检" \
      "7|在线更新（检查版本并覆盖安装）" \
      "8|查看最近日志" \
      "9|清理旧日志" \
      "10|查看/清理变更备份" \
      "11|以 JSON 输出配置" \
      "12|卸载 pve-tools（危险）"
    choice="$MENU_KEY"
    case "$choice" in
      1) config_show; pause_enter ;;
      2)
        k="$(prompt_text "键名（回车取消）" "")"
        if [ -n "$k" ]; then
          config_cmd_get "$k"
        fi
        pause_enter
        ;;
      3)
        ui_note "可用键："
        config_keys | head -n 40 | sed 's/^/    /'
        k="$(prompt_text "要修改的键（回车取消）" "")"
        if [ -n "$k" ]; then
          v="$(prompt_text "新的值（当前：$(config_value "$k")）" "")"
          if [ -z "$v" ] && [ -n "$(config_value "$k")" ]; then
            if ! confirm "新值为空，将清除 $k，继续？" n; then
              continue
            fi
          fi
          config_cmd_set "$k" "$v"
        fi
        pause_enter
        ;;
      4) config_paths; pause_enter ;;
      5) config_cmd_mirror; pause_enter ;;
      6) config_check; pause_enter ;;
      7) config_cmd_update; pause_enter ;;
      8) config_cmd_log show; pause_enter ;;
      9) config_log_clean; pause_enter ;;
      10)
        config_backup_show
        config_backup_clean
        pause_enter
        ;;
      11)
        PT_JSON=1
        config_show
        PT_JSON=0
        pause_enter
        ;;
      12) config_uninstall; pause_enter ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
module_config_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    show | status) config_show ;;
    json)
      PT_JSON=1
      config_show
      ;;
    get) config_cmd_get "$@" ;;
    set) config_cmd_set "$@" ;;
    keys) config_keys ;;
    paths) config_paths ;;
    mirror | mirrors) config_cmd_mirror "$@" ;;
    update | upgrade) config_cmd_update "$@" ;;
    check) config_check ;;
    log) config_cmd_log "$@" ;;
    log-clean) config_log_clean "$@" ;;
    backup | backups) config_cmd_backup "$@" ;;
    backup-clean) config_backup_clean "$@" ;;
    uninstall | remove) config_uninstall ;;
    menu) module_config_menu ;;
    help | -h | --help) config_usage ;;
    *)
      config_usage
      return 2
      ;;
  esac
}
