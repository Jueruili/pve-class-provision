<#
  menu.ps1 — PVE 班級環境「互動式」管理(PowerShell 版,給 Windows 用)
  跟 menu.sh 功能對齊,但用 PowerShell 內建的 Invoke-RestMethod + Import-Csv,
  不需要 curl、也不需要 jq。

  用法(在放著名冊 *.csv 的資料夾裡):
    PowerShell 7 (推薦):  pwsh ./menu.ps1
    Windows 內建 5.1:      powershell -ExecutionPolicy Bypass -File .\menu.ps1

  中文若變亂碼:請用 PowerShell 7,或把本檔另存為「UTF-8 with BOM」。
#>

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# ── 可調設定(不同 PVE 若 storage/zone 名不同,改這裡)──
$REALM            = "pve"
$STORAGE_TEMPLATE = "local"
$STORAGE_DISK     = "local-lvm"
$SDN_ZONE         = "localnetwork"
$DEFAULT_PASSWORD = "00000000"     # 學生初始密碼(PVE 下限 8 碼)
$ALL_GROUP        = "all_students"
$POOL_PREFIX      = "proj_"
$GROUP_PREFIX     = "grp_"
# ──────────────────────────────────────────────────────

$script:BASE = ""; $script:TICKET = ""; $script:CSRF = ""; $script:TARGET = ""
$script:ROSTER = ""; $script:DRY = $false; $script:LAST_ERR = ""; $script:ROWS = @()

# 略過自簽憑證驗證(PVE 用自簽),相容 PS 7 與 Windows 5.1
$IRMExtra = @{}
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $IRMExtra['SkipCertificateCheck'] = $true
} else {
    try {
        Add-Type -TypeDefinition @"
using System.Net; using System.Security.Cryptography.X509Certificates;
public class TrustAllCerts : ICertificatePolicy {
  public bool CheckValidationResult(ServicePoint s, X509Certificate c, WebRequest r, int p) { return true; }
}
"@ -ErrorAction SilentlyContinue
        [System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCerts
    } catch {}
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

# ── 小工具 ──
function Log($m)       { Write-Host "  $m" }
function Write-Ok($m)  { Write-Host "OK $m" -ForegroundColor Green }
function Write-Warn($m){ Write-Host "!! $m" -ForegroundColor Yellow }
function Write-Dry($m) { Write-Host "  [dry] $m" -ForegroundColor Yellow }

function Get-RHead  { @{ Cookie = "PVEAuthCookie=$script:TICKET" } }
function Get-WHead  { @{ Cookie = "PVEAuthCookie=$script:TICKET"; CSRFPreventionToken = $script:CSRF } }

function Api-Get(${path}) {
    try { return Invoke-RestMethod -Method Get -Uri "$script:BASE${path}" -Headers (Get-RHead) @IRMExtra -ErrorAction Stop }
    catch { return $null }
}
function Api-Exists(${path}) {
    try { Invoke-RestMethod -Method Get -Uri "$script:BASE${path}" -Headers (Get-RHead) @IRMExtra -ErrorAction Stop | Out-Null; return $true }
    catch { return $false }
}
function Api-Write($method, ${path}, $body) {
    $p = @{ Method = $method; Uri = "$script:BASE${path}"; Headers = (Get-WHead); ErrorAction = 'Stop' }
    if ($body -and $body.Count -gt 0) { $p['Body'] = $body }
    try { Invoke-RestMethod @p @IRMExtra | Out-Null; $script:LAST_ERR = ""; return $true }
    catch { $script:LAST_ERR = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { $_.Exception.Message }; return $false }
}

# ── 建置元件(讀 $script:DRY)──
function Ensure-Pool($p) {
    if (Api-Exists "/pools/$p") { Log "pool $p 已存在,略過"; return }
    if ($script:DRY) { Write-Dry "建 pool $p"; return }
    if (Api-Write Post "/pools" @{ poolid = $p }) { Log "建 pool $p" } else { Write-Warn "建 pool $p 失敗:$script:LAST_ERR" }
}
function Ensure-Group($g) {
    if (Api-Exists "/access/groups/$g") { Log "group $g 已存在,略過"; return }
    if ($script:DRY) { Write-Dry "建 group $g"; return }
    if (Api-Write Post "/access/groups" @{ groupid = $g }) { Log "建 group $g" } else { Write-Warn "建 group $g 失敗:$script:LAST_ERR" }
}
function Ensure-Acl(${path}, $group, $roles) {
    if ($script:DRY) { Write-Dry "ACL ${path} <- group $group ($roles)"; return }
    if (Api-Write Put "/access/acl" @{ path = ${path}; groups = $group; roles = $roles; propagate = 1 }) { Log "ACL ${path} <- $group" }
    else { Write-Warn "ACL 失敗 ${path}:$script:LAST_ERR" }
}
function Ensure-User($uid, $name) {
    if (Api-Exists "/access/users/$uid") {
        Log "user $uid 已存在(不重設密碼)"
        if (-not $script:DRY) { Api-Write Put "/access/users/$uid" @{ comment = $name } | Out-Null }
    } else {
        if ($script:DRY) { Write-Dry "建 user $uid"; return }
        if (Api-Write Post "/access/users" @{ userid = $uid; password = $DEFAULT_PASSWORD; comment = $name }) { Log "建 user $uid" }
        else { Write-Warn "建 user $uid 失敗:$script:LAST_ERR" }
    }
}
function Set-UserGroups($uid, $groups) {
    if ($script:DRY) { Write-Dry "$uid -> groups $groups"; return }
    if (-not (Api-Write Put "/access/users/$uid" @{ groups = $groups })) { Write-Warn "設 $uid 群組失敗:$script:LAST_ERR" }
}

function Purge-PoolMachines($pool) {  # 停止並銷毀 pool 內所有 CT/VM;stop/destroy 都是 async,要等它完成
    $d = Api-Get "/pools/$pool"
    if (-not $d) { return }
    foreach ($m in @($d.data.members)) {
        if (-not $m.vmid) { continue }
        $base = "/nodes/$($m.node)/$($m.type)/$($m.vmid)"
        if ((Api-Get "$base/status/current").data.status -eq 'running') {
            Log "  停止 $($m.type) $($m.vmid) ..."
            Api-Write Post "$base/status/stop" @{} | Out-Null
            $t = 0
            while ($t -lt 30) { if ((Api-Get "$base/status/current").data.status -eq 'stopped') { break }; Start-Sleep 2; $t++ }
        }
        if (Api-Write Delete "$base`?purge=1&destroy-unreferenced-disks=1" @{}) {
            $t = 0
            while ($t -lt 60) { if (-not (Api-Exists "$base/status/current")) { break }; Start-Sleep 2; $t++ }
            Log "  OK 銷毀 $($m.type) $($m.vmid)"
        } else { Write-Warn "  銷毀 $($m.type) $($m.vmid) 失敗:$script:LAST_ERR" }
    }
}
function Delete-Pool($p) {  # 刪 pool,失敗等一下重試一次(對付 async 殘留)
    if (Api-Write Delete "/pools/$p" @{}) { Log "刪 pool $p"; return }
    Start-Sleep 3
    if (Api-Write Delete "/pools/$p" @{}) { Log "刪 pool $p(重試成功)" } else { Write-Warn "刪 pool $p 失敗:$script:LAST_ERR" }
}

# ── 名冊(Import-Csv 自動處理 BOM / 引號 / 換行)──
function Read-Roster([switch]$Quiet) {
    $script:ROWS = @()
    if (-not (Test-Path $script:ROSTER)) { if (-not $Quiet) { Write-Warn "找不到名冊:$script:ROSTER" }; return $false }
    $rows = Import-Csv -Path $script:ROSTER -Encoding UTF8
    foreach ($r in $rows) {
        $cols = @($r.PSObject.Properties.Name)          # 依欄位「位置」取,避開中文標題/BOM 問題
        if ($cols.Count -lt 3) { continue }
        $sid  = ("" + $r.($cols[0])).Trim()
        $name = ("" + $r.($cols[1])).Trim()
        $team = ("" + $r.($cols[2])).Trim()
        if (-not $sid) { continue }
        if ($sid  -notmatch '^[A-Za-z0-9._-]+$') { if (-not $Quiet) { Write-Warn "學號 '$sid' 非法,略過" }; continue }
        if ($team -notmatch '^[A-Za-z0-9._-]+$') { if (-not $Quiet) { Write-Warn "組別 '$team'(學號 $sid)非英數,略過" }; continue }
        $script:ROWS += [pscustomobject]@{ sid = $sid; name = $name; team = $team }
    }
    return $true
}
function Uniq-Teams { @($script:ROWS.team | Select-Object -Unique) }

# ── 動作 ──
function Do-Provision {
    if (-not (Read-Roster)) { return }
    if ($script:ROWS.Count -eq 0) { Write-Warn "名冊沒有有效資料"; return }
    if ($script:DRY) { Write-Host "=== 預覽 dry-run:不會實際改動 PVE ===" -ForegroundColor Yellow }
    $teams = Uniq-Teams
    Write-Host "名冊:$($script:ROWS.Count) 人、$($teams.Count) 組"
    Write-Host "-- 1) 各組 pool / group / ACL --"
    foreach ($t in $teams) {
        Ensure-Pool  "$POOL_PREFIX$t"
        Ensure-Group "$GROUP_PREFIX$t"
        Ensure-Acl   "/pool/$POOL_PREFIX$t" "$GROUP_PREFIX$t" "PVEVMAdmin,PVEPoolUser"
    }
    Write-Host "-- 2) 共用群組與 ACL --"
    Ensure-Group $ALL_GROUP
    Ensure-Acl "/storage/$STORAGE_TEMPLATE" $ALL_GROUP "PVEDatastoreUser"
    Ensure-Acl "/storage/$STORAGE_DISK"     $ALL_GROUP "PVEDatastoreUser"
    Ensure-Acl "/sdn/zones/$SDN_ZONE"       $ALL_GROUP "PVESDNUser"
    Write-Host "-- 3) 學生帳號 --"
    $out = $null
    if (-not $script:DRY) {
        $out = "credentials_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
        "學號,姓名,組別,帳號,初始密碼" | Out-File -FilePath $out -Encoding UTF8
    }
    foreach ($r in $script:ROWS) {
        $uid = "$($r.sid)@$REALM"
        Ensure-User $uid $r.name
        Set-UserGroups $uid "$GROUP_PREFIX$($r.team),$ALL_GROUP"
        if (-not $script:DRY) { "$($r.sid),$($r.name),$($r.team),$uid,$DEFAULT_PASSWORD" | Out-File -FilePath $out -Append -Encoding UTF8 }
    }
    if ($script:DRY) { Write-Ok "預覽完成(PVE 未改動)。" }
    else { Write-Ok "建置完成,帳密輸出 -> $out"; Write-Warn "全班初始密碼 '$DEFAULT_PASSWORD',請學生首次登入立刻改。" }
}

function Do-Verify {
    Write-Host "-- 驗證 $script:TARGET --"
    $nUser  = @((Api-Get "/access/users").data  | Where-Object { $_.userid  -like "*@$REALM" }).Count
    $nPool  = @((Api-Get "/pools").data         | Where-Object { $_.poolid  -like "$POOL_PREFIX*" }).Count
    $nGroup = @((Api-Get "/access/groups").data | Where-Object { $_.groupid -like "$GROUP_PREFIX*" }).Count
    Write-Host "  @$REALM 帳號:$nUser"
    Write-Host "  $POOL_PREFIX* pools:$nPool"
    Write-Host "  $GROUP_PREFIX* groups:$nGroup"
    if (Read-Roster) {
        Write-Host "  各組人數:"
        foreach ($t in (Uniq-Teams)) {
            $n = @((Api-Get "/access/groups/$GROUP_PREFIX$t").data.members).Count
            Write-Host "    $GROUP_PREFIX${t}: $n 人"
        }
    }
}

function Do-Teardown {
    if (-not (Read-Roster)) { return }
    $purge = $false
    $ans = Read-Host "  連 pool 內的機器一起銷毀嗎?(學生作業會全毀!)打 yes 強制清空,其他=只清空的 pool"
    if ($ans -eq 'yes') { $purge = $true }
    Write-Host "-- 清除 $script:TARGET --"
    foreach ($r in $script:ROWS) {
        $uid = "$($r.sid)@$REALM"
        if (Api-Exists "/access/users/$uid") { if (Api-Write Delete "/access/users/$uid" @{}) { Log "刪 $uid" } else { Write-Warn "刪 $uid 失敗:$script:LAST_ERR" } }
        else { Log "$uid 不存在,略過" }
    }
    foreach ($t in (Uniq-Teams)) {
        $pool = "$POOL_PREFIX$t"
        if (-not (Api-Exists "/pools/$pool")) { Log "pool $pool 不存在,略過"; continue }
        $m = @((Api-Get "/pools/$pool").data.members).Count
        if ($m -gt 0) {
            if ($purge) { Log "pool $pool 內有 $m 台機器 -> 強制銷毀"; Purge-PoolMachines $pool }
            else { Write-Warn "pool $pool 內有 $m 台機器 -> 跳過(要清請用強制清空)"; continue }
        }
        Delete-Pool $pool
    }
    foreach ($t in (Uniq-Teams)) {
        $grp = "$GROUP_PREFIX$t"
        if (Api-Exists "/access/groups/$grp") { if (Api-Write Delete "/access/groups/$grp" @{}) { Log "刪 $grp" } else { Write-Warn "刪 $grp 失敗" } }
    }
    if (Api-Exists "/access/groups/$ALL_GROUP") { if (Api-Write Delete "/access/groups/$ALL_GROUP" @{}) { Log "刪 $ALL_GROUP" } }
    Write-Ok "清除完成。"
}

function Do-Reset {
    Write-Host "-- 完全重置 $script:TARGET:所有 $POOL_PREFIX* / @$REALM / $GROUP_PREFIX* / $ALL_GROUP --" -ForegroundColor Red
    foreach ($p in @((Api-Get "/pools").data | Where-Object { $_.poolid -like "$POOL_PREFIX*" })) {
        $m = @((Api-Get "/pools/$($p.poolid)").data.members).Count
        if ($m -gt 0) { Log "pool $($p.poolid) 有 $m 台機器 -> 銷毀"; Purge-PoolMachines $p.poolid }
        Delete-Pool $p.poolid
    }
    foreach ($u in @((Api-Get "/access/users").data | Where-Object { $_.userid -like "*@$REALM" })) {
        if (Api-Write Delete "/access/users/$($u.userid)" @{}) { Log "刪 $($u.userid)" }
    }
    foreach ($g in @((Api-Get "/access/groups").data | Where-Object { $_.groupid -like "$GROUP_PREFIX*" -or $_.groupid -eq $ALL_GROUP })) {
        if (Api-Write Delete "/access/groups/$($g.groupid)" @{}) { Log "刪 group $($g.groupid)" }
    }
    Write-Ok "完全重置完成(非 $POOL_PREFIX 的自訂 pool 不動)。"
}

function Confirm-Action($msg) { (Read-Host "  確定要「$msg」?打 yes 繼續") -eq 'yes' }

function Select-Roster {
    $files = @(Get-ChildItem -Path . -Filter *.csv -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike 'credentials_*' } | Select-Object -ExpandProperty Name)
    if ($files.Count -eq 0) {
        Write-Warn "這個資料夾沒有名冊 csv(credentials_*.csv 不算)"
        do { $script:ROSTER = (Read-Host "  手動輸入名冊路徑").Trim() } until (Test-Path $script:ROSTER)
        Write-Ok "名冊 -> $script:ROSTER"; return
    }
    Write-Host "  這個資料夾的名冊:"
    for ($i = 0; $i -lt $files.Count; $i++) { Write-Host ("    {0}) {1}" -f ($i + 1), $files[$i]) }
    do { $c = Read-Host "  選哪個名冊(輸入編號)" } until ($c -match '^\d+$' -and [int]$c -ge 1 -and [int]$c -le $files.Count)
    $script:ROSTER = $files[[int]$c - 1]
    Write-Ok "名冊 -> $script:ROSTER"
}

function Connect-Pve {
    $ip = (Read-Host "  PVE IP").Trim()
    if (-not $ip) { Write-Warn "IP 不可空白"; return $false }
    $script:BASE = "https://${ip}:8006/api2/json"
    $sec = Read-Host "  root 密碼(不會顯示)" -AsSecureString
    $pw  = [System.Net.NetworkCredential]::new("", $sec).Password
    try {
        $r = Invoke-RestMethod -Method Post -Uri "$script:BASE/access/ticket" -Body @{ username = "root@pam"; password = $pw } @IRMExtra -ErrorAction Stop
        $pw = $null
        $script:TICKET = $r.data.ticket
        $script:CSRF   = $r.data.CSRFPreventionToken
        if (-not $script:TICKET) { Write-Warn "登入失敗"; return $false }
        $script:TARGET = "root@$ip"
        Write-Ok "已連上 $script:TARGET"
        return $true
    } catch { $pw = $null; Write-Warn "登入失敗:帳密錯,或連不到 ${ip}:8006"; return $false }
}

# ── 主程式 ──
Write-Host "=== PVE 班級環境管理(PowerShell / REST API)===" -ForegroundColor Cyan
Write-Host "1 先連線 PVE"
while (-not (Connect-Pve)) {}
Write-Host "2 選擇名冊"
Select-Roster

while ($true) {
    $sum = ""
    if (Read-Roster -Quiet) { $sum = "$($script:ROWS.Count)人/$((Uniq-Teams).Count)組" }
    Write-Host ""
    Write-Host "----------------------------------------------"
    Write-Host " 目標: $script:TARGET   名冊: $script:ROSTER ($sum)"
    Write-Host "----------------------------------------------"
    Write-Host "  1) 預覽建置(dry-run)   2) 正式建置"
    Write-Host "  3) 驗證現況            4) 清除環境(當前名冊,可連機器一起清)"
    Write-Host "  5) 切換名冊            6) 切換 PVE"
    Write-Host "  7) 完全重置(清這台所有 $POOL_PREFIX/$GROUP_PREFIX/@$REALM,不管名冊)" -ForegroundColor Red
    Write-Host "  0) 離開"
    switch (Read-Host "選擇") {
        '1' { $script:DRY = $true;  Do-Provision }
        '2' { if (Confirm-Action "正式建置(建立/修改帳號與權限)") { $script:DRY = $false; Do-Provision } }
        '3' { Do-Verify }
        '4' { if (Confirm-Action "清除環境(當前名冊)") { Do-Teardown } }
        '5' { Select-Roster }
        '6' { while (-not (Connect-Pve)) {} }
        '7' { if (Confirm-Action "完全重置(會刪掉這台所有 $POOL_PREFIX/$GROUP_PREFIX/@$REALM 帳號與其機器!)") { Do-Reset } }
        '0' { Write-Host "掰掰"; exit }
        default { Write-Warn "無效選擇" }
    }
}
