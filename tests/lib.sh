#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/lib.sh — 极简测试框架（不依赖 bats，兼容 Git Bash / Linux）
# shellcheck shell=bash

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_ROOT
export PVE_TOOLS_NO_COLOR=1
export PVE_TOOLS_NO_CLEAR=1

T_PASS=0
T_FAIL=0
T_CASE=""
T_FAILED_NAMES=()

setup_env() {
  T_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pvetools-test.XXXXXX")" || {
    echo "无法创建临时目录" >&2
    exit 1
  }
  export PVE_TOOLS_ROOT="$T_TMP/root"
  export PVE_TOOLS_SYSCONF="$T_TMP/etc/pve-tools"
  export PVE_TOOLS_LOGDIR="$T_TMP/log"
  export PVE_TOOLS_BACKUPDIR="$T_TMP/backup"
  export PVE_TOOLS_RUNDIR="$T_TMP/run"
  unset PVE_TOOLS_CONFIG PVE_TOOLS_STATE
  mkdir -p "$PVE_TOOLS_ROOT/etc/apt/sources.list.d" \
    "$PVE_TOOLS_ROOT/etc/network" \
    "$PVE_TOOLS_ROOT/etc/ssh" \
    "$PVE_TOOLS_ROOT/etc/systemd/system" \
    "$PVE_TOOLS_ROOT/usr/local/lib/pve-tools" \
    "$PVE_TOOLS_SYSCONF" "$PVE_TOOLS_LOGDIR" "$PVE_TOOLS_BACKUPDIR" "$PVE_TOOLS_RUNDIR" \
    "$T_TMP/bin"

  PT_ASSUME_YES=0
  PT_DRY_RUN=0
  PT_JSON=0
  PT_VERBOSE=0
  PT_QUIET=1
  PT_OFFLINE=0
  PATH="$T_TMP/bin:$PATH"
  export PATH

  # shellcheck source=../lib/core.sh
  source "$PROJECT_ROOT/lib/core.sh"
  # shellcheck source=../lib/ui.sh
  source "$PROJECT_ROOT/lib/ui.sh"
}

teardown_env() {
  [ -n "${T_TMP:-}" ] && [ -d "$T_TMP" ] && rm -rf "$T_TMP" 2>/dev/null || true
}

mock() {
  local name="$1"
  shift
  {
    printf '#!/usr/bin/env bash\n'
    printf '%s\n' "$@"
  } >"$T_TMP/bin/$name"
  chmod +x "$T_TMP/bin/$name"
}

mock_common() {
  mock pveversion 'echo "pve-manager/8.2.4/9f4b1c2d (running kernel: 6.8.12-1-pve)"'
  mock systemctl 'case "$1" in
  is-active) exit 0 ;;
  is-enabled) echo enabled; exit 0 ;;
  list-unit-files) echo "$2"; exit 0 ;;
  --failed) exit 0 ;;
  *) exit 0 ;;
esac'
  mock apt-get 'exit 0'
  mock apt 'echo "Listing..."; exit 0'
  mock dpkg-query 'echo "install ok installed"; exit 0'
  mock dpkg 'echo amd64; exit 0'
  mock update-grub 'exit 0'
  mock ifreload 'exit 0'
  mock ifquery 'exit 0'
  mock sysctl 'if [ "$1" = "-n" ]; then echo 1; else exit 0; fi'
  mock hostname 'echo testhost'
  mock df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; echo "/dev/sda1 100000 50000 50000 50% /"'
  mock free 'echo "              total        used"; exit 0'
  mock smartctl 'echo "SMART overall-health self-assessment test result: PASSED"; exit 0'
  mock zpool 'case "$1" in
  list) echo "tank 100G 20G 80G ONLINE"; exit 0 ;;
  status) echo "all pools are healthy"; exit 0 ;;
esac'
  mock lsblk 'printf "sda          disk  512G Samsung SSD 860\n"'
  mock sensors 'echo "Core 0: +45.0°C  (high = +80.0°C)"'
  mock openssl 'echo "notAfter=Jan  1 00:00:00 2030 GMT"; exit 0'
}

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-值不相等}"
  if [ "$expected" = "$actual" ]; then
    return 0
  fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ %s\n      期望: %q\n      实际: %q\n' "$msg" "$expected" "$actual" >&2
  return 1
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-未包含期望内容}"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    return 0
  fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ %s\n      期望包含: %q\n' "$msg" "$needle" >&2
  printf '      实际: %q\n' "$haystack" >&2
  return 1
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="${3:-不应包含}"
  if ! printf '%s' "$haystack" | grep -qF -- "$needle"; then return 0; fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ %s：不应包含 %q\n' "$msg" "$needle" >&2
  return 1
}

assert_file_exists() {
  local f="$1"
  if [ -f "$f" ]; then return 0; fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ 文件不存在：%s\n' "$f" >&2
  return 1
}

assert_file_absent() {
  local f="$1"
  if [ ! -e "$f" ]; then return 0; fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ 文件应不存在：%s\n' "$f" >&2
  return 1
}

assert_dir_exists() {
  local d="$1"
  if [ -d "$d" ]; then return 0; fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ 目录不存在：%s\n' "$d" >&2
  return 1
}

assert_file_contains() {
  local f="$1" needle="$2" msg="${3:-文件内容不符}"
  assert_file_exists "$f" || return 1
  assert_contains "$(cat "$f")" "$needle" "$msg"
}

# 取文件权限（八进制），兼容 GNU 与 BSD/macOS 的 stat
file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }

assert_json() {
  local text="$1" msg="${2:-JSON 解析失败}"
  local py="${T_PYTHON:-}"
  if [ -z "$py" ]; then
    if command -v python3 >/dev/null 2>&1; then py="python3"; elif command -v python >/dev/null 2>&1; then py="python"; else
      echo "    - 跳过 JSON 校验（无 python）" >&2
      return 0
    fi
  fi
  if printf '%s' "$text" | "$py" -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then
    return 0
  fi
  T_FAIL=$((T_FAIL + 1))
  printf '    ✗ %s\n' "$msg" >&2
  printf '%s\n' "$text" | head -n 20 >&2
  return 1
}

# 运行单个用例：失败只记录，不中断
run_case() {
  local fn="$1"
  T_CASE="$fn"
  local before_fail=$T_FAIL
  printf '  - %s\n' "$fn"
  "$fn"
  if [ "$T_FAIL" -eq "$before_fail" ]; then
    T_PASS=$((T_PASS + 1))
  else
    T_FAILED_NAMES+=("$fn")
  fi
}

test_main() {
  local fn
  setup_env
  mock_common
  if declare -F test_setup >/dev/null 2>&1; then
    test_setup
  fi
  for fn in $(declare -F | awk '{print $3}' | grep '^test_' | grep -vE '^test_(main|setup)$' | sort); do
    run_case "$fn"
  done
  teardown_env
  echo
  printf '  通过: %d  失败: %d\n' "$T_PASS" "$T_FAIL"
  if [ "$T_FAIL" -ne 0 ]; then
    printf '  失败用例: %s\n' "${T_FAILED_NAMES[*]}"
    return 1
  fi
  return 0
}
