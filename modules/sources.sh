#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/sources.sh — 软件源管理
# 覆盖：PVE / Debian / Ceph / LXC 模板源、订阅弹窗、换源校验与恢复。
# shellcheck shell=bash

# 镜像站清单（按推荐顺序）
SOURCES_MIRROR_ORDER=(tuna ustc nju sjtug aliyun tencent huawei cernet official)
declare -gA MIRROR_NAME=(
  [tuna]="清华大学 TUNA"
  [ustc]="中国科学技术大学 USTC"
  [nju]="南京大学"
  [sjtug]="上海交大 SJTUG"
  [aliyun]="阿里云"
  [tencent]="腾讯云"
  [huawei]="华为云"
  [cernet]="教育网 CERNET"
  [official]="Proxmox 官方"
)
declare -gA MIRROR_BASE=(
  [tuna]="https://mirrors.tuna.tsinghua.edu.cn"
  [ustc]="https://mirrors.ustc.edu.cn"
  [nju]="https://mirrors.nju.edu.cn"
  [sjtug]="https://mirror.sjtu.edu.cn"
  [aliyun]="https://mirrors.aliyun.com"
  [tencent]="https://mirrors.cloud.tencent.com"
  [huawei]="https://repo.huaweicloud.com"
  [cernet]="https://mirrors.cernet.edu.cn"
  [official]="http://download.proxmox.com"
)

SOURCES_NAG_JS="$(pt_path /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js)"
SOURCES_NAG_TOKEN="data.status.toLowerCase() !== 'active'"
SOURCES_APT_DIR="$(pt_path /etc/apt/sources.list.d)"
SOURCES_LIST="$(pt_path /etc/apt/sources.list)"

# ---------------------------------------------------------------------------
# 纯函数：生成源文件内容（便于单元测试）
# ---------------------------------------------------------------------------
sources_components() {
  case "$1" in
    bullseye) printf 'main contrib non-free' ;;
    bookworm | trixie) printf 'main contrib non-free non-free-firmware' ;;
    *) printf 'main contrib non-free non-free-firmware' ;;
  esac
}

# 镜像路径：官方源与镜像站的布局不同，必须分别处理
sources_pve_url() {
  local mirror="$1" base="${MIRROR_BASE[$1]:-}"
  [ -n "$base" ] || return 1
  if [ "$mirror" = "official" ]; then
    printf '%s/debian/pve' "$base"
  else
    printf '%s/proxmox/debian/pve' "$base"
  fi
}

sources_ceph_url() {
  local mirror="$1" release="$2" base="${MIRROR_BASE[$1]:-}"
  [ -n "$base" ] || return 1
  if [ "$mirror" = "official" ]; then
    printf '%s/debian/ceph-%s' "$base" "$release"
  else
    printf '%s/proxmox/debian/ceph-%s' "$base" "$release"
  fi
}

sources_debian_url() {
  local mirror="$1" base="${MIRROR_BASE[$1]:-}"
  [ -n "$base" ] || return 1
  if [ "$mirror" = "official" ]; then
    printf 'http://deb.debian.org/debian'
  else
    printf '%s/debian' "$base"
  fi
}

sources_debian_security_url() {
  local mirror="$1" base="${MIRROR_BASE[$1]:-}"
  [ -n "$base" ] || return 1
  if [ "$mirror" = "official" ]; then
    printf 'http://security.debian.org/debian-security'
  else
    printf '%s/debian-security' "$base"
  fi
}

# 生成 PVE 仓库（legacy .list）
sources_render_pve_list() {
  local mirror="$1" suite="$2" url
  url="$(sources_pve_url "$mirror")" || return 1
  cat <<EOF
# 由 pve-tools 生成：PVE 社区源（无订阅）
# 镜像：${MIRROR_NAME[$mirror]:-$mirror}
deb ${url} ${suite} pve-no-subscription
EOF
}

# 生成 PVE 仓库（deb822 .sources）
sources_render_pve_sources() {
  local mirror="$1" suite="$2" url
  url="$(sources_pve_url "$mirror")" || return 1
  cat <<EOF
# 由 pve-tools 生成：PVE 社区源（无订阅）
# 镜像：${MIRROR_NAME[$mirror]:-$mirror}
Types: deb
URIs: ${url}
Suites: ${suite}
Components: pve-no-subscription
EOF
}

sources_render_enterprise_list() {
  local suite="$1"
  cat <<EOF
# 由 pve-tools 生成：PVE 企业源（需有效订阅）
deb https://enterprise.proxmox.com/debian/pve ${suite} pve-enterprise
EOF
}

# 生成 Debian 仓库（legacy .list）
sources_render_debian_list() {
  local mirror="$1" suite="$2" comps url sec
  url="$(sources_debian_url "$mirror")" || return 1
  sec="$(sources_debian_security_url "$mirror")" || return 1
  comps="$(sources_components "$suite")"
  cat <<EOF
# 由 pve-tools 生成：Debian 系统源
# 镜像：${MIRROR_NAME[$mirror]:-$mirror}
deb ${url} ${suite} ${comps}
deb ${url} ${suite}-updates ${comps}
deb ${url} ${suite}-backports ${comps}
deb ${sec} ${suite}-security ${comps}
EOF
}

# 生成 Debian 仓库（deb822 .sources）
sources_render_debian_sources() {
  local mirror="$1" suite="$2" comps url sec
  url="$(sources_debian_url "$mirror")" || return 1
  sec="$(sources_debian_security_url "$mirror")" || return 1
  comps="$(sources_components "$suite")"
  cat <<EOF
# 由 pve-tools 生成：Debian 系统源
# 镜像：${MIRROR_NAME[$mirror]:-$mirror}
Types: deb
URIs: ${url}
Suites: ${suite} ${suite}-updates ${suite}-backports
Components: ${comps}

Types: deb
URIs: ${sec}
Suites: ${suite}-security
Components: ${comps}
EOF
}

sources_render_ceph_list() {
  local mirror="$1" suite="$2" release="$3" url
  url="$(sources_ceph_url "$mirror" "$release")" || return 1
  cat <<EOF
# 由 pve-tools 生成：Ceph ${release} 仓库
# 镜像：${MIRROR_NAME[$mirror]:-$mirror}
deb ${url} ${suite} main
EOF
}

sources_render_ceph_sources() {
  local mirror="$1" suite="$2" release="$3" url
  url="$(sources_ceph_url "$mirror" "$release")" || return 1
  cat <<EOF
# 由 pve-tools 生成：Ceph ${release} 仓库
# 镜像：${MIRROR_NAME[$mirror]:-$mirror}
Types: deb
URIs: ${url}
Suites: ${suite}
Components: main
EOF
}

# ---------------------------------------------------------------------------
# 路径与检测
# ---------------------------------------------------------------------------
sources_debian_deb822() {
  [ -f "$SOURCES_APT_DIR/debian.sources" ]
}

sources_pve_format() {
  # 以已有的 no-subscription 源文件为准；企业源文件不参与格式判断
  if [ -f "$SOURCES_APT_DIR/pve-no-subscription.sources" ]; then
    echo "sources"
  elif [ -f "$SOURCES_APT_DIR/pve-no-subscription.list" ]; then
    echo "list"
  elif sources_debian_deb822; then
    echo "sources"
  else
    echo "list"
  fi
}

sources_ceph_format() {
  if compgen -G "$SOURCES_APT_DIR/ceph*.sources" >/dev/null 2>&1; then echo "sources"; else echo "list"; fi
}

sources_default_ceph_release() {
  local v=""
  if have ceph; then
    # 形如：ceph version 18.2.4 (...) reef (stable)，取代号而不是末尾的 stable
    v="$(ceph --version 2>/dev/null | grep -oE '\b(pacific|quincy|reef|squid)\b' | head -n1)"
  fi
  if [ -z "$v" ]; then
    case "$(pve_major)" in
      7) v="pacific" ;;
      8) v="reef" ;;
      9) v="squid" ;;
      *) v="reef" ;;
    esac
  fi
  printf '%s' "$v"
}

# 去掉同名仓库的另一种格式，避免 APT 重复源告警
sources_drop_other_format() {
  local base="$1" keep="$2" f
  for f in "$SOURCES_APT_DIR/$base.list" "$SOURCES_APT_DIR/$base.sources"; do
    [ -f "$f" ] || continue
    [ "$f" = "$keep" ] && continue
    backup_file "$f" >/dev/null 2>&1 || true
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 移除重复源文件 %s\n' "$C_DIM" "$C_RESET" "$f" >&2
    else
      rm -f "$f"
      ok "移除重复源文件 $f"
    fi
  done
}

# 禁用企业源（改名保留，可恢复）
sources_disable_enterprise() {
  local f
  for f in "$SOURCES_APT_DIR"/pve-enterprise.list "$SOURCES_APT_DIR"/pve-enterprise.sources; do
    [ -f "$f" ] || continue
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 禁用企业源 %s\n' "$C_DIM" "$C_RESET" "$f" >&2
      continue
    fi
    backup_file "$f" >/dev/null 2>&1 || true
    mv -f "$f" "$f.disabled"
    ok "已禁用企业源：$f -> $f.disabled"
  done
}

# ---------------------------------------------------------------------------
# 应用源
# ---------------------------------------------------------------------------
sources_apply_pve() {
  local mirror="$1" suite fmt file
  suite="$(debian_codename)"
  fmt="$(sources_pve_format)"
  if [ "$fmt" = "sources" ]; then
    file="$SOURCES_APT_DIR/pve-no-subscription.sources"
    write_file "$file" "$(sources_render_pve_sources "$mirror" "$suite")" || return 1
    sources_drop_other_format "pve-no-subscription" "$file"
  else
    file="$SOURCES_APT_DIR/pve-no-subscription.list"
    write_file "$file" "$(sources_render_pve_list "$mirror" "$suite")" || return 1
    sources_drop_other_format "pve-no-subscription" "$file"
  fi
  sources_disable_enterprise
  state_set mirror "$mirror"
  state_set suite "$suite"
  ok "PVE 源已指向 ${MIRROR_NAME[$mirror]:-$mirror}（$suite）"
}

sources_apply_debian() {
  local mirror="$1" suite
  suite="$(debian_codename)"
  if sources_debian_deb822; then
    write_file "$SOURCES_APT_DIR/debian.sources" "$(sources_render_debian_sources "$mirror" "$suite")" || return 1
    # 清空旧式 sources.list 中的 deb 行，避免重复
    if [ -f "$SOURCES_LIST" ] && grep -qE '^[[:space:]]*deb[[:space:]]' "$SOURCES_LIST" 2>/dev/null; then
      backup_file "$SOURCES_LIST" >/dev/null 2>&1 || true
      write_file "$SOURCES_LIST" "# 由 pve-tools 接管：Debian 源已迁移至 debian.sources
" || return 1
    fi
  else
    write_file "$SOURCES_LIST" "$(sources_render_debian_list "$mirror" "$suite")" || return 1
  fi
  state_set debian_mirror "$mirror"
  ok "Debian 源已指向 ${MIRROR_NAME[$mirror]:-$mirror}（$suite）"
}

sources_apply_ceph() {
  local mirror="$1" release="${2:-}" suite fmt file
  [ -n "$release" ] || release="$(sources_default_ceph_release)"
  suite="$(debian_codename)"
  fmt="$(sources_ceph_format)"
  if [ "$fmt" = "sources" ]; then
    file="$SOURCES_APT_DIR/ceph.sources"
    write_file "$file" "$(sources_render_ceph_sources "$mirror" "$suite" "$release")" || return 1
    sources_drop_other_format "ceph" "$file"
  else
    file="$SOURCES_APT_DIR/ceph.list"
    write_file "$file" "$(sources_render_ceph_list "$mirror" "$suite" "$release")" || return 1
    sources_drop_other_format "ceph" "$file"
  fi
  state_set ceph_mirror "$mirror"
  state_set ceph_release "$release"
  ok "Ceph 源已指向 ${MIRROR_NAME[$mirror]:-$mirror}（$release / $suite）"
}

sources_apt_refresh() {
  if ((PT_OFFLINE)); then
    warn "离线模式，跳过 apt update"
    return 0
  fi
  if ((PT_DRY_RUN)); then
    printf '  %s[dry-run]%s apt-get update\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi
  ui_step "刷新软件包索引"
  if apt_update; then
    ok "软件包索引更新成功"
    return 0
  fi
  error "apt update 失败：请检查网络与镜像可用性，或执行 pve-tools sources restore 回滚"
  return 1
}

# ---------------------------------------------------------------------------
# 状态
# ---------------------------------------------------------------------------
sources_file_summary() {
  local f="$1"
  [ -f "$f" ] || return 1
  grep -hE '^[[:space:]]*(deb|URIs:|Suites:|Components:)' "$f" 2>/dev/null | head -n 6
}

sources_status() {
  local pve_fmt ceph_fmt
  pve_fmt="$(sources_pve_format)"
  ceph_fmt="$(sources_ceph_format)"
  local pve_file="$SOURCES_APT_DIR/pve-no-subscription.$pve_fmt"
  if [ "$pve_fmt" = "sources" ]; then pve_file="$SOURCES_APT_DIR/pve-no-subscription.sources"; else pve_file="$SOURCES_APT_DIR/pve-no-subscription.list"; fi
  local deb_file
  if sources_debian_deb822; then deb_file="$SOURCES_APT_DIR/debian.sources"; else deb_file="$SOURCES_LIST"; fi
  local ceph_file="$SOURCES_APT_DIR/ceph.$ceph_fmt"

  if ((PT_JSON)); then
    local nag="false"
    [ -f "$SOURCES_NAG_JS" ] && ! grep -qF "$SOURCES_NAG_TOKEN" "$SOURCES_NAG_JS" 2>/dev/null && nag="true"
    printf '{"pve":{"file":"%s","exists":%s,"mirror":"%s","content":"%s"},' \
      "$(json_escape "$pve_file")" "$([ -f "$pve_file" ] && echo true || echo false)" \
      "$(json_escape "$(state_get mirror official)")" "$(json_escape "$(sources_file_summary "$pve_file" 2>/dev/null | tr '\n' ' ')")"
    printf '"debian":{"file":"%s","exists":%s,"mirror":"%s"},' \
      "$(json_escape "$deb_file")" "$([ -f "$deb_file" ] && echo true || echo false)" \
      "$(json_escape "$(state_get debian_mirror official)")"
    printf '"ceph":{"file":"%s","exists":%s,"release":"%s"},' \
      "$(json_escape "$ceph_file")" "$([ -f "$ceph_file" ] && echo true || echo false)" \
      "$(json_escape "$(state_get ceph_release "$(sources_default_ceph_release)")")"
    printf '"nag_removed":%s,"suite":"%s","enterprise_present":%s}\n' \
      "$nag" "$(debian_codename)" "$([ -f "$SOURCES_APT_DIR/pve-enterprise.list" ] || [ -f "$SOURCES_APT_DIR/pve-enterprise.sources" ] && echo true || echo false)"
    return 0
  fi

  ui_section "当前软件源"
  printf '  %-12s %s\n' "Debian" "$(debian_codename) ($(debian_version_id)) · PVE $(pve_major).x"
  printf '  %-12s %s\n' "PVE 源" "$pve_file"
  if [ -f "$pve_file" ]; then
    sources_file_summary "$pve_file" | sed 's/^/      /'
  elif [ -f "$SOURCES_APT_DIR/pve-enterprise.list" ] || [ -f "$SOURCES_APT_DIR/pve-enterprise.sources" ]; then
    printf '      %s未配置社区源（当前仅企业源，需要有效订阅）%s\n' "$C_YELLOW" "$C_RESET"
  else
    printf '      %s未配置（无法接收 PVE 更新；可执行：pve-tools sources set <镜像>）%s\n' "$C_YELLOW" "$C_RESET"
  fi
  printf '  %-12s %s\n' "Debian 源" "$deb_file"
  if [ -f "$deb_file" ]; then
    sources_file_summary "$deb_file" | head -n 4 | sed 's/^/      /'
  fi
  if [ -f "$ceph_file" ]; then
    printf '  %-12s %s\n' "Ceph 源" "$ceph_file"
    sources_file_summary "$ceph_file" | sed 's/^/      /'
  fi
  if [ -f "$SOURCES_APT_DIR/pve-enterprise.list" ] || [ -f "$SOURCES_APT_DIR/pve-enterprise.sources" ]; then
    printf '  %-12s %s\n' "企业源" "存在（可执行 sources set 自动禁用）"
  fi
  if [ -f "$SOURCES_NAG_JS" ]; then
    if grep -qF "$SOURCES_NAG_TOKEN" "$SOURCES_NAG_JS" 2>/dev/null; then
      printf '  %-12s %s\n' "订阅弹窗" "未移除"
    else
      printf '  %-12s %s\n' "订阅弹窗" "已移除"
    fi
  fi
}

sources_show_files() {
  local pve_fmt f
  pve_fmt="$(sources_pve_format)"
  for f in "$SOURCES_APT_DIR/pve-no-subscription.$pve_fmt" "$SOURCES_APT_DIR/debian.sources" "$SOURCES_LIST" \
    "$SOURCES_APT_DIR/ceph.list" "$SOURCES_APT_DIR/ceph.sources"; do
    [ -f "$f" ] || continue
    ui_section "$f"
    sed 's/^/  /' "$f" | head -n 40
  done
}

# ---------------------------------------------------------------------------
# 换源入口
# ---------------------------------------------------------------------------
sources_pick_mirror() {
  local -a specs=()
  local m
  for m in "${SOURCES_MIRROR_ORDER[@]}"; do
    specs+=("$m|${MIRROR_NAME[$m]}  ($(printf '%s' "${MIRROR_BASE[$m]}" | sed 's#https\?://##'))")
  done
  menu_choice "选择镜像站" "${specs[@]}"
  PICKED_MIRROR="$MENU_KEY"
}

sources_set() {
  local mirror="" mode="all" ceph_release="" do_update=1
  while (( $# )); do
    case "$1" in
      --pve-only) mode="pve" ;;
      --debian-only) mode="debian" ;;
      --ceph) shift; ceph_release="${1:-}" ;;
      --no-update) do_update=0 ;;
      -*) die "未知参数：$1" ;;
      *) mirror="$1" ;;
    esac
    shift
  done
  if [ -z "$mirror" ]; then
    if is_tty; then
      sources_pick_mirror
      mirror="$PICKED_MIRROR"
      [ "$mirror" = "q" ] && return 0
    else
      die "请指定镜像站：pve-tools sources set <${SOURCES_MIRROR_ORDER[*]}>"
    fi
  fi
  if [ -z "${MIRROR_BASE[$mirror]:-}" ]; then
    die "未知镜像站：$mirror（可选：${SOURCES_MIRROR_ORDER[*]}）"
  fi

  ui_section "换源计划"
  ui_kv "镜像" "${MIRROR_NAME[$mirror]}"
  ui_kv "范围" "$mode"
  ui_kv "系统" "$(debian_codename) / PVE $(pve_major).x"
  [ -n "$ceph_release" ] && ui_kv "Ceph" "$ceph_release"
  if ! confirm "确认换源？将自动备份现有源文件" y; then
    info "已取消"
    return 1
  fi

  local rc=0
  case "$mode" in
    pve) sources_apply_pve "$mirror" || rc=1 ;;
    debian) sources_apply_debian "$mirror" || rc=1 ;;
    all)
      sources_apply_pve "$mirror" || rc=1
      sources_apply_debian "$mirror" || rc=1
      ;;
  esac
  [ -n "$ceph_release" ] && { sources_apply_ceph "$mirror" "$ceph_release" || rc=1; }
  ((rc == 0)) || return 1
  audit "sources set mirror=$mirror mode=$mode ceph=${ceph_release:-}"

  if ((do_update)); then
    if ((PT_ASSUME_YES)) || confirm "立即执行 apt update 验证源可用性？" y; then
      sources_apt_refresh || return 1
    fi
  fi
  ok "换源完成"
}

sources_restore() {
  local latest="" m run_dir path dest apt_root src_glob
  apt_root="$(pt_path /etc/apt)"
  src_glob="$apt_root/sources.list"
  # 只选择包含 apt 源变更的运行记录，避免误恢复配置/证书等其他变更
  while IFS= read -r m; do
    if grep -qF "$src_glob" "$m" 2>/dev/null; then
      latest="$m"
      break
    fi
    if [ -f "$(dirname "$m")/created.tsv" ] && grep -qF "$src_glob" "$(dirname "$m")/created.tsv" 2>/dev/null; then
      latest="$m"
      break
    fi
  done < <(ls -1d "$PT_BACKUPDIR"/*/manifest.tsv 2>/dev/null | sort -r)
  if [ -z "$latest" ]; then
    error "没有与软件源相关的备份"
    return 1
  fi
  run_dir="$(dirname "$latest")"
  ui_section "最近一次软件源变更备份"
  awk -F'\t' -v r="$src_glob" 'index($2, r) == 1 {printf "  %s  <-  %s\n", $2, $3}' "$latest"
  if [ -f "$run_dir/created.tsv" ] && grep -qF "$src_glob" "$run_dir/created.tsv" 2>/dev/null; then
    ui_note "以下新建文件将被移除："
    grep -F "$src_glob" "$run_dir/created.tsv" | sed 's/^/  /'
  fi
  if ! confirm "恢复这些文件？" n; then return 0; fi

  while IFS=$'\t' read -r _ path dest; do
    [ -n "${path:-}" ] || continue
    if [ ! -f "$dest" ]; then
      warn "备份文件缺失，跳过：$path"
      continue
    fi
    if [ -e "$path" ]; then backup_file "$path" >/dev/null 2>&1 || true; fi
    if cp -a "$dest" "$path" 2>/dev/null; then
      ok "已恢复 $path"
    else
      error "恢复失败：$path"
    fi
  done < <(awk -F'\t' -v r="$src_glob" 'index($2, r) == 1' "$latest")

  # 删除本次运行新建的 apt 相关文件（如新写入的 pve-no-subscription.sources）
  if [ -f "$run_dir/created.tsv" ]; then
    while IFS= read -r path; do
      case "$path" in
        "$src_glob"*)
          if [ -e "$path" ]; then
            rm -f "$path" && ok "已移除新建文件 $path"
          fi
          ;;
      esac
    done <"$run_dir/created.tsv"
  fi
  sources_apt_refresh || true
  ok "软件源恢复完成"
}

sources_check() {
  if ((PT_OFFLINE)); then die "离线模式下无法检查源"; fi
  ui_section "源可用性检查"
  sources_apt_refresh || return 1
  local upgradable
  upgradable="$(apt list --upgradable 2>/dev/null | grep -c upgradable || true)"
  ok "APT 索引正常，可升级软件包：${upgradable} 个"
}

# ---------------------------------------------------------------------------
# LXC 模板源（APLInfo）
# ---------------------------------------------------------------------------
sources_aplinfo_file() { printf '%s' "$(pt_path /usr/share/perl5/PVE/APLInfo.pm)"; }

sources_lxc_url() {
  local f
  f="$(sources_aplinfo_file)"
  [ -f "$f" ] || return 1
  grep -oE 'https?://[^"'"'"']+/images' "$f" 2>/dev/null | head -n1
}

sources_lxc_set() {
  local url="${1:-}" f cur
  f="$(sources_aplinfo_file)"
  if [ ! -f "$f" ]; then
    error "未找到 $f，可能不是 PVE 节点"
    return 1
  fi
  cur="$(sources_lxc_url)"
  if [ -z "$url" ]; then
    url="$(prompt_text "LXC 模板源 URL（以 /images 结尾）" "${cur:-http://download.proxmox.com/images}")"
  fi
  case "$url" in
    http://* | https://*) ;;
    *) die "URL 必须以 http:// 或 https:// 开头" ;;
  esac
  if ! confirm "将 LXC 模板源改为 $url？" y; then return 0; fi
  backup_file "$f" >/dev/null || true
  if [ -n "$cur" ]; then
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 替换 %s -> %s\n' "$C_DIM" "$C_RESET" "$cur" "$url" >&2
    else
      # 转义 sed 替换串中的特殊字符
      local cur_sed url_sed
      cur_sed="${cur//\\/\\\\}"
      cur_sed="${cur_sed//|/\\|}"
      cur_sed="${cur_sed//&/\\&}"
      url_sed="${url//\\/\\\\}"
      url_sed="${url_sed//|/\\|}"
      url_sed="${url_sed//&/\\&}"
      sed -i "s|${cur_sed}|${url_sed}|g" "$f"
    fi
  else
    warn "未能自动定位当前模板源，请手动编辑 $f"
    return 1
  fi
  state_set lxc_url "$url"
  ok "LXC 模板源已更新（执行 pveam update 生效）"
  audit "sources lxc url=$url"
}

# ---------------------------------------------------------------------------
# 订阅弹窗
# ---------------------------------------------------------------------------
sources_nag_status() {
  if [ ! -f "$SOURCES_NAG_JS" ]; then
    printf 'unknown'
    return 0
  fi
  if grep -qF "$SOURCES_NAG_TOKEN" "$SOURCES_NAG_JS" 2>/dev/null; then
    printf 'present'
  else
    printf 'removed'
  fi
}

sources_nag_hook_script() { printf '%s' "$(pt_path /usr/local/lib/pve-tools/nag-refresh.sh)"; }

sources_nag_hook_install() {
  local hook aptconf
  hook="$(sources_nag_hook_script)"
  aptconf="$(pt_path /etc/apt/apt.conf.d/99pve-tools-nag)"
  write_file "$hook" "#!/bin/sh
# pve-tools: 在 pve-manager 升级后自动重新应用订阅弹窗补丁
F=/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js
[ -f \"\$F\" ] || exit 0
if grep -qF \"data.status.toLowerCase() !== 'active'\" \"\$F\"; then
  sed -i \"s/data.status.toLowerCase() !== 'active'/false/g\" \"\$F\"
  systemctl try-restart pveproxy.service >/dev/null 2>&1 || true
fi
exit 0
" 755 || return 1
  write_file "$aptconf" "# pve-tools: 订阅弹窗补丁自动重放
DPkg::Post-Invoke { \"/usr/local/lib/pve-tools/nag-refresh.sh || true\"; };
" || return 1
  ok "已安装自动重放钩子（升级 pve-manager 后自动生效）"
}

sources_nag_hook_remove() {
  local hook aptconf
  hook="$(sources_nag_hook_script)"
  aptconf="$(pt_path /etc/apt/apt.conf.d/99pve-tools-nag)"
  [ -f "$aptconf" ] && { backup_file "$aptconf" >/dev/null || true; rm -f "$aptconf"; ok "已移除 APT 钩子"; }
  [ -f "$hook" ] && { rm -f "$hook"; ok "已移除重放脚本"; }
}

sources_nag_apply() {
  local rc=0
  if [ ! -f "$SOURCES_NAG_JS" ]; then
    error "未找到 $SOURCES_NAG_JS（PVE 未安装 Web 组件？）"
    return 1
  fi
  if ! grep -qF "$SOURCES_NAG_TOKEN" "$SOURCES_NAG_JS" 2>/dev/null; then
    ok "订阅弹窗补丁已存在，无需重复应用"
  else
    local before after
    before="$(grep -cF "$SOURCES_NAG_TOKEN" "$SOURCES_NAG_JS" 2>/dev/null || true)"
    if ((PT_DRY_RUN)); then
      printf '  %s[dry-run]%s 替换 %s 处订阅弹窗判断\n' "$C_DIM" "$C_RESET" "$before" >&2
    else
      backup_file "$SOURCES_NAG_JS" >/dev/null || true
      sed -i "s|${SOURCES_NAG_TOKEN}|false|g" "$SOURCES_NAG_JS"
      after="$(grep -cF "$SOURCES_NAG_TOKEN" "$SOURCES_NAG_JS" 2>/dev/null || true)"
      if [ "$after" != "0" ]; then
        error "补丁未完全生效（剩余 $after 处），已保留备份"
        rc=1
      else
        ok "已移除订阅弹窗判断（$before 处）"
      fi
    fi
  fi
  sources_disable_enterprise || true
  if ((PT_DRY_RUN == 0)) && have systemctl; then
    if confirm "重启 pveproxy 使补丁立即生效？" y; then
      run systemctl restart pveproxy.service || rc=1
    else
      info "稍后可手动执行：systemctl restart pveproxy"
    fi
  fi
  if ((rc == 0)) && ((PT_DRY_RUN == 0)); then
    if confirm "安装自动重放钩子，避免升级后弹窗恢复？" y; then
      sources_nag_hook_install || true
    fi
  fi
  audit "sources nag apply rc=$rc"
  return "$rc"
}

sources_nag_remove_hook() {
  sources_nag_hook_remove
}

# ---------------------------------------------------------------------------
# 交互菜单
# ---------------------------------------------------------------------------
module_sources_menu() {
  local choice
  while :; do
    ui_clear
    ui_banner
    ui_kv "镜像" "$(state_get mirror "未设置")"
    ui_kv "系统" "$(debian_codename) / PVE $(pve_major).x"
    ui_kv "订阅弹窗" "$(sources_nag_status)"
    menu_choice "软件源管理" \
      "1|查看当前源状态" \
      "2|一键换源（PVE + Debian）" \
      "3|仅更换 PVE 源" \
      "4|仅更换 Debian 源" \
      "5|配置 Ceph 源" \
      "6|配置 LXC 模板源" \
      "7|移除订阅弹窗（可持久化）" \
      "8|刷新索引并检查更新" \
      "9|查看源文件内容" \
      "10|恢复源文件备份"
    choice="$MENU_KEY"
    case "$choice" in
      1) sources_status; pause_enter ;;
      2)
        sources_pick_mirror
        [ "$PICKED_MIRROR" = "q" ] && continue
        sources_set "$PICKED_MIRROR"
        pause_enter
        ;;
      3)
        sources_pick_mirror
        [ "$PICKED_MIRROR" = "q" ] && continue
        sources_set "$PICKED_MIRROR" --pve-only
        pause_enter
        ;;
      4)
        sources_pick_mirror
        [ "$PICKED_MIRROR" = "q" ] && continue
        sources_set "$PICKED_MIRROR" --debian-only
        pause_enter
        ;;
      5)
        sources_pick_mirror
        [ "$PICKED_MIRROR" = "q" ] && continue
        local rel
        rel="$(prompt_text "Ceph 版本（pacific/quincy/reef/squid）" "$(sources_default_ceph_release)")"
        sources_apply_ceph "$PICKED_MIRROR" "$rel" && sources_apt_refresh
        pause_enter
        ;;
      6) sources_lxc_set; pause_enter ;;
      7) sources_nag_apply; pause_enter ;;
      8) sources_check; pause_enter ;;
      9) sources_show_files; pause_enter ;;
      10) sources_restore; pause_enter ;;
      q | Q) return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
module_sources_run() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    status | show) sources_status ;;
    files) sources_show_files ;;
    set) sources_set "$@" ;;
    pve) sources_set "${1:?镜像站}" --pve-only --no-update; sources_apt_refresh ;;
    debian) sources_set "${1:?镜像站}" --debian-only --no-update; sources_apt_refresh ;;
    ceph)
      local mirror="${1:-tuna}" rel="${2:-}"
      [ -n "${MIRROR_BASE[$mirror]:-}" ] || die "未知镜像站：$mirror"
      sources_apply_ceph "$mirror" "$rel" || return 1
      sources_apt_refresh
      ;;
    lxc) sources_lxc_set "${1:-}" ;;
    nag | remove-subscription)
      sources_nag_apply
      ;;
    nag-hook)
      case "${1:-install}" in
        install) sources_nag_hook_install ;;
        remove) sources_nag_hook_remove ;;
        *) die "用法：nag-hook install|remove" ;;
      esac
      ;;
    check) sources_check ;;
    restore) sources_restore ;;
    mirrors) printf '%s\n' "${SOURCES_MIRROR_ORDER[@]}" ;;
    *)
      cat <<EOF
用法：pve-tools sources <动作>

  status                查看当前源状态（--json 可用）
  set <镜像> [选项]      一键换源（PVE + Debian）
  pve <镜像>            仅换 PVE 源
  debian <镜像>         仅换 Debian 源
  ceph <镜像> [版本]    配置 Ceph 源
  lxc [URL]             配置 LXC 模板源
  nag                   移除订阅弹窗（并禁用企业源）
  nag-hook install|remove  安装/移除升级后自动重放钩子
  check                 刷新索引并检查更新
  restore               恢复最近一次备份
  mirrors               列出支持的镜像站

镜像站：${SOURCES_MIRROR_ORDER[*]}
EOF
      return 2
      ;;
  esac
}

# 后台联网校验（供 TUI 显示）暂未使用
