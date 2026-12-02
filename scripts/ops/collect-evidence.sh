#!/usr/bin/env bash
# 只读取证：磁盘 I/O / 内存 / Docker 占用 / MySQL 现状。
# 用法: sudo bash collect-evidence.sh [输出目录]
# 仅写报告，不修改任何配置；可重复执行。不接入 CI。
set -u

OUT_DIR="${1:-/var/log/hardware-mall/evidence/$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT_DIR" || exit 1
REPORT="$OUT_DIR/report.txt"
exec > >(tee -a "$REPORT") 2>&1

section() { printf '\n===== %s =====\n' "$1"; }
run() { local t="${1:-10}"; shift; timeout "$t" "$@" 2>&1 | sed 's/^/  /'; }
have() { command -v "$1" >/dev/null 2>&1; }

section "基本信息"
date -Is; uname -a; uptime

section "内存与压力"
run 5 free -h
run 5 grep -E 'MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapTotal|SwapFree|SwapCached|Dirty|Writeback' /proc/meminfo
run 5 cat /proc/pressure/memory
run 5 cat /proc/pressure/io
run 5 swapon --show
run 5 sh -c 'if command -v zramctl >/dev/null 2>&1; then zramctl; else echo "  zramctl 未安装（说明未启用 zram）"; fi'
run 10 ps -eo pid,rss,comm --sort=-rss | head -15

section "磁盘容量与 inode"
run 10 df -h
run 10 df -i
run 10 lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
run 10 lsblk -d -o NAME,ROTA,SIZE,MODEL

section "磁盘调度器（决定 ionice 是否有效）"
run 5 sh -c 'for f in /sys/block/*/queue/scheduler; do echo "$f: $(cat "$f" 2>/dev/null)"; done'

section "磁盘 I/O 快照"
if have iostat; then run 20 iostat -x 1 3; else echo "  iostat 未安装"; fi
if have iotop; then run 15 iotop -b -n 2 -o -q; else echo "  iotop 未安装"; fi

section "关键目录占用"
for d in /var/lib/docker /var/lib/docker/volumes /var/lib/mysql /var/log /var/backups /secure-backups /opt/hardware-mall; do
  [ -e "$d" ] && run 60 du -xsh "$d"
done

section "Docker"
run 20 docker system df -v
run 10 docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Label "com.docker.compose.project"}}'
run 10 sh -c 'echo "volume_count=$(docker volume ls -q | wc -l)"; echo "dangling_volumes:"; docker volume ls -qf dangling=true'
run 10 sh -c 'docker system df -v 2>/dev/null | sed -n "/VOLUME NAME/,\$p" | head -20'
run 15 sh -c 'du -sh /var/lib/docker/containers/*/*-json.log 2>/dev/null | sort -rh | head -20'
run 20 sh -c 'du -sh /var/lib/docker/volumes/* 2>/dev/null | sort -rh | head -10'
run 10 docker inspect hw-backend --format '{{range .Mounts}}{{.Type}} {{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}} -> {{.Destination}}{{"\n"}}{{end}}' 2>/dev/null
run 10 docker stats --no-stream

section "进程 I/O（5 秒采样）"
io_rate() {
  local p="$1"
  local a b
  a=$(awk '/^write_bytes:/{print $2}' "/proc/$p/io" 2>/dev/null) || return
  sleep 5
  b=$(awk '/^write_bytes:/{print $2}' "/proc/$p/io" 2>/dev/null) || return
  echo "  write_bytes_per_sec: $(( (b - a) / 5 ))"
}
for p in $(pgrep -f 'java .*app.jar' | head -3); do
  echo "  --- java pid $p: $(tr '\0' ' ' < "/proc/$p/cmdline" | cut -c1-120)"
  run 5 cat "/proc/$p/io"
  io_rate "$p"
done
MPID=$(pgrep -x mysqld | head -1 || true)
if [ -n "${MPID:-}" ]; then
  echo "  --- mysqld pid $MPID"
  run 5 cat "/proc/$MPID/io"
  io_rate "$MPID"
fi

section "已删除但未释放的文件"
if have lsof; then run 20 lsof +L1; else echo "  lsof 未安装"; fi

section "定时任务与系统服务"
run 10 systemctl list-timers --all --no-pager
run 5 cat /etc/crontab
run 10 sh -c 'ls -l /etc/cron.d /etc/cron.daily 2>/dev/null'
run 10 crontab -l

section "journald 与 OOM 记录"
run 5 journalctl --disk-usage
run 15 sh -c 'journalctl -k --since "7 days ago" --no-pager | grep -i -E "oom|killed process|blocked for more than" | tail -20'

section "备份与发布记录"
run 10 sh -c 'ls -l --time-style=full-iso /var/backups/hardware-mall/ 2>/dev/null | tail -10'
run 10 sh -c 'ls -l --time-style=full-iso /opt/hardware-mall/release-evidence-*.txt 2>/dev/null | tail -5'
run 5 sh -c 'cat /opt/hardware-mall/.current-image-tag 2>/dev/null'
run 10 sh -c 'tail -50 /var/log/apt/history.log 2>/dev/null'

section "应用指标（Actuator）"
if have curl; then
  run 10 sh -c "curl -fsS --max-time 5 http://127.0.0.1:8080/actuator/prometheus 2>/dev/null | grep -E '^hikaricp_connections|^tomcat_threads|^jvm_memory_used_bytes\{area=\"heap\"|^process_cpu_usage|^jvm_gc_pause_seconds_count' | head -40"
else
  echo "  curl 未安装"
fi

section "MySQL"
ENV_FILE=/opt/hardware-mall/.env
if have mysql && [ -f "$ENV_FILE" ]; then
  DB_USER=$(grep -E '^DB_USERNAME=' "$ENV_FILE" | tail -1 | cut -d= -f2-)
  DB_PASS=$(grep -E '^DB_PASSWORD=' "$ENV_FILE" | tail -1 | cut -d= -f2-)
  DB_USER=${DB_USER:-hardware_mall}
  if [ -n "${DB_PASS:-}" ]; then
    MYSQL_PWD="$DB_PASS" mysql -h127.0.0.1 -u"$DB_USER" -N -e "SHOW VARIABLES LIKE 'log_bin'; SHOW VARIABLES LIKE 'innodb_buffer_pool_size'; SHOW VARIABLES LIKE 'max_connections'; SHOW VARIABLES LIKE 'binlog_expire_logs_seconds'; SHOW GLOBAL STATUS WHERE Variable_name IN ('Max_used_connections','Threads_connected','Threads_running','Innodb_buffer_pool_read_requests','Innodb_buffer_pool_reads','Innodb_buffer_pool_pages_free','Innodb_buffer_pool_pages_total','Uptime');" 2>&1 | sed 's/^/  /'
    MYSQL_PWD="$DB_PASS" mysql -h127.0.0.1 -u"$DB_USER" -N -e "SELECT CONCAT('buffer_pool_hit_ratio=', ROUND((1 - (SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME='Innodb_buffer_pool_reads') / NULLIF((SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME='Innodb_buffer_pool_read_requests'),0)) * 100, 2), '%');" 2>&1 | sed 's/^/  /'
    MYSQL_PWD="$DB_PASS" mysql -h127.0.0.1 -u"$DB_USER" -e "SELECT table_schema, ROUND(SUM(data_length+index_length)/1024/1024) AS mb, COUNT(*) AS tbls FROM information_schema.tables WHERE table_schema NOT IN ('mysql','sys','information_schema','performance_schema') GROUP BY table_schema ORDER BY mb DESC;" 2>&1 | sed 's/^/  /'
  else
    echo "  .env 中缺少 DB_PASSWORD，跳过 MySQL 查询"
  fi
else
  echo "  mysql 客户端或 $ENV_FILE 不存在，跳过"
fi

section "MySQL 慢查询分布"
SLOW=/var/log/mysql/slow.log
if [ -r "$SLOW" ]; then
  echo "  total_lines: $(wc -l < "$SLOW")"
  echo "  queries_over_1s: $(grep -oE 'Query_time: [0-9.]+' "$SLOW" | awk '{ if ($2 >= 1) c++ } END { print c+0 }')"
  echo "  queries_over_3s: $(grep -oE 'Query_time: [0-9.]+' "$SLOW" | awk '{ if ($2 >= 3) c++ } END { print c+0 }')"
  echo "  --- tail 30 ---"
  tail -30 "$SLOW" | sed 's/^/  /'
else
  echo "  无法读取 $SLOW"
fi
run 10 sh -c 'ls -lhL /var/lib/mysql/*bin* 2>/dev/null | tail -5'

section "网络连接概览"
if have ss; then run 5 ss -s; fi

section "完成"
echo "报告已写入: $REPORT"
