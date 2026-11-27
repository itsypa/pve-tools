#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/optimize.sh — 系统优化
# 覆盖：sysctl 调优、内核启动参数、CPU 调度、swap/zram、journald、TRIM、
#       local-lvm 合并、ulimit、时间同步，以及预设优化方案。
# shellcheck shell=bash

OPT_SYSCTL_FILE="$(pt_path /etc/sysctl.d/99-pve-tools.conf)"
OPT_GRUB_FILE="$(pt_path /etc/default/grub)"
OPT_FSTAB="$(pt_path /etc/fstab)"

# ---------------------------------------------------------------------------
# sysctl 内容生成（纯函数，便于测试）
# ---------------------------------------------------------------------------
optimize_sysctl_content() {
  local profile="$1" bbr="${2:-1}"
  case "$profile" in
    vm)
      cat <<'EOF'
# 虚拟机宿主优化：降低换出、改善脏页回写
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_ratio = 10
vm.dirty_background_ratio = 5
vm.max_map_count = 262144
kernel.sched_autogroup_enabled = 0
EOF
      ;;
    network)
      cat <<'EOF'
# 网络吞吐优化
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 16384
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.ip_forward = 1
EOF
      if [ "$bbr" = "1" ]; then
        cat <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
      fi
      ;;
    storage)
      cat <<'EOF'
# 存储与文件通知优化
vm.dirty_expire_centisecs = 3000
vm.dirty_writeback_centisecs = 1500
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
EOF
      ;;
    all)
      optimize_sysctl_content vm "$bbr"
      optimize_sysctl_content network "$bbr"
      optimize_sysctl_content storage "$bbr"
      ;;
    *)
      return 1
      ;;
  esac
}

optimize_bbr_available() {
  if have modprobe && modprobe -n tcp_bbr 2>/dev/null; then
    modprobe tcp_bbr 2>/dev/null || true
    [ -e "$(pt_path /sys/module/tcp_bbr)" ] && return 0
  fi
  grep -qw bbr "$(pt_path /proc/sys/net/ipv4/tcp_available_congestion_control)" 2>/dev/null
}

optimize_sysctl_apply() {
  local profile="$1" bbr=0 content
  case "$profile" in
    vm | network | storage | all) ;;
    *) die "未知调优方案：$profile（可选：vm/network/storage/all）" ;;
  esac
  if [ "$profile" = "network" ] || [ "$profile" = "all" ]; then
    if optimize_bbr_available; then bbr=1; fi
  fi
  content="$(optimize_sysctl_content "$profile" "$bbr")"
  write_file "$OPT_SYSCTL_FILE" "# 由 pve-tools 生成：sysctl 调优（$profile）
$content
" || return 1
  if ((PT_DRY_RUN)); then return 0; fi
  if run sysctl --system >/dev/null 2>&1; then
    ok "sysctl 调优已生效（$profile${bbr:+, 含 BBR}）"
  else
    error "部分 sysctl 参数应用失败，请检查 $OPT_SYSCTL_FILE"
    return 1
  fi
  state_set sysctl_profile "$profile"
  audit "optimize sysctl profile=$profile bbr=$bbr"
}

optimize_sysctl_show() {
  ui_section "当前生效值"
  local key
  for key in vm.swappiness vm.vfs_cache_pressure vm.dirty_ratio vm.max_map_count \
    net.core.somaxconn net.ipv4.tcp_congestion_control net.core.default_qdisc \
    net.ipv4.ip_forward fs.inotify.max_user_watches; do
    printf '  %-40s %s\n' "$key" "$(sysctl -n "$key" 2>/dev/null || echo '-')"
  done
  if [ -f "$OPT_SYSCTL_FILE" ]; then
    ui_note "配置文件：$OPT_SYSCTL_FILE"
  fi
}

# ---------------------------------------------------------------------------
# 内核启动参数
# ---------------------------------------------------------------------------
optimize_grub_line() {
  sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"$/\1/p' "$OPT_GRUB_FILE" 2>/dev/null | tail -n1
}

# 计算新参数串（纯函数）
optimize_cmdline_merge() {
  local current="$1" mode="$2" token
  shift 2
  local -a words=() out=()
  local w found
  read -ra words <<<"$current"
  for w in "${words[@]}"; do
    found=0
    for token in "$@"; do
      [ "$w" = "$token" ] && found=1
    done
    if [ "$mode" = "remove" ]; then
      ((found)) || out+=("$w")
    else
      out+=("$w")
    fi
  done
  if [ "$mode" = "add" ]; then
    for token in "$@"; do
      found=0
      for w in "${out[@]}"; do [ "$w" = "$token" ] && found=1; done
      ((found)) || out+=("$token")
    done
  fi
  printf '%s' "${out[*]}"
}

optimize_grub_set() {
  local mode="$1"
  shift
  (( $# )) || { error "缺少参数"; return 1; }
  if [ ! -f "$OPT_GRUB_FILE" ]; then
    error "未找到 $OPT_GRUB_FILE"
    return 1
  fi
  local current new
  current="$(optimize_grub_line)"
  new="$(optimize_cmdline_merge "$current" "$mode" "$@")"
  if [ "$new" = "$current" ]; then
    ok "内核参数无变化"
    return 0
  fi
  ui_kv "原参数" "${current:-(空)}"
  ui_kv "新参数" "${new:-(空)}"
  if ! confirm "修改内核启动参数并更新 GRUB？" y; then return 0; fi
  if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$OPT_GRUB_FILE"; then
    sed_inplace "$OPT_GRUB_FILE" "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$new\"|"
  else
    ensure_line "$OPT_GRUB_FILE" "GRUB_CMDLINE_LINUX_DEFAULT=\"$new\""
  fi
  optimize_grub_refresh
  ok "内核参数已更新（重启后生效）"
  audit "optimize grub $mode $*"
}

optimize_grub_refresh() {
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 更新 GRUB 配置\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi
  if have update-grub; then
    run update-grub >/dev/null || return 1
  elif have proxmox-boot-tool; then
    run proxmox-boot-tool refresh >/dev/null || return 1
  elif have grub-mkconfig; then
    run grub-mkconfig -o "$(pt_path /boot/grub/grub.cfg)" >/dev/null || return 1
  else
    warn "未找到 update-grub / proxmox-boot-tool，请手动更新引导"
    return 1
  fi
  ok "引导配置已刷新"
}

optimize_grub_status() {
  ui_section "内核启动参数"
  printf '  %s\n' "$(optimize_grub_line)"
  printf '\n  当前运行参数（关键项）:\n'
  local t
  for t in iommu intel_iommu amd_iommu pcie_acs_override mitigations hugepages nowatchdog; do
    if grep -qE "(^| )${t}[= ]" /proc/cmdline 2>/dev/null; then
      printf '    %-24s 已启用\n' "$t"
    fi
  done
}

optimize_grub_apply_iommu() {
  local vendor tokens=()
  vendor="$(grep -m1 '^vendor_id' /proc/cpuinfo 2>/dev/null | awk '{print $3}')"
  if [ "$vendor" = "GenuineIntel" ]; then
    tokens=(intel_iommu=on iommu=pt)
  else
    tokens=(amd_iommu=on iommu=pt)
  fi
  optimize_grub_set add "${tokens[@]}"
}

optimize_grub_apply_hugepages() {
  local count="${1:-1024}"
  if ! [[ "$count" =~ ^[1-9][0-9]*$ ]]; then die "hugepages 数量必须是正整数"; fi
  optimize_grub_set add "default_hugepagesz=1G" "hugepagesz=1G" "hugepages=${count}"
}

# ---------------------------------------------------------------------------
# CPU 调度
# ---------------------------------------------------------------------------
optimize_cpu_status() {
  local gov=""
  [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ] && gov="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
  printf '%s' "${gov:-N/A}"
}

optimize_cpu_apply() {
  local gov="${1:-}" avail
  avail="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || true)"
  if [ -z "$avail" ]; then
    error "当前 CPU 未暴露 cpufreq 接口（可能是虚拟机或 BIOS 未开启 P-State）"
    return 1
  fi
  if [ -z "$gov" ]; then
    gov="$(prompt_text "目标调度器（$avail）" "performance")"
  fi
  case " $avail " in
    *" $gov "*) ;;
    *) die "不支持调度器 $gov（可用：$avail）" ;;
  esac
  if ! confirm "将 CPU 调度器设置为 $gov？" y; then return 0; fi
  local dir
  if ((!PT_DRY_RUN)); then
    for dir in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
      [ -w "$dir" ] && printf '%s' "$gov" >"$dir" 2>/dev/null || true
    done
  fi
  # 持久化
  local script
  script="$(pt_path /usr/local/lib/pve-tools/cpufreq.sh)"
  write_file "$script" "#!/bin/sh
# pve-tools: 开机设置 CPU 调度器
for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  [ -w \"\$f\" ] && echo ${gov} > \"\$f\" 2>/dev/null || true
done
exit 0
" 755 || true
  write_file "$(pt_path /etc/systemd/system/pve-tools-cpufreq.service)" "[Unit]
Description=pve-tools CPU governor (${gov})
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/pve-tools/cpufreq.sh

[Install]
WantedBy=multi-user.target
" || true
  if ! ((PT_DRY_RUN)); then
    run systemctl daemon-reload
    run systemctl enable pve-tools-cpufreq.service
  fi
  state_set cpu_governor "$gov"
  ok "CPU 调度器已设置为 $gov（已持久化）"
  audit "optimize cpu governor=$gov"
}

# ---------------------------------------------------------------------------
# swap / zram
# ---------------------------------------------------------------------------
optimize_swap_status() {
  local total used
  total="$(awk '/^SwapTotal/{print $2}' /proc/meminfo 2>/dev/null)"
  used="$(awk '/^SwapUsed|^SwapFree/{print $2}' /proc/meminfo 2>/dev/null | head -n1)"
  if [ "${total:-0}" -eq 0 ]; then
    printf '未启用'
  else
    printf '%s 已用' "$(human_bytes $((total * 1024)))"
  fi
  [ -d "$(pt_path /sys/module/zram)" ] && printf ' · zram 已加载'
}

optimize_swap_off() {
  local disabled_file="$PT_SYSCONF/swap-disabled.txt"
  if [ "$(awk '/^SwapTotal/{print $2}' /proc/meminfo)" -eq 0 ]; then
    ok "当前未启用 swap"
    return 0
  fi
  warn "关闭 swap 会取消交换空间；内存不足时可能触发 OOM。建议改用 zram。"
  confirm "确认关闭 swap？" n || return 0
  if ! ((PT_DRY_RUN)); then
    run swapoff -a || return 1
    ensure_dirs
    grep -E '^[^#].*[[:space:]]swap[[:space:]]' "$OPT_FSTAB" >"$disabled_file" 2>/dev/null || true
  fi
  remove_lines "$OPT_FSTAB" '^[^#].*[[:space:]]swap[[:space:]]'
  ok "swap 已关闭（原 fstab 记录保存在 $disabled_file）"
  state_set swap_mode off
  audit "optimize swap off"
}

optimize_swap_on() {
  local disabled_file="$PT_SYSCONF/swap-disabled.txt"
  if [ -s "$disabled_file" ]; then
    if ! confirm "恢复此前注释的 swap 配置并启用？" y; then return 0; fi
    while IFS= read -r line; do
      ensure_line "$OPT_FSTAB" "$line"
    done <"$disabled_file"
    run swapon -a || return 1
  fi
  state_set swap_mode on
  ok "swap 已启用"
}

optimize_zram_apply() {
  local percent="${1:-25}"
  if ! [[ "$percent" =~ ^[1-9][0-9]?$ ]] || [ "$percent" -gt 80 ]; then
    die "zram 比例应为 1-80 的整数"
  fi
  apt_install zram-tools || die "zram-tools 安装失败"
  write_file "$(pt_path /etc/default/zramswap)" "# 由 pve-tools 生成
ALGO=zstd
PERCENT=${percent}
PRIORITY=100
" || return 1
  if ! ((PT_DRY_RUN)); then
    run systemctl daemon-reload
    run systemctl enable --now zramswap.service || return 1
    run systemctl restart zramswap.service || true
  fi
  ok "zram 已启用（zstd，${percent}% 内存）"
  state_set swap_mode zram
  audit "optimize zram percent=$percent"
}

# ---------------------------------------------------------------------------
# journald / TRIM / ulimit / 时间同步
# ---------------------------------------------------------------------------
optimize_journald_apply() {
  local maxuse="${1:-500M}"
  write_file "$(pt_path /etc/systemd/journald.conf.d/99-pve-tools.conf)" "# 由 pve-tools 生成
[Journal]
SystemMaxUse=${maxuse}
RuntimeMaxUse=200M
SystemMaxFileSize=50M
MaxRetentionSec=1month
" || return 1
  if ! ((PT_DRY_RUN)); then run systemctl restart systemd-journald || return 1; fi
  ok "journald 日志上限已设置为 $maxuse"
  state_set journald_max "$maxuse"
}

optimize_trim_apply() {
  if ! ((PT_DRY_RUN)); then
    run systemctl enable --now fstrim.timer || return 1
    run fstrim -av || true
  fi
  ok "已启用周期性 TRIM（fstrim.timer）"
}

optimize_ulimit_apply() {
  local nofile="${1:-1048576}"
  write_file "$(pt_path /etc/security/limits.d/99-pve-tools.conf)" "# 由 pve-tools 生成
*    soft nofile ${nofile}
*    hard nofile ${nofile}
root soft nofile ${nofile}
root hard nofile ${nofile}
" || return 1
  ok "已设置 nofile 上限为 $nofile（重新登录后生效）"
}

optimize_timesync_apply() {
  local servers="${1:-cn.pool.ntp.org time.cloudflare.com}"
  apt_install chrony || warn "chrony 安装失败，尝试 systemd-timesyncd"
  if _pkg_installed chrony; then
    write_file "$(pt_path /etc/chrony/chrony.conf)" "# 由 pve-tools 生成
pool ${servers%% *} iburst
server ${servers#* } iburst
driftfile /var/lib/chrony/chrony.drift
makestep 1.0 3
rtcsync
logdir /var/log/chrony
" || return 1
    if ! ((PT_DRY_RUN)); then
      run systemctl disable --now systemd-timesyncd 2>/dev/null || true
      run systemctl enable --now chrony || return 1
    fi
  else
    if ! ((PT_DRY_RUN)); then run systemctl enable --now systemd-timesyncd || return 1; fi
  fi
  ok "时间同步已配置"
  audit "optimize timesync"
}

# ---------------------------------------------------------------------------
# local-lvm 合并（高危，需手动输入确认）
# ---------------------------------------------------------------------------
optimize_merge_lvm() {
  if ! have pvesm || ! have lvs; then
    error "缺少 pvesm / lvs，无法执行"
    return 1
  fi
  if ! pvesm status --storage local-lvm >/dev/null 2>&1; then
    warn "未发现 local-lvm 存储，可能已经合并"
    return 0
  fi
  local used
  used="$(grep -rls 'local-lvm' "$(pt_path /etc/pve/nodes)" --include='*.conf' 2>/dev/null | head -n20)"
  if [ -n "$used" ]; then
    error "以下虚拟机/容器仍在使用 local-lvm，请先迁移磁盘："
    printf '%s\n' "$used" | sed 's/^/    /' >&2
    return 1
  fi
  ui_warn_box "此操作将删除 local-lvm 并扩展 root，数据不可恢复！"
  printf '  将执行：pvesm remove local-lvm; lvremove pve/data; lvextend root; resize2fs\n' >&2
  local answer
  answer="$(prompt_text "请输入 MERGE 以确认")"
  [ "$answer" = "MERGE" ] || { info "已取消"; return 0; }
  if ! ((PT_DRY_RUN)); then
    run pvesm remove local-lvm || return 1
    run lvremove -y /dev/pve/data || return 1
    run lvextend -l +100%FREE /dev/pve/root || return 1
    run resize2fs /dev/pve/root || return 1
  fi
  ok "local-lvm 已合并到 root"
  audit "optimize merge-lvm"
}

# ---------------------------------------------------------------------------
# 预设方案
# ---------------------------------------------------------------------------
optimize_profile_apply() {
  local name="${1:-}"
  case "$name" in
    homelab)
      optimize_sysctl_apply vm
      optimize_journald_apply 300M
      optimize_trim_apply
      optimize_ulimit_apply
      ;;
    server)
      optimize_sysctl_apply all
      optimize_cpu_apply performance
      optimize_journald_apply 500M
      optimize_trim_apply
      optimize_ulimit_apply
      ;;
    gpu | passthrough)
      optimize_sysctl_apply vm
      optimize_grub_apply_iommu
      ;;
    storage)
      optimize_sysctl_apply storage
      optimize_trim_apply
      optimize_ulimit_apply
      ;;
    *)
      die "未知预设：${name:-空}（可选：homelab/server/gpu/storage）"
      ;;
  esac
  ok "预设 $name 应用完成"
}

# ---------------------------------------------------------------------------
# 状态汇总
# ---------------------------------------------------------------------------
optimize_status() {
  local gov
  gov="$(optimize_cpu_status)"
  if ((PT_JSON)); then
    printf '{"sysctl_profile":"%s","governor":"%s","swap":"%s","journald":"%s","trim":%s,"iommu":%s}\n' \
      "$(json_escape "$(state_get sysctl_profile none)")" "$(json_escape "$gov")" \
      "$(json_escape "$(optimize_swap_status)")" "$(json_escape "$(state_get journald_max default)")" \
      "$(systemctl is-enabled fstrim.timer >/dev/null 2>&1 && echo true || echo false)" \
      "$(grep -qE '(intel|amd)_iommu=on' /proc/cmdline 2>/dev/null && echo true || echo false)"
    return 0
  fi
  ui_section "系统优化状态"
  ui_kv "sysctl 方案" "$(state_get sysctl_profile "未应用")"
  ui_kv "CPU 调度器" "$gov"
  ui_kv "swap" "$(optimize_swap_status)"
  ui_kv "journald 上限" "$(state_get journald_max "默认")"
  ui_kv "TRIM 定时器" "$(systemctl is-enabled fstrim.timer 2>/dev/null || echo 未启用)"
  ui_kv "IOMMU" "$(grep -qE '(intel|amd)_iommu=on' /proc/cmdline 2>/dev/null && echo 已启用 || echo 未启用)"
  ui_kv "nofile 上限" "$(ulimit -Hn 2>/dev/null || echo '-')"
  ui_kv "时间同步" "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
  if [ -f "$OPT_GRUB_FILE" ]; then
    printf '\n  %sGRUB 参数：%s\n' "$C_DIM" "$(optimize_grub_line)"
  fi
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_optimize_menu() {
  while :; do
    ui_clear
    ui_banner
    ui_kv "sysctl" "$(state_get sysctl_profile "未应用")"
    ui_kv "CPU" "$(optimize_cpu_status)"
    ui_kv "swap" "$(optimize_swap_status)"
    menu_choice "系统优化" \
      "1|查看优化状态" \
      "2|应用 sysctl 调优（vm/network/storage/all）" \
      "3|管理内核启动参数" \
      "4|设置 CPU 调度器" \
      "5|关闭 swap" \
      "6|启用 zram 内存压缩" \
      "7|限制 journald 日志大小" \
      "8|启用周期性 TRIM" \
      "9|调整 nofile 上限" \
      "10|配置时间同步（chrony）" \
      "11|合并 local-lvm 到 root（高危）" \
      "12|应用预设方案（homelab/server/gpu/storage）"
    case "$MENU_KEY" in
      1) optimize_status; pause_enter ;;
      2)
        local p
        p="$(prompt_text "选择方案 vm/network/storage/all" "all")"
        optimize_sysctl_apply "$p" && optimize_sysctl_show
        pause_enter
        ;;
      3)
        ui_section "内核参数选项"
        menu_choice "选择操作" \
          "1|启用 IOMMU（按 CPU 厂商）" \
          "2|配置 1G 大页" \
          "3|关闭 CPU 漏洞缓解（mitigations=off）" \
          "4|移除参数" \
          "5|查看当前参数"
        case "$MENU_KEY" in
          1) optimize_grub_apply_iommu ;;
          2) optimize_grub_apply_hugepages "$(prompt_text "大页数量" "1024")" ;;
          3) optimize_grub_set add mitigations=off ;;
          4)
            local tok
            tok="$(prompt_text "要移除的参数（空格分隔）" "")"
            # shellcheck disable=SC2086
            [ -n "$tok" ] && optimize_grub_set remove $tok
            ;;
          5) optimize_grub_status ;;
        esac
        pause_enter
        ;;
      4)
        local gov
        gov="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || echo performance)"
        ui_note "可用：$gov"
        optimize_cpu_apply "$(prompt_text "调度器" performance)"
        pause_enter
        ;;
      5) optimize_swap_off; pause_enter ;;
      6) optimize_zram_apply "$(prompt_text "zram 占内存百分比" "25")"; pause_enter ;;
      7) optimize_journald_apply "$(prompt_text "日志上限" "500M")"; pause_enter ;;
      8) optimize_trim_apply; pause_enter ;;
      9) optimize_ulimit_apply "$(prompt_text "nofile 上限" "1048576")"; pause_enter ;;
      10) optimize_timesync_apply; pause_enter ;;
      11) optimize_merge_lvm; pause_enter ;;
      12) optimize_profile_apply "$(prompt_text "预设 homelab/server/gpu/storage" "homelab")"; pause_enter ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
module_optimize_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    status) optimize_status ;;
    sysctl)
      case "${1:-apply}" in
        apply) optimize_sysctl_apply "${2:-all}" ;;
        show) optimize_sysctl_show ;;
        *) die "用法：sysctl apply <vm|network|storage|all> | show" ;;
      esac
      ;;
    grub)
      case "${1:-show}" in
        show) optimize_grub_status ;;
        add) shift; optimize_grub_set add "$@" ;;
        remove) shift; optimize_grub_set remove "$@" ;;
        iommu) optimize_grub_apply_iommu ;;
        hugepages) optimize_grub_apply_hugepages "${2:-1024}" ;;
        refresh) optimize_grub_refresh ;;
        *) die "用法：grub show|add|remove|iommu|hugepages|refresh" ;;
      esac
      ;;
    cpu) optimize_cpu_apply "${1:-performance}" ;;
    swap)
      case "${1:-off}" in
        off) optimize_swap_off ;;
        on) optimize_swap_on ;;
        zram) optimize_zram_apply "${2:-25}" ;;
        *) die "用法：swap off|on|zram [百分比]" ;;
      esac
      ;;
    journald) optimize_journald_apply "${1:-500M}" ;;
    trim) optimize_trim_apply ;;
    ulimit) optimize_ulimit_apply "${1:-1048576}" ;;
    timesync) optimize_timesync_apply "${1:-}" ;;
    merge-lvm) optimize_merge_lvm ;;
    profile) optimize_profile_apply "${1:?预设名称}" ;;
    nag) optimize_nag ;;
    *)
      cat <<EOF
用法：pve-tools optimize <动作>

  status                              查看优化状态（--json 可用）
  sysctl apply <vm|network|storage|all>  应用 sysctl 调优
  sysctl show                         查看关键 sysctl 值
  grub show|add|remove|iommu|hugepages 管理内核启动参数
  cpu <governor>                      设置 CPU 调度器并持久化
  swap off|on|zram [百分比]           管理交换空间
  journald [大小]                     限制系统日志占用
  trim                                启用周期性 TRIM
  ulimit [数值]                       调整 nofile 上限
  timesync [服务器]                   配置 chrony 时间同步
  merge-lvm                           合并 local-lvm 到 root（高危）
  profile <homelab|server|gpu|storage>  应用预设方案
EOF
      return 2
      ;;
  esac
}

# 方便从优化菜单直接移除订阅弹窗（委托给 sources 模块）
optimize_nag() {
  local f="$PT_ROOT_DIR/modules/sources.sh"
  # shellcheck source=/dev/null
  [ -f "$f" ] && source "$f"
  if declare -F sources_nag_apply >/dev/null; then
    sources_nag_apply
  else
    die "无法加载 sources 模块"
  fi
}
