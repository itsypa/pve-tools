# 更新日志

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [1.2.0] - 2026-11-28

修复与运维体验改进，无破坏性变更；建议 1.1.0 用户升级。

### 实机修复：PVE 网页「节点 → 网络」面板为空

- 现象：`pvesh get /nodes/<node>/network` 正常，网页里却一条接口都不显示；`ifreload -a`、`ip a` 也都正常。
- 根因：`/etc/network/interfaces` 权限变成 `600 root:root`。PVE 网页端由 `pveproxy`（`www-data`）
  解析该文件，读不到就只能得到空配置；root 下的 `pvesh`/`ifreload` 不受影响，所以故障很隐蔽。
- 仓库内诱因：`network bridge del` 用 `mktemp`（0600）生成临时文件后 `mv` 覆盖，未恢复权限。
- 修复：新增 `net_fix_perm`，`bridge del`/`apply`/`restore` 等写入路径统一把权限修正为 644；
  `network status` 展示文件权限，并在 `www-data` 读不到时给出提示。新增回归测试
  `test_remove_stanza_fixes_perm`。

### 全量排查：写入权限与 PVE 机制冲突

- `write_file`：新建系统文件统一 `chmod 644`，不再受调用者 umask 影响（root 的 umask 为 077 时
  会生成 600 的配置/unit 文件，非 root 读者直接失败）。
- `managed_block`：覆盖前记录并恢复原文件的权限与属主（`/etc/pve` 下是 `root:www-data`）；
  补上写入与 `mv` 的失败检查，rename 不可用时回退为原地写入（兼容 pmxcfs）。
- `network`：检测到 `interfaces.new`（PVE 网页上未应用的改动）时拒绝修改网络配置，
  `network status` 给出提示，`--json` 增加 `pending_changes` 字段。
- 新增回归测试：新建文件权限、受管块保留权限、pending 改动拒绝写入。

### 备份保留策略

- 新增 `config backup [show]`：查看变更备份的份数与占用。
- 新增 `config backup clean [--days N] [--keep K]`：保留最近 K 份（默认 5），其余仅删除超过
  N 天（默认 30）的；带预览、确认、`--dry-run` 与审计，当前运行目录永不删除。
- `install.sh` 安装/更新后只保留最近 2 份 `<安装目录>.bak.*`（每份约 0.5 MB），其余自动清理。
- 新增备份清理、dry-run 与安装备份回收三个测试。

### 在线更新可用性

- 新增配置键 `gh_proxy`：把 GitHub 加速前缀持久化，`pve-tools update` 自动走代理，
  不必每次带 `PVE_TOOLS_GH_PROXY`；环境变量仍然优先。
- `gh_proxy` 校验必须为 `http(s)://` 开头；失败提示改为直接给出可复制的修复命令。
- 直连 `raw.githubusercontent.com` 被阻断时（超时且 0 字节），`update --check` 现在可一条命令自救。

## [1.1.0] - 2026-11-28

首个版本。目标：覆盖 PVE 宿主机日常运维全流程，并保证变更可回滚、可审计、可自动化。

### 新增

- **框架**
  - 模块化 Bash 入口（TUI 菜单 + 非交互 CLI），全局 `--yes / --dry-run / --json / --offline / -v / -q`。
  - 统一日志（`/var/log/pve-tools/<run-id>.log`）与审计（`/etc/pve-tools/audit.log`）。
  - 所有文件写入自动备份到 `/var/backups/pve-tools/<run-id>/`，支持按文件恢复。
  - `managed_block` 受管配置块，重复执行幂等。
  - 测试隔离：`PVE_TOOLS_ROOT` 重定向 + Mock PVE 命令 + Bash 测试套件。

- **sources**：PVE / Debian / Ceph / LXC 换源；deb822 与 legacy 双格式；9 个镜像站；禁用企业源；订阅弹窗补丁与 APT 自动重放钩子；一键恢复。
- **optimize**：sysctl 方案（vm/network/storage/all，含 BBR 检测）、GRUB 内核参数、CPU 调度器持久化、swap/zram、journald、TRIM、nofile、chrony、local-lvm 合并、预设方案。
- **passthrough**：IOMMU 检测与开启、IOMMU 分组、vfio 绑定/解绑、VM 挂载（槽位自动分配、all-functions、x-vga、romfile）、VBIOS 提取、vendor-reset 指引。
- **health**：主机/资源/ZFS/服务/更新/备份/证书/温度/OOM/dmesg 巡检；`check` 退出码；JSON；SMART 汇总与测试；实时监视。
- **network**：网桥、Bond、VLAN、MTU、DNS、IPv6、PVE 防火墙；`apply` 超时自动回滚与 `confirm`；错误立即回滚。
- **storage**：存储状态/使用率告警、物理磁盘与 SSD/HDD 统计、SMART、ZFS 池管理、LVM、NFS/CIFS/dir/zfspool 添加、存储移除。
- **guest**：VM/CT 统一列表与状态、启停、快照、克隆、迁移、配置查看、安全键修改、扩容、磁盘添加、Agent 指引、解锁、转模板。
- **backup**：备份任务、立即备份、systemd 每日定时、保留策略、备份年龄、恢复、PBS 指引。
- **monitor**：Webhook / Telegram / 邮件告警、阈值、`check`、定时巡检、node_exporter 引导。
- **security**：弱项扫描、SSH 加固（`sshd -t` 失败自动回滚）、fail2ban、TOTP、auditd、防火墙。
- **maintenance**：更新（常规/完整/仅安全）、内核安装/卸载/固定、清理、证书、重启检查、时区、主机名、集群、模板索引。
- **tools**：fio/dd 磁盘基准、ioping、iperf3、外网测速、sysbench CPU、pveperf、ZFS ARC、conntrack、socket、温度、负载概览。
- **config**：配置读写（白名单）、路径、默认镜像、git 自更新、依赖检查、日志清理、卸载。
- **安装与文档**：`install.sh`、`Makefile`（test/lint/dist）、README、架构文档、配置示例。

### 在线更新

- `pve-tools update` / `pve-tools config update` 支持非 git 安装：读取远端版本、比较后下载
  最新安装器并原地覆盖，保留 `/etc/pve-tools` 配置与旧版本备份。
- 支持 `--check`（只检查）、`--force`（同版本强制重装）、`--dry-run`。
- 更新时把 raw 源传给安装器，优先逐文件下载，避免 GitHub 归档超时。

### 在线安装

- `install.sh` 支持自举：本地有安装包时按本地安装；通过 `curl ... | bash` 运行时自动下载
  GitHub 分支压缩包（默认 `itsypa/pve-tools` 的 `main`），解压到临时目录后安装。
- 支持 `PVE_TOOLS_REPO_OWNER` / `PVE_TOOLS_REPO_NAME` / `PVE_TOOLS_BRANCH` /
  `PVE_TOOLS_ARCHIVE_URL` / `PVE_TOOLS_GH_PROXY` / `PVE_TOOLS_ARCHIVE_SHA256`。
- 安装时把 `install.sh` 一并放到安装目录，在线安装后也可直接卸载。
- 归档下载被阻断时自动回退到 `raw.githubusercontent.com` 逐文件下载（依赖 `MANIFEST` 清单），
  因此只要 raw 可访问，直连也能完成在线安装。
- 新增本地包、在线压缩包、管道、raw 回退四种安装方式测试。

### PVE 9 实机测试修复

- 内核管理适配 PVE 9 的 `proxmox-kernel-*-signed` 包名（兼容旧版 `pve-kernel`），修复内核列表/重启检查/安装卸载。
- `pvesm status` 容量列单位为 KiB，存储总量/可用量换算为字节，修正 1024 倍偏差。
- `lsblk -P` 解析改用 ASCII 单元分隔符，修复空 MOUNTPOINT 字段被 `read` 合并导致的列错位；thin-pool 重复设备按名称去重。
- `sources restore` 只恢复 `/etc/apt/sources.list*`，并删除本次运行新建的源文件（通过 `created.tsv` 跟踪），实现真正的一键回滚。
- `--dry-run` 成功提示统一标注 `[dry-run]`；`backup run` 在演练时不再报告“成功”，并先校验 guest 是否存在。
- `monitor status` 定时器状态不再重复输出；备份无记录时显示“无”而不是 `-1 天前`。
- `security scan` 不再把 PVE 默认的 `/etc/pve 755 root:www-data` 误报为高危（仅世界可写才告警）。
- `tools arc` 在无 ARC 访问时不再提示“命中率偏低”。

### 整体审查中的修复

- 配置与状态分离：`cfg_*` 写 `config.conf`，`state_*` 写 `state.conf`，修复 `config set mirror` 与 `sources` 读取不一致的问题。
- 官方镜像 URL：`official` 不再错误拼接 `/proxmox`，PVE/Ceph/Debian 分别使用正确路径。
- `guest list` 解析 `pvesh` JSON 时不再丢失最后一个对象。
- 解除最后一个 vfio 设备时清空受管配置，避免残留 `ids=`。
- `backup run-all` 自动跳过模板。
- Ceph 代号识别不再误取 `stable`。
- 菜单输入无效时不再被当作“返回”，而是重新显示菜单。
- 安装器增加符号链接失败检查、卸载清理 APT 钩子，并支持 `PVE_TOOLS_CONF_DIR`（测试/便携）。
- `--dry-run` 纯度：`cfg_set/state_set`、审计日志、node_exporter 安装与 TOTP 安装均不再产生实际写入。
- 删除 `vmbr0`/默认路由所在网桥时要求输入名称确认。
- 新增安装布局测试、JSON 输出测试、CLI 分派与只读入口冒烟测试。

### 已知限制

- 无真实 PVE 集群环境下的自动化测试；测试基于 Mock 与纯函数覆盖。
- 推送后 `raw.githubusercontent.com` 有 1–5 分钟 CDN 缓存，立即 `update` 可能拉到旧版本。
- `backup list/age/prune` 只扫描本地备份目录（默认 `/var/lib/vz/dump`），不含 PBS 上的快照。
- 第三方内核模块（vendor-reset）仅提供指引，不自动编译安装。
- 订阅弹窗补丁依赖 `proxmoxlib.js` 中的现有判断语句；上游若重写该逻辑，需要更新补丁规则。
