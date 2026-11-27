# pve-tools

面向 **Proxmox VE 7 / 8 / 9** 的模块化运维工具箱。把宿主机的换源、优化、直通、巡检、网络、存储、备份、安全等操作，收敛成一套**可审计、可回滚、可自动化**的命令。

- 在线安装：一条 `curl` 命令完成下载与安装
- 在线更新：`pve-tools update` 检查版本并原地覆盖安装
- 13 个模块，中文交互菜单 + 非交互 CLI
- 所有系统文件写入优先备份，支持 `--dry-run`
- 网络变更超时自动回滚，SSH 加固失败自动回滚
- 巡检与查询支持 JSON，可直接接入监控
- 纯 Bash，无重量级依赖，按需安装 `smartctl`/`fio` 等工具

## 快速开始

### 在线安装（推荐）

以 **root** 执行（PVE 默认可能没有 `sudo`）：

```bash
curl -fsSL https://raw.githubusercontent.com/itsypa/pve-tools/main/install.sh | bash
```

国内网络可加 GitHub 加速：

```bash
curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/itsypa/pve-tools/main/install.sh \
  | PVE_TOOLS_GH_PROXY=https://ghfast.top/ bash
```

如果当前不是 root 且系统有 sudo，可把结尾的 `bash` 换成 `sudo bash`。

安装器会自动下载 `main` 分支压缩包到临时目录并完成安装，不会留下仓库文件。可用环境变量覆盖来源：`PVE_TOOLS_REPO_OWNER`、`PVE_TOOLS_REPO_NAME`、`PVE_TOOLS_BRANCH`、`PVE_TOOLS_GH_PROXY`、`PVE_TOOLS_ARCHIVE_URL`、`PVE_TOOLS_ARCHIVE_SHA256`。

> 安装器优先下载 GitHub 归档；若 `github.com` 归档被网络阻断，会自动改用 `raw.githubusercontent.com` 逐文件下载（只要 raw 可访问即可）。若两者都不通，请使用 `PVE_TOOLS_GH_PROXY` 或下方本地安装。

卸载（root）：`/usr/local/lib/pve-tools/install.sh --uninstall`

### 本地安装

```bash
git clone https://github.com/itsypa/pve-tools.git
cd pve-tools
./install.sh

pve-tools doctor       # 环境自检
pve-tools              # 交互主菜单
```

也可不安装，直接以 root 运行 `./pve-tools`。

| 内容 | 路径 |
| --- | --- |
| 程序 | `/usr/local/lib/pve-tools/` |
| 命令 | `/usr/local/sbin/pve-tools` |
| 配置 | `/etc/pve-tools/config.conf` |
| 日志 / 审计 | `/var/log/pve-tools/`、`/etc/pve-tools/audit.log` |
| 变更备份 | `/var/backups/pve-tools/<run-id>/` |

```bash
pve-tools health summary      # 一屏巡检
pve-tools sources status      # 当前软件源
pve-tools guest list          # 虚拟机 / 容器
```

## 模块

| 模块 | 能力 |
| --- | --- |
| `sources` | PVE/Debian/Ceph/LXC 换源（deb822/legacy）、订阅弹窗、备份恢复 |
| `optimize` | sysctl、GRUB 参数、CPU 调度、swap/zram、journald、TRIM、local-lvm |
| `passthrough` | IOMMU 检测/开启、分组、vfio 绑定、VM 挂载、VBIOS |
| `health` | 主机/资源/ZFS/SMART/服务/备份/证书巡检，JSON，检查退出码 |
| `network` | 网桥/Bond/VLAN/MTU/DNS/IPv6/防火墙，应用超时自动回滚 |
| `storage` | 存储状态、磁盘、SMART、ZFS、LVM、NFS/CIFS/dir 管理 |
| `guest` | 启停、快照、克隆、迁移、磁盘、Agent、解锁、转模板 |
| `backup` | 备份任务、定时、立即备份、保留策略、恢复、PBS 指引 |
| `monitor` | 阈值、Webhook/Telegram/邮件、定时巡检、exporter |
| `security` | SSH 加固、fail2ban、TOTP、auditd、弱项扫描 |
| `maintenance` | 更新、内核管理、清理、证书、集群、时区 |
| `tools` | 磁盘/网络/CPU 基准、ARC、conntrack、socket、温度 |
| `config` | 配置读写、镜像、自更新、日志、卸载 |

## 常用示例

```bash
# 换源与订阅弹窗
pve-tools sources set tuna --yes
pve-tools sources nag --yes
pve-tools sources restore

# 巡检
pve-tools health check --json
pve-tools health smart

# 在线更新
pve-tools update --check
pve-tools update

# 虚拟机 / 容器
pve-tools guest list
pve-tools guest snapshot create 100 before-upgrade
pve-tools guest clone 100 200 --full

# 备份
pve-tools backup job add daily-all all local --compress zstd --keep 7
pve-tools backup schedule install 03:30
pve-tools backup run daily-all

# 网络
pve-tools network bridge add vmbr1 --ports eth1 --vlan-aware
pve-tools network apply --timeout 120

# 安全与维护
pve-tools security scan
pve-tools security ssh harden --port 2222
pve-tools maintenance cleanup
```

## CLI

```bash
pve-tools                       # 交互菜单
pve-tools <模块>                # 模块菜单
pve-tools <模块> <动作> [参数]  # 非交互
```

| 选项 | 说明 |
| --- | --- |
| `-y, --yes` | 自动确认 |
| `-n, --dry-run` | 只显示将要执行的变更 |
| `--json` | 查询类动作输出 JSON |
| `--offline` | 跳过联网步骤 |
| `--no-color` / `-v` / `-q` | 颜色 / 调试 / 静默 |
| `-h, --help` / `-V, --version` | 帮助 / 版本 |

退出码：`0` 成功，`1` 执行失败或检查未通过，`2` 参数错误。

## 安全与回滚

- 写入前备份到 `/var/backups/pve-tools/<run-id>/`，`manifest.tsv` 记录原路径与备份路径；`created.tsv` 用于回滚新建文件。
- `--dry-run` 不落盘、不调用变更命令。
- 危险操作默认确认，部分需输入确认词（`MERGE` / `REMOVE`）。
- `network apply` 后超时未确认自动恢复旧配置；应用失败立即回滚。
- SSH 加固写入后执行 `sshd -t`，失败自动恢复。
- 关键操作写入审计日志。

## JSON 与监控

```bash
pve-tools health json | jq .
pve-tools guest list --json | jq '.summary'
pve-tools monitor timer install --interval 15
```

`health check`、`monitor check`、`storage usage`、`security scan` 使用退出码表达结果，便于 cron / CI 使用。

## 配置

`/etc/pve-tools/config.conf` 保存用户可调参数；`/etc/pve-tools/state.conf` 保存工具运行状态，由程序自动维护。

```bash
pve-tools config show
pve-tools config set health_backup_max_days 7
pve-tools config paths
```

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `mirror` | 空 | 默认镜像站 |
| `health_backup_dirs` | `/var/lib/vz/dump` | 备份扫描目录 |
| `health_backup_max_days` | `14` | 备份过期阈值 |
| `health_root_warn` / `health_root_crit` | `85` / `95` | 根分区阈值 |
| `backup_storage` | `local` | 默认备份存储 |
| `backup_keep` | `7` | 默认保留份数 |
| `gh_proxy` | 空 | `update` 的 GitHub 加速前缀（如 `https://ghfast.top/`） |
| `monitor_*` | — | 告警渠道与阈值 |

直连 `raw.githubusercontent.com` 不稳定时，把加速前缀持久化即可，之后 `pve-tools update` 自动走代理：

```bash
pve-tools config set gh_proxy https://ghfast.top/
pve-tools update --check
```

> 推送到 GitHub 后，`raw.githubusercontent.com` 有约 1–5 分钟的 CDN 缓存；
> 刚推送完立即执行 `update` 可能仍拉到旧版本，稍等几分钟重试即可。

### 备份与日志回收

历史不会被自动删除，但提供了带预览与确认的清理命令：

```bash
pve-tools config backup show                     # 变更备份的份数与占用
pve-tools config backup clean --days 30 --keep 5 # 保留最近 5 份，其余超过 30 天才删
pve-tools config log clean --days 30             # 运行日志（每次运行一个文件）
```

`install.sh` 安装或更新后只保留最近 2 份 `pve-tools.bak.*`，其余自动清理。

## 目录结构

```text
pve-tools              # 入口
install.sh             # 安装器
lib/                   # core.sh（框架）、ui.sh（界面）
modules/               # 13 个业务模块
tests/                 # 测试与 Mock
docs/design.md         # 架构与模块契约
config.example.conf    # 配置示例
```

## 测试

```bash
bash tests/run.sh          # 92 项测试
bash -n pve-tools lib/*.sh modules/*.sh
shellcheck -x pve-tools lib/*.sh modules/*.sh
```

测试通过 `PVE_TOOLS_ROOT` 重定向系统路径并 Mock `qm`/`pct`/`pvesm` 等命令，可在任意 Linux 或 Git Bash 运行。新增模块的约定见 [docs/design.md](docs/design.md)。

## 兼容性

- Proxmox VE 7 / 8 / 9，Debian 11 / 12 / 13，Bash ≥ 4.4，root 权限。
- 已在 PVE 9.3.1 / Debian 13 实机验证：巡检、JSON、`--dry-run` 零落盘、安装/卸载、换源与回滚、备份任务、网桥配置增删。
- 生产环境建议先用 `--dry-run` 预演；因使用本工具造成的数据丢失或服务中断由使用者自行承担。
- 订阅弹窗补丁仅影响本机 Web UI 显示，请遵守 Proxmox 订阅条款。

## License

[MIT](LICENSE)
