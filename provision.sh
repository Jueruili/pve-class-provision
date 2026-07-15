#!/usr/bin/env bash
#
# provision.sh — 依名冊在 PVE 上批次建立「學生受限自助環境」
#   建立 users + groups + pools + ACL(權限骨架,不預建 CT/VM)
#
# 用法(在「PVE 主機」上以 root 執行;pveum/pvesh 是本機工具):
#   ./provision.sh [--roster roster.csv] [--dry-run]
#     --dry-run   只印出會做什麼,不實際改動 PVE(但仍會產生 credentials 供預覽)
#     --roster F  指定名冊檔(預設 roster.csv)
#
# 名冊格式(UTF-8、第一列標題、逗號分隔;欄位內不可有逗號):
#   學號,姓名,組別
#   111213001,王小明,1
#   111213003,張三,2       ← 組別跳號 OK
#   111213005,獨行俠,7     ← 一人一組:組別填不同值即可
#
# 設計:provision「只加不減」——重跑會補齊/修正權限,不會刪掉名冊上沒有的帳號,
#       也不會重設已存在帳號的密碼(學生改過的密碼不會被蓋回去)。清除請用 teardown.sh。
#
set -euo pipefail

# ── 機器相關設定(換一台 PVE 就改這裡)──────────────────────
REALM="pve"                 # 學生帳號 realm(@pve,只存在 PVE、不碰主機)
STORAGE_TEMPLATE="local"    # 放 CT 範本的 storage
STORAGE_DISK="local-lvm"    # 放 CT/VM 磁碟的 storage
SDN_ZONE="localnetwork"     # /sdn/zones/<這個>,vmbr0 所在的 zone
DEFAULT_PASSWORD="00000000"  # 初始密碼,學生首次登入請自己改(PVE 密碼最低 8 碼,故用 8 個零)
ALL_GROUP="all_students"    # 共用資源(storage/SDN)掛這個大 group
POOL_PREFIX="proj_"         # pool 名 = proj_<組別>
GROUP_PREFIX="grp_"         # 組 group 名 = grp_<組別>
# ──────────────────────────────────────────────────────────

ROSTER="roster.csv"
DRY_RUN=false

# ── 小工具 ──
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_rst=$'\e[0m'
log()  { echo "  $*"; }
ok()   { echo "${c_grn}✔${c_rst} $*"; }
warn() { echo "${c_yel}⚠${c_rst} $*" >&2; }
die()  { echo "${c_red}✖${c_rst} $*" >&2; exit 1; }
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
run()  { if $DRY_RUN; then echo "  ${c_yel}[dry-run]${c_rst} $*"; else "$@"; fi; }

exists_user()  { pvesh get "/access/users/$1"  >/dev/null 2>&1; }
exists_group() { pvesh get "/access/groups/$1" >/dev/null 2>&1; }
exists_pool()  { pvesh get "/pools/$1"         >/dev/null 2>&1; }

ensure_pool() {
  exists_pool "$1" && { log "pool $1 已存在,略過"; return; }
  run pveum pool add "$1" && log "建 pool $1" || warn "pool $1 add 回報錯誤(可能已存在)"
}
ensure_group() {
  exists_group "$1" && { log "group $1 已存在,略過"; return; }
  run pveum group add "$1" && log "建 group $1" || warn "group $1 add 回報錯誤(可能已存在)"
}
ensure_acl() {  # 重複套用同一條 ACL 無害(idempotent)
  run pveum acl modify "$1" --groups "$2" --roles "$3" || warn "設 ACL 失敗:$1 / $2 / $3"
}
ensure_user() {
  local uid="$1" name="$2"
  if exists_user "$uid"; then
    log "user $uid 已存在(不重設密碼)"
    run pveum user modify "$uid" --comment "$name" || warn "更新 $uid 註解失敗"
  else
    run pveum user add "$uid" --password "$DEFAULT_PASSWORD" --comment "$name" \
      && log "建 user $uid(初始密碼 $DEFAULT_PASSWORD)" || warn "建 user $uid 失敗"
  fi
}
set_user_groups() { run pveum user modify "$1" --groups "$2" || warn "設定 $1 群組失敗"; }

# ── 參數 ──
while [[ $# -gt 0 ]]; do
  case "$1" in
    --roster)  ROSTER="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) grep '^#' "$0" | sed 's/^#\{1,\} \{0,1\}//'; exit 0 ;;
    *) die "未知參數:$1" ;;
  esac
done

# ── 前置檢查 ──
$DRY_RUN && echo "${c_yel}=== DRY-RUN:只印出、不實際執行 ===${c_rst}"
[[ $EUID -eq 0 ]]            || die "請用 root 執行(pveum 需要)"
command -v pveum >/dev/null  || die "找不到 pveum —— 這支要在 PVE 主機上跑"
command -v pvesh >/dev/null  || die "找不到 pvesh —— 這支要在 PVE 主機上跑"
[[ -f "$ROSTER" ]]          || die "找不到名冊:$ROSTER"
pvesm status 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$STORAGE_TEMPLATE" || die "storage '$STORAGE_TEMPLATE' 不存在(改頂部 STORAGE_TEMPLATE)"
pvesm status 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$STORAGE_DISK"     || die "storage '$STORAGE_DISK' 不存在(改頂部 STORAGE_DISK)"
pveam list "$STORAGE_TEMPLATE" 2>/dev/null | grep -q . || warn "'$STORAGE_TEMPLATE' 上沒看到 CT 範本 —— 學生建 CT 前要先下載(見 SOP B 節)"

# ── 讀名冊 ──
declare -A SEEN_TEAM
sids=(); names=(); teams=()
while IFS=, read -r sid name team _ || [[ -n "$sid" ]]; do   # || ... 保證吃到「無換行結尾」的最後一行
  sid="$(trim "${sid//$'\r'/}")"; name="$(trim "${name//$'\r'/}")"; team="$(trim "${team//$'\r'/}")"
  sid="${sid#$'\xef\xbb\xbf'}"                       # 去掉可能的 UTF-8 BOM
  [[ -z "$sid" || "$sid" == \#* ]] && continue
  [[ "$sid"  =~ ^[A-Za-z0-9._-]+$ ]] || die "學號 '$sid' 含非法字元(只能英數 . _ -)"
  [[ -n "$team" ]]                    || die "學號 $sid 沒有組別"
  [[ "$team" =~ ^[A-Za-z0-9._-]+$ ]] || die "組別 '$team'(學號 $sid)含非法字元 —— 請用英數(1 2 3 或 A B),不要中文"
  sids+=("$sid"); names+=("$name"); teams+=("$team"); SEEN_TEAM["$team"]=1
done < <(tail -n +2 "$ROSTER")

[[ ${#sids[@]} -gt 0 ]] || die "名冊沒有有效資料列"
echo "讀到 ${#sids[@]} 位學生、${#SEEN_TEAM[@]} 個組別:${!SEEN_TEAM[*]}"
echo

# ── ① 每組:pool + group + pool ACL(組間隔離)──
echo "── ① 建立各組 pool / group / ACL ──"
for team in "${!SEEN_TEAM[@]}"; do
  pool="${POOL_PREFIX}${team}"; grp="${GROUP_PREFIX}${team}"
  ensure_pool  "$pool"
  ensure_group "$grp"
  ensure_acl   "/pool/$pool" "$grp" "PVEVMAdmin,PVEPoolUser"
done
echo

# ── ② 共用資源:all_students + storage/SDN ACL(只設一次)──
echo "── ② 建立共用群組與資源 ACL ──"
ensure_group "$ALL_GROUP"
ensure_acl "/storage/$STORAGE_TEMPLATE" "$ALL_GROUP" "PVEDatastoreUser"
ensure_acl "/storage/$STORAGE_DISK"     "$ALL_GROUP" "PVEDatastoreUser"
ensure_acl "/sdn/zones/$SDN_ZONE"       "$ALL_GROUP" "PVESDNUser"
echo

# ── ③ 每位學生:user + 入組 + 產出帳密清單 ──
OUT="credentials_$(date +%Y%m%d_%H%M%S).csv"
printf '\xef\xbb\xbf學號,姓名,組別,帳號,初始密碼\n' > "$OUT"   # BOM 讓 Excel 正確顯示中文
echo "── ③ 建立學生帳號 ──"
for i in "${!sids[@]}"; do
  sid="${sids[$i]}"; name="${names[$i]}"; team="${teams[$i]}"
  uid="${sid}@${REALM}"; grp="${GROUP_PREFIX}${team}"
  ensure_user "$uid" "$name"
  set_user_groups "$uid" "$grp,$ALL_GROUP"
  echo "$sid,$name,$team,$uid,$DEFAULT_PASSWORD" >> "$OUT"
done
echo

ok "完成:${#sids[@]} 位學生、${#SEEN_TEAM[@]} 組。"
echo "帳密清單已輸出 → ${c_grn}$OUT${c_rst}"
$DRY_RUN && echo "${c_yel}(這是 dry-run,PVE 實際未變動;credentials 檔仍已產生供預覽)${c_rst}"
warn "全班初始密碼都是 '$DEFAULT_PASSWORD',請學生首次登入立刻改(右上角 → Password)。"
