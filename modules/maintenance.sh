#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# modules/maintenance.sh — 系统维护
# 覆盖：系统更新（常规/完整/仅安全）、可升级包、内核管理、系统清理、证书、重启需求、
#       时区、主机名、集群（创建/加入/状态）、LXC 模板索引。
# 约定：写入系统文件走 write_file（自动备份 + dry-run），高危动作 confirm 默认 n 并 audit。

MAINT_HOSTNAME_FILE="$(pt_path /etc/hostname)"
MAINT_HOSTS_FILE="$(pt_path /etc/hosts)"
MAINT_PVE_SSL_PEM="$(pt_path /etc/pve/local/pve-ssl.pem)"
MAINT_PVE_SSL_KEY="$(pt_path /etc/pve/local/pve-ssl.key)"
MAINT_REBOOT_FLAG="$(pt_path /var/run/reboot-required)"
MAINT_COROSYNC="$(pt_path /etc/pve/corosync.conf)"
MAINT_JOURNAL_KEEP="200M"

# ---------------------------------------------------------------------------
# 通用小工具
# ---------------------------------------------------------------------------
maint_pkg_installed() {
  have dpkg-query || return 1
  local st
  st="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
  case "$st" in
    *"install ok installed"*) return 0 ;;
  esac
  return 1
}

maint_num() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# 根分区可用字节
maint_disk_free() {
  local v
  v="$(df -PB1 / 2>/dev/null | awk 'NR==2{print $4}')"
  if maint_num "$v"; then printf '%s' "$v"; else printf '0'; fi
}

maint_step_report() {
  local label="$1" before="$2" after freed
  after="$(maint_disk_free)"
  freed=$((after - before))
  if ((freed > 0)); then
    printf '  %s%s：释放 %s%s\n' "$C_GREEN" "$label" "$(human_bytes "$freed")" "$C_RESET"
  elif ((freed < 0)); then
    printf '  %s%s：占用增加 %s（日志/缓存仍在写入）%s\n' "$C_YELLOW" "$label" "$(human_bytes $((-freed)))" "$C_RESET"
  else
    printf '  %s%s：无可释放空间%s\n' "$C_DIM" "$label" "$C_RESET"
  fi
}

maint_reboot_hint() {
  local newest
  newest="$(maint_kernel_newest)"
  if [ -f "$MAINT_REBOOT_FLAG" ]; then
    warn "系统提示需要重启才能完全生效（pve-tools maintenance reboot-required 查看详情）"
  elif [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ]; then
    warn "已安装更新的内核 $newest，重启后才会使用（pve-tools maintenance reboot-required）"
  fi
}

# ---------------------------------------------------------------------------
# 系统更新
# ---------------------------------------------------------------------------
maint_update_security() {
  local -a pkgs=()
  local name
  ui_step "筛选安全更新（apt list 中来自 *-security 的包）"
  if ! have apt-get; then
    error "缺少 apt-get"
    return 1
  fi
  while IFS= read -r name; do
    [ -n "$name" ] && pkgs+=("$name")
  done < <(apt list --upgradable 2>/dev/null | awk -F/ 'NR>1 && /security/ {print $1}')

  if ((${#pkgs[@]} == 0)); then
    ok "当前没有可用的安全更新"
    return 0
  fi
  info "安全更新包（${#pkgs[@]} 个）：${pkgs[*]}"
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s apt-get install -y --only-upgrade %s\n' "$C_DIM" "$C_RESET" "${pkgs[*]}" >&2
    return 0
  fi
  if ! run_live env DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade "${pkgs[@]}"; then
    error "安全更新安装失败"
    ui_note "可改用 unattended-upgrades：apt-get install -y unattended-upgrades && unattended-upgrade -d"
    return 1
  fi
  ok "安全更新完成（${#pkgs[@]} 个包）"
}

maint_update() {
  local full=0 sec_only=0 arg
  while (( $# )); do
    arg="$1"
    case "$arg" in
      --full) full=1 ;;
      --security-only) sec_only=1 ;;
      -h | --help)
        cat <<'EOF'
用法：pve-tools maintenance update [--full] [--security-only]

  默认             apt-get update + apt-get -y upgrade
  --full           apt-get update + apt-get -y full-upgrade（允许安装/卸载依赖）
  --security-only  仅升级来自 *-security 仓库的包（apt-get install --only-upgrade）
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
  if ((full && sec_only)); then
    error "--full 与 --security-only 不能同时使用"
    return 2
  fi

  ui_title "系统更新"
  if ((sec_only)); then
    ui_kv "模式" "仅安全更新"
  elif ((full)); then
    ui_kv "模式" "完整升级（full-upgrade）"
  else
    ui_kv "模式" "常规升级（upgrade）"
  fi
  ui_kv "系统" "$(debian_codename) / PVE $(pve_major).x"
  ui_kv "待更新" "$(apt list --upgradable 2>/dev/null | grep -c 'upgradable' || true) 个"
  if ! confirm "确认执行更新？" y; then
    info "已取消"
    return 0
  fi

  if ((PT_OFFLINE)); then
    warn "离线模式：跳过 apt-get update（软件包索引可能过期）"
  else
    ui_step "刷新软件包索引（apt-get update）"
    if ! run_live env DEBIAN_FRONTEND=noninteractive apt-get update; then
      error "apt-get update 失败，已中止（避免使用过期索引升级）"
      ui_note "请检查网络与软件源：pve-tools sources check"
      return 1
    fi
  fi

  if ((sec_only)); then
    maint_update_security || return 1
  elif ((full)); then
    ui_step "apt-get -y full-upgrade"
    if ! run_live env DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade; then
      error "完整升级失败"
      return 1
    fi
  else
    ui_step "apt-get -y upgrade"
    if ! run_live env DEBIAN_FRONTEND=noninteractive apt-get -y upgrade; then
      error "升级失败"
      return 1
    fi
  fi

  ok "更新流程完成"
  audit "maintenance update full=$full security_only=$sec_only"
  maint_reboot_hint
}

maint_upgradable() {
  local line total=0 sec=0
  local -a names=() vers=() repos=()

  if ! have apt-get; then
    error "缺少 apt-get"
    return 1
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in */*) ;; *) continue ;; esac
    local name suite rest ver repo
    name="${line%%/*}"
    rest="${line#*/}"
    suite="${rest%% *}"
    rest="${rest#* }"
    ver="${rest%% *}"
    repo="$suite"
    case "$line" in *security*) repo="$suite（安全）" sec=$((sec + 1)) ;; esac
    total=$((total + 1))
    names+=("$name")
    vers+=("$ver")
    repos+=("$repo")
  done < <(apt list --upgradable 2>/dev/null | grep -E '^[A-Za-z0-9]' || true)

  if ((PT_JSON)); then
    local i first=1
    printf '{%s, %s, "packages": [' "$(jnum total "$total")" "$(jnum security "$sec")"
    if ((${#names[@]} > 0)); then
      for i in "${!names[@]}"; do
        ((first)) || printf ', '
        first=0
        printf '{%s, %s, %s}' "$(jstr name "${names[$i]}")" \
          "$(jstr version "${vers[$i]}")" "$(jstr repo "${repos[$i]}")"
      done
    fi
    printf ']}\n'
    return 0
  fi

  ui_title "可升级软件包"
  if ((total == 0)); then
    ok "没有可升级的软件包"
    return 0
  fi
  ui_kv "总数" "$total 个（其中安全更新 $sec 个）"
  {
    printf '软件包\t新版本\t来源\n'
    local i
    for i in "${!names[@]}"; do
      printf '%s\t%s\t%s\n' "${names[$i]}" "${vers[$i]}" "${repos[$i]}"
    done
  } | print_table
  ui_note "升级：pve-tools maintenance update（或 --security-only / --full）"
}

# ---------------------------------------------------------------------------
# 内核管理
# ---------------------------------------------------------------------------
# 检测内核包前缀：PVE 9+ 使用 proxmox-kernel-*-signed，旧版使用 pve-kernel-*
maint_kernel_prefix() {
  if have dpkg-query && dpkg-query -W -f='${Package}\n' 'proxmox-kernel-*' 2>/dev/null |
    grep -q '^proxmox-kernel-[0-9]'; then
    printf 'proxmox-kernel'
  else
    printf 'pve-kernel'
  fi
}

maint_kernel_versions() {
  have dpkg-query || return 0
  dpkg-query -W -f='${Package} ${Status}\n' 'pve-kernel-*' 'proxmox-kernel-*' 2>/dev/null |
    awk '$NF == "installed" { print $1 }' |
    sed -E 's/^(pve|proxmox)-kernel-//; s/-signed$//' |
    grep -E '^[0-9].*-pve$' | sort -V | uniq
}

# 已安装的最新内核版本（最后一行）
maint_kernel_newest() {
  maint_kernel_versions | tail -n1
}

maint_kernel_json() {
  local running first=1 v
  running="$(uname -r)"
  printf '{%s, "installed": [' "$(jstr running "$running")"
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    ((first)) || printf ', '
    first=0
    printf '{%s, %s}' "$(jstr version "$v")" "$(jbool running "$([ "$v" = "$running" ] && echo 1 || echo 0)")"
  done < <(maint_kernel_versions)
  printf '], %s}\n' "$(jbool boot_tool "$(have proxmox-boot-tool && echo 1 || echo 0)")"
}

maint_kernel_list() {
  local running v
  running="$(uname -r)"
  if ((PT_JSON)); then
    maint_kernel_json
    return 0
  fi
  ui_title "内核管理"
  ui_kv "当前运行" "$running"
  ui_section "已安装的 PVE 内核（pve-kernel / proxmox-kernel）"
  if [ -z "$(maint_kernel_versions)" ]; then
    ui_note "未检测到 PVE 内核包（非 PVE 内核或 dpkg-query 不可用）"
  else
    {
      printf '内核版本\t状态\n'
      while IFS= read -r v; do
        [ -n "$v" ] || continue
        printf '%s\t%s\n' "$v" "$([ "$v" = "$running" ] && echo '运行中' || echo '已安装')"
      done < <(maint_kernel_versions)
    } | print_table
  fi
  ui_section "proxmox-boot-tool kernel list"
  if have proxmox-boot-tool; then
    proxmox-boot-tool kernel list 2>/dev/null | sed 's/^/  /' || warn "proxmox-boot-tool kernel list 执行失败"
  else
    warn "未找到 proxmox-boot-tool"
    ui_note "非 systemd-boot/EFI 方案（如 GRUB）请用 update-grub 与 /etc/default/grub 管理启动项"
  fi
  ui_note "安装：pve-tools maintenance kernel install <版本，如 6.8.12-4-pve>"
  ui_note "固定：pve-tools maintenance kernel pin <版本>（需 proxmox-boot-tool）"
}

maint_kernel_install() {
  local ver="${1:-}" prefix cand pkg=""
  if [ -z "$ver" ]; then
    error "用法：pve-tools maintenance kernel install <版本，如 6.8.12-4-pve>"
    ui_note "可查版本：apt-cache search '^(pve|proxmox)-kernel-[0-9]' | sort -V | tail -n 10"
    return 2
  fi
  ver="${ver#pve-kernel-}"; ver="${ver#proxmox-kernel-}"; ver="${ver%-signed}"
  case "$ver" in
    *-pve) ;;
    *) warn "PVE 内核版本通常以 -pve 结尾（当前：$ver）" ;;
  esac
  prefix="$(maint_kernel_prefix)"
  local -a cands
  if [ "$prefix" = "proxmox-kernel" ]; then
    cands=("proxmox-kernel-${ver}-signed" "proxmox-kernel-${ver}" "pve-kernel-${ver}")
  else
    cands=("pve-kernel-${ver}" "proxmox-kernel-${ver}-signed" "proxmox-kernel-${ver}")
  fi
  for cand in "${cands[@]}"; do
    if have apt-cache; then
      apt-cache show "$cand" >/dev/null 2>&1 || continue
    fi
    pkg="$cand"
    break
  done
  if [ -z "$pkg" ]; then
    warn "软件源中未找到 ${ver} 对应的内核包（版本号有误、索引过期或未配置 PVE 源）"
    ui_note "可用版本：apt-cache search '^(pve|proxmox)-kernel-[0-9]' | sort -V | tail -n 10"
    if ! confirm "仍然尝试安装 ${cands[0]}？" n; then
      info "已取消"
      return 0
    fi
    pkg="${cands[0]}"
  fi
  apt_install "$pkg" || {
    error "$pkg 安装失败"
    return 1
  }
  if have proxmox-boot-tool; then
    run proxmox-boot-tool refresh || warn "proxmox-boot-tool refresh 失败，请手动执行"
  elif have update-grub; then
    run update-grub || warn "update-grub 失败，请手动执行"
  fi
  ok "已安装 $pkg（重启后生效）"
  audit "maintenance kernel install $ver pkg=$pkg"
}

maint_kernel_remove() {
  local ver="${1:-}" cur pkg="" cand hdr_pkg="" hdr_cand
  if [ -z "$ver" ]; then
    error "用法：pve-tools maintenance kernel remove <版本>"
    return 2
  fi
  ver="${ver#pve-kernel-}"; ver="${ver#proxmox-kernel-}"; ver="${ver%-signed}"
  cur="$(uname -r)"
  if [ "$ver" = "$cur" ]; then
    error "不能卸载正在运行的内核：$ver"
    return 1
  fi
  if ! maint_kernel_versions | grep -qxF "$ver"; then
    error "未安装内核：$ver"
    return 1
  fi
  for cand in "proxmox-kernel-${ver}-signed" "proxmox-kernel-${ver}" "pve-kernel-${ver}"; do
    if maint_pkg_installed "$cand"; then
      pkg="$cand"
      break
    fi
  done
  if [ -z "$pkg" ]; then
    error "找不到对应的内核包（已安装版本：$ver）"
    return 1
  fi
  if ! confirm "确认卸载 $pkg（当前运行 $cur）？" n; then
    info "已取消"
    return 0
  fi
  apt_remove "$pkg" || {
    error "$pkg 卸载失败"
    return 1
  }
  for hdr_cand in "proxmox-headers-${ver}" "pve-headers-${ver}"; do
    if maint_pkg_installed "$hdr_cand"; then
      hdr_pkg="$hdr_cand"
      break
    fi
  done
  if [ -n "$hdr_pkg" ]; then
    if confirm "同时卸载匹配的内核头文件 $hdr_pkg？" y; then
      apt_remove "$hdr_pkg" || warn "$hdr_pkg 卸载失败"
    fi
  fi
  if have proxmox-boot-tool; then
    run proxmox-boot-tool refresh || warn "proxmox-boot-tool refresh 失败"
  elif have update-grub; then
    run update-grub || warn "update-grub 失败"
  fi
  ok "已卸载 $pkg"
  audit "maintenance kernel remove $ver pkg=$pkg"
}

maint_kernel_pin() {
  local ver="${1:-}"
  if ! have proxmox-boot-tool; then
    error "未找到 proxmox-boot-tool，无法固定内核"
    ui_note "GRUB 方案：编辑 /etc/default/grub 的 GRUB_DEFAULT 后执行 update-grub"
    return 1
  fi
  if [ -z "$ver" ]; then
    error "用法：pve-tools maintenance kernel pin <版本>"
    return 2
  fi
  ver="${ver#pve-kernel-}"
  if ! maint_kernel_versions | grep -qxF "$ver"; then
    warn "本地未安装 pve-kernel-$ver，固定可能失败"
  fi
  if ! run proxmox-boot-tool kernel pin "$ver"; then
    error "固定内核失败（proxmox-boot-tool kernel pin $ver）"
    return 1
  fi
  ok "已固定内核：$ver（重启后使用）"
  audit "maintenance kernel pin $ver"
}

maint_kernel_unpin() {
  if ! have proxmox-boot-tool; then
    error "未找到 proxmox-boot-tool，无法取消固定"
    return 1
  fi
  if ! run proxmox-boot-tool kernel unpin; then
    error "取消固定失败（proxmox-boot-tool kernel unpin）"
    return 1
  fi
  ok "已取消内核固定"
  audit "maintenance kernel unpin"
}

maint_kernel() {
  local sub="${1:-list}"
  shift 2>/dev/null || true
  case "$sub" in
    list | ls | "") maint_kernel_list ;;
    install | add) maint_kernel_install "${1:-}" ;;
    remove | rm | del) maint_kernel_remove "${1:-}" ;;
    pin) maint_kernel_pin "${1:-}" ;;
    unpin) maint_kernel_unpin ;;
    *)
      error "用法：maintenance kernel list|install <版本>|remove <版本>|pin <版本>|unpin"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 系统清理
# ---------------------------------------------------------------------------
maint_clean_old_logs() {
  local n=0 dir
  dir="$(pt_path /var/log)"
  [ -d "$dir" ] || {
    info "目录不存在：$dir"
    return 0
  }
  if ((PT_DRY_RUN)); then
    find "$dir" -xdev -type f -name '*.gz' -mtime +30 -print 2>/dev/null | head -n 20 | sed 's/^/  /'
    ui_note "[dry-run] 以上为 30 天前的 .gz 日志（未删除）"
    return 0
  fi
  n="$(find "$dir" -xdev -type f -name '*.gz' -mtime +30 -print -delete 2>/dev/null | wc -l)"
  ok "删除 ${n} 个 30 天前的 .gz 日志"
}

maint_clean_tmp() {
  local n=0 dir
  dir="$(pt_path /tmp)"
  [ -d "$dir" ] || {
    info "目录不存在：$dir"
    return 0
  }
  if ((PT_DRY_RUN)); then
    find "$dir" -xdev -type f -mtime +7 -atime +7 -print 2>/dev/null | head -n 20 | sed 's/^/  /'
    ui_note "[dry-run] 以上为 7 天前未访问的文件（未删除）"
    return 0
  fi
  n="$(find "$dir" -xdev -type f -mtime +7 -atime +7 -print -delete 2>/dev/null | wc -l)"
  ok "删除 ${n} 个 /tmp 下 7 天前未访问的文件"
}

maint_cleanup_kernels() {
  local cur ver
  cur="$(uname -r)"
  local -a olds=()
  while IFS= read -r ver; do
    [ -n "$ver" ] || continue
    [ "$ver" = "$cur" ] && continue
    olds+=("$ver")
  done < <(maint_kernel_versions)

  if ((${#olds[@]} == 0)); then
    ok "没有可清理的旧内核"
    return 0
  fi
  ui_section "可清理的旧内核（运行中：$cur）"
  printf '  %s\n' "${olds[@]}"
  ui_note "建议至少保留一个可回退版本；/boot 空间充足时可不清理"
  if ! confirm "确认卸载以上 ${#olds[@]} 个内核包？" n; then
    info "已跳过旧内核清理"
    return 0
  fi
  for ver in "${olds[@]}"; do
    [ "$ver" = "$cur" ] && continue
    apt_remove "pve-kernel-$ver" || warn "卸载 pve-kernel-$ver 失败"
  done
  if have proxmox-boot-tool; then
    run proxmox-boot-tool refresh || warn "proxmox-boot-tool refresh 失败"
  fi
  audit "maintenance cleanup kernels ${olds[*]}"
}

maint_cleanup() {
  local aggressive=0 arg start b sim
  while (( $# )); do
    arg="$1"
    case "$arg" in
      --aggressive) aggressive=1 ;;
      -h | --help)
        cat <<'EOF'
用法：pve-tools maintenance cleanup [--aggressive]

  默认：apt autoremove/clean、journalctl --vacuum-size=200M、
        删除 /var/log 下 30 天前的 *.gz、删除 /tmp 下 7 天前未访问文件
  --aggressive：额外清理非运行中的旧内核（需确认）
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

  start="$(maint_disk_free)"
  ui_title "系统清理"
  ui_kv "根分区可用" "$(human_bytes "$start")"
  ui_kv "模式" "$([ "$aggressive" = "1" ] && echo '激进（含旧内核）' || echo '常规')"
  if ! confirm "确认执行清理？" y; then
    info "已取消"
    return 0
  fi

  ui_step "APT：自动移除无用依赖（autoremove）"
  sim="$(env DEBIAN_FRONTEND=noninteractive apt-get -s autoremove 2>/dev/null | grep -E '^(Remv|Purg) ' || true)"
  if [ -n "$sim" ]; then
    ui_note "将要移除："
    printf '%s\n' "$sim" | sed 's/^/  /'
    if confirm "确认移除以上软件包？" n; then
      run env DEBIAN_FRONTEND=noninteractive apt-get -y autoremove || warn "autoremove 失败，继续"
    else
      info "已跳过 autoremove"
    fi
  else
    ok "没有需要自动移除的软件包"
  fi
  maint_step_report "autoremove" "$start"

  b="$(maint_disk_free)"
  ui_step "APT：清理已下载的包缓存（apt-get clean）"
  run env DEBIAN_FRONTEND=noninteractive apt-get -y clean || warn "apt-get clean 失败，继续"
  maint_step_report "apt-get clean" "$b"

  b="$(maint_disk_free)"
  ui_step "systemd 日志：vacuum 到 ${MAINT_JOURNAL_KEEP}"
  if have journalctl; then
    run journalctl --vacuum-size="$MAINT_JOURNAL_KEEP" || warn "journal 清理失败，继续"
  else
    warn "缺少 journalctl，跳过"
  fi
  maint_step_report "journal 清理" "$b"

  b="$(maint_disk_free)"
  ui_step "/var/log：清理 30 天前的 .gz"
  maint_clean_old_logs || warn "旧日志清理失败，继续"
  maint_step_report "/var/log 旧日志" "$b"

  b="$(maint_disk_free)"
  ui_step "/tmp：清理 7 天前未访问的文件"
  maint_clean_tmp || warn "/tmp 清理失败，继续"
  maint_step_report "/tmp 旧文件" "$b"

  if [ "$aggressive" = "1" ]; then
    b="$(maint_disk_free)"
    ui_step "旧内核清理"
    maint_cleanup_kernels || warn "旧内核清理失败，继续"
    maint_step_report "旧内核" "$b"
  fi

  local after freed
  after="$(maint_disk_free)"
  freed=$((after - start))
  ui_hr
  if ((freed > 0)); then
    ok "清理完成，共释放 $(human_bytes "$freed")（当前可用 $(human_bytes "$after")）"
  else
    ok "清理完成，可用空间 $(human_bytes "$after")（无显著变化）"
  fi
  audit "maintenance cleanup aggressive=$aggressive freed=$freed"
}

# ---------------------------------------------------------------------------
# 证书
# ---------------------------------------------------------------------------
maint_cert_days() {
  local cert="$1" end end_s now_s
  [ -f "$cert" ] || {
    printf '%s' "-1"
    return 0
  }
  have openssl || {
    printf '%s' "-1"
    return 0
  }
  end="$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)"
  [ -n "$end" ] || {
    printf '%s' "-1"
    return 0
  }
  end_s="$(date -d "$end" +%s 2>/dev/null || echo 0)"
  now_s="$(date +%s)"
  if maint_num "$end_s" && [ "$end_s" -gt 0 ]; then
    printf '%s' $(((end_s - now_s) / 86400))
  else
    printf '%s' "-1"
  fi
}

maint_cert_info() {
  local cert="$MAINT_PVE_SSL_PEM" subject issuer nb na days
  if [ ! -f "$cert" ]; then
    error "未找到节点证书：$cert"
    ui_note "非 PVE 节点或证书路径不同？"
    return 1
  fi
  if ! have openssl; then
    error "缺少 openssl，无法解析证书"
    return 1
  fi
  subject="$(openssl x509 -noout -subject -in "$cert" 2>/dev/null | sed 's/^subject=//')"
  issuer="$(openssl x509 -noout -issuer -in "$cert" 2>/dev/null | sed 's/^issuer=//')"
  nb="$(openssl x509 -noout -startdate -in "$cert" 2>/dev/null | cut -d= -f2)"
  na="$(openssl x509 -noout -enddate -in "$cert" 2>/dev/null | cut -d= -f2)"
  days="$(maint_cert_days "$cert")"

  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s, %s, %s}\n' \
      "$(jstr path "$cert")" "$(jstr subject "$subject")" "$(jstr issuer "$issuer")" \
      "$(jstr not_before "$nb")" "$(jstr not_after "$na")" "$(jnum days_left "$days")"
    return 0
  fi

  ui_section "PVE 节点证书"
  ui_kv "文件" "$cert"
  ui_kv "Subject" "$subject"
  ui_kv "Issuer" "$issuer"
  ui_kv "生效时间" "$nb"
  ui_kv "到期时间" "$na"
  if [ "$days" = "-1" ]; then
    ui_kv "剩余" "无法计算"
  elif [ "$days" -lt 0 ]; then
    ui_kv "剩余" "已过期 $((days * -1)) 天（建议 cert renew）"
  elif [ "$days" -lt 30 ]; then
    ui_kv "剩余" "${days} 天（建议 cert renew）"
  else
    ui_kv "剩余" "${days} 天"
  fi
  if [ -f "$MAINT_COROSYNC" ]; then
    ui_note "检测到集群：续期会同步到集群节点（pvecm updatecerts -f）"
  fi
}

maint_cert_renew() {
  local days
  ui_title "证书续期"
  if [ -f "$MAINT_COROSYNC" ]; then
    ui_section "集群模式"
    ui_note "执行 pvecm updatecerts -f：重新生成节点证书并同步集群"
    if ! confirm "确认更新集群节点证书？" n; then
      info "已取消"
      return 0
    fi
    if ! run pvecm updatecerts -f; then
      error "pvecm updatecerts -f 失败"
      ui_note "请检查 pvecm status 与集群连通性"
      return 1
    fi
    ok "集群证书已更新"
    if confirm "重启 pveproxy 使新证书立即生效？" y; then
      run systemctl restart pveproxy || warn "pveproxy 重启失败，请检查 journalctl -u pveproxy"
    fi
    maint_cert_info
    audit "maintenance cert renew cluster"
    return 0
  fi

  ui_section "单机模式"
  ui_note "方式一（推荐）：pvecm updatecerts -f 重新生成自签证书"
  ui_note "方式二：删除 $MAINT_PVE_SSL_PEM 后由 pveproxy 重新生成（本工具会自动备份）"
  if have pvecm && confirm "先尝试 pvecm updatecerts -f？" y; then
    if run pvecm updatecerts -f; then
      ok "证书已更新"
      if confirm "重启 pveproxy？" y; then
        run systemctl restart pveproxy || warn "pveproxy 重启失败"
      fi
      maint_cert_info
      audit "maintenance cert renew standalone pvecm"
      return 0
    fi
    warn "pvecm updatecerts -f 失败，改用删除重建方式"
  fi

  ui_warn_box "将删除节点证书与私钥，随后重启 pveproxy 重新生成；期间 Web UI 会提示证书不受信任"
  ui_note "删除前自动备份到 $PT_BACKUPDIR"
  if ! confirm "确认删除并重建单机证书？" n; then
    info "已取消"
    return 0
  fi
  backup_file "$MAINT_PVE_SSL_PEM" >/dev/null 2>&1 || true
  if [ -f "$MAINT_PVE_SSL_KEY" ]; then
    backup_file "$MAINT_PVE_SSL_KEY" >/dev/null 2>&1 || true
  fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 删除 %s 与 %s，然后 systemctl restart pveproxy\n' \
      "$C_DIM" "$C_RESET" "$MAINT_PVE_SSL_PEM" "$MAINT_PVE_SSL_KEY" >&2
    return 0
  fi
  rm -f "$MAINT_PVE_SSL_PEM" "$MAINT_PVE_SSL_KEY"
  ok "已删除旧证书，正在重启 pveproxy 触发重新生成"
  if ! run systemctl restart pveproxy; then
    error "pveproxy 重启失败，请通过控制台检查（systemctl status pveproxy）"
    return 1
  fi
  sleep 2
  if [ -f "$MAINT_PVE_SSL_PEM" ]; then
    days="$(maint_cert_days "$MAINT_PVE_SSL_PEM")"
    ok "新证书已生成（剩余 ${days} 天）"
  else
    warn "证书未被自动重新生成"
    ui_note "请尝试：systemctl restart pve-cluster pveproxy"
    ui_note "或手动：pvecm updatecerts -f"
    return 1
  fi
  audit "maintenance cert renew standalone delete"
}

maint_cert() {
  local sub="${1:-info}"
  case "$sub" in
    info | status | show) maint_cert_info ;;
    renew | update) maint_cert_renew ;;
    *)
      error "用法：maintenance cert info|renew"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 重启需求
# ---------------------------------------------------------------------------
maint_reboot_required() {
  local need=0 running newest pkg_list=""
  running="$(uname -r)"
  newest="$(maint_kernel_newest)"
  [ -f "$MAINT_REBOOT_FLAG" ] && need=1
  if [ -n "$newest" ] && [ "$newest" != "$running" ]; then
    need=1
  fi
  if [ -f "$MAINT_REBOOT_FLAG.pkgs" ]; then
    pkg_list="$(tr '\n' ' ' <"$MAINT_REBOOT_FLAG.pkgs" 2>/dev/null)"
  fi

  if ((PT_JSON)); then
    printf '{%s, %s, %s, %s, %s}\n' \
      "$(jbool reboot_required "$need")" "$(jstr running_kernel "$running")" \
      "$(jstr newest_kernel "$newest")" "$(jbool flag_file "$([ -f "$MAINT_REBOOT_FLAG" ] && echo 1 || echo 0)")" \
      "$(jstr packages "$pkg_list")"
    ((need == 0))
    return $?
  fi

  ui_title "重启需求检查"
  ui_kv "运行内核" "$running"
  ui_kv "已装最新内核" "${newest:-未检测到}"
  ui_kv "reboot-required" "$([ -f "$MAINT_REBOOT_FLAG" ] && echo "存在（$MAINT_REBOOT_FLAG）" || echo 不存在)"
  [ -n "$pkg_list" ] && ui_kv "触发软件包" "$pkg_list"
  if ((need)); then
    warn "建议尽快重启以完成更新（请在维护窗口执行 reboot）"
    [ -n "$newest" ] && [ "$newest" != "$running" ] &&
      ui_note "新内核 $newest 已安装，重启后才会使用；如需固定其他版本：maintenance kernel pin"
    return 1
  fi
  ok "当前无需重启"
  return 0
}

# ---------------------------------------------------------------------------
# 时区
# ---------------------------------------------------------------------------
maint_timezone() {
  local tz="${1:-}"
  if [ -z "$tz" ]; then
    if ((PT_JSON)); then
      printf '{%s, %s, %s}\n' \
        "$(jstr timezone "$(timedatectl show -p Timezone --value 2>/dev/null || true)")" \
        "$(jstr ntp_synchronized "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)")" \
        "$(jstr now "$(date '+%F %T %Z')")"
      return 0
    fi
    ui_title "时区设置"
    ui_section "当前时间"
    if have timedatectl; then
      timedatectl 2>/dev/null | sed 's/^/  /'
    else
      ui_note "$(date '+%F %T %Z (%z)')"
    fi
    ui_section "常用时区"
    printf '  %s\n' Asia/Shanghai Asia/Hong_Kong Asia/Taipei Asia/Tokyo \
      Asia/Singapore UTC Europe/Berlin Europe/London America/New_York
    ui_note "设置：pve-tools maintenance timezone Asia/Shanghai"
    return 0
  fi
  if have timedatectl; then
    if ! timedatectl list-timezones 2>/dev/null | grep -qxF "$tz"; then
      error "未知时区：$tz"
      ui_note "查看全部：timedatectl list-timezones"
      return 2
    fi
  fi
  if ! confirm "将系统时区设置为 $tz？" y; then
    info "已取消"
    return 0
  fi
  if have timedatectl; then
    if ! run timedatectl set-timezone "$tz"; then
      error "timedatectl set-timezone 失败"
      return 1
    fi
  else
    local zf
    zf="/usr/share/zoneinfo/$tz"
    [ -f "$(pt_path "$zf")" ] || {
      error "时区文件不存在：$zf"
      return 1
    }
    run ln -sf "$zf" "$(pt_path /etc/localtime)" || return 1
    write_file "$(pt_path /etc/timezone)" "$tz"$'\n' || return 1
  fi
  ok "时区已设为 $tz（现在：$(date '+%F %T %Z')）"
  ui_note "集群各节点建议使用相同 TZ，避免备份/定时任务时间不一致"
  audit "maintenance timezone $tz"
}

# ---------------------------------------------------------------------------
# 主机名（高危）
# ---------------------------------------------------------------------------
maint_hostname() {
  local new="" force=0 arg old typed
  while (( $# )); do
    arg="$1"
    case "$arg" in
      --force) force=1 ;;
      -h | --help)
        cat <<'EOF'
用法：pve-tools maintenance hostname <新名称> [--force]

  高危操作：修改 /etc/hostname 与 /etc/hosts 的 127.0.1.1 行，并执行 hostnamectl。
  集群节点改名会破坏集群（检测到 corosync.conf 时默认拒绝，--force 可强制）。
EOF
        return 0
        ;;
      -*)
        error "未知参数：$arg"
        return 2
        ;;
      *) new="$arg" ;;
    esac
    shift
  done

  if [ -z "$new" ]; then
    error "用法：pve-tools maintenance hostname <新名称> [--force]"
    return 2
  fi
  case "$new" in
    *[!A-Za-z0-9.-]*)
      error "主机名只能包含字母、数字、点和连字符：$new"
      return 2
      ;;
  esac
  case "$new" in
    -* | .* | *- | *.)
      error "主机名不能以 '-' 或 '.' 开头/结尾：$new"
      return 2
      ;;
  esac
  if [ "${#new}" -gt 64 ]; then
    error "主机名过长（最多 64 字符）"
    return 2
  fi

  old="$(hostname 2>/dev/null || echo unknown)"
  if [ "$old" = "$new" ]; then
    info "主机名已经是 $new，无需修改"
    return 0
  fi

  if [ -f "$MAINT_COROSYNC" ] && ((force == 0)); then
    error "检测到 $MAINT_COROSYNC：集群节点改名会破坏集群"
    ui_note "请先退出集群（pvecm delnode）或加 --force（风险自负）"
    return 1
  fi

  ui_warn_box "高危：修改主机名会影响 PVE 节点目录、证书、备份任务与监控"
  ui_section "主机名变更计划"
  ui_kv "当前" "$old"
  ui_kv "新值" "$new"
  ui_kv "写入" "$MAINT_HOSTNAME_FILE（+ $MAINT_HOSTS_FILE 的 127.0.1.1 行）"
  ui_note "PVE 节点改名还需手动处理 /etc/pve/nodes/<旧名>，见执行后提示"
  if ((PT_ASSUME_YES)); then
    info "已通过 --yes 自动确认主机名变更"
  else
    typed="$(prompt_required "请输入新主机名 $new 以确认" "")" || true
    if [ "$typed" != "$new" ]; then
      error "输入不匹配，已取消"
      return 1
    fi
  fi

  local hosts_new
  if [ -f "$MAINT_HOSTS_FILE" ]; then
    hosts_new="$(awk -v o="$old" -v n="$new" '
      $1=="127.0.1.1" {
        if (index($0, o) > 0) sub(o, n)
        print; found=1; next
      }
      { print }
      END { if (!found) printf "127.0.1.1\t%s\n", n }
    ' "$MAINT_HOSTS_FILE" 2>/dev/null)"
  else
    hosts_new="127.0.0.1 localhost
127.0.1.1 $new"
  fi

  write_file "$MAINT_HOSTNAME_FILE" "$new"$'\n' 644 || return 1
  if ! ((PT_DRY_RUN)); then
    if [ -n "$hosts_new" ] && [ "$hosts_new" != "$(cat "$MAINT_HOSTS_FILE" 2>/dev/null)" ]; then
      write_file "$MAINT_HOSTS_FILE" "$hosts_new"$'\n' 644 || return 1
    fi
    if have hostnamectl; then
      run hostnamectl set-hostname "$new" || warn "hostnamectl set-hostname 失败，重启后仍会使用新主机名"
    fi
  fi
  ok "主机名配置已更新为 $new"
  ui_section "PVE 节点改名后续（务必手动确认）"
  if [ -d "$(pt_path "/etc/pve/nodes/$old")" ]; then
    ui_note "1) mv /etc/pve/nodes/$old /etc/pve/nodes/$new（pmxcfs 内移动）"
  else
    ui_note "1) 未发现 /etc/pve/nodes/$old（非集群节点或已是新名）"
  fi
  ui_note "2) systemctl restart pve-cluster pveproxy pvedaemon"
  ui_note "3) 检查 /etc/pve 中的备份任务、HA、监控与证书"
  ui_note "4) 确认无异常后可用 pve-tools maintenance cluster status 复核"
  audit "maintenance hostname $old -> $new force=$force"
}

# ---------------------------------------------------------------------------
# 集群
# ---------------------------------------------------------------------------
maint_cluster_status() {
  local clustered=0 quorate="" nodes="" name=""
  [ -f "$MAINT_COROSYNC" ] && clustered=1

  if ((clustered)); then
    if have pvecm; then
      quorate="$(pvecm status 2>/dev/null | sed -n 's/^Quorate:[[:space:]]*//p' | head -n1)"
      nodes="$(pvecm nodes 2>/dev/null)"
      name="$(pvecm status 2>/dev/null | sed -n 's/^Cluster name:[[:space:]]*//p' | head -n1)"
    else
      warn "缺少 pvecm 命令"
    fi
  fi

  if ((PT_JSON)); then
    local first=1 id votes node local_flag
    printf '{%s, %s, %s, "nodes": [' \
      "$(jbool clustered "$clustered")" "$(jstr name "$name")" "$(jstr quorate "$quorate")"
    while IFS=$'\t' read -r id votes node local_flag; do
      [ -n "$node" ] || continue
      ((first)) || printf ', '
      first=0
      printf '{%s, %s, %s, %s}' "$(jnum nodeid "$id")" "$(jnum votes "$votes")" \
        "$(jstr node "$node")" "$(jbool local "$([ "$local_flag" = "(local)" ] && echo 1 || echo 0)")"
    done < <(printf '%s\n' "$nodes" | awk 'NF>=3 && $1 ~ /^[0-9]+$/ {print $1"\t"$2"\t"$3"\t"$4}')
    printf ']}\n'
    return 0
  fi

  ui_title "集群状态"
  if ((clustered == 0)); then
    ui_kv "模式" "单机（未加入集群）"
    ui_note "创建集群：pve-tools maintenance cluster create <集群名>"
    ui_note "加入集群：pve-tools maintenance cluster join <节点IP> [--fingerprint XX:..]"
    if have pvecm; then
      ui_section "pvecm status"
      pvecm status 2>&1 | sed 's/^/  /' | head -n 20
    fi
    return 0
  fi
  ui_kv "集群名" "${name:-未知}"
  ui_kv "Quorate" "${quorate:-未知}"
  ui_kv "corosync" "$(service_active corosync && echo active || echo inactive)"
  if [ -n "$nodes" ]; then
    ui_section "节点列表"
    printf '%s\n' "$nodes" | sed 's/^/  /'
  fi
  ui_section "pvecm status"
  pvecm status 2>&1 | sed 's/^/  /' | head -n 30
}

maint_cluster_create() {
  local name="${1:-}"
  case "$name" in
    -h | --help)
      printf '用法：pve-tools maintenance cluster create <集群名>\n'
      return 0
      ;;
  esac
  if [ -z "$name" ]; then
    error "用法：pve-tools maintenance cluster create <集群名>"
    return 2
  fi
  case "$name" in
    *[!A-Za-z0-9-]*)
      error "集群名只能包含字母、数字与连字符：$name"
      return 2
      ;;
  esac
  if [ -f "$MAINT_COROSYNC" ]; then
    error "已存在 $MAINT_COROSYNC，本节点已在集群中，不能重复创建"
    return 1
  fi
  if ! have pvecm; then
    error "缺少 pvecm 命令（非 PVE 节点？）"
    return 1
  fi
  ui_warn_box "创建集群后，本节点成为集群首个节点，难以无损还原"
  ui_note "前置条件：节点间网络互通、主机名可解析、时间同步、无虚拟机冲突"
  ui_note "创建后加入其它节点：pve-tools maintenance cluster join <本机IP>"
  ui_kv "集群名" "$name"
  if ! confirm "确认创建集群 $name？" n; then
    info "已取消"
    return 0
  fi
  if ! run pvecm create "$name"; then
    error "pvecm create $name 失败"
    ui_note "检查：pvecm status / journalctl -u corosync"
    return 1
  fi
  ok "集群 $name 已创建"
  audit "maintenance cluster create $name"
  maint_cluster_status
}

maint_cluster_join() {
  local ip="" fp="" arg
  while (( $# )); do
    arg="$1"
    case "$arg" in
      --fingerprint)
        shift
        fp="${1:-}"
        ;;
      --fingerprint=*) fp="${arg#*=}" ;;
      -h | --help)
        cat <<'EOF'
用法：pve-tools maintenance cluster join <节点IP|主机名> [--fingerprint XX:XX:...]

  加入已有集群：pvecm add <IP> [--fingerprint <SHA256>]
  高危：会覆盖本机 /etc/pve 配置，且要求本机没有正在运行的虚拟机/容器。
EOF
        return 0
        ;;
      -*)
        error "未知参数：$arg"
        return 2
        ;;
      *) ip="$arg" ;;
    esac
    shift
  done
  if [ -z "$ip" ]; then
    error "用法：pve-tools maintenance cluster join <节点IP> [--fingerprint XX:..]"
    return 2
  fi
  case "$ip" in
    *[!A-Za-z0-9.:-]*)
      error "IP/主机名格式不正确：$ip"
      return 2
      ;;
  esac
  if [ -f "$MAINT_COROSYNC" ]; then
    error "本节点已在集群中（$MAINT_COROSYNC），不能重复加入"
    return 1
  fi
  if ! have pvecm; then
    error "缺少 pvecm 命令（非 PVE 节点？）"
    return 1
  fi
  ui_warn_box "加入集群会覆盖本机 /etc/pve 配置，请先备份虚拟机/容器"
  ui_note "目标节点需已创建集群，且本机与其网络、时间同步正常"
  ui_kv "目标节点" "$ip"
  [ -n "$fp" ] && ui_kv "指纹" "$fp"
  if ! confirm "确认加入集群（pvecm add $ip）？" n; then
    info "已取消"
    return 0
  fi
  local -a addargs=("$ip")
  if [ -n "$fp" ]; then
    addargs+=(--fingerprint "$fp")
  fi
  if ! run pvecm add "${addargs[@]}"; then
    error "pvecm add 失败"
    ui_note "检查目标节点可达性、指纹以及本机是否仍有虚拟机"
    return 1
  fi
  ok "已加入集群"
  audit "maintenance cluster join $ip fp=${fp:-none}"
  maint_cluster_status
}

maint_cluster() {
  local sub="${1:-status}"
  shift 2>/dev/null || true
  case "$sub" in
    status | show | "") maint_cluster_status ;;
    create | init) maint_cluster_create "${1:-}" ;;
    join | add) maint_cluster_join "$@" ;;
    *)
      error "用法：maintenance cluster status|create <名称>|join <IP> [--fingerprint X]"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# LXC 模板索引
# ---------------------------------------------------------------------------
maint_pveam() {
  local sub="${1:-list}"
  if ! have pveam; then
    error "未找到 pveam（非 PVE 节点？）"
    return 1
  fi
  case "$sub" in
    update)
      if ((PT_OFFLINE)); then
        warn "离线模式：跳过 pveam update"
        return 0
      fi
      ui_step "pveam update（刷新可下载模板索引）"
      if ! run pveam update; then
        error "pveam update 失败，请检查网络与模板源（pve-tools sources lxc）"
        return 1
      fi
      ok "模板索引已更新"
      ;;
    list | ls | available)
      ui_section "可下载模板（pveam available，前 30 行）"
      pveam available 2>/dev/null | head -n 30 | sed 's/^/  /' || ui_note "无输出"
      ui_section "本地已下载模板"
      if ! pveam list local 2>/dev/null | sed 's/^/  /'; then
        ui_note "存储 'local' 不可用或未配置"
      fi
      ui_note "下载：pveam download local <模板名>"
      ;;
    *)
      error "用法：maintenance pveam update|list"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_maintenance_menu() {
  local choice
  while :; do
    ui_clear
    ui_banner
    ui_kv "内核" "$(uname -r)"
    ui_kv "根分区可用" "$(human_bytes "$(maint_disk_free)")"
    ui_kv "可升级" "$(apt list --upgradable 2>/dev/null | grep -c 'upgradable' || true) 个"
    ui_kv "重启需求" "$([ -f "$MAINT_REBOOT_FLAG" ] && echo 需要 || echo 不需要)"
    menu_choice "系统维护" \
      "1|系统更新（apt update + upgrade）" \
      "2|仅安装安全更新" \
      "3|完整升级（full-upgrade）" \
      "4|查看可升级软件包" \
      "5|内核管理" \
      "6|系统清理" \
      "7|证书信息 / 续期" \
      "8|重启需求检查" \
      "9|时区设置" \
      "10|修改主机名（高危）" \
      "11|集群管理" \
      "12|LXC 模板索引"
    choice="$MENU_KEY"
    case "$choice" in
      1)
        maint_update
        pause_enter
        ;;
      2)
        maint_update --security-only
        pause_enter
        ;;
      3)
        maint_update --full
        pause_enter
        ;;
      4)
        maint_upgradable
        pause_enter
        ;;
      5)
        maint_kernel_list
        menu_choice "内核操作" \
          "1|查看内核列表" \
          "2|安装内核" \
          "3|卸载内核" \
          "4|固定内核版本" \
          "5|取消固定"
        case "$MENU_KEY" in
          1) maint_kernel_list ;;
          2) maint_kernel_install "$(prompt_text "内核版本（如 6.8.12-4-pve）" "")" ;;
          3) maint_kernel_remove "$(prompt_text "要卸载的内核版本" "")" ;;
          4) maint_kernel_pin "$(prompt_text "要固定的内核版本" "")" ;;
          5) maint_kernel_unpin ;;
        esac
        pause_enter
        ;;
      6)
        menu_choice "清理强度" \
          "1|常规清理（APT/journal/旧日志/tmp）" \
          "2|激进清理（额外清理旧内核）"
        case "$MENU_KEY" in
          1) maint_cleanup ;;
          2) maint_cleanup --aggressive ;;
        esac
        pause_enter
        ;;
      7)
        maint_cert_info
        if confirm "现在续期证书？" n; then
          maint_cert_renew
        fi
        pause_enter
        ;;
      8)
        maint_reboot_required
        pause_enter
        ;;
      9)
        maint_timezone
        if confirm "现在修改时区？" n; then
          maint_timezone "$(prompt_text "时区（如 Asia/Shanghai）" "")"
        fi
        pause_enter
        ;;
      10)
        maint_hostname "$(prompt_text "新主机名" "")"
        pause_enter
        ;;
      11)
        maint_cluster_status
        menu_choice "集群操作" \
          "1|查看状态" \
          "2|创建集群" \
          "3|加入集群"
        case "$MENU_KEY" in
          1) maint_cluster_status ;;
          2) maint_cluster_create "$(prompt_text "集群名" "")" ;;
          3) maint_cluster_join "$(prompt_text "目标节点 IP" "")" ;;
        esac
        pause_enter
        ;;
      12)
        maint_pveam update
        maint_pveam list
        pause_enter
        ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
module_maintenance_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    update | upgrade) maint_update "$@" ;;
    upgradable | upgrades) maint_upgradable ;;
    kernel | kernels) maint_kernel "$@" ;;
    cleanup | clean) maint_cleanup "$@" ;;
    cert | certificate) maint_cert "$@" ;;
    reboot-required | reboot) maint_reboot_required ;;
    timezone | tz) maint_timezone "${1:-}" ;;
    hostname) maint_hostname "$@" ;;
    cluster | ha) maint_cluster "$@" ;;
    pveam | templates) maint_pveam "$@" ;;
    menu) module_maintenance_menu ;;
    *)
      cat <<'EOF'
用法：pve-tools maintenance <动作>

  update [--full] [--security-only]
                                   apt update；常规 upgrade / --full full-upgrade /
                                   --security-only 仅升级 *-security 仓库的包
  upgradable                       列出可升级软件包与数量（--json 可用）
  kernel list                      已安装内核 + proxmox-boot-tool 列表（--json 可用）
  kernel install <版本>            安装 pve-kernel-<版本>
  kernel remove <版本>             卸载内核（拒绝当前运行版本，需确认）
  kernel pin <版本>                固定内核（proxmox-boot-tool kernel pin）
  kernel unpin                     取消固定
  cleanup [--aggressive]           autoremove/clean、journal 200M、/var/log *.gz>30d、
                                   /tmp >7d；--aggressive 额外清理旧内核
  cert info                        节点证书到期信息（--json 可用）
  cert renew                       集群：pvecm updatecerts -f；单机：重建自签证书
  reboot-required                  检查是否需要重启（需要时返回非 0，--json 可用）
  timezone [区域]                  查看/设置时区
  hostname <新名称> [--force]      修改主机名（高危，需输入新名称确认）
  cluster status                   集群状态（--json 可用）
  cluster create <名称>            创建集群（高危）
  cluster join <IP> [--fingerprint X]
                                   加入集群（高危）
  pveam update|list                刷新模板索引 / 列出模板

所有系统文件写入自动备份到 /var/backups/pve-tools；高危操作默认需要手动确认。
EOF
      return 2
      ;;
  esac
}
