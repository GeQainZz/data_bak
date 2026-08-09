#!/usr/bin/env bash
# OpenList 每日备份: 压缩 SOURCE_DIR -> 上传 WebDAV -> 可选 Telegram 通知
# 配置在同目录 openlist-backup.conf; 改 conf 即可, 无需动脚本。
# 支持自动分卷: 归档超过 SPLIT_SIZE(>0) 则切片上传, 绕过 Cloudflare 请求体/超时限制。
# 恢复: cat <name>_*.tar.gz.* > x.tar.gz && tar xzf x.tar.gz   (单片无需合并)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${OPENLIST_BACKUP_CONF:-$SCRIPT_DIR/openlist-backup.conf}"
[ -f "$CONF" ] && . "$CONF"

: "${SOURCE_DIR:=/data}"
: "${STAGING_DIR:=$SCRIPT_DIR/staging}"
: "${WEBDAV_URL:=https://openlist.miuctl.de/dav}"
: "${REMOTE_FOLDER:=hostdzire-in-127.0.0.1}"
: "${BACKUP_NAME:=hostdzire-in}"
: "${OPENLIST_USER:=vpsbak}"
: "${OPENLIST_PASS_FILE:=}"
: "${OPENLIST_PASS:=}"
: "${KEEP_LOCAL_DAYS:=3}"
: "${KEEP_REMOTE_DAYS:=30}"
: "${MAX_RETRY:=5}"
: "${BACKUP_TZ:=Asia/Taipei}"
: "${TG_BOT_TOKEN_FILE:=}"
: "${TG_CHAT_ID_FILE:=}"
: "${TG_BOT_TOKEN:=}"
: "${TG_CHAT_ID:=}"
: "${TG_NOTIFY_ON_SUCCESS:=true}"
: "${LOGDIR:=$SCRIPT_DIR/logs}"
# 单片大小(字节): 0=不分片(默认)
: "${SPLIT_SIZE:=0}"
# 最低上传速度(字节/秒): 超时据此和文件大小动态计算, 确保大文件不被掐
: "${MIN_UPLOAD_BPS:=500000}"
# 连接超时(秒)
: "${CONNECT_TIMEOUT:=30}"

mkdir -p "$STAGING_DIR" "$LOGDIR"

SRC_BASE="$(basename "$SOURCE_DIR")"
SRC_PARENT="$(dirname "$SOURCE_DIR")"
REMOTE_BASE="${WEBDAV_URL%/}"
REMOTE_FOLDER_URL="${REMOTE_BASE}/${REMOTE_FOLDER}"
START_TS=$(date +%s)

log() { local m="[$(date '+%F %T')] $*"; echo "$m"; logger -t "openlist-backup" "$*"; }

resolve_file() {
  local f="$1"
  [ -n "$f" ] && [ -f "$f" ] && head -n1 "$f" | tr -d '\r\n' | sed -E 's/[[:space:]]+$//'
}
die() {
  log "ERROR: $*"
  tg_notify "备份失败" "$*" false
  exit 1
}

TG_TOKEN_VAL="" TG_CHAT_VAL=""
tg_resolve() {
  TG_TOKEN_VAL="${TG_BOT_TOKEN:-$(resolve_file "$TG_BOT_TOKEN_FILE")}"
  TG_CHAT_VAL="${TG_CHAT_ID:-$(resolve_file "$TG_CHAT_ID_FILE")}"
}
tg_send() {
  [ -z "$TG_TOKEN_VAL" ] || [ -z "$TG_CHAT_VAL" ] && return 0
  curl -s --max-time 20 -X POST "https://api.telegram.org/bot${TG_TOKEN_VAL}/sendMessage" \
    -d chat_id="$TG_CHAT_VAL" -d text="$1" -d parse_mode=HTML \
    -d disable_web_page_preview=true -o /dev/null 2>/dev/null || true
}
tg_notify() {
  local title="$1" detail="$2" ok="${3:-true}"
  [ -z "$TG_TOKEN_VAL" ] || [ -z "$TG_CHAT_VAL" ] && return 0
  [ "$ok" = "false" ] || [ "$TG_NOTIFY_ON_SUCCESS" = "true" ] || return 0
  local emoji="✅" dur
  [ "$ok" = "false" ] && emoji="❌"
  dur=$(( $(date +%s) - START_TS ))
  local NL=$'\n'
  local msg="<b>${emoji} OpenList 备份 ${title}</b>"
  msg="${msg}${NL}<b>主机:</b> ${REMOTE_FOLDER}"
  msg="${msg}${NL}<b>源:</b> ${SOURCE_DIR}"
  msg="${msg}${NL}<b>目标:</b> ${REMOTE_FOLDER_URL}/"
  [ -n "${ARCHIVE:-}" ] && msg="${msg}${NL}<b>归档:</b> ${ARCHIVE} (${SZ:-?}B, ${N_PARTS:-1}片)"
  msg="${msg}${NL}<b>耗时:</b> ${dur}s"
  [ -n "$detail" ] && msg="${msg}${NL}<b>详情:</b> ${detail}"
  msg="${msg}${NL}<i>$(TZ="$BACKUP_TZ" date '+%F %T %Z')</i>"
  tg_send "$msg"
}

log "src=$SOURCE_DIR remote=$REMOTE_FOLDER_URL user=$OPENLIST_USER tz=$BACKUP_TZ split=${SPLIT_SIZE}B"

# ---- 凭据 ----
PASS="${OPENLIST_PASS:-$(resolve_file "$OPENLIST_PASS_FILE")}"
[ -n "$PASS" ] || die "未配置 OPENLIST_PASS / OPENLIST_PASS_FILE"
tg_resolve
[ -n "$TG_TOKEN_VAL" ] && log "tg: 已加载 bot/chat, 通知开关=${TG_NOTIFY_ON_SUCCESS}" || log "tg: 未配置, 跳过通知"

# ---- 确保远端目录存在 ----
curl -sS -o /dev/null -X MKCOL -u "$OPENLIST_USER:$PASS" "$REMOTE_FOLDER_URL/" 2>/dev/null \
  || curl -sS -o /dev/null -X MKCOL -u "$OPENLIST_USER:$PASS" "$REMOTE_FOLDER_URL" 2>/dev/null || true

# ---- 压缩 ----
TS="$(TZ="$BACKUP_TZ" date +%Y%m%d_%H%M%S)"
ARCHIVE="${BACKUP_NAME}_${TS}.tar.gz"
LOCAL_FILE="$STAGING_DIR/$ARCHIVE"
log "压缩 -> $LOCAL_FILE"
tar --warning=no-file-changed --ignore-failed-read -czf "$LOCAL_FILE" -C "$SRC_PARENT" "$SRC_BASE"
rc=$?
[ "$rc" -ne 0 ] && [ "$rc" -ne 1 ] && die "tar 失败 rc=$rc"
[ "$rc" -eq 1 ] && log "tar 警告(文件变更, 可忽略)"
SZ="$(wc -c < "$LOCAL_FILE" 2>/dev/null || echo 0)"
log "压缩完成: $ARCHIVE ($SZ 字节)"

# ---- 分卷(若需要) ----
N_PARTS=1
if [ "${SPLIT_SIZE:-0}" -gt 0 ] && [ "$SZ" -gt "${SPLIT_SIZE:-0}" ]; then
  log "归档 ${SZ}B > SPLIT_SIZE ${SPLIT_SIZE}B, 分卷上传"
  split -b "$SPLIT_SIZE" -d -a 3 "$LOCAL_FILE" "${LOCAL_FILE}."
  N_PARTS=$(ls "${LOCAL_FILE}."* 2>/dev/null | wc -l)
  log "分卷完成: ${N_PARTS} 片 (单片 ${SPLIT_SIZE}B)"
fi

# ---- 上传 ----

# 检查远端文件是否存在且大小匹配(PROPFIND), 返回 0=匹配, 1=不存在/大小不符
webdav_check() {
  local url="$1" expect_sz="$2"
  local resp sz
  resp=$(curl -sS --max-time 30 -X PROPFIND -H 'Depth: 0' -u "$OPENLIST_USER:$PASS" "$url" 2>/dev/null) || return 1
  sz=$(echo "$resp" | grep -oE '<D:getcontentlength>[0-9]+' | grep -oE '[0-9]+' | head -1)
  [ -n "$sz" ] && [ "$sz" = "$expect_sz" ] && return 0
  return 1
}

# 远端删除(清锁)
webdav_delete() {
  curl -sS -o /dev/null -X DELETE -u "$OPENLIST_USER:$PASS" "$1" 2>/dev/null || true
}

# 上传单个文件: upload_one <local_path> <remote_url>
# 返回最终 http code (200/201/204=成功)
upload_one() {
  local f="$1" url="$2" c=000 a f_sz eff_timeout
  f_sz=$(wc -c < "$f" 2>/dev/null || echo 0)
  # 动态超时: 基于文件大小和最低上传速度计算, 至少 120s
  eff_timeout=$(( f_sz / MIN_UPLOAD_BPS + 120 ))
  [ "$eff_timeout" -lt 120 ] && eff_timeout=120
  for a in $(seq 1 "$MAX_RETRY"); do
    rm -f /tmp/olbackup_resp.txt /tmp/olbackup_err.txt
    c="$(curl -sS --max-time "$eff_timeout" --connect-timeout "$CONNECT_TIMEOUT" \
      --expect100-timeout 60 -X PUT -T "$f" -u "$OPENLIST_USER:$PASS" \
      -w '%{http_code}' -o /tmp/olbackup_resp.txt "$url" 2>/tmp/olbackup_err.txt)" || c=000
    case "$c" in 200|201|204) break ;; esac
    log "  上传尝试 $a/$MAX_RETRY: HTTP $c (timeout=${eff_timeout}s, file=${f_sz}B)"
    # 000=连接超时: 可能已传完但没收到响应, 先查远端
    if [ "$c" = "000" ]; then
      if webdav_check "$url" "$f_sz"; then
        log "  curl 超时但远端文件已存在且大小匹配, 判定成功"
        c=201; break
      fi
    fi
    # 423=锁定: 先删远端半成品破锁
    case "$c" in 423|500|502|504) webdav_delete "$url" ;; esac
    sleep $((a*10))
  done
  echo "$c"
}

if [ "$N_PARTS" -eq 1 ]; then
  code="$(upload_one "$LOCAL_FILE" "$REMOTE_FOLDER_URL/$ARCHIVE")"
  case "$code" in 200|201|204) log "上传成功: $ARCHIVE (单片)" ;;
    *) die "上传失败 HTTP=$code resp=$(head -c 200 /tmp/olbackup_resp.txt 2>/dev/null)" ;; esac
else
  pidx=0
  for part in "${LOCAL_FILE}."*; do
    pidx=$((pidx+1))
    pname="$(basename "$part")"
    psz=$(wc -c < "$part")
    code="$(upload_one "$part" "$REMOTE_FOLDER_URL/$pname")"
    case "$code" in
      200|201|204) log "上传分片 $pidx/$N_PARTS: $pname OK (${psz}B)" ;;
      *) die "上传分片 $pidx/$N_PARTS 失败 HTTP=$code resp=$(head -c 200 /tmp/olbackup_resp.txt 2>/dev/null)" ;;
    esac
  done
  log "全部分片上传完成: $N_PARTS 片"
fi

# ---- 清理本地旧归档(含分片) ----
if [ -n "${KEEP_LOCAL_DAYS:-}" ] && [ "${KEEP_LOCAL_DAYS:-0}" != "0" ]; then
  find "$STAGING_DIR" -maxdepth 1 -type f \( -name "${BACKUP_NAME}_*.tar.gz" -o -name "${BACKUP_NAME}_*.tar.gz.*" \) -mtime +"$KEEP_LOCAL_DAYS" -delete 2>/dev/null
  log "清理 ${KEEP_LOCAL_DAYS} 天前本地归档(含分片)"
fi

# ---- 清理远端旧备份(按日期前缀, 含分片) ----
remote_retention() {
  [ -z "${KEEP_REMOTE_DAYS:-}" ] && return 0
  [ "${KEEP_REMOTE_DAYS:-0}" = "0" ] && return 0
  local cutoff name d
  cutoff="$(TZ="$BACKUP_TZ" date -d "$KEEP_REMOTE_DAYS days ago" +%Y%m%d 2>/dev/null)" || return 0
  curl -sS -X PROPFIND -H 'Depth: 1' -u "$OPENLIST_USER:$PASS" "$REMOTE_FOLDER_URL/" 2>/dev/null \
    | grep -oE '<[^>]*href>[^<]*</[^>]*href>' | sed -E 's#<[^>]*>([^<]*)</[^>]*>#\1#' > /tmp/olbackup_list.txt
  [ -s /tmp/olbackup_list.txt ] || return 0
  while IFS= read -r href; do
    name="$(basename "$href")"
    [[ "$name" =~ ^${BACKUP_NAME}_([0-9]{8})_[0-9]{6}\.tar\.gz(\.[a-z0-9]+)?$ ]] || continue
    d="${BASH_REMATCH[1]}"
    if [[ "$d" < "$cutoff" ]]; then
      log "删除远端旧备份 $name ($d < $cutoff)"
      curl -sS -X DELETE -u "$OPENLIST_USER:$PASS" "${REMOTE_FOLDER_URL}/$name" -o /dev/null 2>/dev/null || true
    fi
  done < /tmp/olbackup_list.txt
}
remote_retention

log "完成: $ARCHIVE ($SZ 字节, $N_PARTS 片)"
tg_notify "完成" "" true
