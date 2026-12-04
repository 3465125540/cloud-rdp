<#
.SYNOPSIS
  安装 StarDesk 并打印 / 邮件它的「连接信息」—— 与 UU远程 同款的「设备 ID + 验证码」通道。

.DESCRIPTION
  为什么换它：UU远程（网易 GameViewer）2026 年起收费。StarDesk 的 Remote Assist
  提供同款「设备 ID + 验证码」连接模型，且免费。

  ★ 实测事实（2026-12-04 云机 100.105.225.32，改本脚本前必读）：
    1. StarDesk 就是网易 GameViewer 换皮 —— 日志里是 `GameViewerApplication` /
       `nrdbusiness.cpp` / `channel: webcoop`，所以 ini 布局和 UU远程 一脉相承。
    2. 安装：NSIS 静默 `/S`，装到 `C:\Program Files\StarDesk`，主程序 `bin\StarDesk.exe`。
    3. **1.0.5（winget 里的版本）会被强制升级到 1.4.2**，而 1.4.2 才带 CLI
       （`bin\stardeskmgr.exe`）。所以这里直接用官方直链装 1.4.2，省掉一次升级往返。
    4. 设备身份落在 `C:\ProgramData\StarDesk\user_info.ini`：
         [General]
         deviceId=aeawwettlqabsufa      ← 16 位字母数字（不是纯数字！）
       `uuid` 在 `config.ini`。这两个文件由**主程序**在交互会话里跑起来后才生成。
    5. **主程序必须在交互会话（控制台 session）里跑**：SYSTEM / session 0 下
       `StarDesk.exe` 会立刻退出（实测 pid 起了又没，日志无 client 记录）。
    6. CLI `stardeskmgr --list-devices` 走 IPC（要求与主程序同会话），跨会话调用报
       `Empty response from main application`（exit=4）。**读 ini 比调 CLI 稳**。
    7. StarDesk **没有固定密码**：Remote Assist 的验证码是会话级的，且当前渠道
       （webcoop）默认要账号登录。所以邮件只发「设备 ID + 怎么用」，验证码留人工看。

  取设备 ID 的顺序（每级都 fail-soft）：
    ① 读 `C:\ProgramData\StarDesk\user_info.ini` 的 `deviceId`
       （首选，实测稳定；兼容 `%APPDATA%` / `systemprofile` 等其它账户路径）
    ② 读 `config.ini` 的 `uuid`（兜底标识，不是设备 ID，但能定位到机器）
    ③ 调 `bin\stardeskmgr.exe --list-devices`（要求主程序在同会话，多数情况拿不到）
    全部失败 → state=PARTIAL，邮件/桌面 txt 明确写「请到机器上打开 StarDesk 查看」。

  安装策略（分层，全部 fail-soft）：
    ① 已装且版本 >= 1.4？ → 直接用（1.4+ 才有 CLI / 稳定设备身份）
    ② 下载官方 1.4.2 直链 → NSIS `/S` → 轮询 exe 版本号变化
    ③ winget 兜底（版本老，会被强制升级，仅作最后手段）
    ④ 在交互会话拉起主程序（PsExec -i <console session>），等它生成 user_info.ini

.NOTES
  环境变量：
    CLOUDRDP_SYS_DIR          系统目录（日志 / 状态 JSON），默认 D:\cloudrdp-sys
    CLOUDRDP_STARDESK_URL     覆盖安装包直链（默认官方 1.4.2）
    CLOUDRDP_STARDESK_MACHINE 机器标识覆盖（mail-test 单跑用）
    RDP_USERNAME              被控账户（默认 a）
    MAIL_*                    与 0e 步同一套 SMTP（默认不发信，0e 合并；-Mail 才单独发）
  退出码：始终 0（安装 / 取码 / 发信失败都不阻断开机）。
  状态写 <sysdir>\_state\stardesk.json，并透出 STARDESK_* 到 GITHUB_ENV。
  开关：-SkipInstall / -NoSetCode / -NoMail / -Mail / -DryRun / -RefreshOnly。
  日志：默认 <sysdir>\_state\stardesk.log（用 -LogPath 覆盖）。

  ★★ 本文件必须保存为 **UTF-8 with BOM**：0c1 用 powershell.exe 5.1 跑，
     无 BOM 的 UTF-8 会被按 GBK 解码 → 中文注释变乱码 → 语法错 → 脚本静默不执行
     （2026-12-04 真机事故：sd-0c1.out 只有一行 "EXIT="，什么都没产出）。
#>
[CmdletBinding()]
param(
    [string]$InstallDir = 'C:\Program Files\StarDesk',
    [string]$DataDir    = $(if ($env:CLOUDRDP_DATA_DIR) { [string]$env:CLOUDRDP_DATA_DIR } else { 'D:\a\cloud-rdp' }),
    [string]$LogPath    = '',
    [string]$MailTo     = '',
    # 官方安装包直链（实测可用；1.4.2 才带 stardeskmgr.exe CLI）
    [string]$InstallerUrl = $(if ($env:CLOUDRDP_STARDESK_URL) { [string]$env:CLOUDRDP_STARDESK_URL }
                              else { 'https://dl.stardesk.net/StarDesk_Setup_1.4.2.9048_0728184956_webcoop.exe' }),
    # 等主程序生成 user_info.ini 的上限（秒）
    [int]$ProbeSeconds  = 60,
    [switch]$SkipInstall,
    [switch]$NoSetCode,
    [switch]$NoMail,
    [switch]$Mail,
    [switch]$DryRun,
    [switch]$RefreshOnly
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------- 路径 / 日志
$sysDir = if ($env:CLOUDRDP_SYS_DIR) { [string]$env:CLOUDRDP_SYS_DIR }
          elseif (Test-Path 'D:\') { 'D:\cloudrdp-sys' } else { 'C:\cloudrdp-sys' }
$stateDir = Join-Path $sysDir '_state'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
if ([string]::IsNullOrWhiteSpace($LogPath)) { $LogPath = Join-Path $stateDir 'stardesk.log' }
$StatusFile = Join-Path $stateDir 'stardesk.json'

function Say([string]$m)  { Write-Host "[0c1] $m" }
function Warn([string]$m) { Write-Host "[0c1] $m" -ForegroundColor Yellow }
function Log([string]$m) {
    try { ("{0} {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m) |
            Out-File -LiteralPath $LogPath -Append -Encoding utf8 } catch { }
}
function Set-GhEnv([string]$kv) {
    if ($env:GITHUB_ENV) { try { $kv | Out-File $env:GITHUB_ENV -Append -Encoding utf8 } catch { } }
}
function Write-Status($obj) {
    try { ($obj | ConvertTo-Json -Depth 6) | Out-File -LiteralPath $StatusFile -Encoding UTF8 -Force }
    catch { Log ("写状态 JSON 失败: " + $_.Exception.Message) }
}

$rdpUser = if ($env:RDP_USERNAME) { [string]$env:RDP_USERNAME } else { 'a' }

# ---------------------------------------------------------------- 机器标识（Tailscale，不用随机 runnervmXXXX）
function Find-Tailscale {
    foreach ($p in @(
        'C:\Program Files\Tailscale\tailscale.exe',
        'C:\Program Files (x86)\Tailscale\tailscale.exe'
    )) { if (Test-Path -LiteralPath $p) { return $p } }
    $c = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return ''
}
function Get-SDMachineIdentity {
    $id = [ordered]@{ name = ''; ip = ''; label = ''; source = '' }
    try {
        $ts = Find-Tailscale
        if ($ts) {
            $json = (& $ts status --json 2>$null | Out-String)
            if ($json) {
                $o = $json | ConvertFrom-Json
                if ($o.Self) {
                    $id.name = [string]$o.Self.HostName
                    if (-not $id.name -and $o.Self.DNSName) { $id.name = ([string]$o.Self.DNSName).Split('.')[0] }
                    $ips = @($o.Self.TailscaleIPs)
                    $v4 = $ips | Where-Object { [string]$_ -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -First 1
                    if ($v4) { $id.ip = [string]$v4 } elseif ($ips.Count -gt 0) { $id.ip = [string]$ips[0] }
                }
            }
        }
    } catch { }
    if (-not $id.ip -and $env:TS_IP) { $id.ip = ([string]$env:TS_IP).Trim() }
    if ($id.name -and $id.ip) { $id.label = "$($id.name) ($($id.ip))"; $id.source = 'tailscale' }
    elseif ($id.ip)           { $id.label = "($($id.ip))";               $id.source = 'tailscale-ip' }
    else                      { $id.label = '(本机 · 未接入 Tailscale)';  $id.source = 'none' }
    return $id
}

# ---------------------------------------------------------------- 安装
function Find-StarDeskExe {
    foreach ($p in @(
        (Join-Path $InstallDir 'bin\StarDesk.exe'),
        (Join-Path $InstallDir 'StarDesk.exe'),
        "$env:ProgramFiles\StarDesk\bin\StarDesk.exe",
        "${env:ProgramFiles(x86)}\StarDesk\bin\StarDesk.exe"
    )) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
    return ''
}

function Get-StarDeskVersion([string]$Exe) {
    if (-not $Exe) { return '' }
    try { return [string](Get-Item -LiteralPath $Exe).VersionInfo.FileVersion } catch { return '' }
}

function Test-StarDeskModern([string]$Exe) {
    # 1.4+ 才带 stardeskmgr.exe CLI 与稳定的 user_info.ini 布局
    $v = Get-StarDeskVersion $Exe
    if ($v -match '^(\d+)\.(\d+)') {
        $maj = [int]$Matches[1]; $min = [int]$Matches[2]
        if ($maj -gt 1 -or ($maj -eq 1 -and $min -ge 4)) { return $true }
    }
    return $false
}

function Install-StarDeskViaDownload([string]$Url) {
    if ([string]::IsNullOrWhiteSpace($Url)) {
        return [ordered]@{ ok = $false; note = '未配置安装包直链' }
    }
    $tmp = Join-Path $env:TEMP 'stardesk_setup.exe'
    try {
        Say ("下载 StarDesk：" + $Url)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -TimeoutSec 600 -ErrorAction Stop
        $mb = [math]::Round((Get-Item -LiteralPath $tmp).Length / 1MB, 1)
        Log ("下载完成 {0}MB in {1}s" -f $mb, [int]$sw.Elapsed.TotalSeconds)
        if ($mb -lt 20) { return [ordered]@{ ok = $false; note = "下载文件仅 $mb MB，疑似失败" } }

        Say '静默安装 StarDesk（NSIS /S）...'
        # ★ 不用 -Wait：NSIS 在 SYSTEM / session 0 下主进程可能不退出，-Wait 会挂到超时。
        #   改为轮询主程序版本号变化（最多 4 分钟）。
        Start-Process -FilePath $tmp -ArgumentList '/S' -ErrorAction SilentlyContinue | Out-Null
        $ok = $false
        for ($k = 0; $k -lt 80; $k++) {
            Start-Sleep -Seconds 3
            $exe = Find-StarDeskExe
            if ($exe -and (Test-StarDeskModern $exe)) { $ok = $true; break }
        }
        if ($ok) {
            $v = Get-StarDeskVersion (Find-StarDeskExe)
            Log ("安装完成 version=$v")
            return [ordered]@{ ok = $true; note = "官方安装包 /S 安装成功（v$v）" }
        }
        $exe = Find-StarDeskExe
        if ($exe) {
            return [ordered]@{ ok = $true; note = ("已安装但版本偏旧：" + (Get-StarDeskVersion $exe)) }
        }
        return [ordered]@{ ok = $false; note = '静默安装后找不到 StarDesk.exe' }
    } catch {
        return [ordered]@{ ok = $false; note = ('下载/静默安装失败: ' + $_.Exception.Message) }
    }
}

function Install-StarDeskViaWinget {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) { return [ordered]@{ ok = $false; note = 'winget 不可用' } }
    $wout = Join-Path $env:TEMP ('sd-winget-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.log')
    Say '通过 winget 安装 StarDesk（兜底，版本偏旧）...'
    try {
        $p = Start-Process -FilePath $winget.Source -ArgumentList @(
            'install', '--id', 'Stardesk.Stardesk', '--exact', '--silent',
            '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity',
            '--log', $wout
        ) -NoNewWindow -PassThru -ErrorAction Stop
        if (-not $p.WaitForExit(900000)) { try { $p.Kill() } catch { }; return [ordered]@{ ok = $false; note = 'winget 超时' } }
        Log ("winget exit=$($p.ExitCode) log=$wout")
        if ($p.ExitCode -eq 0 -or $p.ExitCode -eq -1978335189) {
            return [ordered]@{ ok = $true; note = "winget 安装成功（exit=$($p.ExitCode)）" }
        }
        return [ordered]@{ ok = $false; note = "winget 失败（exit=$($p.ExitCode)）" }
    } catch {
        return [ordered]@{ ok = $false; note = ('winget 异常: ' + $_.Exception.Message) }
    }
}

function Install-StarDesk {
    $exe = Find-StarDeskExe
    if ($exe -and (Test-StarDeskModern $exe)) {
        return [ordered]@{ ok = $true; exe = $exe; note = ("已安装 v" + (Get-StarDeskVersion $exe) + "，跳过安装") }
    }
    if ($SkipInstall)  { return [ordered]@{ ok = $false; exe = $exe; note = '未安装/版本旧，且 -SkipInstall' } }
    if ($RefreshOnly)  { return [ordered]@{ ok = $false; exe = $exe; note = '-RefreshOnly，跳过安装' } }
    if ($DryRun)       { return [ordered]@{ ok = $false; exe = $exe; note = '-DryRun，跳过安装' } }

    $r = Install-StarDeskViaDownload -Url $InstallerUrl
    Say ("安装结果：" + $r.note)
    $exe = Find-StarDeskExe
    if ($exe) { return [ordered]@{ ok = [bool]$r.ok; exe = $exe; note = $r.note } }

    Say '直链安装未成功，尝试 winget 兜底...'
    $r2 = Install-StarDeskViaWinget
    Log ("winget 兜底：" + $r2.note)
    $exe = Find-StarDeskExe
    if ($exe) { return [ordered]@{ ok = [bool]$r2.ok; exe = $exe; note = ($r.note + ' / ' + $r2.note) } }
    return [ordered]@{ ok = $false; exe = ''; note = ($r.note + ' / ' + $r2.note) }
}

# ---------------------------------------------------------------- 在交互会话拉起主程序
# 为什么必须交互会话：SYSTEM / session 0 下 StarDesk.exe 会立刻退出，
# 只有交互会话里跑起来才会写 user_info.ini（设备身份）。
function Get-ConsoleSessionId {
    try {
        $q = (quser 2>&1 | Out-String)
        # 优先 console 行
        foreach ($ln in ($q -split "`r?`n")) {
            if ($ln -match '\sconsole\s+(\d+)\s') { return [int]$Matches[1] }
        }
        # 退而求其次：任一 Active 会话
        foreach ($ln in ($q -split "`r?`n")) {
            if ($ln -match '\s(\d+)\s+Active\s') { return [int]$Matches[1] }
        }
    } catch { }
    return 0
}

function Start-StarDeskInteractive([string]$Exe) {
    $existing = Get-CimInstance Win32_Process -Filter "Name='StarDesk.exe'" -ErrorAction SilentlyContinue |
                Select-Object -First 1
    if ($existing) {
        Log ("主程序已在运行 pid=$($existing.ProcessId) session=$($existing.SessionId)")
        return [int]$existing.SessionId
    }
    $sid = Get-ConsoleSessionId
    Log ("控制台会话 = $sid")
    if ($sid -le 0) { Warn '找不到交互会话（quser 无 Active）—— 主程序起不来，设备身份可能取不到'; return 0 }

    # 优先用 StarDesk 自带的 PsExec（安装目录 bin\PsExec64.exe）
    $psx = Join-Path $InstallDir 'bin\PsExec64.exe'
    if (-not (Test-Path $psx)) { $psx = Join-Path $InstallDir '1.0.5.6225\PsExec64.exe' }
    if (Test-Path $psx) {
        try {
            Say ("在 session $sid 拉起 StarDesk（PsExec）...")
            & $psx -accepteula -nobanner -i $sid -d -w (Split-Path $Exe -Parent) $Exe 2>&1 | Out-Null
        } catch { Log ("PsExec 异常: " + $_.Exception.Message) }
    } else {
        # 没有 PsExec 就退化为普通 Start-Process（在 SYSTEM 下多半会立刻退出）
        try { Start-Process -FilePath $Exe -ErrorAction SilentlyContinue | Out-Null } catch { }
    }
    Start-Sleep -Seconds 5
    return $sid
}

# ---------------------------------------------------------------- ① 读设备身份（ini）
function Get-StarDeskIniPaths {
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($r in @($env:PROGRAMDATA, 'C:\ProgramData')) {
        if ($r) { $paths.Add((Join-Path $r 'StarDesk')) }
    }
    # 兼容其它账户布局（主程序可能被以别的用户身份拉起过）
    foreach ($u in @($env:USERPROFILE,
                     "$env:SystemDrive\Windows\system32\config\systemprofile",
                     "$env:SystemDrive\Windows\ServiceProfiles\LocalService")) {
        if (-not $u -or -not (Test-Path -LiteralPath $u -ErrorAction SilentlyContinue)) { continue }
        $paths.Add((Join-Path $u 'AppData\Roaming\StarDesk'))
        $paths.Add((Join-Path $u 'AppData\Local\StarDesk'))
    }
    return ,@($paths | Where-Object { $_ } | Select-Object -Unique)
}

function Read-IniValue([string]$File, [string]$Key) {
    if (-not (Test-Path -LiteralPath $File)) { return '' }
    try {
        foreach ($ln in (Get-Content -LiteralPath $File -Encoding UTF8 -ErrorAction Stop)) {
            $s = ([string]$ln).Trim()
            if (-not $s -or $s.StartsWith(';') -or $s.StartsWith('#') -or $s.StartsWith('[')) { continue }
            $i = $s.IndexOf('=')
            if ($i -le 0) { continue }
            if ($s.Substring(0, $i).Trim() -eq $Key) { return $s.Substring($i + 1).Trim().Trim('"') }
        }
    } catch { }
    return ''
}

function Get-StarDeskIdentityFromIni {
    $dev = ''
    $uuid = ''
    $hit = ''
    foreach ($d in (Get-StarDeskIniPaths)) {
        if (-not (Test-Path -LiteralPath $d -ErrorAction SilentlyContinue)) { continue }
        $ui = Join-Path $d 'user_info.ini'
        $cf = Join-Path $d 'config.ini'
        if (-not $dev -and (Test-Path $ui)) {
            $v = Read-IniValue $ui 'deviceId'
            if ($v) { $dev = $v; $hit = $ui }
        }
        if (-not $uuid -and (Test-Path $cf)) {
            $v = Read-IniValue $cf 'uuid'
            if ($v) { $uuid = $v; if (-not $hit) { $hit = $cf } }
        }
    }
    if ($dev -or $uuid) {
        Log ("ini 命中: deviceId=$dev uuid=$uuid path=$hit")
        return [ordered]@{ deviceId = $dev; uuid = $uuid; path = $hit; source = 'ini' }
    }
    return $null
}

# ---------------------------------------------------------------- ② CLI 兜底
function Get-StarDeskIdentityFromCli([string]$Exe) {
    $cli = Join-Path (Split-Path $Exe -Parent) 'stardeskmgr.exe'
    if (-not (Test-Path -LiteralPath $cli)) { return $null }
    try {
        $r = & $cli --list-devices 2>&1 | Out-String
        Log ("stardeskmgr --list-devices exit=$LASTEXITCODE out=" + ($r -replace "`r?`n", ' | '))
        if ($LASTEXITCODE -eq 0 -and $r.Trim()) {
            # 输出形如：name  device_id  online —— 抠 8~24 位字母数字
            $m = [regex]::Match($r, '(?m)^\s*\S.*?\s+([A-Za-z0-9]{8,24})\s+\S')
            if ($m.Success) {
                return [ordered]@{ deviceId = $m.Groups[1].Value; uuid = ''; path = $cli; source = 'cli' }
            }
        }
    } catch { Log ("CLI 异常: " + $_.Exception.Message) }
    return $null
}

# ---------------------------------------------------------------- 三级串联
function Get-StarDeskIdentity([string]$Exe) {
    if ($NoSetCode) { return [ordered]@{ deviceId = ''; uuid = ''; path = ''; source = 'skipped' } }

    # 等主程序写出 user_info.ini（它刚被拉起时可能还没落盘）
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $ProbeSeconds) {
        $r = Get-StarDeskIdentityFromIni
        if ($r -and $r.deviceId) { Say ("取设备 ID 成功（ini）: " + $r.path); return $r }
        Start-Sleep -Seconds 3
    }
    $r = Get-StarDeskIdentityFromIni
    if ($r) { Say ("取设备身份（仅 uuid）: " + $r.path); return $r }

    if ($Exe) {
        $r2 = Get-StarDeskIdentityFromCli $Exe
        if ($r2 -and $r2.deviceId) { Say '取设备 ID 成功（CLI）'; return $r2 }
    }
    return [ordered]@{ deviceId = ''; uuid = ''; path = ''; source = 'none' }
}

# ---------------------------------------------------------------- 主流程
$mi = Get-SDMachineIdentity
$machineOverride = if ($env:CLOUDRDP_STARDESK_MACHINE) { [string]$env:CLOUDRDP_STARDESK_MACHINE } else { '' }
$machineLabel = if ($machineOverride) { $machineOverride } else { "$rdpUser ($($mi.label))" }

$install = Install-StarDesk
$exe = [string]$install.exe
$deviceId = ''
$uuid = ''
$codeSource = 'none'
$configPath = ''
$version = ''
$sessionId = 0

if ($exe) {
    $version = Get-StarDeskVersion $exe
    Log ("installPath=$exe version=$version")
    if (-not $DryRun) {
        $sessionId = Start-StarDeskInteractive -Exe $exe
        $ident  = Get-StarDeskIdentity -Exe $exe
        $deviceId   = [string]$ident.deviceId
        $uuid       = [string]$ident.uuid
        $codeSource = [string]$ident.source
        $configPath = [string]$ident.path
    }
} else {
    Warn ("StarDesk 不可用: " + $install.note)
}

# 设备 ID 有了就算 OK（StarDesk 没有固定密码，验证码要人工看）
$state = if ($exe -and $deviceId) { 'OK' }
         elseif ($exe)           { 'PARTIAL' }
         else                    { 'FAIL' }

# ---------------------------------------------------------------- 打印
Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  StarDesk 远程控制连接信息" -ForegroundColor Cyan
Write-Host "  账户       : $rdpUser（StarDesk 连的是控制台会话）" -ForegroundColor Cyan
Write-Host "  机器       : $machineLabel" -ForegroundColor Cyan
if ($mi.ip) { Write-Host "  Tailscale  : $($mi.ip)" -ForegroundColor DarkGray }
Write-Host "  设备 ID    : $(if ($deviceId) { $deviceId } else { '(未取到)' })" -ForegroundColor Yellow
Write-Host "  >> 怎么用：主控端装 StarDesk → 远程支持 → 输入上面的设备 ID" -ForegroundColor Magenta
Write-Host "  >> 验证码：StarDesk 没有固定密码，会话级验证码需在机器上打开 StarDesk 查看" -ForegroundColor DarkGray
Write-Host "  取码来源   : $codeSource $(if ($configPath) { "（$configPath）" })" -ForegroundColor DarkGray
if ($uuid) { Write-Host "  uuid       : $uuid" -ForegroundColor DarkGray }
Write-Host "  版本       : $version" -ForegroundColor DarkGray
Write-Host "  会话       : $sessionId" -ForegroundColor DarkGray
Write-Host "  安装       : $($install.note)"
Write-Host "  状态       : $state" -ForegroundColor $(if ($state -eq 'OK') { 'Green' } elseif ($state -eq 'PARTIAL') { 'Yellow' } else { 'Red' })
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""

Log ("state=$state account=$rdpUser machine=$machineLabel deviceId=$deviceId uuid=$uuid codeSource=$codeSource version=$version session=$sessionId install=$($install.note)")
Write-Status ([ordered]@{
    state            = $state
    account          = $rdpUser
    machine          = $machineLabel
    machineName      = $mi.name
    machineIp        = $mi.ip
    machineSource    = $mi.source
    deviceId         = $deviceId
    uuid             = $uuid
    verificationCode = ''
    codeSource       = $codeSource
    configPath       = $configPath
    version          = $version
    sessionId        = $sessionId
    installOk        = [bool]$install.ok
    installNote      = $install.note
    installPath      = $exe
    updatedUtc       = (Get-Date).ToUniversalTime().ToString('o')
})
Set-GhEnv "STARDESK_REMOTE=$state"
Set-GhEnv "STARDESK_ACCOUNT=$rdpUser"
if ($machineLabel) { Set-GhEnv "STARDESK_MACHINE=$machineLabel" }
if ($mi.ip)        { Set-GhEnv "STARDESK_TS_IP=$($mi.ip)" }
if ($deviceId)     { Set-GhEnv "STARDESK_DEVICE=$deviceId" }
if ($uuid)         { Set-GhEnv "STARDESK_UUID=$uuid" }
Set-GhEnv "STARDESK_CODE_SOURCE=$codeSource"

# ---------------------------------------------------------------- 桌面 / 状态目录文本
try {
    $infoLines = @(
        "StarDesk 远程控制连接信息（设备 ID）"
        ""
        "  账户      : $rdpUser"
        "  机器      : $machineLabel"
        "  设备 ID   : $(if ($deviceId) { $deviceId } else { '(未取到)' })"
        ""
        "怎么连：主控端装 StarDesk → 远程支持 → 输入上面的「设备 ID」。"
        "验证码：StarDesk 没有固定密码；会话级验证码请在机器上打开 StarDesk 查看。"
        ""
        "  ── 以下为排查信息，连接不需要 ──"
        "  运行器名 : $env:COMPUTERNAME（云机每次开机都变，别记它）"
        "  Tailscale: $($mi.ip)"
        "  取码来源 : $codeSource"
        "  配置文件 : $configPath"
        "  uuid     : $uuid"
        "  版本     : $version"
        "  会话     : $sessionId"
        "  状态     : $state"
        "  安装     : $($install.note)"
        ""
        "（本文件由开机流程 0c1 步自动生成）"
    )
    $cands = New-Object System.Collections.Generic.List[string]
    if ($env:PUBLIC)      { $cands.Add((Join-Path $env:PUBLIC      'Desktop\_CloudRDP_StarDesk连接信息.txt')) }
    if ($env:USERPROFILE) { $cands.Add((Join-Path $env:USERPROFILE 'Desktop\_CloudRDP_StarDesk连接信息.txt')) }
    $cands.Add((Join-Path $stateDir 'stardesk-info.txt'))
    $wrote = ''
    foreach ($t in $cands) {
        try {
            $dir = Split-Path -Parent $t
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { continue }
            $infoLines | Out-File -LiteralPath $t -Encoding UTF8
            $wrote = $t; break
        } catch { }
    }
    if ($wrote) { Say "连接信息已写到：$wrote" } else { Warn "连接信息文件写不进去（Public/用户桌面/状态目录都不行）" }
} catch { Warn "写连接信息文件异常：$($_.Exception.Message)" }

# ---------------------------------------------------------------- 发信（默认不发，0e 合并）
if ($NoMail -or $DryRun -or -not $Mail) {
    Say $(if ($Mail) { '已跳过发信（NoMail/DryRun）' } else { '未单独发信（StarDesk 段已并进 0e 的连接信息邮件）' })
}
else {
    $bodyLines = @(
        'CloudRDP 备用通道已就绪，现在就能连。'
        ''
        "  机器      : $machineLabel"
        "  Tailscale : $($mi.ip)"
        "  设备 ID   : $(if ($deviceId) { $deviceId } else { '(未取到)' })"
        ''
        '怎么连：装 StarDesk 客户端 → 远程支持 → 输入「设备 ID」。'
        '验证码：StarDesk 没有固定密码，会话级验证码需在机器上打开 StarDesk 查看。'
        ''
        '-- 由 GitHub Actions 自动发送'
    )
    $body = ($bodyLines -join "`r`n")
    $mailScript = Join-Path $PSScriptRoot 'send-mail.ps1'
    if (Test-Path -LiteralPath $mailScript) {
        Say "发送 StarDesk 连接信息到邮箱（日志：$LogPath）"
        try {
            & $mailScript -Subject "CloudRDP 备用通道信息" -BodyText $body -MailTo $MailTo -LogPath $LogPath
        } catch { Warn "邮件发送异常：$($_.Exception.Message)" }
    } else { Warn '找不到 send-mail.ps1，跳过发信' }
}

Write-Host "EXIT=0"
exit 0
