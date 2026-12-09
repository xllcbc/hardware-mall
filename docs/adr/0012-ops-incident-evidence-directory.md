# ADR-0012：事故证据目录与运维资料边界

- 状态：Accepted
- 日期：2026-12-09
- 关联：Issue #109、#114；沿用 #108 的“ops 脚本不接 CI”决定
- 相关文档：`docs/ops/README.md`、`docs/ops/事故复盘模板.md`

## 背景

生产是一台 2C2G ECS，偶发整机卡死：小程序与管理端同时不可达、SSH 无法登录、CPU 从 4% 升到
60%，只能重启；重启会销毁线程栈、`/proc`、conntrack 等现场。历史取证没有统一约定：

- 自动取证、人工取证写到不同目录，人工排查还临时用 `/root/incident-*`，每次都要重新决定
  证据放哪；
- 自动取证只在健康检查失败时触发，CPU/load/PSI/磁盘读异常没有触发源；
- 应用日志在容器匿名卷里，容器重建即丢；
- 运行时日志、证据包、脚本、文档的边界没有约定，docs 是否上服务器没有结论；
- 保留时长、总量、权限、敏感信息都没有规则。

结果是间歇性故障无法积累可比证据，每次从零推断。本 ADR 记录由此形成的取舍。

## 决策（接受项）

1. **唯一证据根目录**：宿主机只使用 `/var/log/hardware-mall/incidents/`；事故目录名为本地时间
   `YYYYMMDD-HHMMSS-auto|manual`；`latest` 软链指向最近一次。禁止 `/root`、`/tmp` 和随机目录。
2. **两类取证共用结构**：自动取证按 health / cpu / load / psi / disk 五类信号触发；人工复盘按
   `--since/--until` 时间窗采集；两者都生成同样的六个子目录（host / containers / app / db /
   cache / network）和 `MANIFEST.txt` / `notes.md` / `missing.txt`。
3. **MANIFEST 是包的契约**：固定记录 incident_id、trigger、detected_at、collected_at、窗口、
   hostname、kernel、release_tag、image_tags、collector 角色/路径/sha256、敏感信息警告，以及
   included / missing / truncated 三段清单；缺失项必须写原因。
4. **应用日志按窗口导出**：人工包复制窗口内日志，单包上限 200 MB，超限保留尾部并写进 MANIFEST；
   自动包只记元数据。应用日志仍留在容器卷，本轮不改成宿主机路径。
5. **保留与权限**：30 天或 1 GB，先到者为准；先删最旧 auto 再删最旧 manual；永不删 `latest`
   目标；清理默认 dry-run，`--apply` 才删除；目录 0700 root-only，不自动上传，复盘文档脱敏。
6. **脚本上线、文档不上服务器**：`scripts/ops/` 随 release kit 部署；`docs/ops/` 只在仓库，
   是唯一入口；release kit 的 `tar` 列表不含任何 `docs/` 路径，服务端不保留文档副本。
7. **安装幂等**：用带标记的 root cron 块和独立 logrotate 配置管理计划任务，默认 dry-run，
   安装前后自检 docker / curl / 目录权限 / cron / logrotate 语法。
8. **单机扁平**：不做 hostname 子目录；MANIFEST 记录 hostname，为将来多机追溯留信息。
9. **取证纪律**：只读采集，不重启、不终止容器；允许向 JVM 发送 `SIGQUIT` 取线程栈；容器不在
   运行时直接退出，不计数、不生成包。

## 备选方案（被否决项）

- **`/root/incident-*` 临时目录**：否决。它把证据放在 root 家目录，路径每次现编、不受统一保留
  策略管理，也无法保证 0700 与 `latest` 语义；事故时还要先问“上次放哪了”。已迁移到
  `/var/log/hardware-mall/incidents/`，存量归入一个 manual 包。
- **把 `docs/` 放进 release kit**：否决。操作员和开发者是同一人，仓库就是唯一真相源；把文档
  同步到服务器会产生两份内容并逐渐漂移，还会让发布包依赖文档路径。服务器只需要脚本。
- **本轮就做应用日志 bind mount**：否决（延后，不是放弃）。现状是容器匿名卷，容器重建即丢；
  改成宿主机 bind mount 需要联动 compose、部署与权限，属于下一次发布单独做。本轮先让证据包
  在 `app/` 下留出位置，将来切换路径时不用改 MANIFEST 契约。
- **证据自动上传 OSS / 多主机按 hostname 分层**：否决（超出当前单机规模）。本机 cron 在整机
  卡死时也可能跑不了，云端告警和外部拨测才是兜底；先把单机证据做可靠。
- **接管 journald / MySQL / Redis 日志**：否决。取证只引用或复制，不与 OS 的日志管理打架；
  证据包保留策略只作用于 `incidents/`。

## 后果

- 出事时只有一条路径要找：`incidents/latest`；证据包可比较、可追溯（collector sha256、
  release_tag、image_tags）。
- 自动取证有冷却与 30 秒预算，最坏情况下只增加一次只读采集，不会放大故障。
- 2C2G 磁盘有明确上限：证据 1 GB + 单包 200 MB；运行时日志仍由 logrotate 14 天和
  `docker-compose.prod.yml` 的 `10m×3` 控制。
- 文档与脚本分离：服务器上的脚本可能比 main 新或旧，但文档不会漂移；排查结论只写回仓库。
- 应用日志 bind mount 未做，容器重建仍会丢应用日志文件，只能依赖 `docker logs` 与证据包导出。

## 重新评估条件

- 需要跨主机归集证据时，再引入 hostname 层级或中心化存储；
- 应用日志必须跨容器重建保留时，再做 bind mount 并同步更新 MANIFEST 与部署文档；
- 单机证据量持续逼近 1 GB 或 30 天保留影响排查时，再调整保留参数或引入压缩/冷存储；
- 若自动取证被证明会放大故障（超过预算、影响业务），先收紧阈值与采集项，而不是直接关闭。
