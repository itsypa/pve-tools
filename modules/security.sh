#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# modules/security.sh — 安全加固
# 覆盖：安全状态巡检、弱项扫描、SSH 加固、fail2ban、PVE 防火墙、TOTP 双因素、auditd 审计。
# 约定：所有系统文件写入走 write_file/managed_block（自动备份 + dry-run），危险动作 confirm 默认 n 并 audit。

SEC_SSH_CFG="$(pt_path /etc/ssh/sshd_config)"
SEC_SSH_DROPIN="$(pt_path /etc/ssh/sshd_config.d/99-pve-tools.conf)"
SEC_PAM_SSHD="$(pt_path /etc/pam.d/sshd)"
SEC_F2B_JAIL="$(pt_path /etc/fail2ban/jail.d/pve-tools.local)"
SEC_F2B_FILTER="$(pt_path /etc/fail2ban/filter.d/pveproxy.conf)"
SEC_PVE_PROXY_LOG="$(pt_path /var/log/pveproxy/access.log)"
SEC_AUDIT_RULES="$(pt_path /etc/audit/rules.d/pve-tools.rules)"
SEC_PVE_FW="$(pt_path /etc/pve/firewall/cluster.fw)"
SEC_ROOT_KEYS="$(pt_path /root/.ssh/authorized_keys)"
SEC_ROOT_GA="$(pt_path /root/.google_authenticator)"

SEC_SCAN=()

# ---------------------------------------------------------------------------
# 通用小工具
# ---------------------------------------------------------------------------
sec_pkg_installed() {
  have dpkg-query || return 1
  local st
  st="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
  case "$st" in
    *"install ok installed"*) return 0 ;;
  esac
  return 1
}

sec_num() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# 加载 network.sh 以获得 net_fw_* 函数（该文件顶层只有变量定义，可安全 source）
sec_net_load() {
  declare -F net_fw_status >/dev/null 2>&1 && return 0
  local dir f
  dir="${PT_ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  f="$dir/modules/network.sh"
  [ -f "$f" ] || return 1
  # shellcheck source=/dev/null
  source "$f" 2>/dev/null || return 1
  declare -F net_fw_status >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# SSH 配置读取
# ---------------------------------------------------------------------------
# sshd -T 输出的是合并后的生效值（含 drop-in），取不到时回退 grep 主配置
sec_sshd_effective_get() {
  local key="$1" val=""
  if have sshd; then
    val="$(sshd -T -f "$SEC_SSH_CFG" 2>/dev/null | awk -v k="$key" 'tolower($1)==k {print $2; exit}')"
  fi
  if [ -z "$val" ]; then
    val="$(cat "$SEC_SSH_CFG" "$SEC_SSH_DROPIN" 2>/dev/null |
      grep -iE "^[[:space:]]*${key}[[:space:]]+" | awk '{print $2; exit}')"
  fi
  printf '%s' "$val"
}

sec_ssh_port_effective() {
  local p
  p="$(sec_sshd_effective_get port)"
  if sec_num "$p"; then printf '%s' "$p"; else printf '22'; fi
}

# 校验 sshd 配置；失败时打印原因
sec_sshd_test() {
  if ! have sshd; then
    warn "未找到 sshd，跳过语法校验（请手动执行 sshd -t）"
    return 0
  fi
  local out
  if out="$(sshd -t -f "$SEC_SSH_CFG" 2>&1)"; then
    return 0
  fi
  error "sshd 配置校验失败（sshd -t -f $SEC_SSH_CFG）："
  printf '%s\n' "$out" | sed 's/^/  /' >&2
  return 1
}

sec_root_key_present() {
  [ -s "$SEC_ROOT_KEYS" ] || return 1
  grep -qE '^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-)' "$SEC_ROOT_KEYS" 2>/dev/null
}

sec_totp_enabled() {
  [ -f "$SEC_PAM_SSHD" ] || return 1
  grep -qF 'pam_google_authenticator.so' "$SEC_PAM_SSHD" 2>/dev/null
}

sec_fw_enabled() {
  [ -f "$SEC_PVE_FW" ] || return 1
  grep -qE '^[[:space:]]*enable:[[:space:]]*1' "$SEC_PVE_FW" 2>/dev/null
}

sec_cert_days() {
  local cert
  cert="$(pt_path /etc/pve/local/pve-ssl.pem)"
  [ -f "$cert" ] || {
    printf '%s' "-1"
    return 0
  }
  have openssl || {
    printf '%s' "-1"
    return 0
  }
  local end end_s now_s
  end="$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)"
  [ -n "$end" ] || {
    printf '%s' "-1"
    return 0
  }
  end_s="$(date -d "$end" +%s 2>/dev/null || echo 0)"
  now_s="$(date +%s)"
  if sec_num "$end_s" && [ "$end_s" -gt 0 ]; then
    printf '%s' $(((end_s - now_s) / 86400))
  else
    printf '%s' "-1"
  fi
}

sec_subscription() {
  if declare -F health_subscription >/dev/null 2>&1; then
    health_subscription
    return 0
  fi
  have pvesh || return 0
  pvesh get /nodes/localhost/subscription --output-format json 2>/dev/null |
    grep -o '"status":"[^"]*"' | head -n1 | cut -d'"' -f4
}

sec_failed_logins_24h() {
  local n=0
  if have journalctl; then
    n="$(journalctl -t sshd --since '24 hours ago' --no-pager 2>/dev/null | grep -c 'Failed password' || true)"
  fi
  if sec_num "$n"; then printf '%s' "$n"; else printf '0'; fi
}

sec_failed_logins_recent() {
  if have journalctl; then
    journalctl -t sshd --since '24 hours ago' --no-pager 2>/dev/null | grep 'Failed password' | tail -n 5
  elif have lastb; then
    lastb -n 5 2>/dev/null
  fi
}

# ---------------------------------------------------------------------------
# 状态总览
# ---------------------------------------------------------------------------
sec_status() {
  local port rl pw pubkey kbd maxauth dropin=0
  port="$(sec_ssh_port_effective)"
  rl="$(sec_sshd_effective_get permitrootlogin)"
  pw="$(sec_sshd_effective_get passwordauthentication)"
  pubkey="$(sec_sshd_effective_get pubkeyauthentication)"
  kbd="$(sec_sshd_effective_get kbdinteractiveauthentication)"
  maxauth="$(sec_sshd_effective_get maxauthtries)"
  [ -f "$SEC_SSH_DROPIN" ] && dropin=1

  local hardened
  hardened="$(state_get sec_ssh_hardened 0)"
  [ "$hardened" = "1" ] || hardened=0

  local f2b_inst=0 f2b_act=0 jails="" jailfile=0
  sec_f2b_installed && f2b_inst=1
  service_active fail2ban && f2b_act=1
  jails="$(sec_f2b_jails)"
  [ -f "$SEC_F2B_JAIL" ] && jailfile=1

  local fw_on=0 fw_act=0
  sec_fw_enabled && fw_on=1
  service_active pve-firewall && fw_act=1

  local cert sub fails
  cert="$(sec_cert_days)"
  sub="$(sec_subscription)"
  fails="$(sec_failed_logins_24h)"

  local totp_pkg=0 totp_pam=0 ga=0
  sec_pkg_installed libpam-google-authenticator && totp_pkg=1
  sec_totp_enabled && totp_pam=1
  [ -f "$SEC_ROOT_GA" ] && ga=1

  local audit_act=0 audit_rules=0
  service_active auditd && audit_act=1
  [ -f "$SEC_AUDIT_RULES" ] && audit_rules=1

  sec_num "$maxauth" || maxauth=0

  if ((PT_JSON)); then
    printf '{\n'
    printf '  "ssh": {%s, %s, %s, %s, %s, %s, %s, %s},\n' \
      "$(jnum port "$port")" "$(jstr permit_root_login "$rl")" \
      "$(jstr password_authentication "$pw")" "$(jstr pubkey_authentication "$pubkey")" \
      "$(jstr kbd_interactive "$kbd")" "$(jnum max_auth_tries "$maxauth")" \
      "$(jbool dropin "$dropin")" "$(jbool hardened "$hardened")"
    printf '  "fail2ban": {%s, %s, %s, %s},\n' \
      "$(jbool installed "$f2b_inst")" "$(jbool active "$f2b_act")" \
      "$(jbool jail_file "$jailfile")" "$(jstr jails "$jails")"
    printf '  "firewall": {%s, %s, %s},\n' \
      "$(jbool enabled "$fw_on")" "$(jbool pve_firewall_active "$fw_act")" \
      "$(jstr config "$SEC_PVE_FW")"
    printf '  "pve": {%s, %s},\n' "$(jstr subscription "${sub:-unknown}")" "$(jnum cert_days "$cert")"
    printf '  "totp": {%s, %s, %s},\n' "$(jbool package "$totp_pkg")" \
      "$(jbool pam_configured "$totp_pam")" "$(jbool root_initialized "$ga")"
    printf '  "auditd": {%s, %s, %s},\n' "$(jbool active "$audit_act")" \
      "$(jbool rules_file "$audit_rules")" "$(jstr rules "$SEC_AUDIT_RULES")"
    printf '  %s, %s\n' "$(jnum failed_logins_24h "$fails")" "$(jstr timestamp "$(now)")"
    printf '}\n'
    return 0
  fi

  ui_title "安全状态"
  ui_section "SSH"
  ui_kv "端口" "$port"
  ui_kv "root 登录" "${rl:-未知}"
  ui_kv "密码认证" "${pw:-未知}"
  ui_kv "公钥认证" "${pubkey:-未知}"
  ui_kv "键盘交互" "${kbd:-未知}"
  ui_kv "最大认证次数" "${maxauth:-未知}"
  ui_kv "加固状态" "$([ "$hardened" = "1" ] && echo "已启用（ssh harden）" || echo 未启用)"
  ui_kv "drop-in 文件" "$([ "$dropin" = "1" ] && echo "$SEC_SSH_DROPIN" || echo 不存在)"
  ui_kv "root 已配置密钥" "$(sec_root_key_present && echo 是 || echo 否)"

  ui_section "fail2ban"
  ui_kv "软件包" "$([ "$f2b_inst" = "1" ] && echo 已安装 || echo 未安装)"
  ui_kv "服务" "$([ "$f2b_act" = "1" ] && echo active || echo inactive)"
  ui_kv "Jail" "${jails:-无}"
  ui_kv "本工具 jail 文件" "$([ "$jailfile" = "1" ] && echo "$SEC_F2B_JAIL" || echo 未创建)"

  ui_section "防火墙"
  ui_kv "启用" "$([ "$fw_on" = "1" ] && echo 是 || echo 否)"
  ui_kv "pve-firewall" "$([ "$fw_act" = "1" ] && echo active || echo inactive)"
  ui_kv "规则文件" "$SEC_PVE_FW"

  ui_section "PVE"
  ui_kv "订阅" "${sub:-未知}"
  if [ "$cert" = "-1" ]; then
    ui_kv "节点证书" "无法读取"
  elif [ "$cert" -lt 0 ]; then
    ui_kv "节点证书" "已过期 $((cert * -1)) 天"
  else
    ui_kv "节点证书" "剩余 ${cert} 天"
  fi

  ui_section "失败登录（近 24 小时）"
  ui_kv "次数" "$fails"
  local recent
  recent="$(sec_failed_logins_recent)"
  if [ -n "$recent" ]; then
    printf '%s\n' "$recent" | sed 's/^/  /'
  else
    ui_note "无记录（或日志不可读）"
  fi

  ui_section "双因素与审计"
  ui_kv "TOTP 软件包" "$([ "$totp_pkg" = "1" ] && echo 已安装 || echo 未安装)"
  ui_kv "TOTP PAM" "$([ "$totp_pam" = "1" ] && echo 已启用 || echo 未启用)"
  ui_kv "root 已初始化" "$([ "$ga" = "1" ] && echo 是 || echo 否)"
  ui_kv "auditd" "$([ "$audit_act" = "1" ] && echo active || echo inactive)"
  if [ "$totp_pam" = "1" ] && [ "$ga" = "0" ]; then
    ui_warn_box "TOTP 已写入 PAM，但 root 尚未初始化：请立刻在已登录会话执行 google-authenticator"
  fi
}

# ---------------------------------------------------------------------------
# 弱项扫描
# ---------------------------------------------------------------------------
sec_scan_add() {
  SEC_SCAN+=("$1|$2|$3")
}

sec_scan() {
  SEC_SCAN=()
  local rl pw port
  rl="$(sec_sshd_effective_get permitrootlogin)"
  pw="$(sec_sshd_effective_get passwordauthentication)"
  port="$(sec_ssh_port_effective)"

  case "$rl" in
    yes)
      sec_scan_add FAIL "root 密码登录" "PermitRootLogin yes：允许 root 直接使用密码登录"
      ;;
    prohibit-password | without-password)
      sec_scan_add PASS "root 登录" "仅允许密钥（$rl）"
      ;;
    forced-commands-only)
      sec_scan_add PASS "root 登录" "仅允许强制命令（$rl）"
      ;;
    no)
      sec_scan_add PASS "root 登录" "已完全禁止 root 登录"
      ;;
    '')
      sec_scan_add WARN "root 登录" "无法读取 PermitRootLogin（sshd 未安装或配置异常）"
      ;;
    *)
      sec_scan_add WARN "root 登录" "PermitRootLogin=$rl"
      ;;
  esac

  case "$pw" in
    no) sec_scan_add PASS "密码认证" "已关闭（PasswordAuthentication no）" ;;
    yes) sec_scan_add WARN "密码认证" "仍开启，建议改用密钥登录并关闭密码认证" ;;
    *)
      sec_scan_add WARN "密码认证" "无法读取（${pw:-未知}）"
      ;;
  esac

  if [ "$port" = "22" ]; then
    sec_scan_add WARN "SSH 端口" "仍为默认 22（降低扫描噪声可改端口，需同步放行防火墙）"
  else
    sec_scan_add PASS "SSH 端口" "已改为 $port"
  fi

  if ! sec_f2b_installed; then
    sec_scan_add WARN "fail2ban" "未安装：暴力破解不会自动封禁"
  elif ! service_active fail2ban; then
    sec_scan_add WARN "fail2ban" "已安装但服务未运行"
  else
    sec_scan_add PASS "fail2ban" "运行中（jail：$(sec_f2b_jails)）"
  fi

  if sec_fw_enabled; then
    sec_scan_add PASS "PVE 防火墙" "已启用"
  else
    sec_scan_add WARN "PVE 防火墙" "未启用（enable: 0 或未创建 cluster.fw）"
  fi

  local pve_dir mode owner
  pve_dir="$(pt_path /etc/pve)"
  if [ -d "$pve_dir" ]; then
    mode="$(stat -c '%a' "$pve_dir" 2>/dev/null || true)"
    owner="$(stat -c '%U:%G' "$pve_dir" 2>/dev/null || true)"
    if [ -z "$mode" ]; then
      sec_scan_add WARN "/etc/pve 权限" "无法读取权限"
    else
      # PVE 默认 /etc/pve 为 755 root:www-data（私密内容在 /etc/pve/priv，700）；
      # 只有“其他用户可写”才是高危，普通读/执行不应告警。
      case "${mode: -1}" in
        2 | 3 | 6 | 7)
          sec_scan_add FAIL "/etc/pve 权限" "其他用户可写（$mode $owner），应移除 o+w"
          ;;
        *)
          if [ "${owner##*:}" = "www-data" ]; then
            sec_scan_add PASS "/etc/pve 权限" "$mode $owner（PVE 默认）"
          else
            sec_scan_add WARN "/etc/pve 权限" "$mode $owner（预期 root:www-data）"
          fi
          ;;
      esac
    fi
  else
    sec_scan_add WARN "/etc/pve 权限" "目录不存在（非 PVE 节点？）"
  fi

  if sec_pkg_installed unattended-upgrades; then
    sec_scan_add PASS "自动安全更新" "unattended-upgrades 已安装"
  else
    sec_scan_add WARN "自动安全更新" "未安装 unattended-upgrades（可用 maintenance update --security-only）"
  fi

  local level item detail entry high=0 warn=0 pass=0
  for entry in "${SEC_SCAN[@]}"; do
    case "${entry%%|*}" in
      FAIL) high=$((high + 1)) ;;
      WARN) warn=$((warn + 1)) ;;
      *) pass=$((pass + 1)) ;;
    esac
  done

  if ((PT_JSON)); then
    local first=1
    printf '{%s, %s, %s, "items": [' "$(jnum high "$high")" "$(jnum warn "$warn")" "$(jnum pass "$pass")"
    for entry in "${SEC_SCAN[@]}"; do
      level="${entry%%|*}"
      item="${entry#*|}"
      detail="${item#*|}"
      item="${item%%|*}"
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s}' "$(jstr level "$level")" "$(jstr item "$item")" "$(jstr detail "$detail")"
    done
    printf ']}\n'
    ((high == 0))
    return $?
  fi

  ui_title "安全弱项扫描"
  local icon
  for entry in "${SEC_SCAN[@]}"; do
    level="${entry%%|*}"
    item="${entry#*|}"
    detail="${item#*|}"
    item="${item%%|*}"
    case "$level" in
      FAIL) icon="${C_RED}[高危]${C_RESET}" ;;
      WARN) icon="${C_YELLOW}[警告]${C_RESET}" ;;
      *) icon="${C_GREEN}[通过]${C_RESET}" ;;
    esac
    printf '  %s %-14s %s\n' "$icon" "$item" "$detail"
  done
  ui_hr
  printf '  高危 %d 项 · 警告 %d 项 · 通过 %d 项\n' "$high" "$warn" "$pass"
  if ((high > 0)); then
    error "存在 $high 项高危配置，建议立即处理（pve-tools security ssh harden）"
    audit "security scan high=$high warn=$warn"
    return 1
  fi
  if ((warn > 0)); then
    ok "未发现高危项（$warn 项警告可择机处理）"
  else
    ok "未发现高危项"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# SSH 加固
# ---------------------------------------------------------------------------
sec_ssh_render() {
  local port="$1" keep_pw="$2" totp="$3" keep22="$4" hardened="${5:-1}"
  if [ "$hardened" != "1" ]; then
    # 尚未执行 ssh harden：drop-in 只维护 TOTP 需要的 keyboard-interactive，
    # 避免启用双因素时顺带改掉用户的登录策略（如关闭密码认证）。
    if [ "$totp" = "1" ]; then
      printf '%s\n' "# 由 pve-tools 生成：TOTP 需要 keyboard-interactive" \
        "# 回滚：pve-tools security totp remove" \
        "KbdInteractiveAuthentication yes"
    fi
    return 0
  fi
  {
    printf '%s\n' "# 由 pve-tools 生成：SSH 加固 drop-in"
    printf '%s\n' "# 回滚：pve-tools security ssh restore"
    printf '%s\n' "# sshd 以首个匹配为准，本目录通过 Include 先于主配置生效。"
    case "$port" in
      '' | 22 | 0) ;;
      *) printf 'Port %s\n' "$port" ;;
    esac
    if [ "$keep22" = "1" ] && [ "$port" != "22" ]; then
      printf 'Port 22\n'
    fi
    printf '%s\n' "PermitRootLogin prohibit-password"
    printf '%s\n' "PubkeyAuthentication yes"
    if [ "$keep_pw" = "1" ]; then
      printf '%s\n' "PasswordAuthentication yes"
      printf '%s\n' "# 说明：本次保留了密码认证（--keep-password），密钥可用后建议关闭"
    else
      printf '%s\n' "PasswordAuthentication no"
    fi
    if [ "$totp" = "1" ]; then
      printf '%s\n' "KbdInteractiveAuthentication yes"
      printf '%s\n' "# 说明：TOTP 需要 keyboard-interactive"
    else
      printf '%s\n' "KbdInteractiveAuthentication no"
    fi
    printf '%s\n' "PermitEmptyPasswords no"
    printf '%s\n' "MaxAuthTries 3"
    printf '%s\n' "MaxSessions 10"
    printf '%s\n' "LoginGraceTime 30"
    printf '%s\n' "ClientAliveInterval 300"
    printf '%s\n' "ClientAliveCountMax 2"
    printf '%s\n' "X11Forwarding no"
  }
}

# 主配置若缺少 Include 行则置顶插入：sshd 是“首个匹配生效”，追加到末尾会失效
sec_ssh_ensure_include() {
  local inc="Include /etc/ssh/sshd_config.d/*.conf"
  if [ ! -f "$SEC_SSH_CFG" ]; then
    error "未找到 $SEC_SSH_CFG（未安装 openssh-server？）"
    return 1
  fi
  if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SEC_SSH_CFG" 2>/dev/null; then
    return 0
  fi
  warn "主配置未启用 drop-in 目录，将在 $SEC_SSH_CFG 开头插入 Include 行"
  local content body
  body="$(cat "$SEC_SSH_CFG" 2>/dev/null)"
  content="# pve-tools: 启用 drop-in 目录（必须置顶，sshd 以首个匹配为准）
$inc

${body}"
  write_file "$SEC_SSH_CFG" "${content}"$'\n' 644 || return 1
}

# 按当前状态渲染并写入 drop-in（加固开关 / TOTP 状态自动反映）
sec_ssh_write() {
  local port keep totp keep22 hardened content
  port="$(state_get sec_ssh_port 22)"
  sec_num "$port" || port=22
  keep="$(state_get sec_ssh_keep_password 0)"
  [ "$keep" = "1" ] || keep=0
  keep22="$(state_get sec_ssh_port22 0)"
  [ "$keep22" = "1" ] || keep22=0
  hardened="$(state_get sec_ssh_hardened 0)"
  [ "$hardened" = "1" ] || hardened=0
  totp=0
  sec_totp_enabled && totp=1

  # 既没执行过 harden、也没有 TOTP 需要维护时，不留下多余的 drop-in
  if [ "$hardened" = "0" ] && [ "$totp" = "0" ]; then
    [ -f "$SEC_SSH_DROPIN" ] || return 0
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 删除 %s\n' "$C_DIM" "$C_RESET" "$SEC_SSH_DROPIN" >&2
      return 0
    fi
    backup_file "$SEC_SSH_DROPIN" >/dev/null 2>&1 || true
    rm -f "$SEC_SSH_DROPIN"
    ok "已移除 $SEC_SSH_DROPIN（无待维护的 SSH 配置）"
    return 0
  fi

  content="$(sec_ssh_render "$port" "$keep" "$totp" "$keep22" "$hardened")"
  write_file "$SEC_SSH_DROPIN" "${content}"$'\n' 644
}

sec_ssh_harden() {
  local port="" keep_pw=0 keep22=0 arg
  while (( $# )); do
    arg="$1"
    case "$arg" in
      --port)
        shift
        port="${1:-}"
        ;;
      --port=*) port="${arg#*=}" ;;
      --keep-password) keep_pw=1 ;;
      -h | --help)
        cat <<'EOF'
用法：pve-tools security ssh harden [--port 端口] [--keep-password]

  默认：PermitRootLogin prohibit-password、关闭密码认证、MaxAuthTries 3、
        ClientAliveInterval 300、关闭 X11 转发。
  --port N         同时写入 Port N（需在防火墙放行，默认保留 22 过渡）
  --keep-password  保留密码认证（尚未部署密钥时使用）
EOF
        return 0
        ;;
      *)
        error "未知参数：$arg"
        return 2
        ;;
    esac
    shift
  done

  if [ -n "$port" ]; then
    if ! sec_num "$port"; then
      error "端口必须是数字：$port"
      return 2
    fi
    port=$((10#$port))
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
      error "端口范围 1-65535（当前 $port）"
      return 2
    fi
  else
    port="$(sec_ssh_port_effective)"
  fi

  local totp=0
  sec_totp_enabled && totp=1

  if [ "$keep_pw" != "1" ] && ! sec_root_key_present; then
    ui_warn_box "未检测到 root 的 authorized_keys：关闭密码认证可能导致无法登录"
    ui_note "请先写入公钥到 $SEC_ROOT_KEYS，或改用 --keep-password"
    if ! confirm "仍要关闭密码认证（风险自负）？" n; then
      info "已取消"
      return 0
    fi
  fi

  if [ "$port" != "22" ]; then
    keep22=1
    if ! confirm "端口改为 $port 期间是否同时保留 22 端口（避免失联）？" y; then
      keep22=0
      ui_warn_box "仅监听 $port：重载后若防火墙未放行将无法连接"
    fi
  fi

  ui_section "SSH 加固计划"
  ui_kv "写入文件" "$SEC_SSH_DROPIN"
  ui_kv "PermitRootLogin" "prohibit-password"
  ui_kv "PasswordAuthentication" "$([ "$keep_pw" = "1" ] && echo 'yes（保留）' || echo 'no（关闭）')"
  ui_kv "KbdInteractive" "$([ "$totp" = "1" ] && echo 'yes（TOTP）' || echo 'no')"
  ui_kv "端口" "$port$([ "$keep22" = "1" ] && [ "$port" != "22" ] && echo ' + 22')"
  ui_kv "校验" "写入后 sshd -t，失败自动回滚"
  if ! confirm "确认写入并应用 SSH 加固？" n; then
    info "已取消"
    return 0
  fi

  # 记录回滚现场
  local had=0 old="" was_hardened=0
  if [ -f "$SEC_SSH_DROPIN" ]; then
    had=1
    old="$(cat "$SEC_SSH_DROPIN" 2>/dev/null)"
  fi
  was_hardened="$(state_get sec_ssh_hardened 0)"
  [ "$was_hardened" = "1" ] || was_hardened=0

  sec_ssh_ensure_include || return 1
  state_set sec_ssh_port "$port"
  state_set sec_ssh_keep_password "$keep_pw"
  state_set sec_ssh_port22 "$keep22"
  state_set sec_ssh_hardened 1
  sec_ssh_write || return 1
  if ((PT_DRY_RUN)); then
    info "演练模式：跳过 sshd -t 与重载"
    return 0
  fi

  if ! sec_sshd_test; then
    warn "校验失败，正在回滚 SSH 加固"
    if [ "$had" = "1" ]; then
      printf '%s' "$old" >"$SEC_SSH_DROPIN"
      ok "已恢复原有 drop-in"
    else
      rm -f "$SEC_SSH_DROPIN"
      ok "已删除本次创建的 drop-in"
    fi
    state_set sec_ssh_port 22
    state_set sec_ssh_keep_password 0
    state_set sec_ssh_port22 0
    state_set sec_ssh_hardened "$was_hardened"
    if sec_sshd_test; then
      ok "sshd 配置已恢复可用"
    else
      error "回滚后仍校验失败，请立即检查 $SEC_SSH_CFG"
    fi
    return 1
  fi
  ok "sshd -t 校验通过"

  local e_rl e_pw e_port
  e_rl="$(sec_sshd_effective_get permitrootlogin)"
  e_pw="$(sec_sshd_effective_get passwordauthentication)"
  e_port="$(sec_ssh_port_effective)"
  ui_section "生效配置"
  ui_kv "PermitRootLogin" "${e_rl:-未知}"
  ui_kv "PasswordAuthentication" "${e_pw:-未知}"
  ui_kv "Port" "${e_port:-未知}"
  if ! have sshd; then
    ui_note "sshd 命令不可用，以上值来自配置文件 grep，可能与实际生效值不同"
  fi
  if [ "$keep_pw" != "1" ] && [ -n "$e_pw" ] && [ "$e_pw" != "no" ]; then
    warn "PasswordAuthentication 仍为 $e_pw：主配置中该关键字排在 Include 之前（首个匹配生效）"
    ui_note "请手动把 Include /etc/ssh/sshd_config.d/*.conf 移到 $SEC_SSH_CFG 开头"
  fi

  if [ "$port" != "22" ]; then
    ui_warn_box "SSH 端口已改为 $port，请立刻在防火墙放行，并用新端口验证登录"
    if sec_net_load; then
      if confirm "是否自动在 PVE 防火墙放行 $port/tcp？" y; then
        net_fw_allow "$port" tcp || warn "自动放行失败，请手动：pve-tools network firewall allow $port tcp"
      fi
    else
      ui_note "放行命令：pve-tools network firewall allow $port tcp"
    fi
  fi

  if confirm "立即重载 ssh 使配置生效（不影响已登录会话）？" y; then
    if run systemctl reload ssh; then
      ok "ssh 已重载"
    else
      warn "reload 失败，尝试 restart"
      run systemctl restart ssh || warn "请手动检查：systemctl status ssh"
    fi
  else
    ui_note "稍后手动生效：systemctl reload ssh"
  fi
  audit "security ssh harden port=$port keep_password=$keep_pw keep_port22=$keep22 totp=$totp"
}

sec_ssh_status() {
  local port rl pw pubkey kbd maxauth dropin=0
  port="$(sec_ssh_port_effective)"
  rl="$(sec_sshd_effective_get permitrootlogin)"
  pw="$(sec_sshd_effective_get passwordauthentication)"
  pubkey="$(sec_sshd_effective_get pubkeyauthentication)"
  kbd="$(sec_sshd_effective_get kbdinteractiveauthentication)"
  maxauth="$(sec_sshd_effective_get maxauthtries)"
  [ -f "$SEC_SSH_DROPIN" ] && dropin=1

  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s, %s, %s, %s, %s}\n' \
      "$(jnum port "$port")" "$(jstr permit_root_login "$rl")" \
      "$(jstr password_authentication "$pw")" "$(jstr pubkey_authentication "$pubkey")" \
      "$(jstr kbd_interactive "$kbd")" "$(jnum max_auth_tries "$maxauth")" \
      "$(jbool dropin "$dropin")" "$(jstr dropin_path "$SEC_SSH_DROPIN")"
    return 0
  fi

  ui_section "SSH 生效配置（sshd -T）"
  {
    printf '项目\t值\n'
    printf 'Port\t%s\n' "$port"
    printf 'PermitRootLogin\t%s\n' "${rl:-未知}"
    printf 'PasswordAuthentication\t%s\n' "${pw:-未知}"
    printf 'PubkeyAuthentication\t%s\n' "${pubkey:-未知}"
    printf 'KbdInteractiveAuthentication\t%s\n' "${kbd:-未知}"
    printf 'MaxAuthTries\t%s\n' "${maxauth:-未知}"
  } | print_table
  ui_section "本工具 drop-in"
  if [ "$dropin" = "1" ]; then
    ui_kv "文件" "$SEC_SSH_DROPIN"
    sed 's/^/  /' "$SEC_SSH_DROPIN"
  else
    ui_note "未写入（使用 pve-tools security ssh harden 生成）"
  fi
  if ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SEC_SSH_CFG" 2>/dev/null; then
    warn "$SEC_SSH_CFG 未启用 Include 目录，drop-in 不会生效"
  fi
}

sec_ssh_restore() {
  if [ ! -f "$SEC_SSH_DROPIN" ]; then
    info "未发现 $SEC_SSH_DROPIN，无需恢复"
    return 0
  fi
  if ! confirm "删除 $SEC_SSH_DROPIN 并恢复 SSH 默认配置？" n; then
    info "已取消"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 删除 %s 并 sshd -t\n' "$C_DIM" "$C_RESET" "$SEC_SSH_DROPIN" >&2
    return 0
  fi
  backup_file "$SEC_SSH_DROPIN" >/dev/null 2>&1 || true
  rm -f "$SEC_SSH_DROPIN"
  ok "已删除 $SEC_SSH_DROPIN（备份位于 $PT_BACKUPDIR）"
  state_set sec_ssh_port 22
  state_set sec_ssh_keep_password 0
  state_set sec_ssh_port22 0
  state_set sec_ssh_hardened 0
  if ! sec_sshd_test; then
    error "sshd -t 校验失败，请检查 $SEC_SSH_CFG"
    return 1
  fi
  ok "sshd -t 校验通过"
  if confirm "立即重载 ssh？" y; then
    run systemctl reload ssh || warn "请手动执行：systemctl reload ssh"
  else
    ui_note "稍后手动：systemctl reload ssh"
  fi
  audit "security ssh restore"
}

# ---------------------------------------------------------------------------
# fail2ban
# ---------------------------------------------------------------------------
sec_f2b_installed() {
  sec_pkg_installed fail2ban || have fail2ban-client
}

sec_f2b_jails() {
  have fail2ban-client || return 0
  fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' ' | tr -s ' '
}

sec_f2b_render() {
  local pve=0
  [ "${1:-0}" = "1" ] && pve=1
  cat <<'EOF'
# 由 pve-tools 生成：fail2ban 基础策略
# 回滚：pve-tools security fail2ban uninstall
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
backend = systemd
maxretry = 5
bantime = 1h
EOF
  if ((pve)); then
    cat <<'EOF'

[pveproxy]
enabled = true
port = https,http,8006
filter = pveproxy
logpath = /var/log/pveproxy/access.log
maxretry = 5
bantime = 1h
EOF
  fi
}

sec_f2b_install() {
  local pve=0 had=0 old=""
  if ! confirm "安装并启用 fail2ban（自动封禁暴力破解 IP）？" y; then
    info "已取消"
    return 0
  fi
  apt_install fail2ban || {
    error "fail2ban 安装失败，请检查网络与软件源"
    return 1
  }
  if [ -f "$SEC_PVE_PROXY_LOG" ]; then
    if [ -f "$SEC_F2B_FILTER" ]; then
      pve=1
    else
      warn "检测到 $SEC_PVE_PROXY_LOG，但缺少过滤器 $SEC_F2B_FILTER"
      ui_note "为避免 fail2ban 启动失败，本次不启用 pveproxy jail"
      ui_note "可自行编写过滤器（匹配 /var/log/pveproxy/access.log 的 401）后重新执行"
    fi
  fi
  if [ -f "$SEC_F2B_JAIL" ]; then
    had=1
    old="$(cat "$SEC_F2B_JAIL" 2>/dev/null)"
  fi
  write_file "$SEC_F2B_JAIL" "$(sec_f2b_render "$pve")"$'\n' 644 || return 1

  if have fail2ban-client; then
    if ! run fail2ban-client -t; then
      error "fail2ban 配置测试未通过，正在回滚本次写入"
      if [ "$had" = "1" ]; then
        printf '%s' "$old" >"$SEC_F2B_JAIL"
      else
        rm -f "$SEC_F2B_JAIL"
      fi
      return 1
    fi
    ok "fail2ban 配置测试通过"
  fi

  if ((PT_DRY_RUN)); then
    info "演练模式：跳过 systemctl"
    return 0
  fi
  run systemctl enable --now fail2ban || true
  if ! run systemctl restart fail2ban; then
    error "fail2ban 启动失败，最近日志："
    journalctl -u fail2ban -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
    return 1
  fi
  if service_active fail2ban; then
    ok "fail2ban 已运行"
  else
    warn "fail2ban 未处于 active 状态，请检查 journalctl -u fail2ban"
  fi
  audit "security fail2ban install pveproxy_jail=$pve"
  sec_f2b_status
}

sec_f2b_status() {
  local inst=0 act=0 jailfile=0 jails=""
  sec_f2b_installed && inst=1
  service_active fail2ban && act=1
  jails="$(sec_f2b_jails)"
  [ -f "$SEC_F2B_JAIL" ] && jailfile=1

  if ((PT_JSON)); then
    printf '{%s, %s, %s, "jails": [' \
      "$(jbool installed "$inst")" "$(jbool active "$act")" "$(jbool jail_file "$jailfile")"
    local first=1 j
    for j in $jails; do
      ((first)) || printf ', '
      first=0
      printf '%s' "$(jstr name "$j")"
    done
    printf '], %s}\n' "$(jstr config "$SEC_F2B_JAIL")"
    return 0
  fi

  ui_section "fail2ban"
  ui_kv "软件包" "$([ "$inst" = "1" ] && echo 已安装 || echo 未安装)"
  ui_kv "服务" "$([ "$act" = "1" ] && echo active || echo inactive)"
  ui_kv "Jail" "${jails:-无}"
  ui_kv "本工具 jail 文件" "$([ "$jailfile" = "1" ] && echo "$SEC_F2B_JAIL" || echo 未创建)"
  if [ "$act" = "1" ] && [ -n "$jails" ]; then
    local j
    for j in $jails; do
      ui_note "--- $j ---"
      fail2ban-client status "$j" 2>/dev/null | sed 's/^/  /'
    done
  elif [ "$inst" = "1" ]; then
    ui_note "启动：systemctl enable --now fail2ban"
  else
    ui_note "安装：pve-tools security fail2ban install"
  fi
}

sec_f2b_uninstall() {
  if ! sec_f2b_installed; then
    info "fail2ban 未安装"
    return 0
  fi
  if ! confirm "移除本工具的 fail2ban jail 配置（保留软件包）？" n; then
    info "已取消"
    return 0
  fi
  if [ -f "$SEC_F2B_JAIL" ]; then
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 删除 %s\n' "$C_DIM" "$C_RESET" "$SEC_F2B_JAIL" >&2
    else
      backup_file "$SEC_F2B_JAIL" >/dev/null 2>&1 || true
      rm -f "$SEC_F2B_JAIL"
      ok "已删除 $SEC_F2B_JAIL"
    fi
  else
    info "未发现 $SEC_F2B_JAIL"
  fi
  if ! ((PT_DRY_RUN)); then
    run systemctl restart fail2ban || warn "重启 fail2ban 失败，请检查配置"
  fi
  if confirm "同时卸载 fail2ban 软件包（apt purge）？" n; then
    apt_remove fail2ban || warn "卸载失败，请手动执行 apt purge fail2ban"
  fi
  audit "security fail2ban uninstall"
}

# ---------------------------------------------------------------------------
# PVE 防火墙（复用 network 模块）
# ---------------------------------------------------------------------------
sec_firewall() {
  local sub="${1:-status}"
  case "$sub" in
    status)
      if sec_net_load; then
        if ((PT_JSON)); then
          printf '{%s, %s, %s}\n' "$(jbool enabled "$(sec_fw_enabled && echo 1 || echo 0)")" \
            "$(jbool pve_firewall_active "$(service_active pve-firewall && echo 1 || echo 0)")" \
            "$(jstr config "$SEC_PVE_FW")"
        else
          net_fw_status
        fi
      else
        if ((PT_JSON)); then
          printf '{%s, %s, %s, %s}\n' "$(jbool enabled "$(sec_fw_enabled && echo 1 || echo 0)")" \
            "$(jbool pve_firewall_active "$(service_active pve-firewall && echo 1 || echo 0)")" \
            "$(jstr config "$SEC_PVE_FW")" '"_note": "modules/network.sh 不可用，仅显示基础状态"'
          return 0
        fi
        ui_section "PVE 防火墙（基础状态）"
        ui_kv "规则文件" "$SEC_PVE_FW"
        ui_kv "启用" "$(sec_fw_enabled && echo 是 || echo 否)"
        ui_kv "pve-firewall" "$(service_active pve-firewall && echo active || echo inactive)"
        warn "未找到 modules/network.sh，无法调用 net_fw_* 函数"
        ui_note "请使用：pve-tools network firewall status"
      fi
      ;;
    enable)
      if ! sec_net_load; then
        error "未找到 modules/network.sh，无法启用防火墙"
        ui_note "请使用：pve-tools network firewall enable"
        return 1
      fi
      net_fw_enable
      ;;
    disable)
      if ! sec_net_load; then
        error "未找到 modules/network.sh，无法关闭防火墙"
        ui_note "请使用：pve-tools network firewall disable"
        return 1
      fi
      net_fw_disable
      ;;
    rules)
      if ! sec_net_load; then
        error "未找到 modules/network.sh"
        return 1
      fi
      net_fw_rules
      ;;
    *)
      error "用法：security firewall status|enable|disable|rules"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# TOTP 双因素
# ---------------------------------------------------------------------------
# 删除 managed_block 写入的块（managed_block 无法置空内容，这里自行裁剪）
sec_block_remove() {
  local path="$1" name="$2" begin end content
  begin="# >>> pve-tools:$name >>>"
  end="# <<< pve-tools:$name <<<"
  [ -f "$path" ] || return 0
  grep -qF -- "$begin" "$path" 2>/dev/null || return 0
  content="$(awk -v b="$begin" -v e="$end" '
    $0==b {skip=1; next}
    $0==e {skip=0; next}
    !skip {print}
  ' "$path")"
  write_file "$path" "${content}"$'\n' 644
}

sec_totp_install() {
  ui_warn_box "重要：请先保留一个已登录的 SSH 会话不要关闭，配置失误会导致无法登录"
  ui_note "客户端需支持 keyboard-interactive（PuTTY、Xshell、OpenSSH 均支持）"
  if [ ! -f "$SEC_PAM_SSHD" ]; then
    error "未找到 $SEC_PAM_SSHD（openssh-server 未安装？）"
    ui_note "缺失 PAM 配置时直接写入会导致所有登录失败，已中止"
    return 1
  fi
  if sec_totp_enabled; then
    info "PAM 中已存在 pam_google_authenticator 配置，将只更新 SSH 调用方式"
  fi
  if ! confirm "安装并启用 SSH 双因素认证（TOTP）？" n; then
    info "已取消"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    ui_note "[dry-run] 将安装 libpam-google-authenticator，追加 PAM 行并启用 keyboard-interactive"
    return 0
  fi

  apt_install libpam-google-authenticator || {
    error "libpam-google-authenticator 安装失败"
    return 1
  }

  # 包已安装但 PAM 模块缺失时写 PAM 会导致所有登录失败，先做存在性校验
  local pam_mod=""
  for pam_mod in /lib/*/security/pam_google_authenticator.so \
    /usr/lib/*/security/pam_google_authenticator.so; do
    [ -e "$pam_mod" ] && break
  done
  if [ ! -e "$pam_mod" ]; then
    error "找不到 pam_google_authenticator.so，已中止（避免写坏 PAM）"
    return 1
  fi
  info "PAM 模块：$pam_mod"

  local had_pam=0 old_pam=""
  if [ -f "$SEC_PAM_SSHD" ]; then
    had_pam=1
    old_pam="$(cat "$SEC_PAM_SSHD" 2>/dev/null)"
  fi

  managed_block "$SEC_PAM_SSHD" "totp" "auth required pam_google_authenticator.so" || return 1
  # drop-in 需要 Include 才会生效；此处只补充 Include，不改动其它登录策略
  sec_ssh_ensure_include || return 1
  # 写入后 sec_totp_enabled 为真，会在 drop-in 中打开 KbdInteractiveAuthentication yes
  sec_ssh_write || return 1

  if ((PT_DRY_RUN)); then
    info "演练模式：跳过 sshd -t 与重载"
    return 0
  fi

  if ! sec_sshd_test; then
    warn "sshd -t 校验失败，正在回滚"
    if [ "$had_pam" = "1" ]; then
      printf '%s\n' "$old_pam" >"$SEC_PAM_SSHD"
    else
      rm -f "$SEC_PAM_SSHD"
    fi
    sec_ssh_write >/dev/null 2>&1 || true
    error "已回滚 TOTP 配置"
    return 1
  fi
  ok "sshd -t 校验通过"

  ui_section "后续步骤（必须完成，否则下次登录会被拒绝）"
  ui_note "1) 在当前会话执行：google-authenticator"
  ui_note "   - 基于时间令牌(T)=y、禁止重复使用=y、更新 ~/.google_authenticator=y"
  ui_note "   - 记录密钥与紧急备用码（scratch codes）"
  ui_note "2) 新开一个终端验证：应提示 \"Verification code\""
  ui_note "3) 若验证失败，在本会话执行：pve-tools security totp remove"
  if confirm "现在重载 ssh 让 TOTP 生效？" n; then
    run systemctl reload ssh || warn "reload 失败，请手动执行：systemctl reload ssh"
  else
    ui_note "稍后手动：systemctl reload ssh"
  fi
  audit "security totp install"
}

sec_totp_status() {
  local pkg=0 pam=0 ga=0 kbd
  sec_pkg_installed libpam-google-authenticator && pkg=1
  sec_totp_enabled && pam=1
  [ -f "$SEC_ROOT_GA" ] && ga=1
  kbd="$(sec_sshd_effective_get kbdinteractiveauthentication)"

  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s, %s}\n' "$(jbool package "$pkg")" \
      "$(jbool pam_configured "$pam")" "$(jbool root_initialized "$ga")" \
      "$(jstr kbd_interactive "${kbd:-unknown}")" "$(jstr pam_file "$SEC_PAM_SSHD")"
    return 0
  fi

  ui_section "SSH 双因素（TOTP）"
  ui_kv "软件包" "$([ "$pkg" = "1" ] && echo 已安装 || echo 未安装)"
  ui_kv "PAM 配置" "$([ "$pam" = "1" ] && echo "已写入 $SEC_PAM_SSHD" || echo 未写入)"
  ui_kv "KbdInteractive" "${kbd:-未知}"
  ui_kv "root 已初始化" "$([ "$ga" = "1" ] && echo "是（$SEC_ROOT_GA）" || echo 否)"
  if [ "$pam" = "1" ] && [ "$ga" = "0" ]; then
    ui_warn_box "危险：PAM 已要求 TOTP，但 root 未初始化，登录将失败"
    ui_note "立即在已登录会话执行 google-authenticator，或执行 pve-tools security totp remove"
  fi
  if [ "$pam" = "0" ]; then
    ui_note "启用：pve-tools security totp install"
  fi
}

sec_totp_remove() {
  if ! sec_totp_enabled; then
    info "PAM 中未启用 TOTP，无需移除"
    return 0
  fi
  ui_warn_box "移除后登录将不再需要验证码；请保留一个已登录会话"
  if ! confirm "移除 TOTP 双因素配置？" n; then
    info "已取消"
    return 0
  fi
  sec_block_remove "$SEC_PAM_SSHD" "totp" || return 1
  # 重新渲染 drop-in：此时 TOTP 已关闭，KbdInteractiveAuthentication 自动回到 no
  sec_ssh_write || return 1
  if ((PT_DRY_RUN)); then
    info "演练模式：跳过 sshd -t 与重载"
    return 0
  fi
  if ! sec_sshd_test; then
    error "sshd -t 校验失败，请检查 $SEC_PAM_SSHD 与 $SEC_SSH_DROPIN"
    return 1
  fi
  ok "sshd -t 校验通过"
  if confirm "立即重载 ssh？" y; then
    run systemctl reload ssh || warn "请手动执行：systemctl reload ssh"
  fi
  ui_note "软件包 libpam-google-authenticator 保留（如需卸载：apt purge libpam-google-authenticator）"
  audit "security totp remove"
}

# ---------------------------------------------------------------------------
# auditd
# ---------------------------------------------------------------------------
sec_audit_rules_content() {
  cat <<'EOF'
# 由 pve-tools 生成：关键目录/文件写操作审计
# 注意：-w 目录为非递归监视（仅目录本身变更），不监控子文件内容
-w /etc/pve -p wa -k pve_config
-w /etc/ssh -p wa -k ssh_config
-w /etc/passwd -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d -p wa -k sudoers
-w /etc/audit/rules.d -p wa -k audit_rules
EOF
}

sec_auditd_install() {
  if ! confirm "安装并启用 auditd（审计关键配置写操作）？" y; then
    info "已取消"
    return 0
  fi
  apt_install auditd || {
    error "auditd 安装失败"
    return 1
  }
  write_file "$SEC_AUDIT_RULES" "$(sec_audit_rules_content)"$'\n' 640 || return 1
  if ((PT_DRY_RUN)); then
    info "演练模式：跳过 augenrules/systemctl"
    return 0
  fi
  if have augenrules; then
    if run augenrules --load; then
      ok "审计规则已加载"
    else
      warn "augenrules --load 失败，规则将在重启后由 auditd 加载"
    fi
  else
    warn "未找到 augenrules，规则将在重启后生效"
  fi
  run systemctl enable --now auditd || true
  if service_active auditd; then
    ok "auditd 已运行"
  else
    warn "auditd 未运行，请检查：journalctl -u auditd -n 30"
  fi
  ui_note "验证：auditctl -l | grep -E 'pve_config|ssh_config'"
  ui_note "注意：/etc/pve 是 pmxcfs（FUSE），写入事件可能不完整，请用 ausearch 实测"
  audit "security auditd install"
  sec_auditd_status
}

sec_auditd_status() {
  local act=0 rules=0 loaded=0
  service_active auditd && act=1
  [ -f "$SEC_AUDIT_RULES" ] && rules=1
  if have auditctl; then
    loaded="$(auditctl -l 2>/dev/null | grep -cE 'pve_config|ssh_config|identity|sudoers' || true)"
    sec_num "$loaded" || loaded=0
  fi

  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s}\n' "$(jbool active "$act")" \
      "$(jbool rules_file "$rules")" "$(jnum loaded_rules "$loaded")" \
      "$(jstr rules_path "$SEC_AUDIT_RULES")"
    return 0
  fi

  ui_section "auditd 审计"
  ui_kv "服务" "$([ "$act" = "1" ] && echo active || echo inactive)"
  ui_kv "规则文件" "$([ "$rules" = "1" ] && echo "$SEC_AUDIT_RULES" || echo 未创建)"
  ui_kv "已加载本工具规则" "${loaded} 条"
  if have auditctl; then
    ui_note "auditctl -s："
    auditctl -s 2>/dev/null | sed 's/^/  /'
    if [ "$loaded" -gt 0 ]; then
      ui_note "匹配规则："
      auditctl -l 2>/dev/null | grep -E 'pve_config|ssh_config|identity|sudoers' | sed 's/^/  /'
    fi
  fi
  ui_note "查询事件：ausearch -k pve_config -ts today"
  if [ "$act" = "0" ]; then
    ui_note "启用：pve-tools security auditd install"
  fi
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_security_menu() {
  local choice
  while :; do
    ui_clear
    ui_banner
    ui_kv "SSH" "端口 $(sec_ssh_port_effective) · root=$(sec_sshd_effective_get permitrootlogin)"
    ui_kv "fail2ban" "$(sec_f2b_installed && (service_active fail2ban && echo active || echo inactive) || echo 未安装)"
    ui_kv "防火墙" "$(sec_fw_enabled && echo 已启用 || echo 未启用)"
    ui_kv "TOTP" "$(sec_totp_enabled && echo 已启用 || echo 未启用)"
    menu_choice "安全加固" \
      "1|安全状态总览" \
      "2|弱项扫描（高危返回非 0）" \
      "3|SSH 加固（密钥登录/端口/认证次数）" \
      "4|SSH 状态 / 恢复" \
      "5|fail2ban（安装/状态/卸载）" \
      "6|PVE 防火墙" \
      "7|SSH 双因素 TOTP" \
      "8|auditd 审计"
    choice="$MENU_KEY"
    case "$choice" in
      1)
        sec_status
        pause_enter
        ;;
      2)
        sec_scan
        pause_enter
        ;;
      3)
        sec_ssh_status
        if confirm "现在执行 SSH 加固？" n; then
          local p
          p="$(prompt_text "SSH 端口（回车保持当前）" "$(sec_ssh_port_effective)")"
          if confirm "是否保留密码认证（尚未部署密钥时选是）？" n; then
            sec_ssh_harden --port "$p" --keep-password
          else
            sec_ssh_harden --port "$p"
          fi
        fi
        pause_enter
        ;;
      4)
        sec_ssh_status
        menu_choice "SSH 操作" \
          "1|查看状态" \
          "2|删除 drop-in 并恢复"
        case "$MENU_KEY" in
          1) sec_ssh_status ;;
          2) sec_ssh_restore ;;
        esac
        pause_enter
        ;;
      5)
        sec_f2b_status
        menu_choice "fail2ban 操作" \
          "1|安装并启用" \
          "2|查看状态" \
          "3|卸载/移除配置"
        case "$MENU_KEY" in
          1) sec_f2b_install ;;
          2) sec_f2b_status ;;
          3) sec_f2b_uninstall ;;
        esac
        pause_enter
        ;;
      6)
        menu_choice "PVE 防火墙" \
          "1|查看状态" \
          "2|启用" \
          "3|关闭" \
          "4|查看规则"
        case "$MENU_KEY" in
          1) sec_firewall status ;;
          2) sec_firewall enable ;;
          3) sec_firewall disable ;;
          4) sec_firewall rules ;;
        esac
        pause_enter
        ;;
      7)
        sec_totp_status
        menu_choice "TOTP 操作" \
          "1|安装并启用" \
          "2|查看状态" \
          "3|移除"
        case "$MENU_KEY" in
          1) sec_totp_install ;;
          2) sec_totp_status ;;
          3) sec_totp_remove ;;
        esac
        pause_enter
        ;;
      8)
        sec_auditd_status
        menu_choice "auditd 操作" \
          "1|安装并启用" \
          "2|查看状态"
        case "$MENU_KEY" in
          1) sec_auditd_install ;;
          2) sec_auditd_status ;;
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
module_security_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    status | show) sec_status ;;
    scan) sec_scan ;;
    ssh)
      case "${1:-status}" in
        harden)
          shift
          sec_ssh_harden "$@"
          ;;
        status | show) sec_ssh_status ;;
        restore | reset) sec_ssh_restore ;;
        *)
          error "用法：security ssh harden [--port N] [--keep-password] | status | restore"
          return 2
          ;;
      esac
      ;;
    fail2ban | f2b)
      case "${1:-status}" in
        install) sec_f2b_install ;;
        status | show) sec_f2b_status ;;
        uninstall | remove) sec_f2b_uninstall ;;
        *)
          error "用法：security fail2ban install|status|uninstall"
          return 2
          ;;
      esac
      ;;
    firewall | fw)
      sec_firewall "${1:-status}"
      ;;
    totp | 2fa)
      case "${1:-status}" in
        install) sec_totp_install ;;
        status | show) sec_totp_status ;;
        remove | uninstall) sec_totp_remove ;;
        *)
          error "用法：security totp install|status|remove"
          return 2
          ;;
      esac
      ;;
    auditd | audit)
      case "${1:-status}" in
        install) sec_auditd_install ;;
        status | show) sec_auditd_status ;;
        *)
          error "用法：security auditd install|status"
          return 2
          ;;
      esac
      ;;
    menu) module_security_menu ;;
    *)
      cat <<'EOF'
用法：pve-tools security <动作>

  status                            SSH/fail2ban/防火墙/证书/失败登录概览（--json 可用）
  scan                              弱项扫描，存在高危项时返回非 0（--json 可用）
  ssh harden [--port N] [--keep-password]
                                    SSH 加固：写 drop-in、sshd -t 校验、失败自动回滚
  ssh status                        SSH 生效配置与 drop-in 内容（--json 可用）
  ssh restore                       删除本工具 drop-in 并校验
  fail2ban install|status|uninstall fail2ban（sshd jail，必要时加 pveproxy jail）
  firewall status|enable|disable|rules
                                    复用 network 模块的 net_fw_* 函数
  totp install|status|remove        SSH 双因素（libpam-google-authenticator）
  auditd install|status             auditd 关键文件写审计

危险操作默认需要手动确认；所有系统文件写入均自动备份到 /var/backups/pve-tools。
EOF
      return 2
      ;;
  esac
}
