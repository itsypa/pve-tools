# pve-tools

面向 **Proxmox VE 7 / 8 / 9** 的模块化运维工具箱。目标是把 PVE 宿主机上分散、易错、需要查文档的操作，收敛成一套**可审计、可回滚、可自动化**的命令。

> 设计参考了社区工具 [zxhpipi/pve-source](https://github.com/zxhpipi/pve-source) 的功能定位（换源、优化、直通、监控），并在此基础上扩展到 **13 个模块、双模式（TUI + 非交互 CLI）、JSON 输出、变更备份与自动回滚、内置测试**。

---

## 目录

- [特性](#特性)
- [快速开始](#快速开始)
- [模块一览](#模块一览)
- [CLI 用法](#cli-用法)
- [安全设计](#安全设计)
- [JSON 与监控集成](#json-与监控集成)
- [配置](#配置)
- [目录结构](#目录结构)
- [开发与测试](#开发与测试)
- [常见问题](#常见问题)
- [兼容性与免责声明](#兼容性与免责声明)

---

## 特性

- **13 个模块**：软件源、系统优化、硬件直通、巡检健康、网络、存储、虚拟机/容器、备份、监控告警、安全、维护、性能工具、配置管理。
- **双模式**：
  - `pve-tools` 打开中文交互菜单，适合人工操作；
  - `pve-tools <模块> <动作>` 直接执行，适合脚本、cron、Ansible。
- **默认安全**：
  - 每个被修改的系统文件都会备份到 `/var/backups/pve-tools/<run-id>/`，并附带 `manifest.tsv` 映射，可一键恢复；
  - `--dry-run` 预演全部变更；
  - 危险操作需要确认，部分需要输入确认词（`MERGE` / `REMOVE`）；
  - 关键操作写入 `/etc/pve-tools/audit.log`。
- **可回滚的网络变更**：`network apply` 后若在超时内未确认，自动恢复旧配置，避免远程改网失联。
- **SSH 加固自校验**：写入后执行 `sshd -t`，失败自动回滚。
- **巡检可编排**：`health check` 有严重问题时返回非 0，`health --json` 可直接接入 Prometheus/告警管线。
- **无重量级依赖**：纯 Bash + 系统自带工具；`smartctl`、`fio`、`iperf3`、`fail2ban` 等按需安装。
- **可测试**：仓库自带 Bash 测试套件与 PVE 命令 Mock，不依赖真实 PVE 即可验证核心逻辑。

## 与 pve-source 的关系

`pve-source` 是社区里广受欢迎的 PVE 辅助工具，主打**换源、系统优化、订阅弹窗、温度监控**，发布形式是打包后的可执行文件。本项目是**独立实现**（未复用其代码），在其功能定位之上做了横向扩展：

| 能力 | pve-source（公开定位） | pve-tools |
| --- | --- | --- |
| 形态 | 打包二进制脚本 | 开源 Bash，可读、可改、可审计 |
| 交互 | 终端菜单 | 终端菜单 + 非交互 CLI |
| 软件源 | PVE/Debian/Ceph/LXC 换源 | 增加 deb822 自动适配、9 个镜像、企业源禁用、备份恢复、升级后补丁自动重放 |
| 系统优化 | 常用优化项 | sysctl 方案、GRUB 参数、CPU 调度、swap/zram、journald、TRIM、local-lvm、预设方案 |
| 硬件直通 | IOMMU 配置 | 分组查看、vfio 绑定、VM 挂载、VBIOS 提取、vendor-reset 指引 |
| 巡检 | 温度/状态 | 主机/存储/ZFS/SMART/服务/备份/证书/OOM/内核错误，JSON 与检查退出码 |
| 网络 | — | 网桥/Bond/VLAN/DNS/IPv6/防火墙，应用超时自动回滚 |
| 存储/虚机/备份 | — | 全生命周期管理 |
| 监控告警 | — | Webhook/Telegram/邮件 + systemd 定时巡检 |
| 安全加固 | — | SSH 自校验加固、fail2ban、TOTP、auditd、弱项扫描 |
| 测试 | 不可测（二进制） | 85 项 Bash 测试 + Mock + ShellCheck |

> 说明：上表基于 `pve-source` 的公开说明与常见用法整理；如对方后续新增功能，欢迎提交 PR 对齐。

> **实机验证**：已在 PVE 9.3.1 / Debian 13（8 核 15G，LVM-thin + ZFS 内核模块）上完成只读巡检、JSON 输出、`--dry-run` 零落盘、安装/卸载、换源与回滚、备份任务增删、网桥受管块增删等验证。

## 快速开始

### 安装到系统

```bash
git clone <你的仓库地址> pve-tools
cd pve-tools
sudo ./install.sh

pve-tools doctor     # 环境自检
pve-tools            # 打开交互菜单
```

安装位置：

| 内容 | 路径 |
| --- | --- |
| 程序 | `/usr/local/lib/pve-tools/` |
| 命令 | `/usr/local/sbin/pve-tools`（符号链接） |
| 配置 | `/etc/pve-tools/config.conf` |
| 日志 | `/var/log/pve-tools/<run-id>.log` |
| 变更备份 | `/var/backups/pve-tools/<run-id>/` |

也可以不安装，直接在仓库目录运行：

```bash
sudo ./pve-tools --help
```

### 第一个命令

```bash
pve-tools health summary          # 一屏巡检
pve-tools sources status          # 查看当前软件源
pve-tools guest list              # 列出虚拟机/容器
```

## 模块一览

| 模块 | 主要能力 | 常用命令 |
| --- | --- | --- |
| `sources` | PVE/Debian/Ceph/LXC 源、订阅弹窗、deb822、恢复 | `sources set tuna --yes` |
| `optimize` | sysctl 方案、内核参数、CPU 调度、swap/zram、journald、TRIM、local-lvm 合并 | `optimize profile homelab` |
| `passthrough` | IOMMU 检测/开启、分组、vfio 绑定、VM 挂载、VBIOS | `passthrough groups` |
| `health` | 主机/存储/服务/ZFS/SMART/备份/证书巡检、JSON、检查退出码 | `health check --json` |
| `network` | 网桥/VLAN/Bond/MTU/DNS/IPv6/防火墙、带超时回滚的应用 | `network bridge add vmbr1 --ports eth1` |
| `storage` | 存储状态、磁盘、SMART、ZFS、LVM、NFS/CIFS/dir 添加 | `storage usage` |
| `guest` | 启停、快照、克隆、迁移、磁盘、Agent、解锁、转模板 | `guest snapshot create 100 before-upgrade` |
| `backup` | 备份任务、定时、立即备份、保留策略、恢复、PBS | `backup run 100` |
| `monitor` | 阈值、Webhook/Telegram/邮件、定时巡检、exporter | `monitor check` |
| `security` | SSH 加固、fail2ban、TOTP、auditd、弱项扫描 | `security scan` |
| `maintenance` | 更新、内核管理、清理、证书、集群、时区 | `maintenance cleanup` |
| `tools` | 磁盘/网络/CPU 基准、ARC、conntrack、socket、温度 | `tools disk-bench` |
| `config` | 配置读写、镜像、自更新、日志、卸载 | `config show` |

### `sources` — 软件源

- 镜像站：清华 TUNA、中科大 USTC、南京大学、上海交大、阿里云、腾讯云、华为云、教育网、Proxmox 官方。
- 自动识别 **deb822**（`.sources`，Debian 12/13、PVE 8/9）与旧式 `.list`，并清理重复源。
- 换源前自动备份，`sources restore` 一键回滚。
- 移除订阅弹窗（`proxmoxlib.js` 补丁），可选安装 **APT 钩子**，在 `pve-manager` 升级后自动重放，避免弹窗回归。
- 禁用 `pve-enterprise` 源（改名为 `.disabled`，可恢复）。
- LXC 模板源（`APLInfo.pm`）可切换镜像。

```bash
pve-tools sources set tuna --yes
pve-tools sources nag --yes
pve-tools sources check
pve-tools sources restore
```

### `optimize` — 系统优化

- **sysctl 方案**：`vm` / `network`（自动检测 BBR）/ `storage` / `all`。
- **内核启动参数**：受管写入 `GRUB_CMDLINE_LINUX_DEFAULT`，支持 IOMMU、1G 大页、`mitigations=off`，自动 `update-grub` 或 `proxmox-boot-tool refresh`。
- **CPU 调度器**：sysfs 即时生效 + systemd 单元持久化。
- **swap / zram**：关闭 swap 时保存被注释的 fstab 行，可恢复；zram 使用 zstd。
- **journald 限额、周期 TRIM、nofile、chrony 时间同步**。
- **local-lvm 合并**：高危，检查占用、拒绝在线迁移场景，需输入 `MERGE`。
- **预设方案**：`homelab` / `server` / `gpu` / `storage`。

### `passthrough` — 硬件直通

- 检测 VT-d/AMD-Vi、内核参数、IOMMU 分组、vfio 状态。
- `enable` 写入 IOMMU + `vfio*` 模块并更新 initramfs；可选 ACS 覆盖（有安全提示）。
- `groups` 按组列出设备、类型、当前驱动。
- `bind/unbind` 维护 `vfio-pci ids=`（受管块），可选加入驱动黑名单。
- `vm <id> add <pci>` 自动寻找空闲 `hostpciN`，支持 `--all-functions`、`--primary`（x-vga）、`--romfile`。
- `romfile` 从 sysfs 提取 GPU VBIOS 到 `/usr/share/kvm/`。
- `vendor-reset` 提供 AMD 复位问题的可信来源与步骤（不自动编译第三方内核模块）。

### `health` — 巡检与健康

一屏输出：主机、PVE/内核、负载、内存、根分区/inode、ZFS 池与 ARC、虚机/容器数量、服务状态、更新、备份年龄、证书剩余天数、温度、OOM、dmesg 错误、风险项。

```bash
pve-tools health report
pve-tools health check            # 有严重项 → 退出码 1
pve-tools health json             # JSON
pve-tools health smart            # SMART 健康
pve-tools health smart-test long  # 下发长测试
pve-tools health watch 5          # 实时刷新
```

阈值可在配置中调整（`health_root_warn`、`health_root_crit`、`health_backup_max_days`）。备份扫描目录支持多个（逗号分隔），识别 `vzdump-qemu-*` / `vzdump-lxc-*` 并统计从未备份/过期 guest。

### `network` — 网络

- 生成 `vmbr`、`bond`、VLAN 接口、MTU、DNS、IPv6 开关配置（受管块，自动备份）。
- **安全应用**：
  1. `ifreload -a` 前保存副本；
  2. 应用成功后在后台安排 `--timeout`（默认 120 秒）自动回滚；
  3. 按回车或执行 `pve-tools network confirm` 取消回滚；
  4. 应用失败立即自动回滚。
- PVE 防火墙：启用/关闭、放行端口（自动补齐 22/8006 基础规则）、查看规则。
- 删除/恢复均有备份。

```bash
pve-tools network bridge add vmbr1 --ports eth1 --address 10.10.10.1/24 --vlan-aware
pve-tools network apply --timeout 120
pve-tools network confirm
```

### `storage` — 存储

`pvesm status` 可视化、物理磁盘与 SSD/HDD 统计、SMART、ZFS（状态/scrub/trim/创建/销毁）、LVM 摘要、存储使用率告警（超阈值退出码 1）、NFS/CIFS/dir/zfspool 添加与移除。

### `guest` — 虚拟机 / 容器

统一 `qm`/`pct` 操作：列表（含统计）、状态、启停、快照（列表/创建/回滚/删除）、克隆、迁移、配置查看、安全键修改、扩容、磁盘添加（自动分配 `scsiN`）、Guest Agent 指引、解锁、转模板。

### `backup` — 备份与恢复

- 自有任务配置 `/etc/pve-tools/backup.conf`（`name|vmid|storage|mode|compress|keep|schedule`）。
- `vzdump` 立即备份，失败继续并汇总。
- systemd timer 每日定时（`pve-tools-backup.timer`）。
- 按 guest 保留最近 N 份，删除前列出并确认。
- 备份年龄表、`qmrestore`/`pct restore` 恢复为新 guest。
- PBS 接入指引与 backup 类存储状态。

### `monitor` — 监控告警

- 渠道：Webhook（JSON POST）、Telegram Bot、邮件（`mail`/SMTP）。
- 阈值：CPU/内存/根分区/温度/备份天数。
- `monitor check` 复用 `health` 采集，有告警时下发通知并返回非 0。
- systemd timer 周期巡检（默认 15 分钟）。
- `exporters`：查看/安装 `node_exporter`，说明 `pve-exporter`。

### `security` — 安全加固

- 弱项扫描：root 密码登录、密码认证、SSH 端口、fail2ban、防火墙、`/etc/pve` 权限、安全更新、证书。
- SSH 加固：drop-in 配置 + `sshd -t` 校验 + 失败自动回滚；改端口时默认保留 22 过渡。
- fail2ban：sshd jail，存在 pveproxy 日志时追加对应 jail。
- TOTP（`libpam-google-authenticator`）、auditd 关键文件写审计。
- 防火墙操作复用 `network` 模块。

### `maintenance` — 系统维护

更新（`upgrade`/`full-upgrade`/仅安全）、可升级列表、内核安装/卸载/固定（`proxmox-boot-tool`）、清理（apt/journal/旧日志/旧内核）、证书信息与重建、重启检查、时区、主机名、集群创建/加入、`pveam` 模板索引。

### `tools` — 性能与诊断

`fio` 磁盘基准（无 fio 用 dd 兜底）、`ioping` 延迟、`iperf3` 带宽、外网测速、`sysbench` CPU、`pveperf`、ZFS ARC、conntrack、socket/监听端口、温度、负载/IO 概览。

### `config` — 配置与自更新

配置查看/读取/修改（白名单）、路径、默认镜像、`git pull` 自更新、依赖检查、日志查看/清理、卸载（输入 `REMOVE`，保留备份/日志）。

## CLI 用法

```bash
pve-tools                       # 交互主菜单
pve-tools <模块>                # 模块菜单
pve-tools <模块> <动作> [参数]  # 非交互
```

全局选项（可放在任意位置）：

| 选项 | 说明 |
| --- | --- |
| `-y, --yes` | 自动确认（危险操作仍建议先 `--dry-run`） |
| `-n, --dry-run` | 只显示将要执行的变更 |
| `--json` | 查询类动作输出 JSON |
| `--no-color` | 关闭颜色 |
| `-v, --verbose` | 调试日志 |
| `-q, --quiet` | 仅警告/错误 |
| `--offline` | 跳过联网步骤 |
| `-h, --help` / `-V, --version` | 帮助 / 版本 |

模块级参数（如 `--path`、`--host`）会原样传递给模块。

示例：

```bash
sudo pve-tools sources set ustc --yes
sudo pve-tools optimize sysctl apply network
sudo pve-tools passthrough enable
sudo pve-tools health check --json
sudo pve-tools guest snapshot create 100 before-upgrade "升级前"
sudo pve-tools backup job add daily-all all local --compress zstd --keep 7
sudo pve-tools backup schedule install 03:30
sudo pve-tools monitor threshold set disk 90
sudo pve-tools security ssh harden --port 2222
sudo pve-tools maintenance cleanup --aggressive
```

退出码约定：

| 码 | 含义 |
| --- | --- |
| `0` | 成功 |
| `1` | 执行失败 / 检查未通过 |
| `2` | 参数或用法错误 |

## 安全设计

1. **变更前备份**
   `write_file` / `managed_block` / `ensure_line` / `remove_lines` 都会先备份，并记录到
   `/var/backups/pve-tools/<run-id>/manifest.tsv`（`时间 原路径 备份路径`）。
   可用 `pve-tools sources restore` 或直接按清单恢复。

2. **演练模式**
   所有写操作都遵守 `--dry-run`，只打印计划，不落盘、不执行命令。

3. **确认机制**
   非交互环境（无 TTY）默认拒绝需要确认的操作；必须显式 `--yes`。

4. **审计日志**
   `/etc/pve-tools/audit.log`：时间、执行用户、动作摘要。

5. **网络回滚**
   `network apply` 成功后会创建 systemd 瞬时定时器；超时未确认则恢复旧 `interfaces` 并 `ifreload`。

6. **SSH 自校验**
   `sshd -t` 失败立即恢复原 drop-in。

7. **不越权自动化**
   例如 `vendor-reset` 只给出来源与步骤，不自动下载编译第三方内核模块；`local-lvm` 合并、卸载等需要输入确认词。

## JSON 与监控集成

```bash
pve-tools health json | jq .
pve-tools guest list --json | jq '.summary'
pve-tools storage usage --json | jq '.critical_count'
```

定时巡检（告警渠道配置好后）：

```bash
sudo pve-tools monitor timer install --interval 15
systemctl list-timers 'pve-tools-*'
```

`health check` / `monitor check` 在有严重问题时返回非 0，可直接用于 cron 告警或 CI 巡检。

## 配置

配置文件 `/etc/pve-tools/config.conf`（安装时从 `config.example.conf` 生成），键值格式，无需重启。工具自身的运行状态（当前镜像、优化方案、SSH 加固状态等）保存在 `/etc/pve-tools/state.conf`，由程序自动维护。

```bash
pve-tools config show
pve-tools config set health_backup_max_days 7
pve-tools config paths
```

常用键：

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `mirror` | 空 | 默认镜像站 |
| `health_backup_dirs` | `/var/lib/vz/dump` | 备份扫描目录（逗号分隔） |
| `health_backup_max_days` | `14` | 备份过期阈值 |
| `health_root_warn` / `health_root_crit` | `85` / `95` | 根分区阈值 |
| `backup_storage` | `local` | 默认备份存储 |
| `backup_keep` | `7` | 默认保留份数 |
| `monitor_*` | — | 告警渠道与阈值（写入 `monitor.conf`） |

## 目录结构

```text
pve-tools                    # 入口（参数解析 / 主菜单）
install.sh                   # 安装器
config.example.conf          # 配置示例
lib/
  core.sh                    # 日志、权限、确认、执行、备份、JSON、配置
  ui.sh                      # 颜色、标题、菜单
modules/
  sources.sh optimize.sh passthrough.sh health.sh network.sh storage.sh
  guest.sh backup.sh monitor.sh security.sh maintenance.sh tools.sh config.sh
tests/
  run.sh lib.sh test_*.sh    # 测试套件（Mock PVE 命令）
docs/
  design.md                  # 架构与模块契约
```

## 开发与测试

```bash
# 运行全部测试（无需真实 PVE）
bash tests/run.sh

# 语法检查
bash -n pve-tools lib/*.sh modules/*.sh

# ShellCheck
shellcheck -x pve-tools lib/*.sh modules/*.sh

# 只跑某个套件
bash tests/run.sh core
```

测试通过 `PVE_TOOLS_ROOT` 把 `/etc`、`/var` 等路径重定向到临时目录，并用 `tests/lib.sh` 生成 `qm`/`pct`/`pvesm`/`systemctl` 等 Mock，因此可以在任意 Linux 或 Git Bash 上运行。

新增模块只需：

1. 在 `modules/` 下创建 `<name>.sh`；
2. 实现 `module_<name>_menu()` 与 `module_<name>_run()`；
3. 把模块名加入入口的 `PT_MODULES` 数组与主菜单。

详见 [docs/design.md](docs/design.md)。

## 常见问题

**Q：非交互执行提示“非交互模式（未使用 --yes），跳过”？**
需要确认的操作必须加 `--yes`，或先在 TTY 中运行一次。

**Q：换源后 `apt update` 失败怎么办？**
执行 `pve-tools sources restore` 恢复最近一次备份；或 `pve-tools sources set official` 回到官方源。

**Q：改网络后 SSH 断了？**
`network apply` 默认安排了自动回滚（120 秒）。若已断线，等待回滚后重连；也可通过 PVE 控制台执行
`cp /run/pve-tools/net-backup.interfaces /etc/network/interfaces && ifreload -a`。

**Q：升级 pve-manager 后订阅弹窗又出现了？**
执行 `pve-tools sources nag-hook install` 安装 APT 钩子，之后升级会自动重放补丁。

**Q：会修改我的虚拟机吗？**
只有显式执行 `guest` / `backup` / `storage` 的写操作才会；所有查询类命令只读。

**Q：支持 PVE 9 / Debian 13 吗？**
支持，`debian_codename` 会识别 `trixie`，deb822 源与 Ceph `squid` 均已适配。

## 兼容性与免责声明

- 目标环境：Proxmox VE 7.x / 8.x / 9.x（Debian 11/12/13），Bash ≥ 4.4，root 权限。
- 在生产环境使用前，请先用 `--dry-run` 预演，并确认已了解对应操作的影响。
- 本项目按 MIT 协议开源；对因使用本工具造成的数据丢失或服务中断不承担责任。
- `sources` 的订阅弹窗补丁仅影响本机 Web UI 显示，请遵守 Proxmox 的订阅条款。

## License

[MIT](LICENSE)
