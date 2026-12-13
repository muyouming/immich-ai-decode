#!/bin/bash
# Immich + immich-moments 每小时健康巡检(Proxmox LXC immich-ai,原 Mac launchd 版迁移而来)
# timer: immich-health-check.timer(每小时 :07);日志: /var/log/immich-health.log + journalctl -u immich-health-check
set -u
export PATH=/root/.local/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

LOG="/var/log/immich-health.log"
STATE_DIR="/var/lib/immich-health"
mkdir -p "$STATE_DIR"
TS=$(date "+%F %T")
ALERTS=()
log() { echo "[$TS] $*" | tee -a "$LOG" >&2; }
alert() { ALERTS+=("$1"); }

NAS_SSH="ssh -p 11122 -o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=accept-new muyouming@192.168.3.10"

# ---------- 1. ML 服务(本机)----------
if curl -sm5 -o /dev/null http://localhost:3003/ping 2>/dev/null; then
  log "ML: OK"
else
  systemctl restart immich-ml.service
  alert "ML 服务无响应 → 已重启"
  log "ML: /ping 失败 → systemctl restart"
fi

# ---------- 2. moments 索引 job ----------
ensure_index_job() {
  local unit="$1" name="$2"
  if systemctl is-active --quiet "$unit"; then
    return  # 在跑,交给 systemd
  fi
  # 正常跑完的 journal 末尾是 timings 表格(含 "videos indexed" 行),不是崩溃
  if journalctl -u "$unit" -n 5 --no-pager 2>/dev/null | tail -3 | grep -q "videos indexed"; then
    log "$name 索引: 已完成(正常退出),不重启"
    return
  fi
  local last
  last=$(journalctl -u "$unit" -n 1 --no-pager 2>/dev/null | cut -c1-110)
  if systemctl start "$unit" 2>/dev/null; then
    alert "$name 索引进程不在了 → 已启动(断点续传)"
    log "$name 索引: 进程缺失 → start(上一行: ${last})"
  else
    alert "$name 索引 start 失败"
    log "$name 索引: start 失败(上一行: ${last})"
  fi
}
ensure_index_job immich-moments-index-visual-0.service "visual-s0"
ensure_index_job immich-moments-index-visual-1.service "visual-s1"
ensure_index_job immich-moments-index-visual-2.service "visual-s2"
ensure_index_job immich-moments-index-audio-0.service audio-s0
ensure_index_job immich-moments-index-audio-1.service audio-s1

# ---------- 3. NAS 侧 ----------
NAS_OUT=""
for _nas_attempt in 1 2 3; do
NAS_OUT=$($NAS_SSH 'bash -s' <<'NAS_EOF' 2>/dev/null
export PATH=/usr/local/bin:/usr/bin:/bin:$PATH
echo "SERVER=$(docker ps --format '{{.Names}}' | grep -c '^immich_server$')"
echo "ERR=$(docker logs --since 10m immich_server 2>&1 | grep -c ERROR)"
echo "THUMB=$(docker exec immich_redis redis-cli llen immich_bull:thumbnailGeneration:wait 2>/dev/null)"
echo "META=$(docker exec immich_redis redis-cli llen immich_bull:metadataExtraction:wait 2>/dev/null)"
echo "FACE=$(docker exec immich_redis redis-cli llen immich_bull:facialRecognition:wait 2>/dev/null)"
echo "DISK=$(df -h /volume3 | awk 'NR==2{print $4}')"
NAS_EOF
)
  [ -n "$NAS_OUT" ] && break
  sleep 3
done

if [ -z "$NAS_OUT" ]; then
  alert "NAS SSH 不通"
  log "NAS: SSH 失败"
else
  eval "$NAS_OUT"
  log "NAS: server=$SERVER 10分钟错误=$ERR 队列(thumb=$THUMB meta=$META face=$FACE) 剩余空间=$DISK"
  if [ "${SERVER:-0}" = "0" ]; then
    $NAS_SSH 'export PATH=/usr/local/bin:/usr/bin:/bin:$PATH; cd /volume1/immich && docker compose up -d' >/dev/null 2>&1
    alert "immich_server 容器掉了 → 已拉起"
  fi
  if [ "${ERR:-0}" -gt 30 ]; then
    alert "immich_server 10 分钟内 $ERR 个错误"
  fi
  # 队列是否停滞
  META_PREV=$(cat "$STATE_DIR/meta_wait" 2>/dev/null || echo "")
  echo "${META:-0}" > "$STATE_DIR/meta_wait"
  if [ -n "${META_PREV}" ] && [ "${META:-0}" -ge "${META_PREV}" ] && [ "${META:-0}" != "0" ]; then
    alert "元数据队列停滞(${META_PREV} → ${META})"
  fi
  # 磁盘
  DISK_GB=$(echo "${DISK:-0}" | grep -oE '[0-9]+')
  if [ -n "${DISK_GB:-}" ] && [ "$DISK_GB" -lt 150 ] 2>/dev/null; then
    alert "volume3 剩余空间不足 150G(${DISK})"
  fi
fi

# ---------- 4. 汇总 ----------
if [ "${#ALERTS[@]}" -gt 0 ]; then
  MSG=$(IFS=";"; echo "${ALERTS[*]}")
  log "结果: ⚠️ $MSG"
  logger -t immich-health "$MSG"
else
  log "结果: ✅ 全部正常"
fi
