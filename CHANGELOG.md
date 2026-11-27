# 更新日志

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [1.0.0] - 2026-11-28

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

### 已知限制

- 无真实 PVE 集群环境下的自动化测试；测试基于 Mock 与纯函数覆盖。
- `backup list/age/prune` 只扫描本地备份目录（默认 `/var/lib/vz/dump`），不含 PBS 上的快照。
- 第三方内核模块（vendor-reset）仅提供指引，不自动编译安装。
- 订阅弹窗补丁依赖 `proxmoxlib.js` 中的现有判断语句；上游若重写该逻辑，需要更新补丁规则。
