#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/passthrough.sh — 硬件直通（PCIe / GPU / 网卡 / USB）
# 覆盖：IOMMU 检测与开启、IOMMU 分组、vfio-pci 绑定、虚拟机挂载、VBIOS。
# shellcheck shell=bash

PT_VFIO_CONF="$(pt_path /etc/modprobe.d/vfio.conf)"
PT_MODULES_FILE="$(pt_path /etc/modules)"
PT_KVM_DIR="$(pt_path /usr/share/kvm)"

# 复用 optimize 的 GRUB 工具
if ! declare -F optimize_grub_set >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  [ -f "$PT_ROOT_DIR/modules/optimize.sh" ] && source "$PT_ROOT_DIR/modules/optimize.sh"
fi

passthrough_cpu_vendor() {
  local v
  v="$(grep -m1 '^vendor_id' /proc/cpuinfo 2>/dev/null | awk '{print $3}')"
  case "$v" in
    GenuineIntel) echo "intel" ;;
    AuthenticAMD) echo "amd" ;;
    *) echo "unknown" ;;
  esac
}

passthrough_iommu_enabled() {
  [ -d "$(pt_path /sys/kernel/iommu_groups)" ] || return 1
  local n
  n="$(find "$(pt_path /sys/kernel/iommu_groups)" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
  [ "$n" -gt 0 ]
}

passthrough_iommu_kernel_param() {
  grep -qE '(intel_iommu=on|amd_iommu=on)' /proc/cmdline 2>/dev/null
}

passthrough_vfio_loaded() {
  lsmod 2>/dev/null | grep -q '^vfio_pci' || [ -d "$(pt_path /sys/module/vfio_pci)" ]
}

passthrough_device_desc() {
  local addr="$1"
  have lspci || return 1
  lspci -s "$addr" 2>/dev/null | sed 's/^[^ ]* //' | head -n1
}

passthrough_device_driver() {
  local addr="$1"
  have lspci || return 1
  lspci -k -s "$addr" 2>/dev/null | sed -n 's/.*Kernel driver in use: //p' | head -n1
}

passthrough_device_id() {
  local addr="$1"
  have lspci || return 1
  lspci -n -s "$addr" 2>/dev/null | awk '{print $3}' | head -n1
}

passthrough_is_pci_addr() {
  [[ "$1" =~ ^[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ || "$1" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]]
}

passthrough_normalize_addr() {
  local a="$1"
  if [[ "$a" =~ ^[0-9a-fA-F]{2}: ]]; then printf '0000:%s' "$a"; else printf '%s' "$a"; fi
}

# ---------------------------------------------------------------------------
# 状态
# ---------------------------------------------------------------------------
passthrough_status() {
  local vendor iommu_kernel iommu_on vfio groups acs
  vendor="$(passthrough_cpu_vendor)"
  passthrough_iommu_kernel_param && iommu_kernel="true" || iommu_kernel="false"
  passthrough_iommu_enabled && iommu_on="true" || iommu_on="false"
  passthrough_vfio_loaded && vfio="true" || vfio="false"
  groups="$(find "$(pt_path /sys/kernel/iommu_groups)" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
  grep -q 'pcie_acs_override' /proc/cmdline 2>/dev/null && acs="true" || acs="false"

  if ((PT_JSON)); then
    printf '{"cpu_vendor":"%s","iommu_cmdline":%s,"iommu_active":%s,"vfio_loaded":%s,"groups":%s,"acs_override":%s}\n' \
      "$vendor" "$iommu_kernel" "$iommu_on" "$vfio" "$groups" "$acs"
    return 0
  fi

  ui_section "直通环境"
  ui_kv "CPU 厂商" "$vendor"
  ui_kv "CPU 虚拟化" "$(grep -m1 -oE 'vmx|svm' /proc/cpuinfo 2>/dev/null | head -n1 || echo '未检测到')"
  ui_kv "内核 IOMMU 参数" "$(passthrough_iommu_kernel_param && echo 已启用 || echo 未启用)"
  ui_kv "IOMMU 分组" "$(passthrough_iommu_enabled && echo "$groups 组" || echo '不可用（未开启或 BIOS 未启用 VT-d/AMD-Vi）')"
  ui_kv "ACS 覆盖" "$(grep -q 'pcie_acs_override' /proc/cmdline 2>/dev/null && echo 已启用 || echo 未启用)"
  ui_kv "vfio-pci" "$(passthrough_vfio_loaded && echo 已加载 || echo 未加载)"
  if [ -f "$PT_VFIO_CONF" ]; then
    ui_kv "vfio 设备" "$(passthrough_vfio_ids)"
  fi
  if passthrough_iommu_enabled; then
    if ! passthrough_iommu_kernel_param; then
      printf '\n  %s提示：IOMMU 已由 BIOS/内核默认启用（分组可用），无需再添加内核参数%s\n' "$C_GREEN" "$C_RESET"
    fi
  elif passthrough_iommu_kernel_param; then
    printf '\n  %s提示：内核参数已启用但 IOMMU 未生效，请确认 BIOS 中 VT-d/AMD-Vi 已开启并重启%s\n' "$C_YELLOW" "$C_RESET"
  else
    printf '\n  %s提示：执行 pve-tools passthrough enable 配置 IOMMU（需要重启）%s\n' "$C_YELLOW" "$C_RESET"
  fi
}

passthrough_check() {
  passthrough_status
  # vfio 模块按需加载；直通是否可用的关键是 IOMMU 分组已生效
  passthrough_iommu_enabled
}

# ---------------------------------------------------------------------------
# 开启 IOMMU
# ---------------------------------------------------------------------------
passthrough_enable() {
  local acs=0
  while (( $# )); do
    case "$1" in
      --acs) acs=1 ;;
      *) die "未知参数：$1" ;;
    esac
    shift
  done
  ui_section "配置 IOMMU"
  local vendor tokens
  vendor="$(passthrough_cpu_vendor)"
  case "$vendor" in
    intel) tokens=(intel_iommu=on iommu=pt) ;;
    amd) tokens=(amd_iommu=on iommu=pt) ;;
    *) die "无法识别 CPU 厂商（需要 Intel VT-d 或 AMD-Vi）" ;;
  esac
  ((acs)) && tokens+=("pcie_acs_override=downstream,multifunction")
  ui_kv "CPU" "$vendor"
  ui_kv "参数" "${tokens[*]}"
  ((acs)) && ui_warn_box "ACS 覆盖会破坏 IOMMU 分组隔离性，仅在必要时使用"
  if ! confirm "写入内核参数与 vfio 模块并更新引导？" y; then return 0; fi

  # 内核参数
  if declare -F optimize_grub_set >/dev/null; then
    optimize_grub_set add "${tokens[@]}"
  else
    error "缺少 GRUB 工具（optimize 模块未加载）"
    return 1
  fi

  # vfio 模块
  local m
  for m in vfio vfio_iommu_type1 vfio_pci vfio_virqfd; do
    ensure_line "$PT_MODULES_FILE" "$m"
  done

  if ((!PT_DRY_RUN)); then
    if have update-initramfs; then
      run update-initramfs -u -k all || warn "initramfs 更新失败，请手动执行 update-initramfs -u -k all"
    fi
  fi
  ok "IOMMU 配置完成，重启后生效"
  warn "重启前请确认 BIOS 中已开启 VT-d / AMD-Vi / SR-IOV"
  audit "passthrough enable vendor=$vendor acs=$acs"
}

# ---------------------------------------------------------------------------
# IOMMU 分组
# ---------------------------------------------------------------------------
passthrough_groups() {
  if ! passthrough_iommu_enabled; then
    error "IOMMU 未启用，无法读取分组"
    return 1
  fi
  have lspci || apt_install pciutils
  local g dir dev addr desc driver
  {
    printf '组\t设备\t类型\t驱动\t描述\n'
    for dir in $(find "$(pt_path /sys/kernel/iommu_groups)" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V); do
      g="$(basename "$dir")"
      find "$(pt_path "/sys/kernel/iommu_groups/$g/devices")" -mindepth 1 -maxdepth 1 -type l 2>/dev/null | sed 's#.*/##' | sort | while read -r dev; do
        addr="$(printf '%s' "$dev" | sed 's/^0000://')"
        desc="$(passthrough_device_desc "$addr")"
        driver="$(passthrough_device_driver "$addr")"
        printf '%s\t%s\t%s\t%s\t%s\n' "$g" "$addr" "${desc%% *}" "${driver:--}" "${desc:-未知设备}"
      done
    done
  } | print_table
}

# ---------------------------------------------------------------------------
# 设备清单
# ---------------------------------------------------------------------------
passthrough_devices() {
  have lspci || apt_install pciutils || return 1
  local addr class desc driver
  {
    printf '地址\t类别\t驱动\t描述\n'
    while read -r addr rest; do
      class="$(printf '%s' "$rest" | sed -E 's/^([^:]+):.*/\1/')"
      case "$class" in
        "VGA compatible controller" | "3D controller" | "Audio device" | "Ethernet controller" | \
          "Network controller" | "USB controller" | "Serial bus controller" | "Non-Volatile memory controller" | \
          "SATA controller" | "RAID bus controller") ;;
        *) continue ;;
      esac
      desc="$(passthrough_device_desc "$addr")"
      driver="$(passthrough_device_driver "$addr")"
      printf '%s\t%s\t%s\t%s\n' "$addr" "$class" "${driver:--}" "$desc"
    done < <(lspci 2>/dev/null)
  } | print_table
}

# ---------------------------------------------------------------------------
# vfio 绑定
# ---------------------------------------------------------------------------
passthrough_vfio_ids() {
  [ -f "$PT_VFIO_CONF" ] || return 0
  grep -oE 'ids=[^[:space:]]+' "$PT_VFIO_CONF" 2>/dev/null | sed 's/^ids=//' | tr ',' '\n' | sort -u | paste -sd, -
}

passthrough_vfio_write() {
  local ids="$1" content
  if [ -z "$ids" ]; then
    passthrough_vfio_clear || return 1
    return 0
  fi
  content="options vfio-pci ids=${ids}"
  managed_block "$PT_VFIO_CONF" "vfio" "$content" || return 1
  if ((!PT_DRY_RUN)) && have update-initramfs; then
    run update-initramfs -u -k all || warn "initramfs 更新失败"
  fi
  ok "vfio 绑定已更新：$ids"
}

# 清空本工具的 vfio 受管块（解除最后一个设备时使用）
passthrough_vfio_clear() {
  [ -f "$PT_VFIO_CONF" ] || return 0
  if ! grep -q 'pve-tools:vfio' "$PT_VFIO_CONF" 2>/dev/null; then
    warn "没有由本工具管理的 vfio 配置"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 从 %s 移除 vfio 受管块\n' "$C_DIM" "$C_RESET" "$PT_VFIO_CONF" >&2
    return 0
  fi
  local tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/pve-tools.XXXXXX")" || return 1
  awk '
    $0=="# >>> pve-tools:vfio >>>" {skip=1; next}
    $0=="# <<< pve-tools:vfio <<<" {skip=0; next}
    !skip {print}
  ' "$PT_VFIO_CONF" >"$tmp"
  backup_file "$PT_VFIO_CONF" >/dev/null 2>&1 || true
  cat "$tmp" >"$PT_VFIO_CONF"
  rm -f "$tmp"
  if ((!PT_DRY_RUN)) && have update-initramfs; then
    run update-initramfs -u -k all || warn "initramfs 更新失败"
  fi
  ok "已清空 vfio 绑定"
}

passthrough_bind() {
  local addr="" blacklist=0
  while (( $# )); do
    case "$1" in
      --blacklist) blacklist=1 ;;
      -*) die "未知参数：$1" ;;
      *) addr="$1" ;;
    esac
    shift
  done
  if [ -z "$addr" ]; then
    if is_tty; then
      passthrough_devices
      addr="$(prompt_required "输入要绑定的 PCI 地址（如 01:00.0）")"
    else
      die "用法：passthrough bind <PCI地址> [--blacklist]"
    fi
  fi
  passthrough_is_pci_addr "$addr" || die "PCI 地址格式不正确：$addr"
  local id cur new driver
  id="$(passthrough_device_id "$addr")"
  [ -n "$id" ] || die "无法读取设备 ID：$addr"
  cur="$(passthrough_vfio_ids)"
  new="$id"
  [ -n "$cur" ] && new="${cur},${id}"
  new="$(printf '%s' "$new" | tr ',' '\n' | sort -u | paste -sd, -)"

  driver="$(passthrough_device_driver "$addr")"
  ui_kv "设备" "$addr $(passthrough_device_desc "$addr")"
  ui_kv "ID" "$id"
  ui_kv "当前驱动" "${driver:--}"
  ui_kv "绑定后 ID 列表" "$new"
  confirm "绑定该设备到 vfio-pci？（需要重启生效）" y || return 0

  passthrough_vfio_write "$new"
  if ((blacklist)) && [ -n "$driver" ]; then
    ensure_line "$PT_VFIO_CONF" "blacklist ${driver}"
    ok "已加入黑名单：$driver"
  fi
  if ((!PT_DRY_RUN)) && have update-initramfs; then
    run update-initramfs -u -k all || true
  fi
  audit "passthrough bind $addr id=$id"
}

passthrough_unbind() {
  local addr="$1"
  [ -n "$addr" ] || die "用法：passthrough unbind <PCI地址>"
  local id cur new
  id="$(passthrough_device_id "$addr")"
  cur="$(passthrough_vfio_ids)"
  [ -n "$cur" ] || { warn "当前没有 vfio 绑定"; return 0; }
  new="$(printf '%s' "$cur" | tr ',' '\n' | grep -vx "$id" | paste -sd, -)"
  if ! confirm "解除 $addr ($id) 的 vfio 绑定？" y; then return 0; fi
  passthrough_vfio_write "$new"
  audit "passthrough unbind $addr id=$id"
}

# ---------------------------------------------------------------------------
# 虚拟机挂载
# ---------------------------------------------------------------------------
passthrough_vm_free_slot() {
  local vmid="$1" i cfg
  cfg="$(qm config "$vmid" 2>/dev/null)" || return 1
  for i in $(seq 0 15); do
    if ! grep -qE "^hostpci${i}:" <<<"$cfg"; then
      printf '%s' "$i"
      return 0
    fi
  done
  return 1
}

passthrough_vm_add() {
  local vmid="" addr="" all_fn=0 primary=0 romfile=""
  while (( $# )); do
    case "$1" in
      --all-functions) all_fn=1 ;;
      --primary) primary=1 ;;
      --romfile) shift; romfile="${1:-}" ;;
      -*) die "未知参数：$1" ;;
      *)
        if [ -z "$vmid" ]; then vmid="$1"; else addr="$1"; fi
        ;;
    esac
    shift
  done
  [ -n "$vmid" ] && [ -n "$addr" ] || die "用法：passthrough vm <vmid> add <PCI地址> [--all-functions] [--primary] [--romfile 文件]"
  passthrough_is_pci_addr "$addr" || die "PCI 地址格式不正确：$addr"
  have qm || die "未找到 qm 命令"
  qm status "$vmid" >/dev/null 2>&1 || die "虚拟机 $vmid 不存在"

  local -a addrs=("$addr")
  if ((all_fn)); then
    local base
    base="${addr%.*}"
    mapfile -t addrs < <(lspci -D 2>/dev/null | awk -v b="$base" '$1 ~ ("^" b "\\.") {sub(/^0000:/,"",$1); print $1}')
    ((${#addrs[@]})) || addrs=("$addr")
  fi

  local slot val i
  for i in "${addrs[@]}"; do
    slot="$(passthrough_vm_free_slot "$vmid")" || die "hostpci 槽位已满（0-15）"
    val="${i},pcie=1"
    ((primary)) && val+=",x-vga=1"
    [ -n "$romfile" ] && val+=",romfile=${romfile}"
    qm set "$vmid" "--hostpci${slot}" "$val" >/dev/null 2>&1 || die "qm set 失败：hostpci${slot}=${val}"
    ok "已添加 hostpci${slot}=${val}"
  done
  audit "passthrough vm add vmid=$vmid addr=$addr"
}

passthrough_vm_remove() {
  local vmid="$1" addr="$2" line slot
  [ -n "$vmid" ] && [ -n "$addr" ] || die "用法：passthrough vm <vmid> remove <PCI地址>"
  line="$(qm config "$vmid" 2>/dev/null | grep -E "^hostpci[0-9]+:.*${addr}" | head -n1)" || true
  [ -n "$line" ] || { warn "未找到该设备的 hostpci 配置"; return 1; }
  slot="$(printf '%s' "$line" | sed -n 's/^\(hostpci[0-9]*\):.*/\1/p')"
  confirm "从 VM $vmid 移除 $slot？" y || return 0
  qm set "$vmid" --delete "$slot" >/dev/null || return 1
  ok "已移除 $slot"
}

passthrough_vm_list() {
  local vmid="$1" cfg
  cfg="$(qm config "$vmid" 2>/dev/null)" || die "虚拟机 $vmid 不存在"
  ui_section "VM $vmid 直通设备"
  printf '%s\n' "$cfg" | grep -E '^hostpci[0-9]+:' | sed 's/^/  /' || ui_note "未配置直通设备"
}

# ---------------------------------------------------------------------------
# VBIOS 提取
# ---------------------------------------------------------------------------
passthrough_romfile_dump() {
  local addr="$1" out=""
  shift || true
  while (( $# )); do
    case "$1" in
      --output) shift; out="${1:-}" ;;
      *) ;;
    esac
    shift
  done
  [ -n "$addr" ] || die "用法：passthrough romfile <PCI地址> [--output 文件]"
  passthrough_is_pci_addr "$addr" || die "PCI 地址格式不正确：$addr"
  local full rom
  full="$(passthrough_normalize_addr "$addr")"
  rom="$(pt_path "/sys/bus/pci/devices/$full/rom")"
  [ -e "$rom" ] || die "未找到 $rom"
  [ -n "$out" ] || out="$PT_KVM_DIR/vbios-${addr//[:.]/-}.bin"
  warn "提取 VBIOS 前请确保该 GPU 未被宿主机驱动占用（可先绑定 vfio-pci）"
  confirm "读取 $addr 的 VBIOS 并保存到 $out？" y || return 0
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s 读取 %s -> %s\n' "$C_DIM" "$C_RESET" "$rom" "$out" >&2
    return 0
  fi
  mkdir -p "$(dirname "$out")" || return 1
  printf '1' >"$rom" 2>/dev/null || warn "无法启用 rom 读取（可能被驱动占用）"
  if cat "$rom" >"$out" 2>/dev/null; then
    printf '0' >"$rom" 2>/dev/null || true
    ok "VBIOS 已保存：$out（$(human_bytes "$(stat -c%s "$out" 2>/dev/null || echo 0)")）"
  else
    printf '0' >"$rom" 2>/dev/null || true
    error "读取失败：设备可能正被驱动占用"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# vendor-reset 提示
# ---------------------------------------------------------------------------
passthrough_vendor_reset_info() {
  ui_section "AMD 显卡复位问题（vendor-reset）"
  cat <<'EOF'
  部分 AMD GPU（如 RX 400/500/Vega/Navi）在多次重启虚拟机后会出现
  直通失效（设备报错或宿主机死机），可通过社区模块 vendor-reset 解决。

  官方仓库：https://github.com/gnif/vendor-reset
  安装概要（需内核头文件与 DKMS）：
    apt install -y dkms git build-essential pve-headers-$(uname -r)
    git clone https://github.com/gnif/vendor-reset.git /usr/src/vendor-reset
    dkms install /usr/src/vendor-reset
    echo "vendor-reset" > /etc/modules-load.d/vendor-reset.conf

  本工具不会自动编译第三方内核模块，请确认来源可信后再执行。
EOF
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------
module_passthrough_menu() {
  while :; do
    ui_clear
    ui_banner
    ui_kv "IOMMU" "$(passthrough_iommu_enabled && echo 可用 || echo 不可用)"
    ui_kv "vfio" "$(passthrough_vfio_ids || echo 未绑定)"
    menu_choice "硬件直通" \
      "1|查看直通环境" \
      "2|开启 IOMMU（含 ACS 选项）" \
      "3|查看 IOMMU 分组" \
      "4|列出可直通设备" \
      "5|绑定设备到 vfio-pci" \
      "6|解除 vfio 绑定" \
      "7|虚拟机挂载直通设备" \
      "8|提取 GPU VBIOS" \
      "9|AMD 显卡复位（vendor-reset）说明"
    case "$MENU_KEY" in
      1) passthrough_status; pause_enter ;;
      2)
        local acs="n"
        confirm "是否同时启用 ACS 覆盖（会降低隔离性）？" n && acs="--acs"
        # shellcheck disable=SC2086
        passthrough_enable $acs
        pause_enter
        ;;
      3) passthrough_groups; pause_enter ;;
      4) passthrough_devices; pause_enter ;;
      5) passthrough_bind; pause_enter ;;
      6) passthrough_unbind "$(prompt_required "PCI 地址")"; pause_enter ;;
      7)
        ui_section "虚拟机直通"
        local vmid addr slot
        vmid="$(prompt_required "虚拟机 ID")"
        passthrough_vm_list "$vmid"
        addr="$(prompt_required "PCI 地址（留空返回）" "")" || { pause_enter; continue; }
        [ -z "$addr" ] && { pause_enter; continue; }
        local extra=()
        confirm "是否包含同设备所有功能（音频/USB 等）？" y && extra+=(--all-functions)
        confirm "是否作为主显卡（x-vga=1）？" n && extra+=(--primary)
        passthrough_vm_add "$vmid" "$addr" "${extra[@]}"
        pause_enter
        ;;
      8)
        passthrough_devices
        passthrough_romfile_dump "$(prompt_required "PCI 地址")"
        pause_enter
        ;;
      9) passthrough_vendor_reset_info; pause_enter ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
module_passthrough_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    status) passthrough_status ;;
    check) passthrough_check ;;
    enable) passthrough_enable "$@" ;;
    groups) passthrough_groups ;;
    devices | list) passthrough_devices ;;
    bind) passthrough_bind "$@" ;;
    unbind) passthrough_unbind "$@" ;;
    ids) passthrough_vfio_ids ;;
    vm)
      local sub="${1:-}"
      shift 2>/dev/null || true
      case "$sub" in
        list) passthrough_vm_list "${1:?vmid}" ;;
        add) passthrough_vm_add "$@" ;;
        remove) passthrough_vm_remove "$@" ;;
        *) die "用法：passthrough vm <vmid> list|add|remove ..." ;;
      esac
      ;;
    romfile) passthrough_romfile_dump "$@" ;;
    vendor-reset) passthrough_vendor_reset_info ;;
    *)
      cat <<EOF
用法：pve-tools passthrough <动作>

  status                         查看直通环境（--json 可用）
  check                          检查是否具备直通条件（返回码）
  enable [--acs]                 开启 IOMMU 并加载 vfio（需重启）
  groups                         显示 IOMMU 分组
  devices                        列出可直通设备
  bind <PCI> [--blacklist]       绑定设备到 vfio-pci
  unbind <PCI>                   解除绑定
  ids                            查看已绑定设备 ID
  vm <vmid> list                 查看虚拟机直通配置
  vm <vmid> add <PCI> [--all-functions] [--primary] [--romfile 文件]
  vm <vmid> remove <PCI>         移除直通设备
  romfile <PCI> [--output 文件]  提取 GPU VBIOS
  vendor-reset                   AMD 显卡复位说明
EOF
      return 2
      ;;
  esac
}
