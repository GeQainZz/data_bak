#!/usr/bin/env bash
# OpenList 每日备份: 压缩 SOURCE_DIR -> 上传 WebDAV -> 可选 Telegram 通知
# 配置在同目录 openlist-backup.conf; 改 conf 即可, 无需动脚本。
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
: "${MAX_RETRY:=3}"
: "${BACKUP_TZ:=Asia/Taipei}"
: "${TG_BOT_TOKEN_FILE:=}"
: "${TG_CHAT_ID_FILE:=}"
: "${TG_BOT_TOKEN:=}"
: "${TG_CHAT_ID:=}"
: "${TG_NOTIFY_ON_SUCCESS:=true}"
: "${LOGDIR:=$SCRIPT_DIR/logs}"

mkdir -p "$STAGING_DIR" "$LOGDIR"

SRC_BASE="$(basename "$SOURCE_DIR")"
SRC_PARENT="$(dirname "$SOURCE_DIR")"
REMOTE_BASE="${WEBDAV_URL%/}"
REMOTE_FOLDER_URL="${REMOTE_BASE}/${REMOTE_FOLDER}"
START_TS=$(date +%s)

log() { local m="[$(date '+%F %T')] $*"; echo "$m"; logger -t "openlist-backup" "$*"; }

resolve_file() {  # 裸值读取: 取文件首行, 去尾部空白
  local f="$1"; [ -n "$f" ] && [ -f "$f" ] && head -n1 "$f" | tr -d '\r\n' | sed -E 's/[[:space:]]+$//'
}
die() {
  log "ERROR: $*"
  tg_notify "● 备份失败" "$*" false
  exit 1
}

TG_TOKEN_VAL="" TG_CHAT_VAL=""
tg_resolve() {
  TG_TOKEN_VAL="${TG_BOT_TOKEN:-$(resolve_file "$TG_BOT_TOKEN_FILE")}"
  TG_CHAT_VAL="${TG_CHAT_ID:-$(resolve_file "$TG_CHAT_ID_FILE")}"
}
tg_send() {  # 发单条 text
  [ -z "$TG_TOKEN_VAL" ] || [ -z "$TG_CHAT_VAL" ] && return 0
  curl -s --max-time 20 -X POST "https://api.telegram.org/bot${TG_TOKEN_VAL}/sendMessage" \
    -d chat_id="$TG_CHAT_VAL" -d text="$1" -d parse_mode=HTML \
    -d disable_web_page_preview=true -o /dev/null 2>/dev/null || true
}
tg_notify() {  # title, detail, success_bool
  local title="$1" detail="$2" ok="${3:-true}"
  [ -z "$TG_TOKEN_VAL" ] || [ -z "$TG_CHAT_VAL" ] && return 0
  [ "$ok" = "false" ] || [ "$TG_NOTIFY_ON_SUCCESS" = "true" ] || return 0
  local emoji="✅"; [ "$ok" = "false" ] && emoji="❌"
  local dur=$(( $(date +%s) - START_TS ))
  local msg="<b>${emoji} OpenList 备份 ${title}</b>"
  msg+=$'\n'"<b>主机:</b> ${REMOTE_FOLDER}"
  msg+=$'\n'"<b>源:</b> ${SOURCE_DIR}"
  msg+=$'\n'"<b>目标:</b> ${REMOTE_FOLDER_URL}/"
  [ -n "${ARCHIVE:-}" ] && msg+=$'\n'"<b>归档:</b> ${ARCHIVE} (${SZ:-?}B)"
  [ -n "${code:-}" ] && msg+=$'\n'"<b>HTTP:</b> ${code}"
  msg+=$'\n'"<b>耗时:</b> ${dur}s"
  [ -n "$detail" ] && msg+=$'\n'"<b>详情:</b> ${detail}"
  msg+=$'\n'"<i>$(TZ="$BACKUP_TZ" date '+%F %T %Z')</i>"
  tg_send "$msg"
  [ "$ok" = "false" ] && STATUS_FINAL="FAIL" || STATUS_FINAL="OK"
}

log "src=$SOURCE_DIR remote=$REMOTE_FOLDER_URL user=$OPENLIST_USER tz=$BACKUP_TZ"

# ---- 凭据 ----
PASS="${OPENLIST_PASS:-$(resolve_file "$OPENLIST_PASS_FILE")}"
[ -n "$PASS" ] || die "未配置 OPENLIST_PASS / OPENLIST_PASS_FILE"
tg_resolve
[ -n "$TG_TOKEN_VAL" ] && log "tg: 已加载 bot/chat, 通知开关=${TG_NOTIFY_ON_SUCCESS}" || log "tg: 未配置, 跳过通知"

# ---- 远端目录确保存在 ----
curl -sS -o /dev/null -X MKCOL -u "$OPENLIST_USER:$PASS" "$REMOTE_FOLDER_URL/" 2>/dev/null \
  || curl -sS -o /dev/null -X MKCOL -u "$OPENLIST_USER:$PASS" "$REMOTE_FOLDER_URL" 2>/dev/null || true

# ---- 压缩 ----
TS="$(TZ="$BACKUP_TZ" date +%Y%m%d_%H%M%S)"
ARCHIVE="${BACKUP_NAME}_${TS}.tar.gz"
LOCAL_FILE="$STAGING_DIR/$ARCHIVE"
REMOTE_URL="${REMOTE_FOLDER_URL}/${ARCHIVE}"
log "压缩 -> $LOCAL_FILE"
tar --warning=no-file-changed --ignore-failed-read -czf "$LOCAL_FILE" -C "$SRC_PARENT" "$SRC_BASE"
rc=$?
[ "$rc" -ne 0 ] && [ "$rc" -ne 1 ] && die "tar 失败 rc=$rc"
[ "$rc" -eq 1 ] && log "tar 警告(文件变更, 可忽略)"
SZ="$(wc -c < "$LOCAL_FILE" 2>/dev/null || echo 0)"
log "压缩完成: $ARCHIVE ($SZ 字节)"

# ---- 上传(带重试) ----
code=000
for attempt in $(seq 1 "$MAX_RETRY"); do
  rm -f /tmp/olbackup_resp.txt /tmp/olbackup_err.txt
  code="$(curl -sS -X PUT -T "$LOCAL_FILE" -u "$OPENLIST_USER:$PASS" \
    -w '%{http_code}' -o /tmp/olbackup_resp.txt "$REMOTE_URL" 2>/tmp/olbackup_err.txt)" || code=000
  log "上传尝试 $attempt/$MAX_RETRY: HTTP $code"
  case "$code" in 200|201|204) break ;; esac
  sleep $((attempt*5))
done
case "$code" in
  200|201|204) log "上传成功" ;;
  *) die "上传失败 HTTP=$code resp=$(head -c 200 /tmp/olbackup_resp.txt 2>/dev/null) err=$(head -c 200 /tmp/olbackup_err.txt 2>/dev/null)" ;;
esac

# ---- 清理本地旧归档 ----
if [ -n "${KEEP_LOCAL_DAYS:-}" ] && [ "${KEEP_LOCAL_DAYS:-0}" != "0" ]; then
  find "$STAGING_DIR" -maxdepth 1 -type f -name "${BACKUP_NAME}_*.tar.gz" -mtime +"$KEEP_LOCAL_DAYS" -delete 2>/dev/null \
    && log "清理 ${KEEP_LOCAL_DAYS} 天前本地归档"
fi

# ---- 清理远端旧备份(按文件名内嵌日期, BACKUP_TZ 时区) ----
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
    [[ "$name" =~ ^${BACKUP_NAME}_([0-9]{8})_[0-9]{6}\.tar\.gz$ ]] || continue
    d="${BASH_REMATCH[1]}"
    if [[ "$d" < "$cutoff" ]]; then
      log "删除远端旧备份 $name ($d < $cutoff)"
      curl -sS -X DELETE -u "$OPENLIST_USER:$PASS" "${REMOTE_FOLDER_URL}/$name" -o /dev/null 2>/dev/null || true
    fi
  done < /tmp/olbackup_list.txt
}
remote_retention

log "完成"
tg_notify "完成" "" true
