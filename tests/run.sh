#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/run.sh — 运行全部测试
# 用法：bash tests/run.sh [pattern]
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
FILTER="${1:-}"
FAILED=0
FILES=()

if [ -n "${T_PYTHON:-}" ]; then
  export T_PYTHON
elif command -v python3 >/dev/null 2>&1; then
  export T_PYTHON="python3"
elif command -v python >/dev/null 2>&1; then
  export T_PYTHON="python"
fi

echo "pve-tools 测试套件"
echo "----------------------------------------"

for f in "$HERE"/test_*.sh; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then continue; fi
  FILES+=("$f")
done

for f in "${FILES[@]}"; do
  name="$(basename "$f")"
  echo
  echo "== $name =="
  if bash "$f"; then
    echo "  [通过] $name"
  else
    echo "  [失败] $name"
    FAILED=$((FAILED + 1))
  fi
done

echo
echo "== 入口冒烟测试 =="
smoke_fail=0
out="$(bash "$ROOT/pve-tools" --version 2>/dev/null)"
if [[ "$out" == *pve-tools* ]]; then
  echo "  [ok] --version"
else
  echo "  [FAIL] --version"
  smoke_fail=1
fi
out="$(bash "$ROOT/pve-tools" modules 2>/dev/null)"
if [[ "$out" == *sources* ]]; then
  echo "  [ok] modules"
else
  echo "  [FAIL] modules"
  smoke_fail=1
fi
out="$(bash "$ROOT/pve-tools" --help 2>/dev/null)"
if [[ "$out" == *软件源管理* ]]; then
  echo "  [ok] --help"
else
  echo "  [FAIL] --help"
  smoke_fail=1
fi
if bash "$ROOT/pve-tools" nosuchmodule >/dev/null 2>&1; then
  echo "  [FAIL] 未知模块应返回非 0"
  smoke_fail=1
else
  echo "  [ok] 未知模块返回非 0"
fi
FAILED=$((FAILED + smoke_fail))

echo
echo "========================================"
if [ "$FAILED" -eq 0 ]; then
  echo "全部测试通过"
  exit 0
fi
echo "存在失败：$FAILED"
exit 1
