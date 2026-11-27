#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/test_core.sh — 核心框架测试
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

test_paths() {
  assert_eq "$T_TMP/root/etc/test" "$(pt_path /etc/test)" "pt_path 应加上根前缀"
}

test_json_escape() {
  assert_eq 'a\"b\\c' "$(json_escape 'a"b\c')" "转义引号与反斜杠"
  assert_eq 'line1\nline2' "$(json_escape $'line1\nline2')" "转义换行"
}

test_human_bytes() {
  assert_eq "512B" "$(human_bytes 512)" "字节"
  assert_eq "1.5KB" "$(human_bytes 1536)" "KB"
  assert_eq "2.0GB" "$(human_bytes 2147483648)" "GB"
}

test_write_and_backup() {
  local f="$PVE_TOOLS_ROOT/etc/demo.conf"
  local before after
  before="$(cat "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv 2>/dev/null | wc -l)"
  printf 'old\n' >"$f"
  write_file "$f" "new
"
  assert_file_contains "$f" "new" "写入新内容"
  after="$(cat "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv 2>/dev/null | wc -l)"
  assert_eq "$((before + 1))" "$after" "应记录一条备份"
  assert_contains "$(cat "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv)" "$f" "清单包含文件路径"
  local bak
  bak="$(awk -F'\t' -v p="$f" '$2==p{print $3}' "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv | tail -n1)"
  assert_file_contains "$bak" "old" "备份内容为旧版本"
}

test_write_file_idempotent() {
  local f="$PVE_TOOLS_ROOT/etc/same.conf"
  write_file "$f" "same
"
  local before after
  before="$(cat "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv 2>/dev/null | wc -l)"
  write_file "$f" "same
"
  after="$(cat "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv 2>/dev/null | wc -l)"
  assert_eq "$before" "$after" "内容未变化时不应重复备份"
}

test_managed_block_idempotent() {
  local f="$PVE_TOOLS_ROOT/etc/managed.conf"
  printf 'header\n' >"$f"
  managed_block "$f" "demo" "line-a
line-b"
  managed_block "$f" "demo" "line-a
line-b"
  local begins ends
  begins="$(grep -c '>>> pve-tools:demo >>>' "$f")"
  ends="$(grep -c '<<< pve-tools:demo <<<' "$f")"
  assert_eq "1" "$begins" "受管块开始标记唯一"
  assert_eq "1" "$ends" "受管块结束标记唯一"
  assert_contains "$(cat "$f")" "line-a" "块内容存在"
  assert_contains "$(cat "$f")" "header" "原有内容保留"
}

test_ensure_line() {
  local f="$PVE_TOOLS_ROOT/etc/lines.conf"
  printf 'one\n' >"$f"
  ensure_line "$f" "two"
  ensure_line "$f" "two"
  assert_eq "1" "$(grep -cx 'two' "$f")" "重复行只追加一次"
}

test_remove_lines() {
  local f="$PVE_TOOLS_ROOT/etc/rm.conf"
  printf 'keep\ndrop swap\nkeep2\n' >"$f"
  remove_lines "$f" 'swap'
  assert_file_absent "$f.bak" "不应创建 .bak 文件"
  assert_not_contains "$(cat "$f")" "drop swap" "匹配行已删除"
  assert_contains "$(cat "$f")" "keep2" "其他行保留"
}

test_config_roundtrip() {
  cfg_set demo_key "hello world"
  assert_eq "hello world" "$(cfg_get demo_key)" "读取配置"
  assert_eq "fallback" "$(cfg_get missing fallback)" "默认值"
  cfg_set demo_key "v2"
  assert_eq "v2" "$(cfg_get demo_key)" "覆盖配置"
  assert_eq "1" "$(grep -c '^demo_key=' "$PT_CONFIG")" "同一键只有一行"
}

test_config_special_chars() {
  local url='https://hooks.example.com/x?token=a&b=2|3'
  cfg_set webhook "$url"
  assert_eq "$url" "$(cfg_get webhook)" "特殊字符（& |）不被破坏"
  cfg_set webhook "second"
  assert_eq "second" "$(cfg_get webhook)" "覆盖含特殊字符的旧值"
  assert_eq "1" "$(grep -c '^webhook=' "$PT_CONFIG")" "仍然只有一行"
}

test_state_separate_from_config() {
  state_set mirror tuna
  state_set sysctl_profile vm
  assert_eq "tuna" "$(state_get mirror)" "状态写入后可读"
  assert_file_contains "$PT_STATE" "mirror=tuna" "状态落在 state.conf"
  assert_eq "0" "$(grep -c '^mirror=' "$PT_CONFIG" 2>/dev/null || true)" "state 不写入 config.conf"
  assert_eq "vm" "$(state_get sysctl_profile)" "多个键共存"
  # 旧版本兼容：config.conf 中的状态键仍可读取
  cfg_set legacy_key legacy-value
  assert_eq "legacy-value" "$(state_get legacy_key)" "兼容旧位置"
  # 新值优先级高于旧位置
  state_set legacy_key new-value
  assert_eq "new-value" "$(state_get legacy_key)" "state 优先"
}

test_state_write_respects_dry_run() {
  state_set dry_key before
  cfg_set dry_cfg before
  PT_DRY_RUN=1
  state_set dry_key after
  cfg_set dry_cfg after
  PT_DRY_RUN=0
  assert_eq "before" "$(state_get dry_key)" "dry-run 不写 state.conf"
  assert_eq "before" "$(cfg_get dry_cfg)" "dry-run 不写 config.conf"
}

test_confirm_flags() {
  PT_ASSUME_YES=1
  confirm "test" n
  assert_eq "0" "$?" "自动确认返回 0"
  PT_ASSUME_YES=0
  PT_DRY_RUN=1
  confirm "test" n
  assert_eq "0" "$?" "演练模式无需确认"
  PT_DRY_RUN=0
  confirm "test" n </dev/null
  assert_eq "1" "$?" "非交互且无 --yes 时拒绝"
}

test_backup_restore() {
  local f="$PVE_TOOLS_ROOT/etc/restore.conf"
  printf 'v1\n' >"$f"
  write_file "$f" "v2
"
  restore_file "$f"
  assert_file_contains "$f" "v1" "恢复为最早版本"
}

test_in_list() {
  in_list b a b c
  assert_eq "0" "$?" "列表命中"
  in_list z a b c
  assert_eq "1" "$?" "列表未命中"
}

test_write_file_records_created() {
  local f="$PVE_TOOLS_ROOT/etc/created-only.conf"
  rm -f "$f"
  write_file "$f" "x
"
  local manifest created
  manifest="$(ls -1d "$PVE_TOOLS_BACKUPDIR"/*/manifest.tsv 2>/dev/null | sort -r | head -n1)"
  created="$(dirname "$manifest")/created.tsv"
  assert_file_exists "$created" "新建文件记录"
  assert_contains "$(cat "$created")" "$f" "created.tsv 包含路径"
}

# 回归：root 的 umask 若是 077，新建的系统配置文件会变成 600，
# 非 root 读者（www-data、普通用户调用的 glibc resolver 等）读不到。
test_write_file_new_file_mode() {
  local f="$PVE_TOOLS_ROOT/etc/newmode.conf" old
  rm -f "$f"
  old="$(umask)"
  umask 077
  write_file "$f" "x
"
  umask "$old"
  assert_eq "644" "$(file_mode "$f")" "新建文件不受 umask 077 影响"
}

# 回归：受管块用 /tmp 临时文件覆盖，曾把 640/600 的权限改掉
test_managed_block_preserves_mode() {
  local f="$PVE_TOOLS_ROOT/etc/mode.conf"
  printf 'a\n' >"$f"
  chmod 640 "$f"
  managed_block "$f" "m" "b"
  assert_eq "640" "$(file_mode "$f")" "受管块保留原文件权限"
  assert_contains "$(cat "$f")" "b" "块内容已写入"
}

test_main
