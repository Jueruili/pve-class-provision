# pve-class-provision

依一張**名冊(CSV)**在 Proxmox VE 上批次建立「學生受限自助環境」——`users + groups + pools + ACL`,不用一個一個手動點。對應知識文件:[[PVE 學生自助環境建置 SOP]]。

## 這是什麼

| 檔案 | 作用 |
|---|---|
| `roster.csv` | 你維護的名冊(唯一要編輯的東西):`學號,姓名,組別` |
| `provision.sh` | 建置:讀名冊 → 建各組 pool/group/ACL + 學生帳號 → 輸出帳密清單 |
| `teardown.sh` | 清除:反向刪 user / group /(空的)pool |

## 權限模型

- **每組一個 pool**(`proj_<組別>`)+ **一個 group**(`grp_<組別>`)→ 組間隔離、組內共享
  - 想要「一人一組」:名冊組別欄給每人不同值即可,不用改腳本
- **一個大 group `all_students`** 掛共用資源 ACL(storage / SDN),只設一次
- 每位學生:帳號 = `學號@pve`、初始密碼 = `00000000`(8 個零;PVE 密碼下限 8 碼。登入後自己改)
- 五條 role:pool 上 `PVEVMAdmin`+`PVEPoolUser`;storage 上 `PVEDatastoreUser`×2;SDN 上 `PVESDNUser`

## 怎麼用

> ⚠️ 這兩支要在 **PVE 主機上、以 root 執行**(`pveum`/`pvesh` 是本機工具)。連 dry-run 也是。
> 開發/測試先在**家用 pve**(storage `local`/`local-lvm`、zone `localnetwork`);換課程機再改 `provision.sh` 頂部變數。

```bash
# 1. 把整個資料夾送上 PVE 主機
scp -r pve-class-provision root@<pve-ip>:/root/

# 2. 在 PVE 主機上
cd /root/pve-class-provision
chmod +x provision.sh teardown.sh

# 3. 先空跑看會做什麼(不改動 PVE)
./provision.sh --dry-run

# 4. 沒問題再實跑
./provision.sh
#   → 產生 credentials_YYYYmmdd_HHMMSS.csv(學號,姓名,組別,帳號,初始密碼)

# 清除(期末):先空跑
./teardown.sh --dry-run
./teardown.sh          # 會要你打 yes 確認
```

## 換一台 PVE 要改的

`provision.sh` / `teardown.sh` 頂部變數:`STORAGE_TEMPLATE`、`STORAGE_DISK`、`SDN_ZONE`、`REALM`、`DEFAULT_PASSWORD`。

## 行為與限制(重要)

- **provision 只加不減**:重跑會補齊/修正權限;**不會**刪掉名冊上沒有的帳號,**不會**重設已存在帳號的密碼(學生改過的不會被蓋回)。刪除走 `teardown.sh`。
- **組別命名**:只能英數 `. _ -`,**不要用中文**(PVE 的 pool/group ID 不吃中文)。
- **名冊欄位不可含逗號**(CSV);UTF-8、第一列標題。
- **teardown 預設安全**:只刪空的 pool;pool 內還有機器會跳過並警告(先照 SOP G 手動備份+刪)。`--purge-machines` 尚未實作(會刪學生資料,之後一起加)。
- **沒有配額**:PVE 不限資源,50 人共吃同一台;規格上限靠班規 + 監控(SOP F 節)。
- **弱密碼**:全班同一組 `00000000`,務必要求首次登入立刻改。

## 尚未做(下一步)

- [ ] 第二階段:選配「預建每人一台 CT」(目前只建權限骨架)
- [ ] `teardown.sh --purge-machines`(連機器一起清,含備份)
- [ ] 課程機定案後,填入該機的 storage/zone 變數並實測
