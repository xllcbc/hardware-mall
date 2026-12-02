# 生产磁盘 I/O 限速事件复盘（2026-12-02）

> 2026-12-02 修订：初版把根因写成「日志双写 / 写放大」，已被 sar 实测数据推翻。事件期间读写 IOPS 比 154:1，后段接近 600:1；写与常态一致，打满磁盘 BPS 的是读。

## 事件摘要

| 项 | 内容 |
|---|---|
| 时间 | 2026-12-02 06:18:46（CST，阿里云事件 publishTime） |
| 告警 | `Instance:StoragePerformanceReachLimit:Executed`，reasonCode `SysDiskBPS`，WARN |
| 现象 | 应用无响应、三个容器健康检查连续超时、SSH 登录卡住；**读风暴从约 06:13 持续到 11:37:52 重启**，约 5.3 小时 |
| 结论 | 系统盘 BPS 被一个**持续 5 小时的读循环**顶在限速上限（约 111MB/s），写仅 20–270KB/s。不是写放大、不是一次性扫描、不是 CPU 不足 |

## 实测证据（sar，2026-12-02）

| 时间窗 | 读 | 写 | 读 IOPS | 写 IOPS | 平均请求 | 队列深度 | await | %util |
|---|---|---|---|---|---|---|---|---|
| 06:10:00（基线） | 49 KB/s | 22 KB/s | 3.4 | 2.2 | 12.7 KB | 0.01 | 2 ms | 0.15% |
| 06:10–06:20:48 | **70.3 MB/s** | 0.26 MB/s | 1232 | 8 | 56.9 KB | **114.5** | **92 ms** | 59% |
| 06:20:48–06:30:29 | **111 MB/s** | 20.7 KB/s | 1825 | 3 | — | — | — | — |
| 06:42–10:58（每 10 分钟） | **111 MB/s**（217,03x blocks/s，方差 <0.1%） | 3 IOPS | ~1800 | ~3 | — | — | — | — |
| 11:37:52 | 重启 | | | | | | | |
| 11:50:20 | 36 KB/s | 20 KB/s | 1.4 | 2.0 | — | — | — | — |

- 读吞吐从 06:20 起**平顶在 111MB/s 直到重启**，5.3 小时累计约 2.1TB；盘上只有 21GB 数据 → 相当于同一批文件被读了约 100 遍。
- 平顶、方差极小，说明背后是一个**持续重复读**的进程被限速器压在上限上，不是一次性扫描（扫描几分钟就会结束），也不是业务读。起始时间约 06:13:24，与 `apt-daily-upgrade` 启动重合；但 apt 在 06:20 前已结束，解释不了后续 5 小时。
- 平均请求 57KB、顺序读、队列深度 114：大文件顺序读特征。
- 多日对照：此前一周最大读峰是 11-28 06:30 的约 17MB/s，12-02 是它的 4–6 倍；平时读在 0.2–2MB/s。事件当天写始终在 20–270KB/s，与常态 20KB/s 同量级。
- virtio 盘的 `%util` 不可靠，队列深度、await 和「sysstat 采集自身延迟」才是真信号。

同期旁证（journal）：

- 06:15:07 起三个容器健康检查连续超时（`timed out starting health check`）；
- 06:16:41 / 06:19:15 内核报 `blk_mq_run_work_fn hogged CPU`；
- 06:20:41 的 sysstat 采集自身跑了 8 秒才写完；
- 06:15 起 journald 反复 `Under memory pressure, flushing caches`；
- containerd 大量 `post/forward event: context deadline exceeded`；
- 06:23:55 起应用日志出现 MySQL 通信超时与 Hikari 连接校验失败（`docker logs hw-backend`），DB 已无法响应——风暴的下游症状。

## 因果链

```
约 06:13:24（apt-daily-upgrade 启动）前后，某个进程开始持续读（读源未定位；HBR 已基本排除）
  → 读吞吐很快顶到限速上限 111MB/s，平顶 5.3 小时
  → 06:18:46 系统盘 BPS 触顶被限速（SysDiskBPS）
  → 容器健康检查、containerd、journald、SSH 等所有依赖落盘的路径排队
  → 请求线程与登录会话卡死，直到 11:37:52 重启读循环才消失
```

## 已排除的假设

| 假设 | 证据 |
|---|---|
| 日志双写 / 写放大 | 应用写 1.6KB/s；窗口写 ≤270KB/s；读 IOPS 是写的 154–598 倍 |
| 本地 mysqldump 备份 | 02:30 执行，不在事件窗口（与云备份 HBR 是两回事） |
| Docker 拉镜像 | 窗口内无 pull；5 小时共 13 条签名校验报错，不足以构成校验循环 |
| 阿里云安全 agent（aegis） | 事件窗口内没有任何 aegis `.log` 被写入（02:52 → 11:38 空档），文件缓存库停在 2026-06-15；没有正面证据 |
| 内核卡死任务 | `journalctl -k` 无 hung / blocked 记录（注意：journald 当时被 I/O 饿死可能丢日志；持续小读的进程也不会触发 hung_task） |
| 云备份 HBR（hbrclient） | 客户端 06:49:40 崩溃停摆 78 秒期间读吞吐仍平顶；本地日志与 `/proc/io` 均无窗口内证据（见下节） |
| apt 升级（作为持续读源） | 起始时间吻合（06:13:24），但 06:20 前已结束，解释不了 5 小时持续读；且只升级 jq/ca-certificates |
| 业务读流量 | DB 仅 2MB 且命中缓存；57KB 顺序全量读不符合业务形态 |
| Hikari 连接池耗尽 | 事后采样峰值 11 连接、0 次获取超时；本次应用卡在 MySQL 网络读超时，不是池获取超时 |

## 云备份 HBR（hbrclient）：基本排除

`ps` 发现 `hbrclient` 与 updater 常驻，曾是候选。但三条证据都指向排除：

- 06:00–11:40 窗口内，`/opt/alibabacloud/hbrclient` 下只有 `logs/updater.log` 在 11:37 被写入，客户端自身无日志落盘；
- 重启以来 `/proc/852/io` 的 `read_bytes` 仅约 116MB，当前空闲；
- `hbrclient.service` 在 06:49:40 崩溃（累计 26min55s CPU）、06:51:40 重启、09:31:49 再次崩溃；而 06:50:58 的 sar 样本覆盖了它停摆的 78 秒，读吞吐仍平顶 217,029 blocks/s——若它是唯一读源，该区间均值应掉约 15%，实际没有。

HBR 的崩溃更像被读风暴饿死（上传/校验失败），不是起因。边界：sar 是区间平均；若 unit 用 `KillMode=process`，子进程可能存活，可用 `systemctl show -p KillMode hbrclient.service` 复核。控制台执行记录可作最终确认，但优先级已降低。

## 根因（按可行动性）

1. **某个进程进入持续读循环（未定位）**：读吞吐 5 小时平顶在限速上限，说明读源无界且一直没退出，重启才终止。aegis、内核 hung task、dockerd、HBR 四条线已排除；本地日志没有留下读源的痕迹，只剩云助手执行记录与下一次现场捕获。
2. **镜像长期不清理**：约 58 对镜像、约 9GB；任何全目录读取（扫描/遍历/校验）都会被它放大，清理仍然值得。
3. **page cache 太小**：2G 内存里 buffer pool 占 512M（库只有 2MB），扫描几乎全部穿透到盘。
4. **日志与内存压力**：journald 930MB，容器日志此前无上限（已加日志上限）。
5. **监控缺位**：只盯 CPU/内存，没有读吞吐、队列深度、await、BPS 事件告警。
6. **卡死时无登录与取证手段**（密码/VNC 与取证脚本，分别处理）。

## 本次仓库改动（分支 `fix/prod-disk-io-hardening`）

| 文件 | 改动 | 与本次事件的关系 |
|---|---|---|
| `docker-compose.prod.yml` | backend/redis/admin `json-file`，10m×3 | 防止日志无限增长 |
| `.github/workflows/backend-admin-deploy.yml` | 部署与回滚均加 `--remove-orphans`；发布包纳入 `scripts/backup`、`scripts/ops` | 清理孤儿容器 |
| `scripts/ops/collect-evidence.sh` | 只读取证（内存/PSI、磁盘、I/O、Docker、MySQL、慢查询等） | 下次事故保留现场 |
| `scripts/ops/incident-capture.sh` | 健康检查失败自动取证；读吞吐触发与可写探针待 issue #107 补 | 同上 |
| 本文档 | 复盘与服务器侧操作清单 | — |

两个 ops 脚本只用于人工与 cron 调用，不接入 CI。

已评估并放弃的改动：

- **prod 日志异步 / 去 STDOUT / root WARN / 滚动策略**：实测应用只写 1.6KB/s，写侧不是原因；去掉 STDOUT 会让 `docker logs` 看不到业务日志，而文件在匿名卷里，事故时反而降低可观测性。回退。
- **`connection-timeout` 30000 → 3000**：Hikari 的超时只约束「从池里拿连接」，不约束 SQL 执行与网络读；本次报错是 `SocketTimeoutException: Read timed out`，实测峰值 11 连接、0 次获取超时。不解决本次问题，回退。
- **备份脚本 `nice` / `gzip -1` / `pipefail`**：备份在 02:30、库仅 2MB，与事件无关；不改本来在工作的脚本。

## 服务器侧待执行（root，按序）

### 1. 定位读源（先做）

已确认：读吞吐 06:20 起平顶 111MB/s，直到 11:37:52 重启；11:50 回落到 36KB/s。**读循环随重启消失**。

已排查结果：

- aegis：事件窗口内没有任何 `.log` 被写入（02:52 → 11:38 空档），文件缓存库 mtime 停在 2026-06-15 → 无正面证据；
- 内核：无 hung / blocked 记录（journald 被 I/O 饿死可能丢日志，且持续小读不会触发 hung_task）；
- dockerd：5 小时共 13 条签名校验报错，不是校验循环；
- HBR：06:49:40 崩溃、06:51:40 重启、09:31:49 再崩溃；06:50:58 的样本覆盖其停摆 78 秒仍平顶 → 基本排除（详见下节）。

剩余动作：

- `apt-daily-upgrade`：06:13:24 启动，06:51 仍在 fork（06:51:19 还有 fork 警告），PackageKit 06:57 才退出——它自己被读风暴拖慢了约 44 分钟，是受害者，不是读源。
- 控制台：云安全中心 → 扫描记录；云助手 → 执行记录（是否有 06:1x 的定时命令）。
- 云助手（aliyun-assist）是否在 06:1x 执行过命令（之前的扫描只覆盖 aegis / hbr / /var/log，漏了这里）：
  ```
  find /usr/local/share/aliyun-assist -xdev -type f -newermt "2026-12-02 06:00" ! -newermt "2026-12-02 11:40" -printf '%TY-%Tm-%Td %TH:%TM %8s %p\n' 2>/dev/null | sort | head -40
  ```
  控制台再看云助手 → 执行记录。
- 复核 HBR 的 KillMode（默认 control-group 会杀掉子进程；若是 process 需重新评估）：
  ```
  systemctl show -p KillMode hbrclient.service
  ```
- 容器/应用日志里 06:1x 的异常（应用日志在容器匿名卷里）：
  ```
  docker logs --since 2026-12-02T06:00:00 --until 2026-12-02T06:30:00 hw-backend 2>&1 | tail -100
  ```

### 2. 约束扫描（确认后）

- 控制台里把 `/var/lib/docker` 加入扫描排除（若支持），或把全盘扫描移到业务低峰。
- 无法配置时，用 cgroup v2 `io.max` 限读带宽（mq-deadline 下有效；`ionice` 无效）。先确认 agent 所属 cgroup：
  ```
  cat /proc/$(pgrep -f AliYunDun | head -1)/cgroup
  ```
  按实际路径设置读带宽上限，并用 `iostat -x 5` 验证。
- 不要关闭安全 agent 本身。

### 3. MySQL 参数

编辑 `/etc/mysql/mysql.conf.d/zz-hardware-mall.cnf`：

```ini
innodb_buffer_pool_size = 256M
max_connections = 40
```

```
sudo systemctl restart mysql
```

依据：实测库文件仅 2MB、buffer pool 实际只用了 21MB 页面、命中率 96.7%；512M 是纯占位，降下来给 page cache 留余量。binlog 保留期不动（30 天总量仅 62KB）。

### 4. 定时任务（root crontab）

```cron
* * * * * /opt/hardware-mall/scripts/ops/incident-capture.sh >> /var/log/hardware-mall/watchdog.log 2>&1
30 2 * * * DB_PASSWORD=<备份账号密码> /opt/hardware-mall/scripts/backup/db-daily-backup.sh >> /var/log/hardware-mall/backup.log 2>&1
15 4 * * * docker image prune -a -f --filter "until=336h" >> /var/log/hardware-mall/docker-prune.log 2>&1
20 4 * * * journalctl --vacuum-size=200M >> /var/log/hardware-mall/journal-vacuum.log 2>&1
```

镜像保留 14 天；回滚只需要上一版本，缺失时发布会从仓库重新 pull。**不要**执行 `docker system prune -a`。

### 5. 存量清理（确认后再删）

```
docker system df -v
docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Label "com.docker.compose.project"}}'
docker volume ls -qf dangling=true
sudo lsof +L1
```

顺序：`docker image prune -f` → `docker builder prune -f` → 逐个确认后 `docker rm` → 确认后删孤儿卷。

### 6. 云监控告警与读吞吐看门狗

- 云监控：系统盘读吞吐 > 20MB/s 持续 5 分钟、BPS 限速事件、`MemAvailable` < 150MB、容器 unhealthy。
- 本机兜底（这次盲了 5 小时，只有阿里云一条事件信号）：每分钟读 `/proc/diskstats`，读带宽超阈值并持续 N 分钟时，抓 `pidstat -d 1 5`（或 `/proc/*/io` 的 read_bytes 增量 top 10）、`iostat -x`、`ps`，追加日志并走现有告警通道；只留证据、不自动 kill。实现方式：扩展现有 `incident-capture.sh`（见 issue #107），不新增第二个 cron。

### 7. 登录能力

控制台重置 root 密码并存管；验证 VNC 管理终端可登；配通部署用户 SSH key。

## 验证

1. 部署后 `docker logs hw-backend` 仍能看到业务日志（STDOUT 保留）；`docker exec hw-backend tail -n 50 /var/log/hardware-mall/application.log` 也应有文件日志。
   （日志目录仍是匿名卷，容器重建即丢；改为宿主机 bind mount 是下一轮的待办。）
2. watchdog 演练（低峰，健康触发会产生一次线程栈）：
   ```
   sudo HEALTH_URL=http://127.0.0.1:9/health FAIL_THRESHOLD=1 COOLDOWN_MIN=0 bash /opt/hardware-mall/scripts/ops/incident-capture.sh
   ```
   确认生成完整 incidents 目录。
3. 清理后对比 `docker system df` 与 `df -h`，确认占用明显下降。
4. 部署后跑一次 `scripts/release/smoke.sh`。
5. **读风暴回归**：下一个 06:1x（或确认后的任务时间）跑 `iostat -x 5`，读吞吐应显著低于 70MB/s；仍高则说明读源未受约束。

## 后续判据（先观察，再花钱）

- **磁盘**：本次是无界读循环，不是业务流量；**升盘无效**（循环会吃满任何盘型）。先定位读源并加看门狗；只有确认是合法业务负载时才考虑 ESSD PL1 / 独立数据盘。
- **内存**：`MemAvailable` 长期 < 150MB 或 swap 活跃 → 升到 4G。与本次卡死分开决策。
- **备份保留期**：维持 30 天。
- **nginx 代理超时**：维持 shop 60s / admin 120s；缩短需重启 / 重新部署，另议。
- **JVM 堆参数**：本轮不动。

## 待确认

1. 读循环的进程身份：aegis、内核 hung task、dockerd、HBR 均已排除；只剩云助手执行记录（`/usr/local/share/aliyun-assist`）与控制台记录。若同样干净，现场证据即告丢失，转靠读吞吐看门狗。
2. 为什么 5 小时内没有任何进程级信号：当前只有阿里云 BPS 事件一条告警，本机读吞吐无人监控。
3. 登录问题（密码 / VNC）单独收敛。
