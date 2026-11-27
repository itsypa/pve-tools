#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# modules/monitor.sh — 监控与告警
# 覆盖：告警渠道（Webhook/Telegram/邮件）、阈值、阈值巡检、systemd 定时器、exporter 引导。
# 依赖：lib/core.sh、lib/ui.sh；巡检数据复用 modules/health.sh（按需加载，不重复实现采集）。

MON_CONF="${PVE_TOOLS_MONITOR_CONF:-$PT_SYSCONF/monitor.conf}"
MON_UNIT_DIR="$(pt_path /etc/systemd/system)"
MON_SERVICE="pve-tools-monitor.service"
MON_TIMER="pve-tools-monitor.timer"
MON_DEFAULT_INTERVAL=15
MON_NODE_EXPORTER_VERSION="1.8.2"

# 阈值默认值（可通过 monitor.conf 覆盖）
MON_DEF_CPU_WARN=85
MON_DEF_MEM_WARN=90
MON_DEF_DISK_WARN=85
MON_DEF_TEMP_WARN=85
MON_DEF_BACKUP_DAYS=14

# 最近一次巡检产生的告警："level|message"
MON_ALERTS=()

# ---------------------------------------------------------------------------
# 配置文件读写（key=value；不 source，避免执行任意内容）
# 说明：core 的 cfg_get/cfg_set 固定操作 PT_CONFIG，这里需要独立的 monitor.conf，
#       因此实现同构的读写；写入统一走 write_file，自带备份与 dry-run。
# ---------------------------------------------------------------------------
mon_get() {
  local key="$1" def="${2:-}" val=""
  if [ -f "$MON_CONF" ]; then
    val="$(sed -n "s/^${key}=//p" "$MON_CONF" 2>/dev/null | tail -n1)"
  fi
  printf '%s' "${val:-$def}"
}

# 把临时文件内容写回 monitor.conf（保持 600，避免 token 泄露）
mon_conf_write_from() {
  local tmp="$1" content=""
  if [ -s "$tmp" ]; then
    content="$(cat "$tmp")"
    content="${content}"$'\n'
  fi
  write_file "$MON_CONF" "$content" 600
}

mon_set() {
  local key="$1" val="$2" tmp rc=0
  case "$val" in
    *$'\n'*)
      error "配置值中不能包含换行"
      return 1
      ;;
  esac
  ensure_dirs
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")" || return 1
  if [ -f "$MON_CONF" ]; then
    grep -v "^${key}=" "$MON_CONF" >"$tmp" 2>/dev/null || true
  fi
  printf '%s=%s\n' "$key" "$val" >>"$tmp"
  mon_conf_write_from "$tmp" || rc=1
  rm -f "$tmp"
  return "$rc"
}

mon_del() {
  local key="$1" tmp rc=0
  [ -f "$MON_CONF" ] || return 0
  grep -q "^${key}=" "$MON_CONF" 2>/dev/null || return 0
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")" || return 1
  grep -v "^${key}=" "$MON_CONF" >"$tmp" 2>/dev/null || true
  mon_conf_write_from "$tmp" || rc=1
  rm -f "$tmp"
  return "$rc"
}

mon_is_num() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------
# 阈值
# ---------------------------------------------------------------------------
mon_threshold_key() {
  case "$1" in
    cpu) printf 'cpu_warn' ;;
    mem) printf 'mem_warn' ;;
    disk) printf 'disk_warn' ;;
    temp) printf 'temp_warn' ;;
    backup_days | backup | backup_max_days) printf 'backup_max_days' ;;
    *) return 1 ;;
  esac
}

mon_threshold_label() {
  case "$1" in
    cpu) printf 'CPU 使用率(%%)' ;;
    mem) printf '内存使用率(%%)' ;;
    disk) printf '根分区使用率(%%)' ;;
    temp) printf '最高温度(°C)' ;;
    backup_days | backup | backup_max_days) printf '备份最大天数' ;;
    *) printf '%s' "$1" ;;
  esac
}

mon_threshold() {
  local name="$1" def="$2" key val
  key="$(mon_threshold_key "$name")" || {
    printf '%s' "$def"
    return 0
  }
  val="$(mon_get "$key" "$def")"
  mon_is_num "$val" || val="$def"
  printf '%s' "$val"
}

monitor_threshold_set() {
  local name="${1:-}" val="${2:-}" key def min max
  if [ -z "$name" ]; then
    error "用法：pve-tools monitor threshold set <cpu|mem|disk|temp|backup_days> <值>"
    return 2
  fi
  case "$name" in
    cpu)
      key="cpu_warn" def="$MON_DEF_CPU_WARN" min=1 max=100
      ;;
    mem)
      key="mem_warn" def="$MON_DEF_MEM_WARN" min=1 max=100
      ;;
    disk)
      key="disk_warn" def="$MON_DEF_DISK_WARN" min=1 max=100
      ;;
    temp)
      key="temp_warn" def="$MON_DEF_TEMP_WARN" min=30 max=130
      ;;
    backup_days | backup | backup_max_days)
      key="backup_max_days" def="$MON_DEF_BACKUP_DAYS" min=1 max=3650
      ;;
    *)
      error "未知阈值项：$name（可选 cpu|mem|disk|temp|backup_days）"
      return 2
      ;;
  esac
  if ! mon_is_num "$val"; then
    error "阈值必须是整数：$val"
    return 2
  fi
  # 10# 前缀避免 "08" 被当成八进制
  val=$((10#$val))
  if [ "$val" -lt "$min" ] || [ "$val" -gt "$max" ]; then
    error "$name 阈值取值范围 $min-$max（当前 $val）"
    return 2
  fi
  mon_set "$key" "$val" || return 1
  ok "$(mon_threshold_label "$name") 阈值已设为 $val"
  audit "monitor threshold $key=$val"
}

monitor_threshold_show() {
  local cpu mem disk temp bdays
  cpu="$(mon_threshold cpu "$MON_DEF_CPU_WARN")"
  mem="$(mon_threshold mem "$MON_DEF_MEM_WARN")"
  disk="$(mon_threshold disk "$MON_DEF_DISK_WARN")"
  temp="$(mon_threshold temp "$MON_DEF_TEMP_WARN")"
  bdays="$(mon_threshold backup_days "$MON_DEF_BACKUP_DAYS")"

  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s, %s}\n' \
      "$(jnum cpu_warn "$cpu")" "$(jnum mem_warn "$mem")" \
      "$(jnum disk_warn "$disk")" "$(jnum temp_warn "$temp")" \
      "$(jnum backup_max_days "$bdays")"
    return 0
  fi
  {
    printf '项目\t阈值\t说明\n'
    printf 'cpu\t%s%%\t超过该值告警\n' "$cpu"
    printf 'mem\t%s%%\t超过该值告警\n' "$mem"
    printf 'disk\t%s%%\t根分区使用率\n' "$disk"
    printf 'temp\t%s°C\t传感器最高温度\n' "$temp"
    printf 'backup_days\t%s 天\t超过该天数视为备份过期\n' "$bdays"
  } | print_table
}

# 阈值交互设置
monitor_threshold_pick() {
  menu_choice "选择阈值项" \
    "1|CPU 使用率（cpu_warn）" \
    "2|内存使用率（mem_warn）" \
    "3|根分区使用率（disk_warn）" \
    "4|温度上限（temp_warn）" \
    "5|备份最大天数（backup_max_days）"
  local name=""
  case "$MENU_KEY" in
    1) name="cpu" ;;
    2) name="mem" ;;
    3) name="disk" ;;
    4) name="temp" ;;
    5) name="backup_days" ;;
    *) return 0 ;;
  esac
  local cur def
  case "$name" in
    cpu) def="$MON_DEF_CPU_WARN" ;;
    mem) def="$MON_DEF_MEM_WARN" ;;
    disk) def="$MON_DEF_DISK_WARN" ;;
    temp) def="$MON_DEF_TEMP_WARN" ;;
    *) def="$MON_DEF_BACKUP_DAYS" ;;
  esac
  cur="$(mon_threshold "$name" "$def")"
  monitor_threshold_set "$name" "$(prompt_text "$(mon_threshold_label "$name") 新阈值" "$cur")"
}

# ---------------------------------------------------------------------------
# 告警渠道
# ---------------------------------------------------------------------------
mon_mask_url() {
  local u="$1"
  [ -n "$u" ] || return 0
  printf '%s' "$u" | sed -E 's#^(https?://[^/]+).*#\1/***#'
}

mon_mask_token() {
  local t="$1"
  if [ -z "$t" ]; then return 0; fi
  if [ "${#t}" -le 8 ]; then
    printf '***'
  else
    printf '%s***' "${t:0:6}"
  fi
}

mon_channel_webhook() { [ -n "$(mon_get webhook_url)" ]; }

mon_channel_telegram() {
  [ -n "$(mon_get telegram_token)" ] && [ -n "$(mon_get telegram_chat)" ]
}

mon_channel_email() { [ -n "$(mon_get email_to)" ]; }

mon_channel_count() {
  local n=0
  mon_channel_webhook && n=$((n + 1))
  mon_channel_telegram && n=$((n + 1))
  mon_channel_email && n=$((n + 1))
  printf '%s' "$n"
}

monitor_alert_add() {
  local kind="${1:-}"
  shift 2>/dev/null || true
  case "$kind" in
    webhook)
      local url="${1:-}"
      if [ -z "$url" ]; then
        url="$(prompt_required "Webhook URL（POST JSON）")" || return 2
      fi
      case "$url" in
        http://* | https://*) ;;
        *)
          error "URL 必须以 http:// 或 https:// 开头"
          return 2
          ;;
      esac
      mon_set webhook_url "$url" || return 1
      ok "已保存 Webhook：$(mon_mask_url "$url")"
      ui_note "发送内容：{\"title\":..,\"text\":..,\"source\":\"pve-tools\",\"host\":..,\"time\":..}"
      ui_note "企业微信/钉钉/飞书等需要特定字段的机器人，建议自建中转或使用官方模板"
      audit "monitor alert add webhook"
      ;;
    telegram)
      local token="${1:-}" chat="${2:-}"
      if [ -z "$token" ]; then
        token="$(prompt_required "Telegram Bot Token（形如 123456789:AA...）")" || return 2
      fi
      if [ -z "$chat" ]; then
        chat="$(prompt_required "Telegram chat_id（用户/群，形如 123456789 或 -1001234567890）")" || return 2
      fi
      case "$token" in
        *:*) ;;
        *)
          error "Bot Token 格式不正确（应为 <数字>:<字符串>，含冒号）"
          return 2
          ;;
      esac
      local t_id="${token%%:*}" t_secret="${token#*:}"
      case "$t_id" in
        '' | *[!0-9]*)
          error "Bot Token 的 : 前部分应为数字：$t_id"
          return 2
          ;;
      esac
      if [ -z "$t_secret" ]; then
        error "Bot Token 的 : 后部分不能为空"
        return 2
      fi
      case "$chat" in
        @* | -[0-9]* | [0-9]*) ;;
        *)
          error "chat_id 格式不正确（数字，或 @channel 形式）"
          return 2
          ;;
      esac
      mon_set telegram_token "$token" || return 1
      mon_set telegram_chat "$chat" || return 1
      ok "已保存 Telegram：token=$(mon_mask_token "$token") chat=$chat"
      audit "monitor alert add telegram"
      ;;
    email)
      local to="${1:-}"
      if [ -z "$to" ]; then
        to="$(prompt_required "收件人邮箱")" || return 2
      fi
      case "$to" in
        *@*.*) ;;
        *)
          error "邮箱格式不正确：$to"
          return 2
          ;;
      esac
      mon_set email_to "$to" || return 1
      ok "已保存收件人：$to"
      if [ -t 0 ]; then
        local host port user pass from
        host="$(prompt_text "SMTP 服务器（留空则使用本机 mail/mailx）" "$(mon_get smtp_host)")"
        if [ -n "$host" ]; then
          mon_set smtp_host "$host" || true
          port="$(prompt_text "SMTP 端口（465/587 使用 TLS，25 明文）" "$(mon_get smtp_port 587)")"
          mon_is_num "$port" || port=587
          mon_set smtp_port "$port" || true
          user="$(prompt_text "SMTP 用户名（留空表示免认证）" "$(mon_get smtp_user)")"
          mon_set smtp_user "$user" || true
          if [ -n "$user" ]; then
            pass="$(prompt_secret "SMTP 密码（留空则不修改）" || true)"
            [ -n "$pass" ] && mon_set smtp_pass "$pass"
          fi
          from="$(prompt_text "发件人地址" "$(mon_get smtp_from "pve-tools@$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo localhost)")")"
          mon_set smtp_from "$from" || true
        fi
      else
        ui_note "非交互模式：如需 SMTP 直发，请补充 smtp_host/smtp_port/smtp_user/smtp_pass/smtp_from"
      fi
      audit "monitor alert add email"
      ;;
    *)
      error "用法：alert add webhook <url> | telegram <token> <chat_id> | email <地址>"
      return 2
      ;;
  esac
}

monitor_alert_list() {
  local wh="-" tg="-" em="-" whs="未配置" tgs="未配置" ems="未配置"
  mon_channel_webhook && {
    whs="已配置" wh="$(mon_mask_url "$(mon_get webhook_url)")"
  }
  mon_channel_telegram && {
    tgs="已配置" tg="chat=$(mon_get telegram_chat) token=$(mon_mask_token "$(mon_get telegram_token)")"
  }
  mon_channel_email && {
    ems="已配置" em="$(mon_get email_to)"
  }

  if ((PT_JSON)); then
    printf '{\n'
    printf '  "webhook": {%s, %s},\n' "$(jbool configured "$(mon_channel_webhook && echo 1 || echo 0)")" \
      "$(jstr target "$wh")"
    printf '  "telegram": {%s, %s},\n' "$(jbool configured "$(mon_channel_telegram && echo 1 || echo 0)")" \
      "$(jstr target "$tg")"
    printf '  "email": {%s, %s},\n' "$(jbool configured "$(mon_channel_email && echo 1 || echo 0)")" \
      "$(jstr target "$em")"
    printf '  %s\n' "$(jnum configured_channels "$(mon_channel_count)")"
    printf '}\n'
    return 0
  fi

  ui_section "告警渠道"
  {
    printf '通道\t状态\t目标\n'
    printf 'webhook\t%s\t%s\n' "$whs" "$wh"
    printf 'telegram\t%s\t%s\n' "$tgs" "$tg"
    printf 'email\t%s\t%s\n' "$ems" "$em"
  } | print_table
  if [ "$(mon_channel_count)" = "0" ]; then
    ui_note "尚未配置任何渠道，可执行：pve-tools monitor alert add webhook <url>"
  fi
}

monitor_alert_del() {
  local ch="${1:-}"
  if [ -z "$ch" ]; then
    ch="$(prompt_text "要删除的通道（webhook/telegram/email）" "")"
  fi
  case "$ch" in
    webhook)
      mon_channel_webhook || {
        info "webhook 未配置"
        return 0
      }
      ;;
    telegram)
      mon_channel_telegram || {
        info "telegram 未配置"
        return 0
      }
      ;;
    email)
      mon_channel_email || {
        info "email 未配置"
        return 0
      }
      ;;
    *)
      error "未知通道：$ch（可选 webhook|telegram|email）"
      return 2
      ;;
  esac
  if ! confirm "确认删除 $ch 告警渠道配置？" n; then
    info "已取消"
    return 0
  fi
  case "$ch" in
    webhook) mon_del webhook_url || return 1 ;;
    telegram)
      mon_del telegram_token || return 1
      mon_del telegram_chat || return 1
      ;;
    email)
      mon_del email_to || return 1
      mon_del smtp_host || return 1
      mon_del smtp_port || return 1
      mon_del smtp_user || return 1
      mon_del smtp_pass || return 1
      mon_del smtp_from || return 1
      ;;
  esac
  ok "已删除 $ch 渠道"
  audit "monitor alert del $ch"
}

# ---------------------------------------------------------------------------
# 发送实现
# ---------------------------------------------------------------------------
mon_http_post() {
  local url="$1" payload="$2" out code body
  have curl || {
    error "缺少 curl，无法访问告警接口"
    return 1
  }
  out="$(curl -sS --max-time 15 -H 'Content-Type: application/json' -X POST \
    --data-binary "$payload" -w $'\n__HTTP__%{http_code}' "$url" 2>&1)" || {
    error "请求失败：$(printf '%s' "$out" | head -n2)"
    return 1
  }
  code="${out##*__HTTP__}"
  body="${out%$'\n'__HTTP__*}"
  case "$code" in
    2??) return 0 ;;
    *)
      error "HTTP $code：$(printf '%s' "$body" | head -c 300)"
      return 1
      ;;
  esac
}

mon_send_webhook() {
  local title="$1" body="$2" url payload host
  url="$(mon_get webhook_url)"
  [ -n "$url" ] || return 1
  host="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown)"
  payload="{\"title\":\"$(json_escape "$title")\",\"text\":\"$(json_escape "$body")\",\"source\":\"pve-tools\",\"host\":\"$(json_escape "$host")\",\"time\":\"$(json_escape "$(now)")\"}"
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s POST %s\n' "$C_DIM" "$C_RESET" "$(mon_mask_url "$url")" >&2
    return 0
  fi
  mon_http_post "$url" "$payload"
}

mon_send_telegram() {
  local title="$1" body="$2" token chat url payload text resp
  token="$(mon_get telegram_token)"
  chat="$(mon_get telegram_chat)"
  [ -n "$token" ] && [ -n "$chat" ] || return 1
  url="https://api.telegram.org/bot${token}/sendMessage"
  text="$(json_escape "${title}"$'\n'"${body}")"
  payload="{\"chat_id\":\"$(json_escape "$chat")\",\"text\":\"${text}\",\"disable_web_page_preview\":true}"
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s POST Telegram sendMessage（chat=%s）\n' "$C_DIM" "$C_RESET" "$chat" >&2
    return 0
  fi
  have curl || {
    error "缺少 curl，无法访问 Telegram API"
    return 1
  }
  resp="$(curl -sS --max-time 15 -H 'Content-Type: application/json' -X POST \
    --data-binary "$payload" "$url" 2>&1)" || {
    error "Telegram 请求失败：$(printf '%s' "$resp" | head -c 300)"
    return 1
  }
  case "$resp" in
    *'"ok":true'*) return 0 ;;
    *)
      error "Telegram 返回错误：$(printf '%s' "$resp" | head -c 300)"
      return 1
      ;;
  esac
}

# 无 mail/mailx 时用 curl 直连 SMTP（配置了 smtp_host 才会走这里）
mon_send_email_smtp() {
  local to="$1" from="$2" title="$3" body="$4"
  local host port user pass msg rc=0
  host="$(mon_get smtp_host)"
  [ -n "$host" ] || return 1
  have curl || {
    error "缺少 curl，无法直连 SMTP"
    return 1
  }
  port="$(mon_get smtp_port 587)"
  mon_is_num "$port" || port=587
  user="$(mon_get smtp_user)"
  pass="$(mon_get smtp_pass)"
  msg="$(mktemp "${TMPDIR:-/tmp}/pve-tools-mail.XXXXXX")" || return 1
  {
    printf 'From: %s\n' "$from"
    printf 'To: %s\n' "$to"
    printf 'Subject: %s\n' "$title"
    printf 'Date: %s\n' "$(date -R 2>/dev/null || date)"
    printf 'MIME-Version: 1.0\n'
    printf 'Content-Type: text/plain; charset=UTF-8\n'
    printf 'Content-Transfer-Encoding: 8bit\n\n'
    printf '%s\n' "$body"
  } >"$msg"
  local -a args=(-sS --max-time 30 --url "smtp://${host}:${port}"
    --mail-from "$from" --mail-rcpt "$to" --upload-file "$msg")
  case "$port" in
    465 | 587) args+=(--ssl-reqd) ;;
  esac
  if [ -n "$user" ]; then
    args+=(--user "${user}:${pass}")
  fi
  curl "${args[@]}" >/dev/null 2>&1 || rc=$?
  rm -f "$msg"
  if ((rc != 0)); then
    error "SMTP 发送失败（curl 退出码 $rc）"
    return 1
  fi
  return 0
}

mon_send_email() {
  local title="$1" body="$2" to from host
  to="$(mon_get email_to)"
  [ -n "$to" ] || return 1
  host="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo localhost)"
  from="$(mon_get smtp_from "pve-tools@$host")"
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 发送邮件到 %s\n' "$C_DIM" "$C_RESET" "$to" >&2
    return 0
  fi
  if have mail; then
    printf '%s\n' "$body" | mail -s "$title" "$to" && return 0
    error "mail 发送失败"
    return 1
  fi
  if have mailx; then
    printf '%s\n' "$body" | mailx -s "$title" "$to" && return 0
    error "mailx 发送失败"
    return 1
  fi
  if [ -n "$(mon_get smtp_host)" ]; then
    mon_send_email_smtp "$to" "$from" "$title" "$body"
    return $?
  fi
  warn "未找到 mail/mailx，且未配置 smtp_host，无法发送邮件"
  ui_note "安装邮件客户端：apt-get install -y mailutils（或 bsd-mailx 提供 mailx）"
  ui_note "或重新执行 alert add email 并填写 SMTP 服务器，由 curl 直连 SMTP 发送"
  return 1
}

# 对外统一下发通知：monitor_notify <标题> <内容>
monitor_notify() {
  local title="${1:-}" body="${2:-}" tried=0 sent=0
  [ -n "$title" ] || title="pve-tools 通知"
  mon_channel_webhook && {
    tried=$((tried + 1))
    if mon_send_webhook "$title" "$body"; then sent=$((sent + 1)); else warn "Webhook 发送失败"; fi
  }
  mon_channel_telegram && {
    tried=$((tried + 1))
    if mon_send_telegram "$title" "$body"; then sent=$((sent + 1)); else warn "Telegram 发送失败"; fi
  }
  mon_channel_email && {
    tried=$((tried + 1))
    if mon_send_email "$title" "$body"; then sent=$((sent + 1)); else warn "邮件发送失败"; fi
  }
  if ((tried == 0)); then
    warn "未配置任何告警渠道（pve-tools monitor alert add ...）"
    return 1
  fi
  if ((sent > 0)); then
    ok "通知已发送（$sent/$tried 个渠道）"
    audit "monitor notify tried=$tried sent=$sent"
    return 0
  fi
  error "所有告警渠道均发送失败"
  return 1
}

# 供其他模块使用的短别名
mon_notify() { monitor_notify "$@"; }

monitor_alert_test() {
  local which="${1:-}" title body rc=0
  title="【pve-tools】测试消息"
  body="这是一条来自 $(hostname -f 2>/dev/null || hostname 2>/dev/null || echo 未知主机) 的测试通知，时间 $(now)。"
  if [ -n "$which" ]; then
    case "$which" in
      webhook) mon_channel_webhook || {
        error "webhook 未配置"
        return 1
      } ;;
      telegram) mon_channel_telegram || {
        error "telegram 未配置"
        return 1
      } ;;
      email) mon_channel_email || {
        error "email 未配置"
        return 1
      } ;;
      *)
        error "用法：alert test [webhook|telegram|email]"
        return 2
        ;;
    esac
  fi
  if [ -z "$which" ] && [ "$(mon_channel_count)" = "0" ]; then
    error "未配置任何告警渠道，请先执行：pve-tools monitor alert add ..."
    return 1
  fi
  ui_step "发送测试消息${which:+（$which）}"
  if [ -n "$which" ]; then
    case "$which" in
      webhook) mon_send_webhook "$title" "$body" || rc=1 ;;
      telegram) mon_send_telegram "$title" "$body" || rc=1 ;;
      email) mon_send_email "$title" "$body" || rc=1 ;;
    esac
    if ((rc == 0)); then
      ok "测试消息已发送"
    else
      error "测试消息发送失败，请检查配置与网络"
    fi
    return "$rc"
  fi
  monitor_notify "$title" "$body" || rc=1
  return "$rc"
}

# ---------------------------------------------------------------------------
# 巡检
# ---------------------------------------------------------------------------
mon_ensure_health() {
  if declare -F health_collect >/dev/null 2>&1; then return 0; fi
  local dir f
  dir="${PT_ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  f="$dir/modules/health.sh"
  if [ ! -f "$f" ]; then
    error "未找到 health 模块：$f"
    return 1
  fi
  # shellcheck source=/dev/null
  if ! source "$f"; then
    error "加载 health 模块失败：$f"
    return 1
  fi
  declare -F health_collect >/dev/null 2>&1
}

# CPU 使用率（采样 /proc/stat 约 1 秒）
mon_cpu_pct() {
  local f=/proc/stat t1 i1 t2 i2 dt di
  [ -r "$f" ] || {
    printf '0'
    return 0
  }
  read -r t1 i1 < <(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9+$10, $5+$6; exit}' "$f" 2>/dev/null)
  if ! mon_is_num "${t1:-}" || ! mon_is_num "${i1:-}"; then
    printf '0'
    return 0
  fi
  sleep 1
  read -r t2 i2 < <(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9+$10, $5+$6; exit}' "$f" 2>/dev/null)
  if ! mon_is_num "${t2:-}" || ! mon_is_num "${i2:-}"; then
    printf '0'
    return 0
  fi
  dt=$((t2 - t1))
  di=$((i2 - i1))
  if ((dt <= 0)); then
    printf '0'
    return 0
  fi
  printf '%s' $(((dt - di) * 100 / dt))
}

mon_alert() {
  MON_ALERTS+=("$1|$2")
}

mon_ge() {
  local a="${1:-0}" b="${2:-0}"
  mon_is_num "$a" || a=0
  mon_is_num "$b" || b=0
  [ "$a" -ge "$b" ]
}

monitor_check_json() {
  local cpu_pct="$1" mem_pct="$2" disk_pct="$3" temp="$4" bage="$5" bstale="$6"
  local first=1 a
  printf '{\n'
  printf '  %s,\n' "$(jbool ok "$([ ${#MON_ALERTS[@]} -eq 0 ] && echo 1 || echo 0)")"
  printf '  "metrics": {%s, %s, %s, %s, %s, %s},\n' \
    "$(jnum cpu_pct "$cpu_pct")" "$(jnum mem_pct "$mem_pct")" \
    "$(jnum disk_pct "$disk_pct")" "$(jnum temp_c "$temp")" \
    "$(jnum backup_age_days "$bage")" "$(jnum backup_stale_guests "$bstale")"
  printf '  "thresholds": {%s, %s, %s, %s, %s},\n' \
    "$(jnum cpu_warn "$(mon_threshold cpu "$MON_DEF_CPU_WARN")")" \
    "$(jnum mem_warn "$(mon_threshold mem "$MON_DEF_MEM_WARN")")" \
    "$(jnum disk_warn "$(mon_threshold disk "$MON_DEF_DISK_WARN")")" \
    "$(jnum temp_warn "$(mon_threshold temp "$MON_DEF_TEMP_WARN")")" \
    "$(jnum backup_max_days "$(mon_threshold backup_days "$MON_DEF_BACKUP_DAYS")")"
  printf '  "alerts": ['
  for a in "${MON_ALERTS[@]:-}"; do
    [ -n "$a" ] || continue
    ((first)) || printf ', '
    first=0
    printf '{%s, %s}' "$(jstr severity "${a%%|*}")" "$(jstr message "${a#*|}")"
  done
  printf '],\n'
  printf '  %s\n' "$(jstr timestamp "$(now)")"
  printf '}\n'
}

monitor_check() {
  local quiet=0
  while (( $# )); do
    case "$1" in
      --quiet | -q) quiet=1 ;;
      --json) PT_JSON=1 ;;
      *) ;;
    esac
    shift
  done
  # shellcheck disable=SC2034  # PT_QUIET 由 lib/core.sh 的 _log 读取
  ((quiet)) && PT_QUIET=1

  mon_ensure_health || return 1
  health_collect

  local cpu_pct mem_pct disk_pct temp bage bstale cpu_w mem_w disk_w temp_w bdays
  cpu_pct="$(mon_cpu_pct)"
  mem_pct="${H[mem_pct]:-0}"
  disk_pct="${H[root_pct]:-0}"
  temp="${H[temp_max]:-0}"
  bage="${H[backup_age]:--1}"
  bstale="${H[backup_stale]:-0}"
  # health 采集在异常环境下可能给出空值，统一归一化后再比较/输出 JSON
  mon_is_num "$cpu_pct" || cpu_pct=0
  mon_is_num "$mem_pct" || mem_pct=0
  mon_is_num "$disk_pct" || disk_pct=0
  mon_is_num "$temp" || temp=0
  mon_is_num "$bstale" || bstale=0
  case "$bage" in
    -[0-9]*) ;;
    *[!0-9]*) bage="-1" ;;
    '') bage="-1" ;;
  esac
  cpu_w="$(mon_threshold cpu "$MON_DEF_CPU_WARN")"
  mem_w="$(mon_threshold mem "$MON_DEF_MEM_WARN")"
  disk_w="$(mon_threshold disk "$MON_DEF_DISK_WARN")"
  temp_w="$(mon_threshold temp "$MON_DEF_TEMP_WARN")"
  bdays="$(mon_threshold backup_days "$MON_DEF_BACKUP_DAYS")"

  MON_ALERTS=()
  mon_ge "$cpu_pct" "$cpu_w" && mon_alert warn "CPU 使用率 ${cpu_pct}%（阈值 ${cpu_w}%）"
  mon_ge "$mem_pct" "$mem_w" && mon_alert warn "内存使用率 ${mem_pct}%（阈值 ${mem_w}%）"
  if mon_ge "$disk_pct" 95; then
    mon_alert crit "根分区使用率 ${disk_pct}%（严重）"
  elif mon_ge "$disk_pct" "$disk_w"; then
    mon_alert warn "根分区使用率 ${disk_pct}%（阈值 ${disk_w}%）"
  fi
  mon_ge "$temp" "$temp_w" && mon_alert warn "最高温度 ${temp}°C（阈值 ${temp_w}°C）"
  # bage 为 -1 表示无法读取备份信息，不参与判定
  if mon_is_num "$bage" && [ "$bage" -ge 0 ] && [ "$bage" -ge "$bdays" ]; then
    mon_alert warn "最新备份已是 ${bage} 天前（阈值 ${bdays} 天）"
  fi
  mon_ge "$bstale" 1 && mon_alert warn "有 ${bstale} 个虚拟机/容器未备份或备份过期"
  mon_ge "${H[security_updates]:-0}" 1 && mon_alert warn "有 ${H[security_updates]} 个安全更新未安装"
  mon_ge "${H[failed_units]:-0}" 1 && mon_alert crit "有 ${H[failed_units]} 个 systemd 单元处于 failed 状态"

  state_set monitor_last_check "$(now)"
  state_set monitor_last_alerts "${#MON_ALERTS[@]}"

  if ((PT_JSON)); then
    monitor_check_json "$cpu_pct" "$mem_pct" "$disk_pct" "$temp" "$bage" "$bstale"
  else
    ui_title "监控巡检：${H[host]:-$(hostname 2>/dev/null)}"
    {
      printf '指标\t当前\t阈值\n'
      printf 'CPU\t%s%%\t%s%%\n' "$cpu_pct" "$cpu_w"
      printf '内存\t%s%%\t%s%%\n' "$mem_pct" "$mem_w"
      printf '根分区\t%s%%\t%s%%\n' "$disk_pct" "$disk_w"
      printf '温度\t%s°C\t%s°C\n' "$temp" "$temp_w"
      if [ "$bage" -ge 0 ] 2>/dev/null; then
        printf '备份\t%s 天前\t%s 天\n' "$bage" "$bdays"
      else
        printf '备份\t无记录\t%s 天\n' "$bdays"
      fi
    } | print_table
    if ((${#MON_ALERTS[@]} == 0)); then
      ok "所有指标均在阈值内"
    else
      ui_section "告警（${#MON_ALERTS[@]} 项）"
      local a
      for a in "${MON_ALERTS[@]}"; do
        printf '  %s %s\n' "$(health_issue_icon "${a%%|*}")" "${a#*|}"
      done
    fi
  fi

  if ((${#MON_ALERTS[@]} == 0)); then
    return 0
  fi

  # 有告警才下发通知
  local body="" a host
  host="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown)"
  for a in "${MON_ALERTS[@]}"; do
    case "${a%%|*}" in
      crit) body+="- [严重] ${a#*|}"$'\n' ;;
      *) body+="- [警告] ${a#*|}"$'\n' ;;
    esac
  done
  body+="主机：${host}"$'\n'"时间：$(now)"
  monitor_notify "【pve-tools】${host} 巡检告警（${#MON_ALERTS[@]} 项）" "$body" || true
  return 1
}

# ---------------------------------------------------------------------------
# 状态
# ---------------------------------------------------------------------------
monitor_status() {
  local cpu mem disk temp bdays interval
  cpu="$(mon_threshold cpu "$MON_DEF_CPU_WARN")"
  mem="$(mon_threshold mem "$MON_DEF_MEM_WARN")"
  disk="$(mon_threshold disk "$MON_DEF_DISK_WARN")"
  temp="$(mon_threshold temp "$MON_DEF_TEMP_WARN")"
  bdays="$(mon_threshold backup_days "$MON_DEF_BACKUP_DAYS")"
  interval="$(mon_get check_interval "$MON_DEFAULT_INTERVAL")"
  mon_is_num "$interval" || interval="$MON_DEFAULT_INTERVAL"

  local t_enabled="not-found" t_active="inactive"
  if systemd_available; then
    t_enabled="$(systemctl is-enabled "$MON_TIMER" 2>/dev/null || true)"
    [ -n "$t_enabled" ] || t_enabled="not-found"
    t_active="$(systemctl is-active "$MON_TIMER" 2>/dev/null || true)"
    [ -n "$t_active" ] || t_active="inactive"
  fi

  if ((PT_JSON)); then
    printf '{\n'
    printf '  %s,\n' "$(jstr config_file "$MON_CONF")"
    printf '  "thresholds": {%s, %s, %s, %s, %s},\n' \
      "$(jnum cpu_warn "$cpu")" "$(jnum mem_warn "$mem")" \
      "$(jnum disk_warn "$disk")" "$(jnum temp_warn "$temp")" \
      "$(jnum backup_max_days "$bdays")"
    printf '  "channels": {%s, %s, %s, %s, %s, %s, %s},\n' \
      "$(jbool webhook "$(mon_channel_webhook && echo 1 || echo 0)")" \
      "$(jstr webhook_target "$(mon_mask_url "$(mon_get webhook_url)")")" \
      "$(jbool telegram "$(mon_channel_telegram && echo 1 || echo 0)")" \
      "$(jstr telegram_chat "$(mon_get telegram_chat)")" \
      "$(jbool email "$(mon_channel_email && echo 1 || echo 0)")" \
      "$(jstr email_to "$(mon_get email_to)")" \
      "$(jnum configured "$(mon_channel_count)")"
    printf '  "timer": {%s, %s, %s, %s},\n' \
      "$(jbool installed "$([ -f "$MON_UNIT_DIR/$MON_TIMER" ] && echo 1 || echo 0)")" \
      "$(jstr enabled "$t_enabled")" "$(jstr active "$t_active")" \
      "$(jnum interval_min "$interval")"
    printf '  %s, %s, %s\n' "$(jstr last_check "$(state_get monitor_last_check "从未")")" \
      "$(jnum last_alerts "$(state_get monitor_last_alerts 0)")" \
      "$(jstr timestamp "$(now)")"
    printf '}\n'
    return 0
  fi

  ui_title "监控与告警"
  ui_section "配置文件"
  ui_kv "路径" "$MON_CONF"
  if [ -f "$MON_CONF" ]; then
    ui_kv "状态" "存在（权限 $(stat -c '%a' "$MON_CONF" 2>/dev/null || echo '?')）"
  else
    ui_kv "状态" "尚未创建"
  fi
  ui_section "阈值"
  ui_kv "CPU" "${cpu}%"
  ui_kv "内存" "${mem}%"
  ui_kv "根分区" "${disk}%"
  ui_kv "温度" "${temp}°C"
  ui_kv "备份期限" "${bdays} 天"
  monitor_alert_list
  ui_section "定时巡检"
  ui_kv "间隔" "${interval} 分钟"
  ui_kv "单元文件" "${t_enabled} / ${t_active}"
  if [ -f "$MON_UNIT_DIR/$MON_TIMER" ]; then
    ui_kv "下次执行" "$(systemctl list-timers "$MON_TIMER" --no-pager --no-legend 2>/dev/null | awk 'NF{print $1, $2, $3; exit}')"
  else
    ui_note "未安装定时器，可执行：pve-tools monitor timer install --interval ${MON_DEFAULT_INTERVAL}"
  fi
  ui_kv "上次巡检" "$(state_get monitor_last_check "从未")（告警 $(state_get monitor_last_alerts 0) 项）"
}

# ---------------------------------------------------------------------------
# systemd 定时器
# ---------------------------------------------------------------------------
mon_time_command() {
  local exe
  exe="$(command -v pve-tools 2>/dev/null || true)"
  [ -n "$exe" ] || exe="/usr/local/sbin/pve-tools"
  printf '%s' "$exe"
}

mon_timer_service_content() {
  local exe="$1"
  cat <<EOF
# 由 pve-tools 生成：单次巡检服务（由 pve-tools-monitor.timer 触发）
# 手动执行：$exe monitor check --quiet
[Unit]
Description=pve-tools 定时巡检与告警
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$exe monitor check --quiet
Nice=10
EOF
}

mon_timer_timer_content() {
  local interval="$1"
  cat <<EOF
# 由 pve-tools 生成：每 ${interval} 分钟触发一次巡检
[Unit]
Description=pve-tools 监控定时器（每 ${interval} 分钟）

[Timer]
OnBootSec=2min
OnUnitActiveSec=${interval}min
AccuracySec=30s
Persistent=true
Unit=pve-tools-monitor.service

[Install]
WantedBy=timers.target
EOF
}

monitor_timer_install() {
  local interval="$MON_DEFAULT_INTERVAL" exe
  while (( $# )); do
    case "$1" in
      --interval)
        shift
        interval="${1:-}"
        ;;
      --interval=*) interval="${1#*=}" ;;
      -h | --help)
        printf '用法：pve-tools monitor timer install [--interval 分钟]\n'
        return 0
        ;;
      -*)
        error "未知参数：$1"
        return 2
        ;;
      *) interval="$1" ;;
    esac
    shift
  done
  if ! mon_is_num "$interval"; then
    error "间隔必须是整数分钟：$interval"
    return 2
  fi
  interval=$((10#$interval))
  if [ "$interval" -lt 1 ] || [ "$interval" -gt 1440 ]; then
    error "间隔范围 1-1440 分钟（当前 $interval）"
    return 2
  fi
  if [ "$interval" -lt 5 ]; then
    warn "间隔小于 5 分钟会增加巡检开销（health 采集包含 apt/备份扫描）"
  fi
  systemd_available || {
    error "systemd 不可用，无法安装定时器"
    return 1
  }
  exe="$(mon_time_command)"
  if [ ! -x "$exe" ]; then
    warn "未找到可执行的 pve-tools（$exe），定时任务可能无法运行"
    ui_note "请先安装到 /usr/local/sbin/pve-tools 或加入 PATH"
  fi
  if ! confirm "安装定时巡检：每 ${interval} 分钟执行 $exe monitor check --quiet？" y; then
    info "已取消"
    return 0
  fi
  mon_set check_interval "$interval" || true
  write_file "$MON_UNIT_DIR/$MON_SERVICE" "$(mon_timer_service_content "$exe")"$'\n' || return 1
  write_file "$MON_UNIT_DIR/$MON_TIMER" "$(mon_timer_timer_content "$interval")"$'\n' || return 1
  if ((PT_DRY_RUN)); then
    info "演练模式：跳过 systemctl daemon-reload / enable"
    return 0
  fi
  run systemctl daemon-reload || return 1
  if ! run systemctl enable --now "$MON_TIMER"; then
    error "启用定时器失败，请执行：systemctl status $MON_TIMER / journalctl -u $MON_SERVICE"
    return 1
  fi
  ok "已启用定时巡检：每 ${interval} 分钟"
  audit "monitor timer install interval=$interval exe=$exe"
  monitor_timer_status
}

monitor_timer_status() {
  local enabled="not-found" active="inactive" next="" installed=0
  [ -f "$MON_UNIT_DIR/$MON_TIMER" ] && installed=1
  if systemd_available; then
    enabled="$(systemctl is-enabled "$MON_TIMER" 2>/dev/null || echo 'not-found')"
    active="$(systemctl is-active "$MON_TIMER" 2>/dev/null || echo 'inactive')"
    next="$(systemctl list-timers "$MON_TIMER" --no-pager --no-legend 2>/dev/null | awk 'NF{print $1, $2, $3, $4; exit}')"
  fi
  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s, %s, %s}\n' \
      "$(jbool installed "$installed")" "$(jstr enabled "$enabled")" \
      "$(jstr active "$active")" "$(jstr next "$next")" \
      "$(jnum interval_min "$(mon_get check_interval "$MON_DEFAULT_INTERVAL")")" \
      "$(jstr service "$MON_SERVICE")"
    return 0
  fi
  ui_section "定时巡检状态"
  ui_kv "定时器" "$MON_TIMER"
  ui_kv "服务" "$MON_SERVICE"
  ui_kv "单元文件" "$([ "$installed" = "1" ] && echo 已安装 || echo 未安装)"
  ui_kv "启用状态" "$enabled"
  ui_kv "运行状态" "$active"
  ui_kv "间隔" "$(mon_get check_interval "$MON_DEFAULT_INTERVAL") 分钟"
  [ -n "$next" ] && ui_kv "下次执行" "$next"
  if [ "$installed" = "1" ]; then
    ui_note "查看日志：journalctl -u $MON_SERVICE -n 50"
  else
    ui_note "安装：pve-tools monitor timer install --interval 15"
  fi
}

monitor_timer_remove() {
  local f
  if [ ! -f "$MON_UNIT_DIR/$MON_TIMER" ] && [ ! -f "$MON_UNIT_DIR/$MON_SERVICE" ]; then
    info "未安装定时器，无需移除"
    return 0
  fi
  if ! confirm "确认移除定时巡检（$MON_TIMER）？" n; then
    info "已取消"
    return 0
  fi
  if systemd_available && ! ((PT_DRY_RUN)); then
    run systemctl disable --now "$MON_TIMER" || true
  fi
  for f in "$MON_UNIT_DIR/$MON_TIMER" "$MON_UNIT_DIR/$MON_SERVICE"; do
    [ -e "$f" ] || continue
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 删除 %s\n' "$C_DIM" "$C_RESET" "$f" >&2
      continue
    fi
    backup_file "$f" >/dev/null 2>&1 || true
    rm -f "$f" && ok "已删除 $f"
  done
  if systemd_available && ! ((PT_DRY_RUN)); then
    run systemctl daemon-reload || true
  fi
  ok "定时巡检已移除（配置文件 $MON_CONF 保留）"
  audit "monitor timer remove"
}

# ---------------------------------------------------------------------------
# 导出器（Prometheus 生态）
# ---------------------------------------------------------------------------
mon_node_exporter_unit() {
  local user="root"
  if have getent && getent passwd prometheus >/dev/null 2>&1; then
    user="prometheus"
  fi
  cat <<EOF
# 由 pve-tools 生成：node_exporter（主机指标）
[Unit]
Description=Prometheus node_exporter
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$user
ExecStart=/usr/local/bin/node_exporter --web.listen-address=:9100
Restart=on-failure
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
}

mon_exporters_install_node() {
  local ver="${1:-$MON_NODE_EXPORTER_VERSION}" arch url tmpdir tarball bin target
  if ((PT_OFFLINE)); then
    warn "离线模式（--offline）：跳过 node_exporter 下载"
    ui_note "可手动下载后放到 $(pt_path /usr/local/bin)/node_exporter"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将下载 node_exporter v${ver:-$MON_NODE_EXPORTER_VERSION} 到 $(pt_path /usr/local/bin) 并创建 systemd 单元"
    return 0
  fi
  have curl || {
    error "需要 curl 才能下载，请先安装 curl"
    return 1
  }
  case "$(uname -m)" in
    x86_64 | amd64) arch="amd64" ;;
    aarch64 | arm64) arch="arm64" ;;
    armv7l) arch="armv7" ;;
    *)
      error "暂不支持的架构：$(uname -m)"
      return 1
      ;;
  esac
  url="https://github.com/prometheus/node_exporter/releases/download/v${ver}/node_exporter-${ver}.linux-${arch}.tar.gz"
  ui_step "下载 node_exporter v${ver}（${arch}）"
  ui_note "$url"
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/pve-tools-ne.XXXXXX")" || return 1
  tarball="$tmpdir/node_exporter.tar.gz"
  if ! curl -fsSL --max-time 180 -o "$tarball" "$url"; then
    rm -rf "$tmpdir"
    error "下载失败（无外网、GitHub 不可达或版本号不存在）"
    ui_note "手动下载：https://github.com/prometheus/node_exporter/releases"
    ui_note "或用发行版包：apt-get install -y prometheus-node-exporter（服务名 prometheus-node-exporter）"
    return 1
  fi
  if ! tar -xzf "$tarball" -C "$tmpdir" 2>/dev/null; then
    rm -rf "$tmpdir"
    error "解压失败，可能下载内容不完整"
    return 1
  fi
  bin="$tmpdir/node_exporter-${ver}.linux-${arch}/node_exporter"
  if [ ! -f "$bin" ]; then
    rm -rf "$tmpdir"
    error "压缩包结构与预期不符，已放弃安装"
    return 1
  fi
  target="$(pt_path /usr/local/bin)/node_exporter"
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 安装 %s -> %s\n' "$C_DIM" "$C_RESET" "$bin" "$target" >&2
    rm -rf "$tmpdir"
    return 0
  fi
  if ! install -m 0755 "$bin" "$target"; then
    rm -rf "$tmpdir"
    error "安装到 $target 失败"
    return 1
  fi
  rm -rf "$tmpdir"
  ok "已安装 $target"
  "$target" --version 2>&1 | head -n2 | sed 's/^/  /' || true
  if confirm "创建 systemd 单元 node_exporter.service 并立即启动？" n; then
    write_file "$MON_UNIT_DIR/node_exporter.service" "$(mon_node_exporter_unit)"$'\n' || return 1
    if ((PT_DRY_RUN)); then return 0; fi
    run systemctl daemon-reload || true
    if run systemctl enable --now node_exporter.service; then
      ok "node_exporter 已启动，监听 :9100/metrics"
      audit "monitor exporters install node_exporter v$ver"
    else
      error "启动失败，请检查：systemctl status node_exporter"
      return 1
    fi
  else
    ui_note "可手动运行：$target --web.listen-address=:9100"
    ui_note "或稍后执行：pve-tools monitor exporters --install 重新选择创建单元"
  fi
}

monitor_exporters() {
  local do_install=0 ver="$MON_NODE_EXPORTER_VERSION" arg
  while (( $# )); do
    arg="$1"
    case "$arg" in
      --install | --install-node) do_install=1 ;;
      --version)
        shift
        ver="${1:-$MON_NODE_EXPORTER_VERSION}"
        ;;
      --version=*) ver="${arg#*=}" ;;
      -h | --help)
        printf '用法：pve-tools monitor exporters [--install] [--version 1.8.2]\n'
        return 0
        ;;
      -*)
        error "未知参数：$arg"
        return 2
        ;;
      *)
        error "未知参数：$arg"
        return 2
        ;;
    esac
    shift
  done

  ui_title "监控数据导出器"
  ui_section "node_exporter（主机 CPU/内存/磁盘/网络）"
  ui_note "监听 :9100/metrics，Prometheus 抓取后即可画图与告警。"
  ui_note "安装方式一（推荐）：本工具下载官方二进制并可选创建 systemd 单元"
  ui_note "  pve-tools monitor exporters --install"
  ui_note "安装方式二：发行版包 apt-get install -y prometheus-node-exporter"
  ui_note "  （Debian 包自带 systemd 单元 prometheus-node-exporter.service）"
  ui_section "pve-exporter（PVE API：虚拟机/容器/存储指标）"
  ui_note "监听 :9221，需要 PVE 上的只读 API 用户或 API Token。"
  ui_note "1) 安装 Python 工具：apt-get install -y python3-pip"
  ui_note "2) pip3 install --break-system-packages prometheus-pve-exporter"
  ui_note "   （Debian 12+ 受 PEP 668 保护，必须带 --break-system-packages 或使用 venv）"
  ui_note "3) 配置 /etc/pve-exporter/pve.yml：default: {user: monitor@pve, password: ..., verify_ssl: false}"
  ui_note "4) 启动：pve_exporter /etc/pve-exporter/pve.yml --web.listen-address=:9221"
  ui_note "   （具体命令以 pip 安装后的 pve_exporter --help 为准）"
  ui_section "抓取与告警"
  ui_note "Prometheus 侧示例："
  ui_note "  - job_name: pve-node"
  ui_note "    static_configs: [{targets: ['$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo pve1)'\":9100\"]}]"
  ui_note "本工具的阈值巡检是独立方案（无需 Prometheus）：monitor timer install"

  if ((do_install == 0)); then
    ui_note "如需自动安装 node_exporter：pve-tools monitor exporters --install"
    ui_note "（--offline 时会跳过下载）"
    return 0
  fi
  if ! confirm "确认下载并安装 node_exporter v${ver} 到 /usr/local/bin？" y; then
    info "已取消"
    return 0
  fi
  mon_exporters_install_node "$ver"
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
monitor_alert_menu() {
  while :; do
    ui_section "告警渠道"
    monitor_alert_list
    menu_choice "渠道操作" \
      "1|添加/修改 Webhook" \
      "2|添加/修改 Telegram" \
      "3|添加/修改 邮件" \
      "4|删除渠道" \
      "5|发送测试消息"
    case "$MENU_KEY" in
      1) monitor_alert_add webhook; pause_enter ;;
      2)
        monitor_alert_add telegram
        pause_enter
        ;;
      3) monitor_alert_add email; pause_enter ;;
      4) monitor_alert_del; pause_enter ;;
      5) monitor_alert_test; pause_enter ;;
      q | Q) return 0 ;;
    esac
  done
}

module_monitor_menu() {
  local choice
  while :; do
    ui_clear
    ui_banner
    ui_kv "渠道" "已配置 $(mon_channel_count) 个"
    ui_kv "CPU/内存" "$(mon_threshold cpu "$MON_DEF_CPU_WARN")% / $(mon_threshold mem "$MON_DEF_MEM_WARN")%"
    ui_kv "定时巡检" "$(mon_get check_interval "$MON_DEFAULT_INTERVAL") 分钟"
    ui_kv "上次巡检" "$(state_get monitor_last_check "从未")"
    menu_choice "监控与告警" \
      "1|查看状态（渠道/阈值/定时器）" \
      "2|立即执行阈值巡检" \
      "3|设置阈值" \
      "4|告警渠道管理" \
      "5|定时巡检（systemd timer）" \
      "6|导出器（node_exporter / pve-exporter）" \
      "7|查看配置文件"
    choice="$MENU_KEY"
    case "$choice" in
      1)
        monitor_status
        pause_enter
        ;;
      2)
        monitor_check
        pause_enter
        ;;
      3)
        monitor_threshold_show
        monitor_threshold_pick
        pause_enter
        ;;
      4) monitor_alert_menu ;;
      5)
        monitor_timer_status
        menu_choice "定时器操作" \
          "1|安装/更新定时器" \
          "2|查看状态" \
          "3|移除定时器"
        case "$MENU_KEY" in
          1) monitor_timer_install --interval "$(prompt_text "巡检间隔（分钟）" "$(mon_get check_interval "$MON_DEFAULT_INTERVAL")")"; pause_enter ;;
          2) monitor_timer_status; pause_enter ;;
          3) monitor_timer_remove; pause_enter ;;
        esac
        ;;
      6)
        monitor_exporters
        if confirm "现在自动下载安装 node_exporter？" n; then
          mon_exporters_install_node
        fi
        pause_enter
        ;;
      7)
        ui_section "$MON_CONF"
        if [ -f "$MON_CONF" ]; then
          sed -E 's/^(telegram_token|smtp_pass)=.*/\1=***已隐藏***/' "$MON_CONF" | sed 's/^/  /'
        else
          ui_note "尚未创建，可执行：pve-tools monitor alert add webhook <url>"
        fi
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
module_monitor_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    status | show) monitor_status ;;
    threshold | thresholds)
      case "${1:-show}" in
        set)
          shift
          monitor_threshold_set "${1:-}" "${2:-}"
          ;;
        show | "") monitor_threshold_show ;;
        *)
          error "用法：monitor threshold set <cpu|mem|disk|temp|backup_days> <值>"
          return 2
          ;;
      esac
      ;;
    alert)
      case "${1:-list}" in
        add)
          shift
          monitor_alert_add "${1:-}" "${2:-}" "${3:-}"
          ;;
        list | ls | "") monitor_alert_list ;;
        del | delete | remove)
          shift
          monitor_alert_del "${1:-}"
          ;;
        test)
          shift
          monitor_alert_test "${1:-}"
          ;;
        *)
          error "用法：monitor alert add <webhook|telegram|email> ... | list | del <通道> | test [通道]"
          return 2
          ;;
      esac
      ;;
    notify)
      monitor_notify "${1:-}" "${2:-}"
      ;;
    check | watch)
      monitor_check "$@"
      ;;
    timer)
      case "${1:-status}" in
        install)
          shift
          monitor_timer_install "$@"
          ;;
        remove | uninstall)
          monitor_timer_remove
          ;;
        status | "") monitor_timer_status ;;
        *)
          error "用法：monitor timer install|remove|status [--interval 分钟]"
          return 2
          ;;
      esac
      ;;
    exporters | exporter)
      monitor_exporters "$@"
      ;;
    menu)
      module_monitor_menu
      ;;
    *)
      cat <<EOF
用法：pve-tools monitor <动作>

  status                          查看告警渠道、阈值与定时器（--json 可用）
  threshold                       查看阈值（--json 可用）
  threshold set <项> <值>         项：cpu|mem|disk|temp|backup_days
  alert add webhook <url>         配置 Webhook（POST JSON）
  alert add telegram <token> <chat_id>
  alert add email <地址>          配置邮件（可再填 SMTP 参数）
  alert list                      列出渠道（--json 可用）
  alert del <通道>                删除渠道（webhook|telegram|email）
  alert test [通道]               发送测试消息
  check [--quiet]                 阈值巡检，有告警时返回非 0，并下发通知
  notify <标题> <内容>            手动下发通知（供其他模块调用）
  timer install [--interval 分钟] 安装 systemd 定时巡检
  timer status                    查看定时器状态（--json 可用）
  timer remove                    移除定时巡检
  exporters [--install] [--version x.y.z]
                                  查看/自动安装 node_exporter，说明 pve-exporter

阈值默认值：CPU ${MON_DEF_CPU_WARN}% / 内存 ${MON_DEF_MEM_WARN}% / 根分区 ${MON_DEF_DISK_WARN}% /
            温度 ${MON_DEF_TEMP_WARN}°C / 备份 ${MON_DEF_BACKUP_DAYS} 天
配置文件：${MON_CONF}
EOF
      return 2
      ;;
  esac
}
