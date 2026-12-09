# 五金商城运维文档

> 本文件是运维资料的**唯一入口**。文档只在仓库，不上服务器；服务器上只放脚本。
> 相关决策见 [ADR-0012](../adr/0012-ops-incident-evidence-directory.md)。

## 1. 四类资料，不要再用“日志”统称

“日志”这一个词同时指四件生命周期完全不同的事，出事时最容易因此找错地方。先分清：

| 类型 | 是什么 | 谁产生 | 放在哪 | 生命周期 |
|---|---|---|---|---|
| **运行时日志** | 应用、容器、内核、journald 持续写入的流水 | 应用 logback、Docker `json-file`、journald | 容器 `/var/log/hardware-mall/`、`docker logs`、journald | 自动滚动（logrotate 14 天、journald vacuum、`docker-compose.prod.yml` 的 `10m×3`），会丢 |
| **事故证据包** | 一次事故的只读取证快照，一次事故一份 | `scripts/ops/auto-capture.sh` / `manual-capture.sh` | `/var/log/hardware-mall/incidents/<事故 ID>/` | 保留 30 天或 1 GB，见第 5 节 |
| **运维脚本** | 可重复执行的采集、清理、安装脚本 | 仓库 `scripts/ops/` | 随 release kit 部署到 `/opt/hardware-mall/scripts/ops/` | 每次发布替换，版本跟随镜像 |
| **运维文档** | 术语、目录契约、复盘模板、ADR | 仓库 `docs/ops/` 与 `docs/adr/` | **只在仓库** | 随代码评审演进，服务器上没有副本 |

判据：会自己滚动的叫运行时日志；为了“这一次事故”停下现场抓下来的叫证据包；能重复执行的 `.sh` 叫脚本；说明怎么做的 Markdown 叫文档。

## 2. 目录契约

宿主机只有一个证据根目录，**禁止**使用 `/root/incident-*`、`/tmp` 或临时随机目录：

```
/var/log/hardware-mall/            # 0700 root-only
├── incidents/                     # 唯一证据根目录（INCIDENT_ROOT）
│   ├── 20261208-143000-auto/      # 自动取证
│   ├── 20261208-160500-manual/    # 人工复盘
│   └── latest -> 20261208-160500-manual
├── watchdog.log                   # 自动取证 cron 输出（运行时日志）
├── prune.log                      # 清理任务输出（运行时日志）
└── backup.log                     # 数据库备份输出（运行时日志）

/var/lib/hardware-mall/watchdog/   # 触发计数与冷却状态（STATE_DIR），不是证据
```

- **事故 ID**：本地时间 `YYYYMMDD-HHMMSS` 加角色后缀，只有 `-auto` 与 `-manual` 两种；
  例 `20261208-143000-auto`。
- **`latest`**：软链，永远指向最近一次采集完成的包。`ls -l .../latest` 一条命令找到现场；
  清理任务永远不会删除它的目标。
- 同一秒内重复人工取证会顺延到下一秒；脚本发现自己创建目录，不再让人先建一个文件夹。
- 当前按**单机扁平**设计，不做 hostname 子目录；主机名只写进 MANIFEST，供将来多机追溯。

### 包内结构（固定六个子目录）

| 子目录 | 内容 |
|---|---|
| `host/` | 当前系统状态、时间窗 journal、上一轮内核日志、sar 原始文件、cron/timers |
| `containers/` | `docker ps`、`docker stats`、inspect 与容器日志 |
| `app/` | 窗口内应用日志导出、`window.txt`、`log-files.txt` |
| `db/` | MySQL 状态、processlist、慢查询与日志引用 |
| `cache/` | Redis `INFO` 与日志引用 |
| `network/` | 套接字、conntrack、网络统计 |

根目录固定三个文件：`MANIFEST.txt`（采集清单）、`notes.md`（复盘草稿）、`missing.txt`
（缺失项与原因）。缺失项**必须写原因**，不能留空——留空会被误读成“没有问题”。

## 3. MANIFEST 字段

`MANIFEST.txt` 的键值段固定为以下顺序，值一律单行：

| 字段 | 含义 |
|---|---|
| `incident_id` | 事故包目录名，如 `20261208-143000-auto` |
| `trigger` | 触发源：`auto` 包记录命中的 `health` / `cpu` / `load` / `psi` / `disk`（可逗号分隔）；`manual` 包记录 `manual` |
| `detected_at` | 检测到异常的时间（人工包默认等于窗口结束时间） |
| `collected_at` | 取证完成时间 |
| `window_start` / `window_end` | 采集时间窗的绝对时间（ISO 8601） |
| `window` | 时间窗的可读形式 |
| `hostname` | 主机名，为将来多机追溯保留 |
| `kernel` | 内核版本 |
| `release_tag` | 线上镜像 tag（部署时写入的 commit sha） |
| `image_tags` | 被采集容器使用的镜像 tag |
| `collector_role` | 采集角色/脚本名，如 `ops/manual-capture.sh` |
| `collector_path` | 采集脚本绝对路径 |
| `collector_sha256` | 采集脚本及其依赖库的组合摘要，确认证据由哪版脚本产生 |
| `sensitive_warning` | 固定敏感信息警告 |

键值段之后是三个清单段，没有内容时写 `(none)`：

- `included:` 实际写入的文件（相对包路径）；
- `missing:` 缺失项及原因（与 `missing.txt` 同步）；
- `truncated:` 被截断或跳过的文件及原因（例如应用日志达到 200 MB 上限）。

## 4. 常用命令

所有脚本只读采集，**不重启、不停止、不删除**任何容器或主机服务。自动取证是唯一例外：
允许向 JVM 发送 `SIGQUIT` 获取线程栈，JVM 不会因此退出。

### 人工复盘（任意时间窗）

```bash
# 默认最近 60 分钟；时间接受 date(1) 可解析的绝对/相对写法
sudo bash /opt/hardware-mall/scripts/ops/manual-capture.sh \
  --since '2026-12-08 14:00' --until '2026-12-08 15:00'
```

- 等价环境变量：`INCIDENT_SINCE` / `INCIDENT_UNTIL`（参数优先）。
- 应用日志只复制当前 `application.log` 与修改时间落在窗口前后各 1 小时内的轮转文件，
  按新到旧复制；累计超过 `APP_LOG_MAX_BYTES`（默认 209715200，即 200 MB）时保留最大文件的
  尾部，并把截断写进 MANIFEST 的 `truncated`。
- 未安装的工具或不可读的日志不会让取证失败，而是进 `missing.txt` 并说明原因。

### 自动取证（root cron，每分钟）

```bash
sudo bash /opt/hardware-mall/scripts/ops/auto-capture.sh
```

默认阈值（全部可用环境变量覆盖）：

| 触发源 | 默认阈值 | 对应变量 |
|---|---|---|
| `health` | 健康检查连续失败 2 次 | `HEALTH_URL`、`HEALTH_FAIL_THRESHOLD` |
| `cpu` | 使用率 > 50% 持续 3 分钟 | `CPU_THRESHOLD`、`CPU_SUSTAIN_MIN` |
| `load` | load1 > 2 × 核数持续 3 分钟 | `LOAD_MULTIPLIER`、`LOAD_SUSTAIN_MIN` |
| `psi` | io/cpu `some avg10` > 20 持续 2 分钟 | `PSI_IO_THRESHOLD`、`PSI_CPU_THRESHOLD`、`PSI_SUSTAIN_MIN` |
| `disk` | 读吞吐 > 20 MB/s 持续 5 分钟 | `DISK_READ_THRESHOLD_MB`、`DISK_READ_SUSTAIN_MIN` |

- 冷却 `COOLDOWN_MIN` 默认 30 分钟；单次运行（含采集）预算 `CAPTURE_BUDGET_SECONDS`
  默认 30 秒，上一轮未结束时本轮直接跳过——取证不能放大故障。
- 容器不在运行（发布窗口）时直接退出，不计失败、不写状态、不生成包。
- `INCIDENT_CAPTURE_FORCE=1` 绕过阈值与冷却，只用于演练和测试。
- 自动包只记录应用日志的元数据（文件名、大小、mtime），不复制日志正文。
- 连续计数与冷却状态在 `/var/lib/hardware-mall/watchdog/`，可用 `STATE_DIR` 覆盖。

### 清理

```bash
# 默认 dry-run：只打印 would delete，不动文件
sudo bash /opt/hardware-mall/scripts/ops/prune-evidence.sh
# 真正删除
sudo bash /opt/hardware-mall/scripts/ops/prune-evidence.sh --apply
```

### 宿主机安装/升级 cron 与 logrotate

```bash
# 默认 dry-run，先看计划
sudo bash /opt/hardware-mall/scripts/ops/install-ops.sh
sudo bash /opt/hardware-mall/scripts/ops/install-ops.sh --apply
```

- 幂等：用 `# BEGIN/END hardware-mall ops` 标记块管理 root crontab，重复执行不会重复追加。
- 安装 cron：每分钟 `auto-capture.sh`，每天 04:30 `prune-evidence.sh --apply`。
- 安装 `/etc/logrotate.d/hardware-mall`：只轮转 `watchdog.log`、`prune.log`、`backup.log`
  （daily、rotate 14、compress），**不接管** journald、MySQL、Redis 自己的日志。
- 安装前自检 `docker`、`curl`、取证脚本可执行；安装后自检目录 0700、cron 内容与
  logrotate 语法；只允许 root 执行（含 dry-run）。

## 5. 保留与权限

### 保留策略（先到者为准）

- 包目录 mtime 超过 **30 天**，或所有包总量超过 **1 GB**（1073741824 字节）。
- 超限时先删最旧的 `-auto` 包，再删最旧的 `-manual` 包，各自从旧到新。
- **永不删除 `latest` 指向的包**；删除后若 `latest` 目标消失，自动重指到最新存活包，
  没有包时删除悬空软链。
- 默认 dry-run；`--apply` 才删除。每天 04:30 由 cron 执行，删除记录追加到 `prune.log`。
- 只处理符合 `<YYYYMMDD-HHMMSS>-auto|manual` 的目录；其他目录、文件以及 `/root`、`/tmp`
  下的内容一律不碰。

### 权限与敏感信息

- `/var/log/hardware-mall` 与每个事故包都是 **0700 root-only**（包内文件 0600），
  由 `umask 077` + `chmod` 保证。
- 导出用 root 打包；**不自动上传**任何证据。包内含 JWT、openid、手机号等敏感信息，
  MANIFEST 固定写敏感信息警告。
- 复盘文档提交到仓库前必须脱敏：不写 token、手机号、openid、完整订单号、密钥。
- 运行时日志由 logrotate / journald / Docker 自己滚动；证据包由 `prune-evidence.sh` 清理，
  两套保留规则互不接管。

## 6. 出事前 10 分钟清单

目标：先固定现场，再恢复服务。**重启会销毁线程栈、`/proc`、conntrack 等现场**，
所以重启前必须确认证据已经落盘。

1. **记录时间与现象**（0 分钟）：何时开始、哪些端不可达、CPU/内存/磁盘告警、最近一次发布
   时间。发布在故障之后发生并不构成因果，不要因此跳过取证。
2. **不要先重启**：先执行人工取证，时间窗覆盖故障开始到当前：
   ```bash
   sudo bash /opt/hardware-mall/scripts/ops/manual-capture.sh \
     --since '2026-12-08 14:00' --until now
   ```
3. **确认包已生成**：`ls -l /var/log/hardware-mall/incidents/latest`，并 `readlink` 看它指向
   本次事故 ID。
4. **读 `MANIFEST.txt` 的 `missing` / `truncated`**：知道哪些证据没拿到、为什么没拿到，
   这比假装完整更重要。
5. **补齐 `notes.md` 摘要与时间线**：趁记忆新鲜写下检测时间、告警 ID、你的操作顺序。
6. **保存外部信号**：云监控事件 ID/截图、外部拨测记录、控制台执行记录。整机卡死时本机
   cron 也可能跑不了，云端告警和外部拨测是唯一可靠的兜底。
7. **检查自动包**：若 cron 已触发，`latest` 之外还应有 `<时间>-auto` 包；不要删除它。
8. **重启前最后确认**：`latest` 包目录非空、`MANIFEST.txt` 已生成、`notes.md` 已写摘要。
   只有确认后才重启。
9. **重启后补采**：把上一轮内核日志、重启后的基线状态记进复盘；不要覆盖原包。
10. **24 小时内写复盘**：用 [事故复盘模板](事故复盘模板.md)，包含摘要、时间线、证据、
    已排除假设、根因、行动项、验证；脱敏后提交到 `docs/ops/`，并在本文件第 7 节登记。

出事后**不要**：`rm -rf` 任何 `incidents` 目录、把证据复制到 `/tmp` 或 `/root`、自动上传、
在证据包上原地改文件。需要整理时新建一个 manual 包。

## 7. 复盘与决策索引

- [事故复盘模板](事故复盘模板.md)
- [生产磁盘 I/O 限速事件复盘（2026-12-02）](2026-12-02-磁盘IO限速事件复盘.md)
- [ADR-0012：事故证据目录与运维资料边界](../adr/0012-ops-incident-evidence-directory.md)
- [发布与数据库迁移 Runbook](../release-runbook.md)

新增复盘时：复制模板 → 按上文结构填写 → 文件名用 `<日期>-<事件简述>复盘.md` → 加到本节索引。

## 8. 发布边界

- `scripts/ops/` 随 release kit 上服务器（见 `.github/workflows/backend-admin-deploy.yml`），
  部署后服务器上有最新采集脚本。
- `docs/` **不进 release kit**：操作员和开发者是同一人，仓库就是唯一真相源，服务器上不需要
  文档副本，避免两份内容漂移。release kit 的 `tar` 列表只含 compose、迁移与 `scripts/`
  下的脚本，不包含任何 `docs/` 路径；新增文档时不要往里加 `docs/`。
- 取证脚本不接 CI（沿用 #108 的决定），测试在本地和 PR 证据中运行：
  `bash scripts/ops/tests/test-*.sh`。运维工具不进入发布门禁。
