#!/usr/bin/env bash
#
# menu.sh — PVE 班級環境「互動式」管理(走 REST API,從 Mac 遠端操作任何 PVE)
#
# 在放著名冊(*.csv)的資料夾裡執行:
#   ./menu.sh
# 啟動後輸入 PVE 的 IP + root 密碼即可;選單裡可切換名冊、切換 PVE。
#
# 需求:curl、bash。只讀本機名冊、對遠端 PVE 打 https://<IP>:8006 API。
# 密碼:read -s 隱藏輸入、只存記憶體、用 stdin 餵給 curl(不進 ps/log/檔案)。
#
set -o pipefail

# ── 可調設定(不同 PVE 若 storage/zone 名不同,改這裡)──
REALM="pve"
STORAGE_TEMPLATE="local"
STORAGE_DISK="local-lvm"
SDN_ZONE="localnetwork"
DEFAULT_PASSWORD="00000000"     # 學生初始密碼(PVE 下限 8 碼)
ALL_GROUP="all_students"
POOL_PREFIX="proj_"
GROUP_PREFIX="grp_"
# ──────────────────────────────────────────────────────

ROSTER=""
BASE=""; TICKET=""; CSRF=""; LAST_BODY=""; TARGET=""; DRY=false
SIDS=(); NAMES=(); TEAMS=()

c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_cyn=$'\e[36m'; c_rst=$'\e[0m'
log()  { echo "  $*"; }
ok()   { echo "${c_grn}✔${c_rst} $*"; }
warn() { echo "${c_yel}⚠${c_rst} $*" >&2; }
die()  { echo "${c_red}✖${c_rst} $*" >&2; exit 1; }
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
err_msg() { printf '%s' "$LAST_BODY" | grep -o '"message":"[^"]*"' | head -1 | sed 's/^"message":"//; s/"$//'; }

# ── REST API 層 ──
api_login() {
  local ip="$1" pw resp
  BASE="https://$ip:8006/api2/json"
  read -rsp "  root 密碼(不會顯示): " pw; echo
  resp=$(printf '%s' "$pw" | curl -sk --max-time 15 \
      --data-urlencode "username=root@pam" \
      --data-urlencode "password@-" \
      "$BASE/access/ticket" 2>/dev/null)
  pw=""   # 立刻清掉
  TICKET=$(printf '%s' "$resp" | grep -o '"ticket":"[^"]*"'              | head -1 | sed 's/^"ticket":"//; s/"$//; s#\\/#/#g')
  CSRF=$(printf '%s' "$resp"   | grep -o '"CSRFPreventionToken":"[^"]*"' | head -1 | sed 's/^"CSRFPreventionToken":"//; s/"$//')
  [[ -n "$TICKET" ]] || { warn "登入失敗:帳號密碼錯,或連不到 $ip:8006"; return 1; }
}
api_get()    { curl -sk --max-time 20 -H "Cookie: PVEAuthCookie=$TICKET" "$BASE$1" 2>/dev/null; }
api_exists() { [[ "$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' -H "Cookie: PVEAuthCookie=$TICKET" "$BASE$1" 2>/dev/null)" == 200 ]]; }
api_write() {  # method path [--data-urlencode ...]  → 回傳 0=2xx;body 存 LAST_BODY
  local method="$1" path="$2"; shift 2
  local resp code
  resp=$(curl -sk --max-time 30 -w $'\n%{http_code}' -X "$method" \
      -H "Cookie: PVEAuthCookie=$TICKET" -H "CSRFPreventionToken: $CSRF" \
      "$@" "$BASE$path" 2>/dev/null)
  code="${resp##*$'\n'}"; LAST_BODY="${resp%$'\n'*}"
  [[ "$code" =~ ^2 ]]
}

# ── 建置元件(讀全域 DRY)──
ensure_pool() {
  api_exists "/pools/$1" && { log "pool $1 已存在,略過"; return; }
  $DRY && { echo "  ${c_yel}[dry]${c_rst} 建 pool $1"; return; }
  api_write POST "/pools" --data-urlencode "poolid=$1" && log "建 pool $1" || warn "建 pool $1 失敗:$(err_msg)"
}
ensure_group() {
  api_exists "/access/groups/$1" && { log "group $1 已存在,略過"; return; }
  $DRY && { echo "  ${c_yel}[dry]${c_rst} 建 group $1"; return; }
  api_write POST "/access/groups" --data-urlencode "groupid=$1" && log "建 group $1" || warn "建 group $1 失敗:$(err_msg)"
}
ensure_acl() {  # path groupid roles
  $DRY && { echo "  ${c_yel}[dry]${c_rst} ACL $1 ← group $2 ($3)"; return; }
  api_write PUT "/access/acl" \
      --data-urlencode "path=$1" --data-urlencode "groups=$2" \
      --data-urlencode "roles=$3" --data-urlencode "propagate=1" \
    && log "ACL $1 ← $2" || warn "ACL 失敗 $1:$(err_msg)"
}
ensure_user() {  # uid name
  if api_exists "/access/users/$1"; then
    log "user $1 已存在(不重設密碼)"
    $DRY || api_write PUT "/access/users/$1" --data-urlencode "comment=$2" >/dev/null
  else
    $DRY && { echo "  ${c_yel}[dry]${c_rst} 建 user $1"; return; }
    api_write POST "/access/users" \
        --data-urlencode "userid=$1" --data-urlencode "password=$DEFAULT_PASSWORD" \
        --data-urlencode "comment=$2" \
      && log "建 user $1" || warn "建 user $1 失敗:$(err_msg)"
  fi
}
set_user_groups() {  # uid groups
  $DRY && { echo "  ${c_yel}[dry]${c_rst} $1 → groups $2"; return; }
  api_write PUT "/access/users/$1" --data-urlencode "groups=$2" >/dev/null || warn "設 $1 群組失敗:$(err_msg)"
}

# ── 名冊 ──
read_roster() {
  SIDS=(); NAMES=(); TEAMS=()
  [[ -f "$ROSTER" ]] || { warn "找不到名冊:$ROSTER"; return 1; }
  local sid name team _
  while IFS=, read -r sid name team _ || [[ -n "$sid" ]]; do
    sid="$(trim "${sid//$'\r'/}")"; name="$(trim "${name//$'\r'/}")"; team="$(trim "${team//$'\r'/}")"
    sid="${sid#$'\xef\xbb\xbf'}"
    [[ -z "$sid" || "$sid" == \#* ]] && continue
    [[ "$sid"  =~ ^[A-Za-z0-9._-]+$ ]] || { warn "學號 '$sid' 非法,略過"; continue; }
    [[ "$team" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "組別 '$team'(學號 $sid)非英數,略過"; continue; }
    SIDS+=("$sid"); NAMES+=("$name"); TEAMS+=("$team")
  done < <(tail -n +2 "$ROSTER" 2>/dev/null)
}
uniq_teams() { [[ ${#TEAMS[@]} -eq 0 ]] && return; printf '%s\n' "${TEAMS[@]}" | sort -u; }
roster_summary() { read_roster >/dev/null 2>&1; echo "${#SIDS[@]}人/$(uniq_teams | grep -c .)組"; }

# ── 動作 ──
do_provision() {
  read_roster || return
  [[ ${#SIDS[@]} -gt 0 ]] || { warn "名冊沒有有效資料"; return; }
  $DRY && echo "${c_yel}=== 預覽 dry-run:不會實際改動 PVE ===${c_rst}"
  echo "名冊:${#SIDS[@]} 人、$(uniq_teams | grep -c .) 組"
  echo "── ① 各組 pool / group / ACL ──"
  local t
  while read -r t; do [[ -z "$t" ]] && continue
    ensure_pool  "${POOL_PREFIX}$t"
    ensure_group "${GROUP_PREFIX}$t"
    ensure_acl   "/pool/${POOL_PREFIX}$t" "${GROUP_PREFIX}$t" "PVEVMAdmin,PVEPoolUser"
  done < <(uniq_teams)
  echo "── ② 共用群組與 ACL ──"
  ensure_group "$ALL_GROUP"
  ensure_acl "/storage/$STORAGE_TEMPLATE" "$ALL_GROUP" "PVEDatastoreUser"
  ensure_acl "/storage/$STORAGE_DISK"     "$ALL_GROUP" "PVEDatastoreUser"
  ensure_acl "/sdn/zones/$SDN_ZONE"       "$ALL_GROUP" "PVESDNUser"
  echo "── ③ 學生帳號 ──"
  local OUT="" i
  if ! $DRY; then OUT="credentials_$(date +%Y%m%d_%H%M%S).csv"; printf '\xef\xbb\xbf學號,姓名,組別,帳號,初始密碼\n' > "$OUT"; fi
  for i in "${!SIDS[@]}"; do
    local uid="${SIDS[$i]}@$REALM" grp="${GROUP_PREFIX}${TEAMS[$i]}"
    ensure_user "$uid" "${NAMES[$i]}"
    set_user_groups "$uid" "$grp,$ALL_GROUP"
    $DRY || echo "${SIDS[$i]},${NAMES[$i]},${TEAMS[$i]},$uid,$DEFAULT_PASSWORD" >> "$OUT"
  done
  $DRY && ok "預覽完成(PVE 未改動)。" || ok "建置完成,帳密輸出 → ${c_grn}$OUT${c_rst}"
  $DRY || warn "全班初始密碼 '$DEFAULT_PASSWORD',請學生首次登入立刻改。"
}

do_verify() {
  echo "── 驗證 $TARGET ──"
  echo "  @$REALM 帳號:$(api_get /access/users  | grep -o "@$REALM\"" | wc -l | tr -d ' ')"
  echo "  ${POOL_PREFIX}* pools:$(api_get /pools | grep -o "\"poolid\":\"$POOL_PREFIX" | wc -l | tr -d ' ')"
  echo "  ${GROUP_PREFIX}* groups:$(api_get /access/groups | grep -o "\"groupid\":\"$GROUP_PREFIX" | wc -l | tr -d ' ')"
  echo "  $ALL_GROUP 相關 ACL:$(api_get /access/acl | grep -o "$ALL_GROUP" | wc -l | tr -d ' ')"
  read_roster >/dev/null 2>&1
  echo "  各組人數:"
  local t
  while read -r t; do [[ -z "$t" ]] && continue
    echo "    ${GROUP_PREFIX}$t: $(api_get "/access/groups/${GROUP_PREFIX}$t" | grep -o "@$REALM" | wc -l | tr -d ' ') 人"
  done < <(uniq_teams)
}

require_jq() { command -v jq >/dev/null || { warn "此功能需要 jq(解析機器清單);Mac 裝法:brew install jq"; return 1; }; }

purge_pool_machines() {  # 停止並銷毀 pool 內所有 CT/VM($1=poolid)。stop/destroy 都是 async,要等它完成
  require_jq || return 1
  local node type vmid base tries
  api_get "/pools/$1" | jq -r '.data.members[]? | "\(.node) \(.type) \(.vmid)"' 2>/dev/null \
  | while read -r node type vmid; do
      [[ -z "$vmid" ]] && continue
      base="/nodes/$node/$type/$vmid"
      # 開機中才停,並等它真的 stopped
      if [[ "$(api_get "$base/status/current" | jq -r '.data.status' 2>/dev/null)" == "running" ]]; then
        log "  停止 $type $vmid ..."
        api_write POST "$base/status/stop" >/dev/null
        tries=0
        while [[ $tries -lt 30 ]]; do
          [[ "$(api_get "$base/status/current" | jq -r '.data.status' 2>/dev/null)" == "stopped" ]] && break
          sleep 2; tries=$((tries+1))
        done
      fi
      # 銷毀是 async task → 等 guest 真的消失,pool 才會變空
      if api_write DELETE "$base?purge=1&destroy-unreferenced-disks=1" >/dev/null; then
        tries=0
        while [[ $tries -lt 60 ]]; do
          api_exists "$base/status/current" || break   # 非 200 = 已不存在
          sleep 2; tries=$((tries+1))
        done
        log "  ✔ 銷毀 $type $vmid"
      else
        warn "  銷毀 $type $vmid 失敗:$(err_msg)"
      fi
    done
}

delete_pool() {  # 刪 pool,失敗等一下重試一次(對付 async 殘留)
  api_write DELETE "/pools/$1" >/dev/null && { log "刪 pool $1"; return; }
  sleep 3
  api_write DELETE "/pools/$1" >/dev/null && log "刪 pool $1(重試成功)" || warn "刪 pool $1 失敗:$(err_msg)"
}

do_teardown() {
  read_roster || return
  local purge=false ans
  read -rp "  ${c_red}連 pool 內的機器一起銷毀嗎?(學生作業會全毀!)${c_rst}打 yes 強制清空,其他=只清空的 pool: " ans
  [[ "$ans" == "yes" ]] && { purge=true; require_jq || return; }
  echo "── 清除 $TARGET(當前名冊的帳號 + pool/group + $ALL_GROUP)$($purge && echo ' + 強制銷毀機器')──"
  local i t
  for i in "${!SIDS[@]}"; do
    local uid="${SIDS[$i]}@$REALM"
    api_exists "/access/users/$uid" && { api_write DELETE "/access/users/$uid" >/dev/null && log "刪 $uid" || warn "刪 $uid 失敗:$(err_msg)"; } || log "$uid 不存在,略過"
  done
  while read -r t; do [[ -z "$t" ]] && continue
    local pool="${POOL_PREFIX}$t"
    api_exists "/pools/$pool" || { log "pool $pool 不存在,略過"; continue; }
    local m; m=$(api_get "/pools/$pool" | grep -o '"vmid"' | wc -l | tr -d ' ')
    if [[ "$m" -gt 0 ]]; then
      if $purge; then log "pool $pool 內有 $m 台機器 → 強制銷毀"; purge_pool_machines "$pool"
      else warn "pool $pool 內有 $m 台機器 → 跳過(要清請用強制清空)"; continue; fi
    fi
    delete_pool "$pool"
  done < <(uniq_teams)
  while read -r t; do [[ -z "$t" ]] && continue
    local grp="${GROUP_PREFIX}$t"
    api_exists "/access/groups/$grp" && { api_write DELETE "/access/groups/$grp" >/dev/null && log "刪 $grp" || warn "刪 $grp 失敗"; }
  done < <(uniq_teams)
  api_exists "/access/groups/$ALL_GROUP" && { api_write DELETE "/access/groups/$ALL_GROUP" >/dev/null && log "刪 $ALL_GROUP" || warn "刪 $ALL_GROUP 失敗"; }
  ok "清除完成。"
}

do_reset() {  # 完全重置:不管名冊,清掉這台上所有 proj_*/grp_*/all_students/@pve(含機器)
  require_jq || return
  echo "── ${c_red}完全重置${c_rst} $TARGET:所有 ${POOL_PREFIX}* pool(含機器)、@$REALM 帳號、${GROUP_PREFIX}* / $ALL_GROUP group ──"
  local p u g m
  for p in $(api_get /pools | jq -r '.data[]?.poolid' 2>/dev/null | grep "^${POOL_PREFIX}"); do
    m=$(api_get "/pools/$p" | grep -o '"vmid"' | wc -l | tr -d ' ')
    [[ "$m" -gt 0 ]] && { log "pool $p 有 $m 台機器 → 銷毀"; purge_pool_machines "$p"; }
    delete_pool "$p"
  done
  for u in $(api_get /access/users | jq -r '.data[]?.userid' 2>/dev/null | grep "@${REALM}\$"); do
    api_write DELETE "/access/users/$u" >/dev/null && log "刪 $u"
  done
  for g in $(api_get /access/groups | jq -r '.data[]?.groupid' 2>/dev/null | grep -E "^${GROUP_PREFIX}|^${ALL_GROUP}\$"); do
    api_write DELETE "/access/groups/$g" >/dev/null && log "刪 group $g"
  done
  ok "完全重置完成(非 ${POOL_PREFIX} 的自訂 pool 不動)。"
}

confirm()      { local a; read -rp "  ${c_yel}⚠${c_rst} 確定要「$1」?打 yes 繼續: " a; [[ "$a" == "yes" ]]; }
select_roster() {  # 列出資料夾裡的名冊 csv,用數字選
  local files=() f i choice
  while IFS= read -r f; do files+=("$f"); done < <(ls -1 *.csv 2>/dev/null | grep -v '^credentials_')
  if [[ ${#files[@]} -eq 0 ]]; then
    warn "這個資料夾沒有名冊 csv(credentials_*.csv 不算)"
    while true; do
      read -rp "  手動輸入名冊路徑: " ROSTER; ROSTER="$(trim "$ROSTER")"
      [[ -f "$ROSTER" ]] && break || warn "找不到 $ROSTER"
    done
    ok "名冊 → $ROSTER"; return
  fi
  echo "  這個資料夾的名冊:"
  for i in "${!files[@]}"; do printf "    %d) %s\n" "$((i+1))" "${files[$i]}"; done
  while true; do
    read -rp "  選哪個名冊(輸入編號): " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice>=1 && choice<=${#files[@]} )); then
      ROSTER="${files[$((choice-1))]}"; ok "名冊 → $ROSTER"; break
    fi
    warn "請輸入 1~${#files[@]}"
  done
}
connect() {  # 問 IP(不給預設,不可空白)+ 密碼
  local ip
  while true; do
    read -rp "  PVE IP: " ip; ip="$(trim "$ip")"
    [[ -n "$ip" ]] && break || warn "IP 不可空白"
  done
  api_login "$ip" || return 1
  TARGET="root@$ip"; ok "已連上 $TARGET"
}

# ── 主程式 ──
command -v curl >/dev/null || die "需要 curl"
echo "${c_cyn}=== PVE 班級環境管理(REST API)===${c_rst}"
echo "① 先連線 PVE"
connect || exit 1
echo "② 選擇名冊"
select_roster
while true; do
  echo
  echo "──────────────────────────────────────────────"
  echo " 目標:${c_cyn}${TARGET}${c_rst}   名冊:${c_cyn}${ROSTER}${c_rst}($(roster_summary))"
  echo "──────────────────────────────────────────────"
  echo "  1) 預覽建置(dry-run)    2) 正式建置"
  echo "  3) 驗證現況             4) 清除環境(當前名冊,可選連機器一起清)"
  echo "  5) 切換名冊             6) 切換 PVE"
  echo "  7) ${c_red}完全重置${c_rst}(清掉這台所有 ${POOL_PREFIX}/${GROUP_PREFIX}/@$REALM,不管名冊)"
  echo "  0) 離開"
  read -rp "選擇: " choice
  case "$choice" in
    1) DRY=true;  do_provision ;;
    2) confirm "正式建置(建立/修改帳號與權限)" && { DRY=false; do_provision; } ;;
    3) do_verify ;;
    4) confirm "清除環境(當前名冊)" && do_teardown ;;
    5) select_roster ;;
    6) connect ;;
    7) confirm "完全重置(會刪掉這台所有 ${POOL_PREFIX}/${GROUP_PREFIX}/@$REALM 帳號與其機器!)" && do_reset ;;
    0) echo "掰掰 👋"; exit 0 ;;
    *) warn "無效選擇" ;;
  esac
done
