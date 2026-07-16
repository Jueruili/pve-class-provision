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

do_teardown() {
  read_roster || return
  echo "── 清除 $TARGET(帳號 + 各組 pool/group + $ALL_GROUP;pool 內有機器的保留)──"
  local i t
  for i in "${!SIDS[@]}"; do
    local uid="${SIDS[$i]}@$REALM"
    api_exists "/access/users/$uid" && { api_write DELETE "/access/users/$uid" && log "刪 $uid" || warn "刪 $uid 失敗:$(err_msg)"; } || log "$uid 不存在,略過"
  done
  while read -r t; do [[ -z "$t" ]] && continue
    local pool="${POOL_PREFIX}$t"
    api_exists "/pools/$pool" || { log "pool $pool 不存在,略過"; continue; }
    local m; m=$(api_get "/pools/$pool" | grep -o '"vmid"' | wc -l | tr -d ' ')
    [[ "$m" -gt 0 ]] && { warn "pool $pool 內有 $m 台機器 → 跳過(先備份+刪機器)"; continue; }
    api_write DELETE "/pools/$pool" && log "刪 pool $pool" || warn "刪 pool $pool 失敗:$(err_msg)"
  done < <(uniq_teams)
  while read -r t; do [[ -z "$t" ]] && continue
    local grp="${GROUP_PREFIX}$t"
    api_exists "/access/groups/$grp" && { api_write DELETE "/access/groups/$grp" && log "刪 $grp" || warn "刪 $grp 失敗"; }
  done < <(uniq_teams)
  api_exists "/access/groups/$ALL_GROUP" && { api_write DELETE "/access/groups/$ALL_GROUP" && log "刪 $ALL_GROUP" || warn "刪 $ALL_GROUP 失敗"; }
  ok "清除完成(有機器的 pool 已保留,見上方警告)。"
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
  echo "  3) 驗證現況             4) 清除環境"
  echo "  5) 切換名冊             6) 切換 PVE"
  echo "  0) 離開"
  read -rp "選擇: " choice
  case "$choice" in
    1) DRY=true;  do_provision ;;
    2) confirm "正式建置(建立/修改帳號與權限)" && { DRY=false; do_provision; } ;;
    3) do_verify ;;
    4) confirm "清除環境(刪帳號 / 空 pool / group)" && { DRY=false; do_teardown; } ;;
    5) select_roster ;;
    6) connect ;;
    0) echo "掰掰 👋"; exit 0 ;;
    *) warn "無效選擇" ;;
  esac
done
