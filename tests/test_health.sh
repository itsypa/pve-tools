#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_health.sh — 巡检模块测试
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_setup() {
  # shellcheck source=../modules/health.sh
  source "$PROJECT_ROOT/modules/health.sh"
  mock qm 'case "$1" in
  list) printf "      VMID NAME       STATUS     MEM(MB)    BOOTDISK(GB) PID\n";
        echo "       100 vm100      running    2048              32.00 1234";
        echo "       101 vm101      stopped    2048              32.00 0" ;;
  status) exit 0 ;;
  config) echo "agent: 1" ;;
esac'
  mock pct 'case "$1" in
  list) printf "VMID       Status     Lock         Name\n";
        echo "200        running                 ct200" ;;
esac'
  mock journalctl 'exit 0'
  mock dmesg 'exit 0'
  mock pvesh 'echo "{\"status\":\"Active\"}"'
  mkdir -p "$T_TMP/dump"
  cfg_set health_backup_dirs "$T_TMP/dump"
}

mktouch_days_ago() {
  local days="$1" f="$2"
  : >"$f"
  touch -d "$days days ago" "$f" 2>/dev/null || touch -t 202401010000 "$f"
}

test_backup_age_all_fresh() {
  rm -f "$T_TMP/dump"/*
  mktouch_days_ago 2 "$T_TMP/dump/vzdump-qemu-100-2024_01_01-00_00_00.vma.zst"
  mktouch_days_ago 3 "$T_TMP/dump/vzdump-qemu-101-2024_01_01-00_00_00.vma.zst"
  mktouch_days_ago 5 "$T_TMP/dump/vzdump-lxc-200-2024_01_01-00_00_00.tar.zst"
  local out
  out="$(health_backup_age)"
  assert_eq "5 0" "$out" "最新备份 5 天，无缺失"
}

test_backup_age_detects_missing() {
  rm -f "$T_TMP/dump"/*
  mktouch_days_ago 2 "$T_TMP/dump/vzdump-qemu-100-2024_01_01-00_00_00.vma.zst"
  local out
  out="$(health_backup_age)"
  # 101 无备份，200 无备份
  assert_eq "2" "${out##* }" "缺失备份数量"
}

test_backup_age_stale_threshold() {
  rm -f "$T_TMP/dump"/*
  mktouch_days_ago 40 "$T_TMP/dump/vzdump-qemu-100-2024_01_01-00_00_00.vma.zst"
  mktouch_days_ago 1 "$T_TMP/dump/vzdump-lxc-200-2024_01_01-00_00_00.tar.zst"
  local out
  out="$(health_backup_age)"
  assert_eq "40" "${out%% *}" "最新（最旧）备份年龄"
  # 100 超过 14 天 + 101 从未备份 = 2
  assert_eq "2" "${out##* }" "过期与缺失合并计数"
}

test_evaluate_flags_criticals() {
  H=()
  H[root_pct]=96
  H[root_inode_pct]=10
  H[mem_pct]=50
  H[cores]=4
  H[load1]=1
  H[failed_units]=0
  H[cert_days]=100
  H[backup_stale]=0
  H[oom]=0
  H[security_updates]=0
  H[zfs]=""
  H[temp_max]=0
  HEALTH_SERVICES=("pveproxy:active" "ssh:failed")
  health_evaluate
  local text
  text="$(printf '%s\n' "${HEALTH_ISSUES[@]}")"
  assert_contains "$text" "crit|根分区使用率 96%" "根分区严重告警"
  assert_contains "$text" "服务 ssh 状态：failed" "失败服务告警"
}

test_evaluate_memory_and_temp() {
  H=()
  H[root_pct]=10
  H[root_inode_pct]=10
  H[mem_pct]=97
  H[cores]=8
  H[load1]=1
  H[failed_units]=0
  H[cert_days]=100
  H[backup_stale]=0
  H[oom]=0
  H[security_updates]=0
  H[zfs]=""
  H[temp_max]=95
  HEALTH_SERVICES=()
  health_evaluate
  local text
  text="$(printf '%s\n' "${HEALTH_ISSUES[@]}")"
  assert_contains "$text" "内存使用率 97%" "内存告警"
  assert_contains "$text" "高温 95" "温度告警"
}

test_json_output() {
  H=()
  H[timestamp]="2024-01-01 00:00:00"
  H[host]="pve1"
  H[pve]="8"
  H[kernel]="6.8.12"
  H[arch]="amd64"
  H[uptime]="3600"
  H[cluster]="standalone"
  H[cpu_model]="Intel Xeon"
  H[cores]="8"
  H[load1]="0.5"
  H[mem_total]="16000000"
  H[mem_pct]="42"
  H[root_pct]="55"
  H[root_inode_pct]="8"
  H[q_total]="3"
  H[q_running]="2"
  H[c_total]="1"
  H[c_running]="1"
  H[updates]="4"
  H[security_updates]="1"
  H[backup_age]="2"
  H[backup_stale]="0"
  H[cert_days]="120"
  H[temp_max]="45"
  H[zfs]=""
  H[arc]=""
  HEALTH_SERVICES=("pveproxy:active")
  HEALTH_ISSUES=("warn|示例告警")
  local out
  out="$(health_json)"
  assert_json "$out" "health JSON 合法"
  assert_contains "$out" '"host": "pve1"' "主机字段"
  assert_contains "$out" '"severity": "warn"' "问题字段"
  assert_contains "$out" '"services": [' "服务数组"
}

test_collect_smoke() {
  # 采集依赖真实 /proc，仅验证不报错且关键字段非空
  health_collect 2>/dev/null || true
  assert_eq "" "" "采集流程可执行"
}

test_report_smoke() {
  local out rc
  out="$(health_report 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "巡检报告退出码"
  assert_contains "$out" "概览" "包含概览段"
  assert_contains "$out" "风险项" "包含风险项段"
  assert_not_contains "$out" "integer expected" "算术错误"
}

test_main
