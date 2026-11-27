# 架构与模块契约

本文档说明 `pve-tools` 的内部结构、可复用的核心 API，以及新增模块时需要遵守的约定。

## 1. 分层

```text
pve-tools (入口)
  ├─ 参数解析（全局开关）
  ├─ 主菜单 / 模块分发
  └─ doctor / modules / help
        │
        ├─ lib/core.sh     运行时：路径、日志、权限、确认、执行、备份、JSON、配置
        ├─ lib/ui.sh       展示：颜色、标题、菜单、暂停
        │
        └─ modules/*.sh    业务模块（每个模块一个文件）
              ├─ module_<name>_menu()   交互菜单
              └─ module_<name>_run()    CLI 动作分派
```

设计目标：

- **模块之间零耦合**：模块只依赖 `lib/core.sh`、`lib/ui.sh` 的公共函数；需要复用其他模块时用 `declare -F` 检测后按需 `source`（如 `monitor` 复用 `health`）。
- **可测试**：所有系统路径经 `pt_path` 拼接，测试时用 `PVE_TOOLS_ROOT` 重定向到临时目录。
- **可审计**：写操作统一走 `write_file` / `managed_block` / `ensure_line` / `remove_lines`，自动备份并记录 manifest。

## 2. 核心 API

| 函数 | 用途 |
| --- | --- |
| `pt_path <绝对路径>` | 拼接 `PVE_TOOLS_ROOT` 前缀（测试隔离） |
| `info/ok/warn/error/debug/die` | 分级日志；`error` 写 stderr 不退出，`die` 退出 |
| `audit <消息>` | 写入 `/etc/pve-tools/audit.log` |
| `require_root` / `require_pve` / `have` | 环境检查 |
| `pve_major` / `debian_codename` / `debian_version_id` | 版本识别 |
| `confirm <提示> [默认]` | 受 `--yes` / `--dry-run` / TTY 影响的安全确认 |
| `prompt_text` / `prompt_required` / `prompt_secret` | 交互输入（非 TTY 时返回默认值） |
| `run <命令...>` | 静默执行，失败打印尾部输出；`--dry-run` 时只打印 |
| `run_live` | 实时输出（apt 等长任务） |
| `write_file <路径> <内容> [权限]` | 原子写入 + 自动备份（内容相同则跳过） |
| `managed_block <文件> <名称> <内容>` | 用标记包裹一段配置，重复执行只保留一份 |
| `ensure_line` / `remove_lines` / `sed_inplace` | 带备份的行级编辑 |
| `backup_file` / `restore_file` / `list_backups` | 备份与恢复 |
| `jstr` / `jnum` / `jbool` / `json_escape` | JSON 片段构造 |
| `print_table` | 接收 TSV，自动对齐（优先 `column`） |
| `kv_get` / `kv_set` | 任意 key=value 文件读写（不 source） |
| `cfg_get` / `cfg_set` | `config.conf`：用户可调参数 |
| `state_get` / `state_set` | `state.conf`：工具运行状态（兼容读取旧 `config.conf`） |

## 3. 模块契约

每个模块文件：

```bash
#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# modules/demo.sh — 一句话说明
# shellcheck shell=bash

module_demo_menu() {
  while :; do
    ui_clear; ui_banner
    menu_choice "演示模块" "1|查看状态" "2|执行操作"
    case "$MENU_KEY" in
      1) demo_status; pause_enter ;;
      2) demo_do; pause_enter ;;
      q|Q) return 0 ;;
    esac
  done
}

module_demo_run() {
  local action="${1:-}"; shift || true
  case "$action" in
    status) demo_status ;;
    do) demo_do "$@" ;;
    *) demo_usage >&2; return 2 ;;
  esac
}
```

约定：

1. **只读动作**应支持 `PT_JSON=1`（入口的 `--json`）并输出**纯 JSON 到 stdout**；日志走 stderr。
2. **写动作**必须：
   - `confirm`（默认 `n`）；
   - 用 `write_file` / `managed_block` 写系统文件；
   - 完成后 `audit`；
   - 遵守 `--dry-run`（通过 `run` / `write_file` 自动生效）。
3. **未知动作**打印用法并 `return 2`。
4. 不依赖 `jq`；不假设 `systemctl` 一定存在；不使用 `set -e`。
5. 交互函数在非 TTY 下要能安全退出（`prompt_*` 已处理大部分情况）。
6. **权限**：写系统文件时保留原文件的权限与属主，新建文件默认 `644`，不要依赖调用者的 umask。
   PVE 的 Web 端以 `www-data` 读取 `/etc/network/interfaces`，该文件必须是 `644`；一旦变成
   `600`，网页「节点 → 网络」会显示为空，而 root 下的 `pvesh`/`ifreload` 全部正常，极难排查。
7. **不绕过 PVE 自身机制**：`/etc/network/interfaces.new` 存在（网页上有尚未应用的改动）时
   不要直接修改 `interfaces`，否则改动会被 PVE 忽略，应用 pending 后还会被整份覆盖。

## 4. 路径与测试隔离

运行时目录均可通过环境变量覆盖：

| 变量 | 默认值 |
| --- | --- |
| `PVE_TOOLS_ROOT` | 空（真实根） |
| `PVE_TOOLS_SYSCONF` | `/etc/pve-tools` |
| `PVE_TOOLS_LOGDIR` | `/var/log/pve-tools` |
| `PVE_TOOLS_BACKUPDIR` | `/var/backups/pve-tools` |
| `PVE_TOOLS_RUNDIR` | `/run/pve-tools` |

测试中设置这些变量后，模块内所有 `pt_path "/etc/..."` 都会落到临时目录，因此可以在非 PVE 环境运行。

## 5. 备份布局

```text
/var/backups/pve-tools/
└── 20261128-010203-12345/      # run-id
    ├── 1/etc/apt/sources.list  # 序号目录避免同一文件多次备份互相覆盖
    ├── 2/etc/default/grub
    └── manifest.tsv            # 时间 \t 原路径 \t 备份路径
```

`restore_file <路径>` 会从最新 run-id 中查找该路径的最后一条备份并恢复。

## 6. JSON 约定

- 顶层对象；时间字段 `timestamp` 为 `YYYY-MM-DD HH:MM:SS`。
- 查询类动作在 `--json` 下**不得**输出横幅、表格或提示，仅 JSON。
- 空集合输出 `[]` / `{}`，不要省略键。
- 数值使用 `jnum`（无引号），其余使用 `jstr`（转义）。

## 7. 退出码

| 码 | 含义 |
| --- | --- |
| 0 | 成功 / 检查通过 |
| 1 | 执行失败 / 检查发现严重问题 |
| 2 | 参数或用法错误 |

`health check`、`monitor check`、`storage usage`、`security scan`、`maintenance reboot-required` 等使用退出码表达结果，便于 cron / CI 判断。

## 8. 安全回滚设计

**网络**：`network apply` 成功后写 `/run/pve-tools/net-pending` 并用 `systemd-run --on-active` 安排回滚脚本；用户确认后删除 pending 并停止定时器。脚本在超时后复制 `/run/pve-tools/net-backup.interfaces` 回去并 `ifreload -a`。

**SSH**：写入 drop-in 后执行 `sshd -t`；失败时恢复旧内容（或删除新建文件）并重新校验。

**订阅弹窗补丁**：`sources nag` 备份 `proxmoxlib.js` 后替换判断；可选 APT `Post-Invoke` 钩子在 `pve-manager` 升级后重放。

## 9. 测试策略

- `tests/lib.sh` 提供断言、临时根目录、Mock 注入。
- Mock 通过向 `PATH` 前置可执行桩实现（`qm`、`pct`、`pvesm`、`systemctl`、`pve-firewall` 等）。
- 纯函数（源文件渲染、GRUB 参数合并、网桥/bond 渲染、JSON、备份年龄解析）直接单测。
- 只读入口（`storage status`、`guest list`、`backup list`、`monitor status`、`sec status`、`config show`）做冒烟测试并校验 JSON。
- 运行：`bash tests/run.sh`。

## 10. 新增模块清单

1. 创建 `modules/<name>.sh`，实现两个入口函数；
2. 在 `pve-tools` 的 `PT_MODULES` 数组中加入模块名；
3. 在主菜单增加一项，并更新 `module_desc`；
4. 在 `README.md` 的模块表补充；
5. 在 `tests/test_modules.sh` 增加只读冒烟测试（如适用）。
