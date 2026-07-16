# pve-class-provision

> [!NOTE]
> 用**一張名冊 CSV**,在 Proxmox VE 上一鍵**建立 / 驗證 / 清除**整班「學生受限自助環境」——
> 每位學生一個受限帳號,能自助開機器做專題,**互相看不到也動不了**,也碰不到主機。

給助教用的班級 PVE 管理工具。不用一個一個手動點權限,50 人跟 5 人一樣快。

---

## 需求

| 平台 | 用哪支 | 需要什麼 |
|---|---|---|
| **Mac / Linux** | `menu.sh` | `bash`、`curl`(系統內建)、`jq` |
| **Windows** | `menu.ps1` | PowerShell(**系統內建**,免裝 curl / jq / WSL) |

- **`jq`**(僅 Mac/Linux):用來解析 PVE 回傳的機器清單。**選項 `4`/`7` 的「銷毀機器」需要它**,其他功能不需要。
  macOS 裝法:`brew install jq`
- **一台 Proxmox VE**(8 / 9),你有 `root@pam` 密碼
- 你的電腦能連到 PVE 的 `https://<IP>:8006`(同校網,或用 Tailscale)

---

## 快速開始

**1. 取得**
```bash
git clone <this-repo> && cd pve-class-provision
```

**2. 準備名冊**:參考 `roster.csv`,存成自己的 csv(例如 `class.csv`),格式 `學號,姓名,組別`。

**3. 啟動互動選單**

- **Mac / Linux**
  ```bash
  chmod +x menu.sh
  ./menu.sh
  ```
- **Windows**(擇一)
  ```powershell
  powershell -ExecutionPolicy Bypass -File .\menu.ps1   # 內建 PowerShell 5.1
  pwsh ./menu.ps1                                        # PowerShell 7(較穩,建議)
  ```

啟動後都一樣:輸入 **PVE 的 IP** → **root 密碼**(隱藏輸入)→ **用數字選名冊** → 進主選單,選 `2) 正式建置`。
建完會產生 `credentials_YYYYmmdd_HHMMSS.csv`(學號 / 姓名 / 組別 / 帳號 / 初始密碼)發給學生。

---

## 名冊格式

UTF-8、第一列標題、逗號分隔;**欄位內不可有逗號**,**組別只能用英數**(`1 2 3` 或 `A B`,不要中文)。

> 可以直接用 Excel 或 Google Sheet 匯出 `.csv`(**請選 UTF-8 編碼**,不然中文姓名會亂碼)。第一列標題為 `學號,姓名,組別`。

```csv
學號,姓名,組別
111213001,王小明,1
111213002,李小華,1
111213003,張三,2
111213099,獨行俠,7
```
> 「一人一組」= 組別填不同值即可(例如上面 `獨行俠` 自己一組 `7`)。

---

## 主選單

| 選項 | 做什麼 |
|---|---|
| `1` 預覽建置 | dry-run,只印出會做什麼,不改動 PVE |
| `2` 正式建置 | 依名冊建 pool / group / ACL / 學生帳號,輸出帳密 CSV |
| `3` 驗證現況 | 印出帳號數、各組人數、pool / group / ACL |
| `4` 清除環境 | 清掉**當前名冊**對應的帳號 / pool / group;可選「連機器一起銷毀」 |
| `5` 切換名冊 | 換一份 csv |
| `6` 切換 PVE | 換一台(重新輸入 IP + 密碼) |
| `7` 完全重置 | **不管名冊**,清掉這台所有 `proj_*` / `grp_*` / `@pve` 帳號(含機器) |
| `0` 離開 | |

### `4` 清除環境 vs `7` 完全重置

- **`4`** 跟著「當前載入的名冊」走 → 只清這份名冊列的東西。針對某個班 / 某份名冊精準收尾用。
- **`7`** 不看名冊 → 把整台上所有班級物件全掃。換屆重來、或出現跨名冊殘渣時用。
- 兩者都能**強制銷毀開機中的機器**(`4` 會問你 yes/no;`7` 一律連機器清)。

---

## 權限模型(每位學生拿到什麼)

- **每組一個 pool**(`proj_<組別>`)+ **一個 group**(`grp_<組別>`)→ 組間隔離、組內共享
- **一個大 group `all_students`** 掛共用資源 ACL,只設一次
- 每位學生 = `學號@pve` 帳號,五條 ACL:

| ACL | 作用 |
|---|---|
| pool + `PVEVMAdmin` | 在自己 pool 內建立 / 刪除 / 設定 / 開關機 / Console / 快照 |
| pool + `PVEPoolUser` | **看得見** pool(精靈的 Resource Pool 下拉靠它) |
| `/storage/<範本區>` + `PVEDatastoreUser` | 看得到並使用 CT 範本 |
| `/storage/<磁碟區>` + `PVEDatastoreUser` | 容器磁碟有地方放 |
| `/sdn/zones/<zone>` + `PVESDNUser` | 網卡能接 `vmbr0` |

**碰不到**:別組機器、主機 shell、儲存 / 網路架構、權限系統。

---

## 換一台 PVE / 調參數

打開 `menu.sh`(或 `menu.ps1`)頂部的變數區,兩支要一致:

```bash
REALM="pve"                 # 學生帳號 realm
STORAGE_TEMPLATE="local"    # 放 CT 範本的 storage(不同機器可能不同)
STORAGE_DISK="local-lvm"    # 放 CT/VM 磁碟的 storage
SDN_ZONE="localnetwork"     # vmbr0 所在的 sdn zone
DEFAULT_PASSWORD="00000000" # 學生初始密碼(PVE 下限 8 碼)
```

**部署前到那台核對**(名稱錯學生就放不了磁碟):Datacenter → Storage(看 Content 欄)、Datacenter → SDN → Zones。

---

## ⚠️ 部署前必看

1. **先下載 CT 範本**:學生建 CT 需要 `local` 上有 `ubuntu-24.04-standard`(見下方助教篇 A)。**只用 LTS/stable**。
2. **`credentials_*.csv` 含學生個資** —— 別 commit、別外流(已被 `.gitignore` 擋,但要提醒)。
3. **沒有資源配額**:PVE 不限資源,N 個學生共吃同一台 → 靠約定 + 監控(Datacenter → Search 按 usage 排序)。
4. **`4`(強制)/ `7` 會銷毀學生機器** —— 期末清場前,要留的先 **Backup(vzdump)**,刪了就沒了。
5. **弱密碼**:全班同一組初始密碼,務必要求學生**首次登入立刻改**。

---

# 助教(部署前準備)

## A. 準備 CT 範本(全班共用,做一次)

1. 左樹捲到最底(或左上切 Storage View)→ 點 `local` → **CT Templates** 分頁
2. 按 **Templates** 按鈕 → 搜尋 → 下載 **`ubuntu-24.04-standard`**(或 `debian-12-standard`)
3. ⚠️ **只下載 LTS/stable 版**。實測 `ubuntu-26.04` 在 PVE 9.0.3 建立容器時報 `unsupported Ubuntu version '26.04'`——主機軟體比範本舊就會這樣
4. (若 Templates 清單是空的:開節點 Shell 跑 `pveam update` 再試)

![CT Templates 空的,要去 Templates 下載](docs/img/01-ct-templates-empty.png)

![下載 ubuntu-24.04-standard](docs/img/02-download-ubuntu2404.png)

## 五條 ACL(Access Control List)在做什麼

工具會自動幫每位學生設好這五條(下方截圖是手動設定的樣子,幫助理解):

| ACL | 作用 |
|---|---|
| pool + `PVEVMAdmin` | 在自己 pool 內建立 / 刪除 / 設定 / 開關機 / Console / 快照 |
| pool + `PVEPoolUser` | **看得見** pool(精靈的 Resource Pool 下拉靠它) |
| `/storage/local` + `PVEDatastoreUser` | 看得到並使用 CT 範本 |
| `/storage/local-lvm` + `PVEDatastoreUser` | 容器磁碟有地方放 |
| `/sdn/zones/localnetwork` + `PVESDNUser` | 網卡能接 `vmbr0` |

![ACL 設定 1](docs/img/03-acl-1.png)
![ACL 設定 2](docs/img/04-acl-2.png)
![ACL 設定 3](docs/img/05-acl-3.png)
![ACL 設定 4](docs/img/06-acl-4.png)
![ACL 設定 5](docs/img/07-acl-5.png)
![ACL 設定 6](docs/img/08-acl-6.png)

---

# 學生(從乾淨的 Windows / Mac)

## 1. 第一次登入

![學生登入畫面](docs/img/09-student-login.png)

1. 瀏覽器開 `https://<IP>:8006` → 憑證警告 → 進階 → 繼續前往
2. 帳號 = 學號、密碼 = **助教給的初始密碼**、**Realm 切到 Proxmox VE authentication server**
3. 「No valid subscription」彈窗按 OK(所有人都會看到,正常)
4. 右上角使用者選單 → Password → **改掉初始密碼**
5. 你會看到幾乎空白的介面:一個節點、你的 pool、兩個 storage——**別人的機器對你而言不存在**,這是正常的

![學生看到的空白介面](docs/img/10-student-empty-ui.png)

## 2. 建立第一台容器

右上角 **Create CT**,逐頁填:

| 分頁 | 填什麼 | 備註 |
|---|---|---|
| **General** | CT ID 用系統給的;Hostname 自取;**Resource Pool 選你自己的 pool** ⚠️ | Password 是**容器裡 root 的密碼**,跟你的 PVE 帳號密碼無關;Unprivileged / Nesting 保持勾選 |
| **Template** | Storage `local` → 選 `ubuntu-24.04-standard` | |
| **Disks** | Storage `local-lvm`、8 GB | |
| **CPU** | 1 core | |
| **Memory** | 512 MB | swap 預設不動 |
| **Network** | Bridge `vmbr0`;IPv4 **由 Static 改成 DHCP** ⚠️ | 預設是 Static,留空會報錯 |
| **DNS** | 全部預設 | |
| **Confirm** | 勾 Start after created → Finish | 建立約 10 秒 |

![Create CT 精靈](docs/img/11-student-create-ct.png)

## 3. 用它:瀏覽器 Console

左樹點你的容器 → **Console** → 按 Enter → 帳號 `root`、密碼 = 精靈裡設的那組。查 IP:

```bash
ip a
```

看 `eth0` 的 `inet 10.32.x.x` 就是你機器的位址(`dynamic` = DHCP 發的)。

## 4. 從自己筆電 SSH 進容器

Mac 開 Terminal、Windows 開 PowerShell(兩者都內建 ssh):

```bash
ssh root@10.32.x.x
```

⚠️ **會吃到 `Permission denied`——這是正常的**:Ubuntu 預設禁止 root 用密碼走 SSH(`PermitRootLogin prohibit-password`,防全網段暴力破解)。兩個解法:

**法 A(建議)——建一般使用者**,回瀏覽器 Console:
```bash
adduser 你的名字        # 設密碼,其餘一路 Enter
usermod -aG sudo 你的名字
```
然後從筆電:
```bash
ssh 你的名字@10.32.x.x
```
進去後需要管理權限時用 `sudo 指令`(驗證:`sudo whoami` 應回 `root`)。

**法 B——直接放行 root(風險自負)**:改設定檔 → 重啟服務讓它重讀:
```bash
nano /etc/ssh/sshd_config      # Ctrl+W 可搜尋 PermitRootLogin
```
把 `#PermitRootLogin prohibit-password` 改成 `PermitRootLogin yes`(刪掉開頭的 `#`),存檔後重啟:
```bash
systemctl restart ssh          # Ubuntu 上服務名叫 ssh,不是 sshd
```
⚠️ 代價:全網段任何人都能對你的 root 跑密碼暴力破解——實驗完建議改回 `prohibit-password` 再重啟一次。

## 5. 日常注意

### 快照(Snapshot)——你的後悔藥

- **拍**:點容器 → **Snapshot** → Take Snapshot → 取名(限英數與連字號)
- **滾**:選快照 → **Rollback**。照片之後的所有變更會被丟棄、不可反悔;容器會停機回滾
- 三個限制:① 容器快照**不含記憶體**,rollback 回來等於重新開機 ② **快照 ≠ 備份**——照片跟本尊在同一顆碟上 ③ LVM-Thin 基本上只能回**最新一張**,想回更舊要先刪掉比它新的
- 確定不回頭的舊快照記得 **Remove**——差異塊會持續吃共用空間

### 其他

- 玩壞到懶得救:關機 → More → Remove → 重建(你有完整生殺權,砍掉重練不用找助教)

---

## 授權

MIT
