#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_modules.sh — 子模块冒烟测试
# 目标：在模拟 PVE 环境下调用只读入口，捕获未绑定变量、命令缺失、JSON 非法等集成问题。
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_setup() {
  mock pvesm 'case "$1" in
  status) printf "Name             Type     Status           Total            Used       Available        %%\n";
          printf "local             dir     active        1000000          400000         600000   40.00%%\n";
          printf "local-lvm     lvmthin     active        2000000         1000000         1000000   50.00%%\n" ;;
  list) echo "local dir"; echo "local-lvm lvmthin" ;;
  add|remove) exit 0 ;;
esac'
  mock qm 'case "$1" in
  list) printf "      VMID NAME       STATUS     MEM(MB)    BOOTDISK(GB) PID\n";
        echo "       100 web01      running    2048              32.00 1234";
        echo "       101 db01       stopped    4096              64.00 0" ;;
  status) case "${2:-}" in 100|101) echo "status: running"; exit 0 ;; *) echo "status: stopped"; exit 1 ;; esac ;;
  config) printf "agent: 1\ncores: 2\nmemory: 2048\nscsi0: local-lvm:vm-100-disk-0,size=32G\nnet0: virtio=AA:BB:CC:DD:EE:FF,bridge=vmbr0\n" ;;
  listsnapshot) echo "current"; exit 0 ;;
  shutdown|stop|start|reboot|unlock|template|resize|clone|migrate|set|snapshot|delsnapshot|rollback) exit 0 ;;
esac'
  mock pct 'case "$1" in
  list) printf "VMID       Status     Lock         Name\n";
        echo "200        running                 ct200" ;;
  status) case "${2:-}" in 200) echo "status: running"; exit 0 ;; *) exit 1 ;; esac ;;
  config) printf "cores: 1\nmemory: 512\nrootfs: local-lvm:vm-200-disk-0,size=8G\n" ;;
  *) exit 0 ;;
esac'
  mock fail2ban-client 'case "$1" in
  status) echo "Status"; echo "|- Number of jail:	1"; exit 0 ;;
  *) exit 0 ;;
esac'
  mock sshd 'exit 0'
  mock timedatectl 'echo "yes"; exit 0'
  mock lastb 'exit 0'
  mock ss 'echo "Total: 0"; exit 0'
  mock conntrack 'exit 0'
  mock iostat 'exit 0'
  mock vmstat 'exit 0'
  mock pveperf 'echo "CPU BOGOMIPS: 10000"; exit 0'
  mock fstrim 'exit 0'
  mock vzdump 'exit 0'
  mock ip 'echo "lo UNKNOWN 127.0.0.1/8"; echo "vmbr0 UP 192.168.1.10/24"; exit 0'
  mock bridge 'exit 0'
  mock pve-firewall 'exit 0'
  mock pvesh 'echo "[{\"id\":\"qemu/100\",\"name\":\"web01\",\"status\":\"running\",\"maxmem\":2147483648,\"maxdisk\":34359738368,\"uptime\":3600,\"node\":\"pve1\",\"template\":0},{\"id\":\"lxc/200\",\"name\":\"ct200\",\"status\":\"running\",\"maxmem\":536870912,\"maxdisk\":8589934592,\"uptime\":1800,\"node\":\"pve1\",\"template\":0}]"'
  mkdir -p "$PVE_TOOLS_ROOT/etc/pve" "$PVE_TOOLS_ROOT/etc/ssh" "$T_TMP/dump"
  cat >"$PVE_TOOLS_ROOT/etc/pve/storage.cfg" <<'EOF'
dir: local
	path /var/lib/vz
	content iso,vztmpl,backup

lvmthin: local-lvm
	thinpool data
	vgname pve
	content images,rootdir
EOF
  printf 'PermitRootLogin yes\nPasswordAuthentication yes\nPort 22\n' >"$PVE_TOOLS_ROOT/etc/ssh/sshd_config"
  cfg_set backup_dir "$T_TMP/dump"
  : >"$T_TMP/dump/vzdump-qemu-100-2024_01_01-00_00_00.vma.zst"
  : >"$T_TMP/dump/vzdump-lxc-200-2024_01_02-00_00_00.tar.zst"
  # shellcheck source=../modules/storage.sh
  source "$PROJECT_ROOT/modules/storage.sh"
  # shellcheck source=../modules/guest.sh
  source "$PROJECT_ROOT/modules/guest.sh"
  # shellcheck source=../modules/backup.sh
  source "$PROJECT_ROOT/modules/backup.sh"
  # shellcheck source=../modules/monitor.sh
  source "$PROJECT_ROOT/modules/monitor.sh"
  # shellcheck source=../modules/security.sh
  source "$PROJECT_ROOT/modules/security.sh"
  # shellcheck source=../modules/maintenance.sh
  source "$PROJECT_ROOT/modules/maintenance.sh"
  # shellcheck source=../modules/tools.sh
  source "$PROJECT_ROOT/modules/tools.sh"
  # shellcheck source=../modules/config.sh
  source "$PROJECT_ROOT/modules/config.sh"
  # shellcheck source=../modules/sources.sh
  source "$PROJECT_ROOT/modules/sources.sh"
  # shellcheck source=../modules/optimize.sh
  source "$PROJECT_ROOT/modules/optimize.sh"
  # shellcheck source=../modules/passthrough.sh
  source "$PROJECT_ROOT/modules/passthrough.sh"
  # shellcheck source=../modules/network.sh
  source "$PROJECT_ROOT/modules/network.sh"
  # shellcheck source=../modules/health.sh
  source "$PROJECT_ROOT/modules/health.sh"
}

# 执行并捕获致命错误；返回 0 表示没有 shell 级错误
run_soft() {
  local name="$1"
  shift
  local out rc
  out="$("$@" 2>&1)"
  rc=$?
  if printf '%s' "$out" | grep -qE 'unbound variable|syntax error|command not found'; then
    T_FAIL=$((T_FAIL + 1))
    printf '    ✗ %s 出现运行时错误（rc=%s）\n%s\n' "$name" "$rc" "$(printf '%s' "$out" | head -n 8)" >&2
    return 1
  fi
  RUN_OUT="$out"
  RUN_RC="$rc"
  return 0
}

test_storage_status() {
  run_soft storage_status storage_status || return
  assert_eq "0" "$RUN_RC" "storage status 退出码"
  assert_contains "$RUN_OUT" "local-lvm" "包含存储名"
}

test_storage_json() {
  PT_JSON=1 run_soft storage_status storage_status || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  assert_json "$RUN_OUT" "storage status JSON"
  assert_contains "$RUN_OUT" '"storages"' "JSON 结构"
}

test_guest_list() {
  run_soft guest_list guest_list || return
  assert_eq "0" "$RUN_RC" "guest list 退出码"
  assert_contains "$RUN_OUT" "100" "包含 VM 100"
  assert_contains "$RUN_OUT" "200" "包含 CT 200"
}

test_guest_json() {
  PT_JSON=1 run_soft guest_list guest_list || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  assert_json "$RUN_OUT" "guest list JSON"
}

test_backup_list() {
  run_soft backup_list backup_list || return
  assert_eq "0" "$RUN_RC" "backup list 退出码"
  assert_contains "$RUN_OUT" "100" "列出备份"
}

test_backup_json() {
  PT_JSON=1 run_soft backup_list backup_list || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  assert_json "$RUN_OUT" "backup list JSON"
}

test_security_json() {
  PT_JSON=1 run_soft sec_status sec_status || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  assert_json "$RUN_OUT" "security status JSON"
}

test_tools_arc_json() {
  PT_JSON=1 run_soft tools_arc tools_arc || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  if [ "$RUN_RC" -eq 0 ]; then
    assert_json "$RUN_OUT" "tools arc JSON"
  fi
}

test_unknown_action_usage() {
  local m rc
  for m in storage guest backup monitor security maintenance tools config; do
    "module_${m}_run" __no_such_action >/dev/null 2>&1
    rc=$?
    assert_eq "2" "$rc" "模块 $m 未知动作返回 2"
  done
}

test_menus_quit_cleanly() {
  local m err rc
  err="$T_TMP/menu-err.log"
  for m in storage guest backup monitor security maintenance tools config; do
    : >"$err"
    printf 'q\n' | "module_${m}_menu" >/dev/null 2>"$err"
    rc=$?
    assert_eq "0" "$rc" "模块 $m 菜单可正常退出"
    if grep -qE 'unbound variable|command not found' "$err"; then
      T_FAIL=$((T_FAIL + 1))
      printf '    ✗ 模块 %s 菜单出现运行时错误：%s\n' "$m" "$(head -n 3 "$err")" >&2
    fi
  done
}

test_monitor_status() {
  run_soft monitor_status monitor_status || return
  assert_eq "0" "$RUN_RC" "monitor status 退出码"
}

test_monitor_json() {
  PT_JSON=1 run_soft monitor_status monitor_status || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  assert_json "$RUN_OUT" "monitor status JSON"
}

test_security_status() {
  run_soft sec_status sec_status || return
  assert_eq "0" "$RUN_RC" "security status 退出码"
}

test_maintenance_upgradable() {
  run_soft maint_upgradable maint_upgradable || return
  assert_eq "0" "$RUN_RC" "maintenance upgradable 退出码"
}

test_tools_arc() {
  run_soft tools_arc tools_arc || return
}

test_config_show() {
  PT_JSON=1 run_soft config_show config_show || {
    PT_JSON=0
    return
  }
  PT_JSON=0
  assert_json "$RUN_OUT" "config show JSON"
}

# 只读入口批量冒烟：只关心是否有 shell 级错误，不强制退出码
test_readonly_actions() {
  local fn
  for fn in storage_status storage_usage storage_disks guest_list backup_list backup_age \
    monitor_status monitor_threshold_show sec_status sec_ssh_status maint_upgradable \
    maint_kernel_list maint_cert_info maint_reboot_required maint_cluster_status \
    tools_thermal tools_sockets tools_arc config_show config_paths \
    sources_status optimize_status passthrough_status net_status health_report; do
    run_soft "$fn" "$fn" || true
  done
  run_soft "guest_status" guest_status 100 || true
  assert_eq "0" "0" "只读入口冒烟完成"
}

# 配置模块写 state 键后，sources 模块应能读到同一份状态
test_config_state_integration() {
  PT_ASSUME_YES=1
  module_config_run set mirror nju >/dev/null 2>&1
  assert_eq "nju" "$(state_get mirror)" "config set 写入 state.conf"
  assert_file_contains "$PT_STATE" "mirror=nju" "状态文件内容"
  local out
  PT_JSON=1 out="$(sources_status)"
  PT_JSON=0
  assert_contains "$out" '"mirror":"nju"' "sources 读到 config 写入的镜像"
  # monitor_* 必须落到 monitor.conf（去掉前缀），monitor 模块才能读到
  PT_ASSUME_YES=1
  module_config_run set monitor_cpu_warn 77 >/dev/null 2>&1
  assert_eq "77" "$(mon_get cpu_warn)" "monitor_ 前缀映射到 monitor.conf"
  # 普通键落到 config.conf
  module_config_run set backup_dir "$T_TMP/dump2" >/dev/null 2>&1
  assert_eq "$T_TMP/dump2" "$(cfg_get backup_dir)" "普通键写入 config.conf"
}

# 变更备份清理：保留最近 N 份，其余只有超期才删
test_config_backup_clean() {
  local bdir="$T_TMP/backups-clean" old_bdir="$PT_BACKUPDIR"
  mkdir -p "$bdir/20200101-000000-1/1" "$bdir/20200102-000000-1/1" "$bdir/20200103-000000-1/1"
  : >"$bdir/20200101-000000-1/1/f"
  touch -d '60 days ago' "$bdir/20200101-000000-1"
  touch -d '60 days ago' "$bdir/20200102-000000-1"
  PT_BACKUPDIR="$bdir"
  PT_ASSUME_YES=1
  config_backup_clean --days 30 --keep 2 >/dev/null 2>&1
  PT_BACKUPDIR="$old_bdir"
  assert_file_absent "$bdir/20200101-000000-1" "超期且不在保留份数内应删除"
  assert_dir_exists "$bdir/20200102-000000-1" "超期但在最近 2 份内应保留"
  assert_dir_exists "$bdir/20200103-000000-1" "最近一份应保留"
}

test_config_backup_clean_dry_run() {
  local bdir="$T_TMP/backups-dry" old_bdir="$PT_BACKUPDIR"
  mkdir -p "$bdir/20200101-000000-1/1" "$bdir/20200102-000000-1/1"
  touch -d '60 days ago' "$bdir/20200101-000000-1"
  PT_BACKUPDIR="$bdir"
  PT_ASSUME_YES=1
  PT_DRY_RUN=1
  config_backup_clean --days 1 --keep 1 >/dev/null 2>&1
  PT_DRY_RUN=0
  PT_BACKUPDIR="$old_bdir"
  assert_dir_exists "$bdir/20200101-000000-1" "dry-run 不删除备份"
}

# gh_proxy：可持久化，环境变量优先；非法值拒绝
test_config_gh_proxy() {
  PT_ASSUME_YES=1
  module_config_run set gh_proxy https://ghfast.top/ >/dev/null 2>&1
  assert_eq "https://ghfast.top/" "$(config_gh_proxy)" "config gh_proxy 可读"
  local got
  got="$(PVE_TOOLS_GH_PROXY=https://env.example/ config_gh_proxy)"
  assert_eq "https://env.example/" "$got" "环境变量优先于配置"
  module_config_run set gh_proxy abc >/dev/null 2>&1
  assert_eq "2" "$?" "非法 gh_proxy 被拒绝"
  assert_eq "https://ghfast.top/" "$(config_gh_proxy)" "非法值不覆盖原值"
}

# 查询类动作在 --json 下必须输出合法 JSON
test_query_json_outputs() {
  local fn
  for fn in monitor_alert_list monitor_timer_status sec_scan sec_ssh_status \
    maint_kernel_list maint_cert_info maint_cluster_status storage_usage config_paths \
    sources_status optimize_status passthrough_status net_status; do
    PT_JSON=1 run_soft "$fn" "$fn" || {
      PT_JSON=0
      continue
    }
    PT_JSON=0
    # 环境不满足时函数会以非 0 返回并只打印错误，不强制要求 JSON
    if [ "$RUN_RC" -eq 0 ] && [[ "$RUN_OUT" == \{* || "$RUN_OUT" == \[* ]]; then
      assert_json "$RUN_OUT" "$fn JSON 合法"
    fi
  done
}

# CLI 分派：module_<name>_run 的常用动作能正确调用到实现
test_cli_dispatch_known_actions() {
  local spec m action
  for spec in "storage status" "guest list" "backup list" "monitor status" \
    "security status" "maintenance upgradable" "tools arc" "config show" \
    "sources status" "optimize status" "passthrough status" "network status" \
    "health summary"; do
    m="${spec%% *}"
    action="${spec#* }"
    run_soft "module_${m}_run ${action}" "module_${m}_run" "$action" || true
  done
  assert_eq "0" "0" "CLI 分派冒烟完成"
}

# storage add 的参数解析与预览（dry-run，不落盘）
test_storage_add_dry_run() {
  PT_ASSUME_YES=1 PT_DRY_RUN=1
  run_soft "storage_add nfs" storage_add nfs audit-test --server 10.0.0.5 --export /data --content backup || true
  PT_DRY_RUN=0 PT_ASSUME_YES=0
  assert_not_contains "$RUN_OUT" "unbound variable" "storage add 无未绑定变量"
}

# 变更类入口的 dry-run 冒烟：不得写盘，也不得出现未绑定变量
test_mutation_dry_runs() {
  local rc
  PT_ASSUME_YES=1 PT_DRY_RUN=1
  run_soft "guest_start" guest_start 100 || true
  run_soft "guest_stop" guest_stop 100 || true
  run_soft "guest_snapshot_create" guest_snapshot_create 100 snap1 || true
  run_soft "guest_clone" guest_clone 100 300 --name copy --full || true
  run_soft "backup_job_add" backup_job_add testjob all local --keep 3 || true
  run_soft "backup_run" backup_run 100 || true
  run_soft "sec_ssh_harden" sec_ssh_harden --keep-password || true
  run_soft "net_bridge_add" net_bridge_add drybr --ports eth9 || true
  run_soft "monitor_threshold_set" monitor_threshold_set cpu 80 || true
  run_soft "monitor_alert_add" monitor_alert_add webhook https://example.com/hook || true
  run_soft "maint_cleanup" maint_cleanup || true
  PT_DRY_RUN=0 PT_ASSUME_YES=0
  rc=0
  assert_eq "0" "$rc" "dry-run 变更入口冒烟完成"
}

test_config_version_parse() {
  local f="$T_TMP/fake-pve-tools"
  printf 'PT_VERSION="2.3.4"\n' >"$f"
  assert_eq "2.3.4" "$(config_parse_version "$f")" "解析版本号"
}

test_config_update_check() {
  local remote="$T_TMP/remote"
  mkdir -p "$remote"
  sed 's/^PT_VERSION=.*/PT_VERSION="9.9.9"/' "$PROJECT_ROOT/pve-tools" >"$remote/pve-tools"
  local out rc
  out="$(PVE_TOOLS_RAW_BASE="file://$remote" module_config_run update --check 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "更新检查退出码"
  assert_contains "$out" "9.9.9" "显示远端版本"
  assert_contains "$out" "发现新版本" "提示可更新"

  cp "$PROJECT_ROOT/pve-tools" "$remote/pve-tools"
  out="$(PVE_TOOLS_RAW_BASE="file://$remote" module_config_run update --check 2>&1)" || true
  assert_contains "$out" "已是最新" "同版本提示最新"
}

test_main
