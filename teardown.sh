#!/usr/bin/env bash
#
# teardown.sh — 依名冊反向清除 provision 建立的 users / groups /(空的)pools
#
# 安全設計:
#   * 預設「只刪空的 pool」——pool 內若還有機器,跳過並警告(先照 SOP G 手動備份+清機器)
#   * 非 dry-run 會先要你打 yes 確認
#   * 不會去動任何學生機器(destroy VM/CT 不在這支範圍;那個之後再一起加 --purge-machines)
#
# 用法(在「PVE 主機」上以 root 執行):
#   ./teardown.sh [--roster roster.csv] [--dry-run]
#
set -euo pipefail

REALM="pve"
ALL_GROUP="all_students"
POOL_PREFIX="proj_"
GROUP_PREFIX="grp_"
ROSTER="roster.csv"
DRY_RUN=false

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
pool_machines() { pvesh get "/pools/$1" --output-format json 2>/dev/null | grep -o '"vmid"' | wc -l | tr -d ' '; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --roster)  ROSTER="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --purge-machines) die "--purge-machines 尚未實作(會刪學生機器,想加我們一起確認邏輯)。請先照 SOP G 手動備份+刪機器。" ;;
    -h|--help) grep '^#' "$0" | sed 's/^#\{1,\} \{0,1\}//'; exit 0 ;;
    *) die "未知參數:$1" ;;
  esac
done

$DRY_RUN && echo "${c_yel}=== DRY-RUN:只印出、不實際執行 ===${c_rst}"
[[ $EUID -eq 0 ]]           || die "請用 root 執行"
command -v pveum >/dev/null || die "找不到 pveum —— 這支要在 PVE 主機上跑"
command -v pvesh >/dev/null || die "找不到 pvesh —— 這支要在 PVE 主機上跑"
[[ -f "$ROSTER" ]]         || die "找不到名冊:$ROSTER"

# 讀名冊
declare -A SEEN_TEAM
sids=()
while IFS=, read -r sid _name team _ || [[ -n "$sid" ]]; do   # || ... 保證吃到「無換行結尾」的最後一行
  sid="$(trim "${sid//$'\r'/}")"; team="$(trim "${team//$'\r'/}")"
  sid="${sid#$'\xef\xbb\xbf'}"
  [[ -z "$sid" || "$sid" == \#* ]] && continue
  sids+=("$sid"); [[ -n "$team" ]] && SEEN_TEAM["$team"]=1
done < <(tail -n +2 "$ROSTER")
[[ ${#sids[@]} -gt 0 ]] || die "名冊沒有有效資料列"

echo "即將清除:${#sids[@]} 個帳號、${#SEEN_TEAM[@]} 組的 pool/group,以及 $ALL_GROUP。"
if ! $DRY_RUN; then
  read -rp "確認?打 yes 繼續:" ans
  [[ "$ans" == "yes" ]] || die "已取消"
fi
echo

# ① 刪帳號
echo "── ① 刪除學生帳號 ──"
for sid in "${sids[@]}"; do
  uid="${sid}@${REALM}"
  if exists_user "$uid"; then run pveum user delete "$uid" && log "刪 user $uid" || warn "刪 $uid 失敗"
  else log "user $uid 不存在,略過"; fi
done
echo

# ② 刪各組 pool(只刪空的)
echo "── ② 刪除各組 pool(只刪空的)──"
for team in "${!SEEN_TEAM[@]}"; do
  pool="${POOL_PREFIX}${team}"
  if ! exists_pool "$pool"; then log "pool $pool 不存在,略過"; continue; fi
  n="$(pool_machines "$pool")"
  if [[ "${n:-0}" -gt 0 ]]; then
    warn "pool $pool 內還有 $n 台機器 → 跳過(先照 SOP G 備份+刪機器,再重跑)"
    continue
  fi
  run pveum pool delete "$pool" && log "刪 pool $pool" || warn "刪 pool $pool 失敗"
done
echo

# ③ 刪 group
echo "── ③ 刪除群組 ──"
for team in "${!SEEN_TEAM[@]}"; do
  grp="${GROUP_PREFIX}${team}"
  if exists_group "$grp"; then run pveum group delete "$grp" && log "刪 group $grp" || warn "刪 $grp 失敗"
  else log "group $grp 不存在,略過"; fi
done
if exists_group "$ALL_GROUP"; then run pveum group delete "$ALL_GROUP" && log "刪 group $ALL_GROUP" || warn "刪 $ALL_GROUP 失敗"; fi
echo

ok "清除完成(pool 內仍有機器的組已保留,見上方警告)。"
