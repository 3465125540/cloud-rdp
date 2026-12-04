<#
.SYNOPSIS
  安装 StarDesk 并打印 / 邮件它的「连接信息」—— 与 UU远程 同款的「设备 ID + 验证码」通道。

.DESCRIPTION
  为什么换它：UU远程（网易 GameViewer）2026 年起收费。StarDesk 的 Remote Assist
  提供同款「设备 ID + 验证码」连接模型，且免费。

  ★ 实测事实（2026-12-04 云机 100.100.16.49 / 100.105.225.32，改本脚本前必读）：
    1. StarDesk 就是网易 GameViewer 换皮 —— 日志里是 `GameViewerApplication` /
       `nrdbusiness.cpp` / `channel: webcoop`，所以 ini 布局和 UU远程 一脉相承。
    2. 安装：NSIS 静默 `/S`，装到 `C:\Program Files\StarDesk`，主程序 `bin\StarDesk.exe`。
    3. **1.0.5（winget 里的版本）会被强制升级到 1.4.2**，而 1.4.2 才带 CLI
       （`bin\stardeskmgr.exe`）。所以这里直接用官方直链装 1.4.2，省掉一次升级往返。
    4. **两套 ID 别搞混**（这是之前踩的最大坑）：
       · 界面「设备 ID」= **纯数字**（8~9 位），主控端就输这个。
         来源：`C:\ProgramData\StarDesk\remote_assist_code.ini` 的 `id`
       · 内部 `deviceId` = 16 位字母数字（如 aeawwetxj4absumo），在 `user_info.ini`，
         是服务端标识，**用户输不进去**（界面只收数字）。
    5. **固定密码**同样在 `remote_assist_code.ini`：
         [remote_assist_code]
         id=<纯数字设备 ID>
         customize_code=<DPAPI 密文>      ← 固定密码（UU远程 的 CLI -c 写的就是它）
         verify_type=1                    ← 仅使用自定义码（实测值！2 无效）
         enable_remote=1
       实测：直接写这个 ini、重启服务，服务**不会删它**（结构被接受）。
       DPAPI 必须用 **LocalMachine** 作用域 —— 服务（SYSTEM）和用户会话都要能解。
    6. **必须登录账号才能拿到数字 ID**：官方帮助 Step 2 原文
       「Before connecting, both the host device and client device must be signed in」。
       未登录时 CLI 会直接报 `Error: Application is not logged in`，
       且 `remote_assist_code.ini` 的 `id` 保持为空。所以：
         · 想全自动 → 在仓库 Secret 里配 StarDesk 账号，脚本里做登录（见 TODO）
         · 只配固定密码 → state=PARTIAL，数字 ID 需人工登录后回填
    7. **主程序必须在交互会话（控制台 session）里跑**：SYSTEM / session 0 下
       `StarDesk.exe` 起了立刻退，不会生成任何 ini。
    8. CLI `stardeskmgr --list-devices` 走 IPC（要求与主程序同会话 + 已登录），
       跨会话/未登录都拿不到 → **读 ini 比调 CLI 稳**。

  取身份的优先级（每级 fail-soft）：
    ① `remote_assist_code.ini`：`id`（纯数字设备 ID）+ `customize_code`（固定密码）
    ② `user_info.ini` / `config.ini`：内部 deviceId + uuid（仅排查用）
    ③ `stardeskmgr --list-devices`（要求同会话 + 已登录，多数拿不到）
    全失败 → state=PARTIAL，邮件/桌面 txt 写明「需登录 StarDesk 账号后重试」。

  固定密码（无人值守的关键，默认写入）：
    格式 8~16 位、字母+数字都要有（`a1234567` 合规；可用 CLOUDRDP_STARDESK_CODE 覆盖）。
    写入 `customize_code`（DPAPI LocalMachine）+ `verify_type=1`（仅自定义码）+
    `enable_remote=1`（允许远程支持），然后重启 StarDeskService 生效。

  安装策略（分层，全部 fail-soft）：
    ① 已装且版本 >= 1.4？ → 直接用（1.4+ 才有 CLI / 稳定 ini 布局）
    ② 下载官方 1.4.2 直链 → NSIS `/S` → 轮询 exe 版本号变化
    ③ winget 兜底（版本老，会被强制升级，仅作最后手段）
    ④ 在交互会话拉起主程序（PsExec -i <console session>），等它生成 ini

.NOTES
  环境变量：
    CLOUDRDP_SYS_DIR          系统目录（日志 / 状态 JSON），默认 D:\cloudrdp-sys
    CLOUDRDP_STARDESK_URL     覆盖安装包直链（默认官方 1.4.2）
    CLOUDRDP_STARDESK_CODE    固定密码（默认 a1234567；8~16 位含字母数字）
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
    # ★ 固定密码（无人值守的关键）：8~16 位、字母+数字都要有。
    #   写入 remote_assist_code.ini 的 customize_code（DPAPI LocalMachine 加密）
    #   + verify_type=1（仅自定义码），与 UU远程 的 CLI `-c` 等价。
    [string]$CustomCode = $(if ($env:CLOUDRDP_STARDESK_CODE) { [string]$env:CLOUDRDP_STARDESK_CODE } else { 'a1234567' }),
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

# ---------------------------------------------------------------- 登录态持久化
# ★ 为什么必须做（2026-12-04 实测结论）：
#   1. 云机每次开机都是**全新 VM** —— 不持久化 = 每次都是新设备、每次都要重新登录。
#   2. StarDesk 的登录态走 **WebView2**（用户级 AppData\Local\StarDesk\EBWebView\...\Network\Cookies）。
#      实测：无头环境（无真实显示器）下 WebView2 根本起不来 → 云机上从来没有 Cookies 目录。
#   3. 所以「登录一次、以后不用再验」的唯一可行路径是：
#        登录成功 → 把 WebView2 用户数据目录打包 → 传到 139 云盘
#        下次开机 → 先拉回来 → 主程序启动时自动带上 cookie
#   本函数负责「检测 / 备份 / 还原」，真正的上传下载交给 sync-up/sync-down（同一套 139 通道）。
function Get-StarDeskWebViewDirs {
    $dirs = New-Object System.Collections.Generic.List[string]
    foreach ($u in @($env:LOCALAPPDATA,
                     "$env:SystemDrive\Users\$rdpUser\AppData\Local",
                     "$env:SystemDrive\Windows\system32\config\systemprofile\AppData\Local",
                     "$env:SystemDrive\Windows\ServiceProfiles\LocalService\AppData\Local")) {
        if (-not $u) { continue }
        $sd = Join-Path $u 'StarDesk'
        if (-not (Test-Path -LiteralPath $sd -ErrorAction SilentlyContinue)) { continue }
        # EBWebView 是 WebView2 的标准用户数据目录名
        foreach ($n in @('EBWebView', 'WebView2', 'StarDesk.exe.WebView2')) {
            $p = Join-Path $sd $n
            if (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue) { $dirs.Add($p) }
        }
        # 兜底：StarDesk 目录下任何含 Network\Cookies 的子目录
        Get-ChildItem -LiteralPath $sd -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if (Test-Path -LiteralPath (Join-Path $_.FullName 'Network\Cookies') -ErrorAction SilentlyContinue) {
                $dirs.Add($_.FullName)
            }
        }
    }
    return ,@($dirs | Select-Object -Unique)
}

function Get-StarDeskLoginState {
    # 返回：signed=是否已登录（有可用 cookie），dirs=WebView2 目录，cookies=Cookies 文件
    $out = [ordered]@{ signed = $false; dirs = @(); cookies = @(); note = '' }
    $dirs = Get-StarDeskWebViewDirs
    $out.dirs = @($dirs)
    $ck = @()
    foreach ($d in $dirs) {
        foreach ($rel in @('Network\Cookies', 'Cookies')) {
            $p = Join-Path $d $rel
            if (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue) { $ck += $p }
        }
    }
    $out.cookies = @($ck)
    if ($ck.Count -gt 0) {
        # Cookies 文件存在且非空 → 视为有登录态（具体有效性与过期由服务端判定）
        $sz = ($ck | ForEach-Object { (Get-Item -LiteralPath $_ -ErrorAction SilentlyContinue).Length } | Measure-Object -Sum).Sum
        if ($sz -and $sz -gt 1024) { $out.signed = $true; $out.note = "Cookies $($ck.Count) 个，共 $sz B" }
        else { $out.note = "Cookies 文件过小（$sz B），可能只是空库" }
    } else {
        $out.note = '未找到 WebView2 Cookies（无头环境下界面没起来，登录态无从产生）'
    }
    return $out
}

function Backup-StarDeskLoginState([string]$Dest) {
    # 把 WebView2 目录整体复制到 $Dest（用于随后 sync-up 到 139）
    $st = Get-StarDeskLoginState
    if (-not $st.signed) { return [ordered]@{ ok = $false; note = $st.note } }
    try {
        New-Item -ItemType Directory -Force -Path $Dest -ErrorAction SilentlyContinue | Out-Null
        $n = 0
        foreach ($d in $st.dirs) {
            $leaf = Split-Path $d -Leaf
            $t = Join-Path $Dest $leaf
            # /MIR 会删目标多余文件；这里要「合并」用 /E
            & robocopy $d $t /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
            if ($LASTEXITCODE -lt 8) { $n++ }
        }
        Log ("登录态已备份到 $Dest（$n 个目录）")
        return [ordered]@{ ok = $true; note = "已备份 $n 个目录到 $Dest" }
    } catch {
        return [ordered]@{ ok = $false; note = ('备份失败: ' + $_.Exception.Message) }
    }
}

function Restore-StarDeskLoginState([string]$Src) {
    # 从 $Src 还原 WebView2 目录（主程序启动前调用；主程序运行时 Cookies 被独占，还原会失败）
    if (-not (Test-Path -LiteralPath $Src -ErrorAction SilentlyContinue)) {
        return [ordered]@{ ok = $false; note = "源目录不存在: $Src" }
    }
    $targets = @{
        'EBWebView'            = (Join-Path $env:LOCALAPPDATA 'StarDesk\EBWebView')
        'StarDesk.exe.WebView2'= (Join-Path $env:LOCALAPPDATA 'StarDesk\StarDesk.exe.WebView2')
        'WebView2'             = (Join-Path $env:LOCALAPPDATA 'StarDesk\WebView2')
    }
    $n = 0
    foreach ($leaf in $targets.Keys) {
        $s = Join-Path $Src $leaf
        if (-not (Test-Path -LiteralPath $s -ErrorAction SilentlyContinue)) { continue }
        $t = $targets[$leaf]
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path $t -Parent) -ErrorAction SilentlyContinue | Out-Null
            & robocopy $s $t /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
            if ($LASTEXITCODE -lt 8) { $n++ }
        } catch { Log ("还原 $leaf 异常: " + $_.Exception.Message) }
    }
    if ($n -gt 0) {
        Log ("登录态已从 $Src 还原（$n 个目录）")
        return [ordered]@{ ok = $true; note = "已还原 $n 个目录" }
    }
    return [ordered]@{ ok = $false; note = '没有可还原的目录' }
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
    $numId  = ''   # ★ 界面 Device ID：纯数字（实测 8~9 位），来自 remote_assist_code.ini 的 id
    $dev    = ''   # 内部 deviceId：16 位字母数字（服务端标识，不是给用户输入的）
    $uuid   = ''
    $code   = ''   # 固定密码（DPAPI 密文，本机可解）
    $verifyType = ''
    $hit = ''
    foreach ($d in (Get-StarDeskIniPaths)) {
        if (-not (Test-Path -LiteralPath $d -ErrorAction SilentlyContinue)) { continue }

        # ★ remote_assist_code.ini 才是「远程支持」凭据所在（与 UU远程 同源同结构）
        $ac = Join-Path $d 'remote_assist_code.ini'
        if (Test-Path $ac) {
            if (-not $numId) {
                # 纯数字设备码：优先 id，其次 assist_id
                foreach ($k in @('id', 'assist_id', 'assistId')) {
                    $v = Read-IniValue $ac $k
                    if ($v -match '^\d{6,12}$') { $numId = $v; $hit = $ac; break }
                }
            }
            if (-not $code) {
                foreach ($k in @('customize_code', 'customizeCode', 'customCode', 'code', 'verify_code')) {
                    $v = Read-IniValue $ac $k
                    if ($v) { $code = $v; if (-not $hit) { $hit = $ac }; break }
                }
            }
            if (-not $verifyType) { $verifyType = Read-IniValue $ac 'verify_type' }
        }

        $ui = Join-Path $d 'user_info.ini'
        if (-not $dev -and (Test-Path $ui)) {
            $v = Read-IniValue $ui 'deviceId'
            if ($v) { $dev = $v; if (-not $hit) { $hit = $ui } }
        }
        $cf = Join-Path $d 'config.ini'
        if (-not $uuid -and (Test-Path $cf)) {
            $v = Read-IniValue $cf 'uuid'
            if ($v) { $uuid = $v; if (-not $hit) { $hit = $cf } }
        }
    }
    if ($numId -or $dev -or $uuid -or $code) {
        Log ("ini 命中: numId=$numId deviceId=$dev uuid=$uuid codeLen=$($code.Length) verifyType=$verifyType path=$hit")
        return [ordered]@{
            numberId   = $numId
            deviceId   = $dev
            uuid       = $uuid
            code       = $code
            verifyType = $verifyType
            path       = $hit
            source     = 'ini'
        }
    }
    return $null
}

# ---------------------------------------------------------------- 固定密码：写 remote_assist_code.ini
# ★ 为什么直接写 ini 而不是调 CLI：StarDesk 1.4.2 的 stardeskmgr 只有 term 子命令，
#   没有 set-password；而 UU远程（同源）的官方做法就是 CLI `-c` 写 customize_code，
#   本质同样是改 remote_assist_code.ini。这里用同款结构 + DPAPI 加密，等价且不依赖 IPC。
function Protect-StarDeskCode([string]$Plain) {
    try { Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue } catch { }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plain)
    # LocalMachine 作用域：服务（SYSTEM）与用户会话都能解 —— 跨账户必需
    $enc = [System.Security.Cryptography.ProtectedData]::Protect(
        $bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Convert]::ToBase64String($enc)
}

function Set-StarDeskFixedCode([string]$Code) {
    if ([string]::IsNullOrWhiteSpace($Code)) { return [ordered]@{ ok = $false; note = '固定密码为空' } }
    # 格式硬约束（UU远程 客户端校验同款）：8~16 位，字母+数字都要有
    if ($Code -notmatch '^[A-Za-z0-9]{8,16}$' -or $Code -notmatch '[A-Za-z]' -or $Code -notmatch '\d') {
        return [ordered]@{ ok = $false; note = "格式不合规（需 8~16 位、字母+数字）：$Code" }
    }
    $dir = $null
    foreach ($d in (Get-StarDeskIniPaths)) {
        if (Test-Path -LiteralPath $d -ErrorAction SilentlyContinue) { $dir = $d; break }
    }
    if (-not $dir) {
        $dir = Join-Path $env:PROGRAMDATA 'StarDesk'
        New-Item -ItemType Directory -Force -Path $dir -ErrorAction SilentlyContinue | Out-Null
    }
    $ini = Join-Path $dir 'remote_assist_code.ini'
    try {
        $enc = Protect-StarDeskCode $Code
        $now = [int][double]::Parse((Get-Date -UFormat %s))
        # 保留已有 id / 其它键，只覆盖与「固定密码」相关的
        $exist = @{}
        $existSect = ''
        if (Test-Path $ini) {
            foreach ($ln in (Get-Content -LiteralPath $ini -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                $s = ([string]$ln).Trim()
                if (-not $s -or $s.StartsWith(';') -or $s.StartsWith('#')) { continue }
                if ($s -match '^\[(.+)\]$') { $existSect = $Matches[1]; continue }
                $i = $s.IndexOf('='); if ($i -le 0) { continue }
                $exist[$s.Substring(0, $i).Trim()] = $s.Substring($i + 1).Trim()
            }
        }
        # ★ 段名必须沿用**已有**的那个（实测是内部 deviceId，如 [aeawwevguaabsxej]），
        #   不能写死 [remote_assist_code] —— StarDesk 按 deviceId 分段找，
        #   段名不对等于没写（服务读不到，固定密码不生效）。
        $sectName = if ($existSect) { $existSect } else { 'remote_assist_code' }
        $out = [ordered]@{
            'id'                        = [string]$exist['id']
            'code'                      = [string]$exist['code']
            'refresh_type'              = '0'
            'last_refresh_time'         = [string]$now
            'enable_remote'             = '1'
            'customize_code'            = $enc
            'verify_type'               = '1'
            'connect_type'              = '0'
            'has_code'                  = '1'
            'remote_assist_entropy'     = [string]$exist['remote_assist_entropy']
            'remote_assist_entropy_version' = '1'
        }
        $lines = @("[$sectName]")
        foreach ($k in $out.Keys) { $lines += ("{0}={1}" -f $k, $out[$k]) }
        $lines -join "`r`n" | Out-File -LiteralPath $ini -Encoding UTF8 -Force
        Log ("固定密码已写入: $ini (section=$sectName, DPAPI LocalMachine, verify_type=1)")
        return [ordered]@{ ok = $true; note = "已写入（section=$sectName, DPAPI + verify_type=1）"; path = $ini; encrypted = $enc }
    } catch {
        return [ordered]@{ ok = $false; note = ('写入失败: ' + $_.Exception.Message) }
    }
}

# 解回明文（只为自检；DPAPI LocalMachine 在本机同一台机器上可解）
function Unprotect-StarDeskCode([string]$Cipher) {
    if ([string]::IsNullOrWhiteSpace($Cipher)) { return '' }
    if ($Cipher -match '^[A-Za-z0-9]{8,16}$') { return $Cipher }   # 已是明文
    try {
        Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
        $raw = [Convert]::FromBase64String($Cipher)
        foreach ($scope in @('LocalMachine', 'CurrentUser')) {
            try {
                $sc = [System.Security.Cryptography.DataProtectionScope]::$scope
                $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($raw, $null, $sc)
                $txt = [System.Text.Encoding]::UTF8.GetString($dec).Trim([char]0).Trim()
                if ($txt) { return $txt }
            } catch { }
        }
    } catch { }
    return ''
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
                return [ordered]@{
                    numberId = ''; deviceId = $m.Groups[1].Value; uuid = ''
                    code = ''; verifyType = ''; path = $cli; source = 'cli'
                }
            }
        }
    } catch { Log ("CLI 异常: " + $_.Exception.Message) }
    return $null
}

# ---------------------------------------------------------------- 三级串联
function Get-StarDeskIdentity([string]$Exe) {
    if ($NoSetCode) {
        return [ordered]@{ numberId = ''; deviceId = ''; uuid = ''; code = ''; verifyType = ''; path = ''; source = 'skipped' }
    }

    # 等主程序写出 ini（它刚被拉起时可能还没落盘）
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $ProbeSeconds) {
        $r = Get-StarDeskIdentityFromIni
        if ($r -and ($r.numberId -or $r.deviceId)) { Say ("取设备身份成功（ini）: " + $r.path); return $r }
        Start-Sleep -Seconds 3
    }
    $r = Get-StarDeskIdentityFromIni
    if ($r) { Say ("取设备身份（部分）: " + $r.path); return $r }

    if ($Exe) {
        $r2 = Get-StarDeskIdentityFromCli $Exe
        if ($r2 -and $r2.deviceId) { Say '取设备身份成功（CLI）'; return $r2 }
    }
    return [ordered]@{ numberId = ''; deviceId = ''; uuid = ''; code = ''; verifyType = ''; path = ''; source = 'none' }
}

# ---------------------------------------------------------------- 主流程
$mi = Get-SDMachineIdentity
$machineOverride = if ($env:CLOUDRDP_STARDESK_MACHINE) { [string]$env:CLOUDRDP_STARDESK_MACHINE } else { '' }
$machineLabel = if ($machineOverride) { $machineOverride } else { "$rdpUser ($($mi.label))" }

$install = Install-StarDesk
$exe = [string]$install.exe
$numberId = ''
$deviceId = ''
$uuid = ''
$fixedCode = ''
$codeSource = 'none'
$configPath = ''
$version = ''
$sessionId = 0
$codeSet = [ordered]@{ ok = $false; note = '未执行' }
$loginState = [ordered]@{ signed = $false; dirs = @(); cookies = @(); note = '未检测' }
$loginBackup = [ordered]@{ ok = $false; note = '未执行' }
$loginDir = Join-Path $stateDir 'stardesk-login'

if ($exe) {
    $version = Get-StarDeskVersion $exe
    Log ("installPath=$exe version=$version")
    if (-not $DryRun) {
        # ★ 启动主程序**之前**先还原上次备份的登录态 —— 主程序一跑起来 Cookies 就被独占，
        #   那时再还原必然失败（robocopy rc>=8）。
        # ★★ 登录态还原：两条来源，优先用「本机导出的包」（含 token，能免验证码自动登录）
        #   必须在 Start-StarDeskInteractive **之前** —— 主程序一跑，ini 与 Cookies 都被独占。
        $loginZip = Join-Path $stateDir 'stardesk-login.zip'
        $restoredBy = ''
        if (Test-Path -LiteralPath $loginZip) {
            $rst = Join-Path $PSScriptRoot 'restore-stardesk-login.ps1'
            if (Test-Path -LiteralPath $rst) {
                try {
                    & $rst -Zip $loginZip -SysDir $sysDir -Quiet
                    if ($LASTEXITCODE -eq 0) {
                        $restoredBy = 'zip'
                        Say '登录态已从 stardesk-login.zip 还原（token 有效 → 主程序将自动登录）'
                    } else {
                        Say ("登录态包还原失败（rc=$LASTEXITCODE），回退到目录方式")
                    }
                } catch { Say ('还原包异常: ' + $_.Exception.Message) }
            }
        }
        if (-not $restoredBy -and (Test-Path -LiteralPath $loginDir -ErrorAction SilentlyContinue)) {
            $rs = Restore-StarDeskLoginState -Src $loginDir
            if ($rs.ok) { $restoredBy = 'dir' }
            Say ("登录态还原（目录）：" + $(if ($rs.ok) { 'OK' } else { '跳过' }) + "（$($rs.note)）")
        }

        $sessionId = Start-StarDeskInteractive -Exe $exe
        $ident  = Get-StarDeskIdentity -Exe $exe
        $numberId   = [string]$ident.numberId
        $deviceId   = [string]$ident.deviceId
        $uuid       = [string]$ident.uuid
        $codeSource = [string]$ident.source
        $configPath = [string]$ident.path

        # ★ 固定密码：写了就用固定码（无人值守的关键）
        if (-not $NoSetCode) {
            $codeSet = Set-StarDeskFixedCode -Code $CustomCode
            Say ("固定密码设置：" + $(if ($codeSet.ok) { 'OK' } else { 'FAIL' }) + "（$($codeSet.note)）")
        } else {
            $codeSet = [ordered]@{ ok = $false; note = '已跳过（NoSetCode）' }
        }
        # 固定密码优先用我们设的那个（已知明文），其次解 ini 里的密文
        $fixedCode = if ($codeSet.ok) { $CustomCode } else { Unprotect-StarDeskCode $ident.code }
        if ($fixedCode) { $codeSource = if ($codeSet.ok) { 'custom' } else { 'ini-dpapi' } }

        # ★ 登录态：检测 + 有就备份（下次开机还原 → 不用重新验证）
        Start-Sleep -Seconds 8
        $loginState = Get-StarDeskLoginState
        # token 比 Cookies 更可靠：主程序读 user_info.ini 的 token 自动登录
        $hasToken = $false
        try {
            $uiNow = Join-Path (Join-Path $env:ProgramData 'StarDesk') 'user_info.ini'
            if (Test-Path -LiteralPath $uiNow) {
                foreach ($ln in (Get-Content -LiteralPath $uiNow -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                    if ($ln -match '^token=\S') { $hasToken = $true; break }
                }
            }
        } catch { }
        if ($hasToken -and -not $loginState.signed) {
            $loginState.signed = $true
            $loginState.note = '已登录（user_info.ini 含 token）'
        }
        Say ("登录态：" + $(if ($loginState.signed) { '已登录' } else { '未登录' }) + "（$($loginState.note)）")
        if ($loginState.signed) {
            $loginBackup = Backup-StarDeskLoginState -Dest $loginDir
            if ($loginBackup.ok) { Say "登录态已备份，下次开机自动还原（不用重新验证）" }
        }
        # ★ 未登录时挂一个后台监听：你 RDP 上去手动登录一次，它一发现 cookie 就立刻保存。
        #   为什么必须人工：2026-12-04 实测，无头会话没有输入队列
        #   （SetCursorPos 恒回 (0,0)、GetWindowRect/ClientRect 都是 0x0），
        #   鼠标/键盘/UIA/PostMessage 全部注入无效；登录 API 又走网关签名。
        #   所以「登录」这一步只能人来做，本脚本只负责把成果留下来。
        if (-not $loginState.signed) {
            try {
                $saver = Join-Path $PSScriptRoot 'save-stardesk-login.ps1'
                if (Test-Path -LiteralPath $saver) {
                    $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                                '-File', $saver, '-SysDir', $sysDir, '-Watch',
                                '-TimeoutMinutes', '240', '-IntervalSeconds', '30', '-Quiet')
                    Start-Process -FilePath 'powershell.exe' -ArgumentList $psArgs -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
                    Say '已启动登录态监听（RDP 登录后 30 秒内自动保存 cookie）'
                    Log '已启动 save-stardesk-login.ps1 -Watch（240 分钟）'
                }
            } catch { Log ("启动登录态监听失败: " + $_.Exception.Message) }
        }
    }
} else {
    Warn ("StarDesk 不可用: " + $install.note)
}

# 判定：有「界面可输入的设备 ID」+ 有固定密码 = OK
#   ★ 注意 deviceId（16 位字母数字）是内部标识，用户输不进去；界面只收纯数字 numberId。
$state = if ($exe -and $numberId -and $fixedCode) { 'OK' }
         elseif ($exe -and $fixedCode)            { 'PARTIAL' }   # 有密码但缺数字 ID（未登录账号）
         elseif ($exe)                            { 'PARTIAL' }
         else                                     { 'FAIL' }

# ---------------------------------------------------------------- 打印
Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  StarDesk 远程控制连接信息" -ForegroundColor Cyan
Write-Host "  账户       : $rdpUser（StarDesk 连的是控制台会话）" -ForegroundColor Cyan
Write-Host "  机器       : $machineLabel" -ForegroundColor Cyan
if ($mi.ip) { Write-Host "  Tailscale  : $($mi.ip)" -ForegroundColor DarkGray }
Write-Host "  设备 ID    : $(if ($numberId) { $numberId } else { '(未取到：需登录 StarDesk 账号)' })" -ForegroundColor Yellow
Write-Host "  固定密码   : $(if ($fixedCode) { $fixedCode } else { '(未设置)' })" -ForegroundColor Yellow
Write-Host "  >> 怎么用：主控端装 StarDesk → 远程支持 → 输入「设备 ID + 固定密码」" -ForegroundColor Magenta
if ($deviceId) { Write-Host "  内部设备码 : $deviceId（服务端标识，用户不用输）" -ForegroundColor DarkGray }
Write-Host "  取码来源   : $codeSource $(if ($configPath) { "（$configPath）" })" -ForegroundColor DarkGray
if ($uuid) { Write-Host "  uuid       : $uuid" -ForegroundColor DarkGray }
Write-Host "  版本       : $version" -ForegroundColor DarkGray
Write-Host "  会话       : $sessionId" -ForegroundColor DarkGray
Write-Host "  安装       : $($install.note)"
Write-Host "  固定密码   : $($codeSet.note)" -ForegroundColor DarkGray
Write-Host "  登录态     : $(if ($loginState.signed) { '已登录（cookie 已备份，下次开机免验证）' } else { '未登录' }) $($loginState.note)" -ForegroundColor $(if ($loginState.signed) { 'Green' } else { 'Yellow' })
if ($loginBackup.ok) { Write-Host "  登录态备份 : $($loginBackup.note)" -ForegroundColor DarkGray }
Write-Host "  状态       : $state" -ForegroundColor $(if ($state -eq 'OK') { 'Green' } elseif ($state -eq 'PARTIAL') { 'Yellow' } else { 'Red' })
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""

Log ("state=$state account=$rdpUser machine=$machineLabel numberId=$numberId deviceId=$deviceId uuid=$uuid fixedCode=$fixedCode codeSource=$codeSource version=$version session=$sessionId install=$($install.note) codeSet=$($codeSet.note)")
Write-Status ([ordered]@{
    state            = $state
    account          = $rdpUser
    machine          = $machineLabel
    machineName      = $mi.name
    machineIp        = $mi.ip
    machineSource    = $mi.source
    numberId         = $numberId
    deviceId         = $deviceId
    uuid             = $uuid
    password         = $fixedCode
    verificationCode = $fixedCode
    passwordSet      = [bool]$codeSet.ok
    passwordNote     = $codeSet.note
    signedIn         = [bool]$loginState.signed
    loginNote        = $loginState.note
    loginCookies     = @($loginState.cookies)
    loginBackedUp    = [bool]$loginBackup.ok
    loginBackupNote  = $loginBackup.note
    loginDir         = $loginDir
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
if ($numberId)     { Set-GhEnv "STARDESK_DEVICE=$numberId" }
if ($deviceId)     { Set-GhEnv "STARDESK_DEVICE_LONG=$deviceId" }
if ($uuid)         { Set-GhEnv "STARDESK_UUID=$uuid" }
if ($fixedCode)    { Set-GhEnv "STARDESK_CODE=$fixedCode" }
Set-GhEnv "STARDESK_CODE_SOURCE=$codeSource"

# ---------------------------------------------------------------- 桌面 / 状态目录文本
try {
    $infoLines = @(
        "StarDesk 远程控制连接信息（设备 ID + 固定密码）"
        ""
        "  账户      : $rdpUser"
        "  机器      : $machineLabel"
        "  设备 ID   : $(if ($numberId) { $numberId } else { '(未取到 —— 需登录 StarDesk 账号)' })"
        "  固定密码  : $(if ($fixedCode) { $fixedCode } else { '(未设置)' })"
        ""
        "怎么连：主控端装 StarDesk → 远程支持 → 输入上面的「设备 ID」+「固定密码」。"
        if (-not $numberId) { "注意：数字设备 ID 需要 StarDesk 登录账号后才会下发；固定密码已就绪。" }
        ""
        "  ── 以下为排查信息，连接不需要 ──"
        "  运行器名 : $env:COMPUTERNAME（云机每次开机都变，别记它）"
        "  Tailscale: $($mi.ip)"
        "  内部设备码: $deviceId（服务端标识，用户不用输）"
        "  取码来源 : $codeSource"
        "  配置文件 : $configPath"
        "  uuid     : $uuid"
        "  版本     : $version"
        "  会话     : $sessionId"
        "  状态     : $state"
        "  安装     : $($install.note)"
        "  固定密码 : $($codeSet.note)"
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
        "  设备 ID   : $(if ($numberId) { $numberId } else { '(未取到 —— 需登录 StarDesk 账号)' })"
        "  固定密码  : $(if ($fixedCode) { $fixedCode } else { '(未设置)' })"
        ''
        '怎么连：装 StarDesk 客户端 → 远程支持 → 输入「设备 ID」+「固定密码」。'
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
