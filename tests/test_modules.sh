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
  status) echo "status: running"; exit 0 ;;
  config) printf "agent: 1\ncores: 2\nmemory: 2048\nscsi0: local-lvm:vm-100-disk-0,size=32G\nnet0: virtio=AA:BB:CC:DD:EE:FF,bridge=vmbr0\n" ;;
  listsnapshot) echo "current"; exit 0 ;;
  shutdown|stop|start|reboot|unlock|template|resize|clone|migrate|set|snapshot|delsnapshot|rollback) exit 0 ;;
esac'
  mock pct 'case "$1" in
  list) printf "VMID       Status     Lock         Name\n";
        echo "200        running                 ct200" ;;
  status) echo "status: running"; exit 0 ;;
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

test_main
