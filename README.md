# pve-class-provision

用**一張名冊 CSV**,在 Proxmox VE 上一鍵**建立 / 驗證 / 清除**整班「學生受限自助環境」——
每位學生一個受限帳號,能自助開機器做專題,**互相看不到也動不了**,也碰不到主機。

> 給助教用的班級 PVE 管理工具。不用一個一個手動點權限,50 人跟 5 人一樣快。

---

## 需求

- **你的電腦**(Mac / Linux):`bash`、`curl`、`jq`
  - macOS 內建 curl;`jq` 裝法:`brew install jq`
- **一台 Proxmox VE**(8 / 9),你有 `root@pam` 密碼
- 網路能連到 PVE 的 `https://<IP>:8006`(同校網,或用 Tailscale)

## 快速開始(3 步)

```bash
# 1. 取得
git clone <this-repo> && cd pve-class-provision
chmod +x menu.sh

# 2. 準備名冊(參考 roster.csv 範例),存成自己的 csv,例如 class.csv
#    格式:學號,姓名,組別

# 3. 啟動互動選單
./menu.sh
```

啟動後:輸入 **PVE 的 IP** → **root 密碼**(隱藏輸入)→ **用數字選名冊** → 進主選單,選 `2) 正式建置`。
建完會產生 `credentials_YYYYmmdd_HHMMSS.csv`(學號 / 姓名 / 組別 / 帳號 / 初始密碼)發給學生。

## 名冊格式

UTF-8、第一列標題、逗號分隔;**欄位內不可有逗號**,**組別只能用英數**(`1 2 3` 或 `A B`,不要中文)。

```csv
學號,姓名,組別
111213001,王小明,1
111213002,李小華,1
111213003,張三,2
111213099,獨行俠,7     # 一人一組:組別填不同值即可
```

## 主選單(menu.sh)

| 選項 | 做什麼 |
|---|---|
| `1` 預覽建置 | dry-run,只印出會做什麼,不改動 PVE |
| `2` 正式建置 | 依名冊建 pool / group / ACL / 學生帳號,輸出帳密 CSV |
| `3` 驗證現況 | 印出帳號數、各組人數、pool/group/ACL |
| `4` 清除環境 | 清掉**當前名冊**對應的帳號 / pool / group;可選「連機器一起銷毀」 |
| `5` 切換名冊 | 換一份 csv |
| `6` 切換 PVE | 換一台(重新輸入 IP + 密碼) |
| `7` 完全重置 | **不管名冊**,清掉這台所有 `proj_*` / `grp_*` / `@pve` 帳號(含機器) |
| `0` 離開 | |

### `4` 清除環境 vs `7` 完全重置

- **`4`** 跟著「當前載入的名冊」走 → 只清這份名冊列的東西。針對某個班 / 某份名冊精準收尾用。
- **`7`** 不看名冊 → 把整台上所有班級物件全掃。換屆重來、或出現跨名冊殘渣時用。
- 兩者都能**強制銷毀開機中的機器**(`4` 會問你 yes/no;`7` 一律連機器清)。

## 權限模型(每位學生拿到什麼)

- **每組一個 pool**(`proj_<組別>`)+ **一個 group**(`grp_<組別>`)→ 組間隔離、組內共享
  - 「一人一組」= 名冊組別給每人不同值即可
- **一個大 group `all_students`** 掛共用資源 ACL(儲存 / 網路),只設一次
- 每位學生 = `學號@pve` 帳號,五條 role:
  - pool 上 `PVEVMAdmin` + `PVEPoolUser`(在自己 pool 內完整管理機器)
  - `/storage/local`、`/storage/local-lvm` 上 `PVEDatastoreUser`(放範本 / 磁碟)
  - `/sdn/zones/localnetwork` 上 `PVESDNUser`(接 vmbr0)
- **碰不到**:別組機器、主機 shell、儲存 / 網路架構、權限系統

## 換一台 PVE / 調參數

打開 `menu.sh` 頂部的變數區:

```bash
REALM="pve"                 # 學生帳號 realm
STORAGE_TEMPLATE="local"    # 放 CT 範本的 storage(不同機器可能不同)
STORAGE_DISK="local-lvm"    # 放 CT/VM 磁碟的 storage
SDN_ZONE="localnetwork"     # vmbr0 所在的 sdn zone
DEFAULT_PASSWORD="00000000" # 學生初始密碼(PVE 下限 8 碼)
```

## ⚠️ 部署前必看

1. **先下載 CT 範本**:學生建 CT 需要 `local` 上有 `ubuntu-24.04-standard`(或 debian LTS)。
   PVE → `local` → CT Templates → Templates 下載;或主機 `pveam update && pveam download local ubuntu-24.04-standard_...`。
   **只用 LTS**(範本比主機新會報 `unsupported version`)。
2. **弱密碼**:全班同一組初始密碼,務必要求學生**首次登入立刻改**(右上角 → Password)。
3. **沒有配額**:PVE 不限資源,N 個學生共吃同一台 → 靠約定 + 監控(Datacenter → Search 按 usage 排序)。
4. **清除會毀資料**:`4`(強制)/`7` 會**銷毀學生機器**,期末清場前記得先 Backup(vzdump)要留的。
5. **帳密 CSV 含個資**:`credentials_*.csv` 已被 `.gitignore` 擋下,別外流、別 commit。

## 另一種用法:直接在 PVE 主機上跑

`provision.sh` / `teardown.sh` 是等價的 on-host 版(用 `pveum`,scp 到主機上跑):

```bash
scp provision.sh teardown.sh class.csv root@<pve-ip>:/root/
ssh root@<pve-ip>
./provision.sh --roster class.csv --dry-run   # 先預覽
./provision.sh --roster class.csv             # 建置
```

> 差異:主機版 `teardown.sh` 只刪空的 pool(安全);「強制銷毀機器 + 完全重置」的功能在 **menu.sh**。**一般建議用 menu.sh。**

## 授權

MIT(或自訂)。
