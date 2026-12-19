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
    4. **三种 ID 别搞混**（2026-12-19 在 2.0.1 界面上实测纠正，之前是错的）：
       · 界面「Device ID」= 9 位纯数字，显示成 `661 550 226`。**不落盘**，只在「远程支持」页的
         界面标签和主控端设备列表里；云机无头点不开那一页，所以脚本拿不到 → 走设备列表连接。
       · `remote_assist_code.ini` 的 `id` = 8 位十六进制内部码（`6D49AD45`），**不是**设备 ID，
         用户输不进去；它是 DPAPI entropy 对照表的索引。
       · 内部 `deviceId` = 16 位字母数字（如 aeawwetxj4absumo），在 `user_info.ini`，服务端标识。
    5. **登录凭证 = `user_info.ini` 的 `token`**（JWT，不是 cookie）。实测 15 天后、跨重启、
       跨版本升级仍自动登录。有桌面的机器登录一次 → export-stardesk-login.ps1 导出 →
       zip 放到 `<sysdir>\_state\stardesk-login.zip` → 每次开机自动复用，不用再收验证码。
    6. **固定密码**：`code`（临时验证码）和 `customize_code`（固定密码）都是 DPAPI LocalMachine
       密文，entropy = UTF-8("<十六进制id>-<GUID>")。对照表见下文 Get-StarDeskEntropyMap。
       `verify_type`：0=仅临时码  1=仅自定义码（固定密码）  2=两者皆可。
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
    # 官方安装包直链（实测可用，NSIS /S 静默）。
    # ★ 用 2.0.1：它登录后会把 DPAPI entropy 对照表缓存到 cache\config_<userId>.json，
    #   没有这张表就写不进固定密码（1.4.2 不落盘）。
    [string]$InstallerUrl = $(if ($env:CLOUDRDP_STARDESK_URL) { [string]$env:CLOUDRDP_STARDESK_URL }
                              else { 'https://dl.stardesk.net/StarDesk_Setup_v2.0.1.283.exe' }),
    # 等主程序生成 user_info.ini 的上限（秒）
    [int]$ProbeSeconds  = 60,
    # ★ 固定密码（无人值守的关键）：8~16 位、字母+数字都要有。
    #   写入 remote_assist_code.ini 的 customize_code（DPAPI LocalMachine + 当前 id 的 entropy）
    #   + verify_type=1（仅自定义码）。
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

# ★ remote_assist_code.ini 按「段」解析（2026-12-19）
#   段名 = 内部 deviceId。应用认为手里那份失效时（密文解不开 / 首行带 BOM 认不出段名），
#   会在文件**末尾追加**一个同名新段（id、code 重新生成）。
#   所以「当前生效」的永远是**最后一个**段 —— 取第一个会读到过期 id。
function Read-StarDeskAssistIni([string]$File) {
    $sections = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $File -ErrorAction SilentlyContinue)) { return ,($sections.ToArray()) }
    $cur = $null
    foreach ($ln in (Get-Content -LiteralPath $File -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        $t = ([string]$ln).Trim([char]0xFEFF).Trim()
        if (-not $t -or $t.StartsWith(';') -or $t.StartsWith('#')) { continue }
        if ($t -match '^\[(.+)\]$') {
            $cur = [pscustomobject]@{ name = $Matches[1].Trim(); kv = [ordered]@{} }
            $sections.Add($cur); continue
        }
        $i = $t.IndexOf('='); if ($i -le 0 -or -not $cur) { continue }
        $cur.kv[$t.Substring(0, $i).Trim()] = $t.Substring($i + 1).Trim()
    }
    return ,($sections.ToArray())
}
function Get-StarDeskIdentityFromIni {
    # ★ 三种 ID 别搞混（2026-12-19 在 2.0.1 界面上实测）：
    #   · numberId  界面「Device ID」：9 位纯数字，显示成 661 550 226 这种三段式。
    #               只存在于「远程支持」页的界面标签和主控端的设备列表里，**不落盘**。
    #   · hexId     remote_assist_code.ini 的 id：8 位十六进制（6D49AD45）。内部码，
    #               同时是 DPAPI entropy 对照表的索引。以前把它当设备 ID 报出去是错的。
    #   · deviceId  user_info.ini 的 deviceId：16 位字母数字。服务端标识，用户输不进去。
    $r = [ordered]@{ numberId = ''; hexId = ''; deviceId = ''; uuid = ''; code = ''; customizeCode = ''
                     verifyType = ''; sections = 0; path = ''; source = 'ini' }
    foreach ($d in (Get-StarDeskIniPaths)) {
        if (-not (Test-Path -LiteralPath $d -ErrorAction SilentlyContinue)) { continue }
        $ac = Join-Path $d 'remote_assist_code.ini'
        if ((-not $r.hexId) -and (Test-Path -LiteralPath $ac)) {
            $secs = Read-StarDeskAssistIni $ac
            if ($secs.Count -gt 0) {
                $kv = $secs[$secs.Count - 1].kv          # 最后一个段 = 当前生效
                $hid = ([string]$kv['id']).ToUpper()
                if ($hid -match '^[0-9A-F]{6,12}$') {
                    $r.hexId = $hid; $r.code = [string]$kv['code']; $r.customizeCode = [string]$kv['customize_code']
                    $r.verifyType = [string]$kv['verify_type']; $r.sections = $secs.Count; $r.path = $ac
                }
            }
        }
        $ui = Join-Path $d 'user_info.ini'
        if (-not $r.deviceId -and (Test-Path -LiteralPath $ui)) {
            $v = Read-IniValue $ui 'deviceId'
            if ($v) { $r.deviceId = $v; if (-not $r.path) { $r.path = $ui } }
        }
        $cf = Join-Path $d 'config.ini'
        if (-not $r.uuid -and (Test-Path -LiteralPath $cf)) {
            $v = Read-IniValue $cf 'uuid'
            if ($v) { $r.uuid = $v; if (-not $r.path) { $r.path = $cf } }
        }
    }
    if ($r.hexId -or $r.deviceId -or $r.uuid) {
        Log ("ini 命中: hexId=$($r.hexId) sections=$($r.sections) deviceId=$($r.deviceId) uuid=$($r.uuid) verifyType=$($r.verifyType) path=$($r.path)")
        return $r
    }
    return $null
}

# ---------------------------------------------------------------- 固定密码 / DPAPI entropy
# ★★ 2026-12-19 实测破解（本机用已知明文 a1234567 验证通过）：
#   code（临时验证码）和 customize_code（固定密码）都是 DPAPI **LocalMachine** 密文，
#   但带应用私有 entropy：
#       entropy = UTF-8("<十六进制id>-<GUID>")    例: 6D49AD45-AB8D-4A3D-A4B9-B9CE9F555737
#   对照表由服务端下发（/api/v1/tool/configures_with_version，接口要 X-Param-SIGN 签名，脚本调不了），
#   但 **2.0.1 客户端登录后会把它缓存到** C:\ProgramData\StarDesk\cache\config_<userId>.json：
#       configs.remote_assist_entropy_202506.data.entropies[] = { "<ID>": "<ID>-<GUID>" }
#   1.4.2 不落这个文件 —— 所以云机要装 2.0.1（本脚本默认安装包已切到 2.0.1.283）。
#   没有正确 entropy 时写进去的 customize_code 会被应用当空值丢掉，这正是 12-04 卡住的原因。
function Get-StarDeskEntropyMap {
    $map = @{}
    $cd = Join-Path (Join-Path $env:ProgramData 'StarDesk') 'cache'
    if (-not (Test-Path -LiteralPath $cd -ErrorAction SilentlyContinue)) { return $map }
    foreach ($f in (Get-ChildItem -LiteralPath $cd -File -Filter 'config_*.json' -ErrorAction SilentlyContinue)) {
        try {
            $j = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $node = $j.configs.remote_assist_entropy_202506.data.entropies
            foreach ($e in @($node)) {
                if (-not $e) { continue }
                foreach ($p in $e.PSObject.Properties) {
                    if ($p.Name -notmatch '^PS' -and [string]$p.Value) {
                        $map[$p.Name.Trim().ToUpper()] = [string]$p.Value
                    }
                }
            }
        } catch { }
    }
    return $map
}

function Protect-StarDeskCode([string]$Plain, [string]$Entropy = '') {
    try { Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue } catch { }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plain)
    $ent = $null
    if ($Entropy) { $ent = [System.Text.Encoding]::UTF8.GetBytes($Entropy) }
    # LocalMachine 作用域：服务（SYSTEM）与用户会话都能解 —— 跨账户必需
    $enc = [System.Security.Cryptography.ProtectedData]::Protect(
        $bytes, $ent, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Convert]::ToBase64String($enc)
}

# 解回明文：依次试给定 entropy（UTF-8 / UTF-16）与无 entropy；作用域先 LocalMachine。
function Unprotect-StarDeskCode([string]$Cipher, [string[]]$Entropies = @()) {
    if ([string]::IsNullOrWhiteSpace($Cipher)) { return '' }
    if ($Cipher -match '^[A-Za-z0-9]{8,16}$') { return $Cipher }   # 已是明文
    try {
        Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
        $raw = [Convert]::FromBase64String($Cipher)
        $cands = New-Object 'System.Collections.Generic.List[byte[]]'
        foreach ($e in $Entropies) {
            if (-not $e) { continue }
            $cands.Add([System.Text.Encoding]::UTF8.GetBytes($e))
            $cands.Add([System.Text.Encoding]::Unicode.GetBytes($e))
        }
        $cands.Add($null)
        foreach ($ent in $cands) {
            foreach ($scope in @('LocalMachine', 'CurrentUser')) {
                try {
                    $sc = [System.Security.Cryptography.DataProtectionScope]::$scope
                    $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($raw, $ent, $sc)
                    $txt = [System.Text.Encoding]::UTF8.GetString($dec).Trim([char]0).Trim()
                    if ($txt) { return $txt }
                } catch { }
            }
        }
    } catch { }
    return ''
}

function Write-StarDeskTextNoBom([string]$Path, [string]$Text) {
    # ★ 必须无 BOM + CRLF —— 应用自己写的就是这个格式。
    #   12-04 用 Out-File 写出带 BOM 的文件，首行 "[section]" 被当成普通文本，
    #   应用就认为配置不存在，在末尾追加新段（「双段」的成因之一）。
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Stop-StarDeskStack {
    # ★ 必须连 StarDeskService 一起停：服务在跑的时候会用内存里的状态把 ini 写回去，
    #   写进去的固定密码 1 秒内就被盖掉（2026-12-19 本机实测：函数报「已写入」，文件却原样）。
    try { Stop-Service -Name 'StarDeskService' -Force -ErrorAction SilentlyContinue } catch { }
    foreach ($n in @('StarDesk', 'StarDeskServer', 'StarDeskHealthd')) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.Kill(); Log ("  停止 {0} pid={1}" -f $_.ProcessName, $_.Id) } catch { }
        }
    }
    try {
        Get-CimInstance Win32_Process -Filter "Name='msedgewebview2.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match 'StarDesk' } | ForEach-Object {
                try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue; Log ("  停止 msedgewebview2 pid={0}" -f $_.ProcessId) } catch { }
            }
    } catch { }
    Start-Sleep -Seconds 3
}

function Start-StarDeskServiceSafe {
    try {
        $svc = Get-Service -Name 'StarDeskService' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Running') { Start-Service -Name 'StarDeskService' -ErrorAction SilentlyContinue }
    } catch { Log ('启动 StarDeskService 失败: ' + $_.Exception.Message) }
}

function Test-StarDeskToken([string]$UserIni) {
    if (-not (Test-Path -LiteralPath $UserIni -ErrorAction SilentlyContinue)) { return $false }
    foreach ($ln in (Get-Content -LiteralPath $UserIni -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ($ln -match '^token=\S{20,}') { return $true }
    }
    return $false
}

function Get-StarDeskCodeState([string]$Ini, [string]$Entropy, [string]$Custom) {
    # effective = 固定密码处于生效状态：verify_type=1 且 customize_code 能用当前 id 的 entropy 解回 Custom
    # tempCode  = 临时验证码明文（verify_type=0 时主控端输它）
    $r = [ordered]@{ effective = $false; tempCode = ''; verifyType = ''; customizeCode = ''; sections = 0 }
    if (-not (Test-Path -LiteralPath $Ini -ErrorAction SilentlyContinue)) { return $r }
    $secs = Read-StarDeskAssistIni $Ini
    if ($secs.Count -eq 0) { return $r }
    $r.sections = $secs.Count
    $kv = $secs[$secs.Count - 1].kv
    $r.verifyType = [string]$kv['verify_type']
    $ents = @(); if ($Entropy) { $ents = @($Entropy) }
    $cc = Unprotect-StarDeskCode ([string]$kv['customize_code']) -Entropies $ents
    if ($cc) { $r.customizeCode = $cc }
    if ($r.verifyType -eq '1' -and $cc -and $cc -eq $Custom) { $r.effective = $true }
    $r.tempCode = Unprotect-StarDeskCode ([string]$kv['code']) -Entropies $ents
    return $r
}

function Set-StarDeskFixedCode([string]$Code) {
    if ([string]::IsNullOrWhiteSpace($Code)) { return [ordered]@{ ok = $false; note = '固定密码为空' } }
    # 格式硬约束（界面 Set Custom Code 弹窗同款）：8~16 位，字母+数字都要有
    if ($Code -notmatch '^[A-Za-z0-9]{8,16}$' -or $Code -notmatch '[A-Za-z]' -or $Code -notmatch '\d') {
        return [ordered]@{ ok = $false; note = "格式不合规（需 8~16 位、字母+数字）：$Code" }
    }
    $ini = $null
    foreach ($d in (Get-StarDeskIniPaths)) {
        $c = Join-Path $d 'remote_assist_code.ini'
        if (Test-Path -LiteralPath $c -ErrorAction SilentlyContinue) { $ini = $c; break }
    }
    if (-not $ini) { return [ordered]@{ ok = $false; note = 'remote_assist_code.ini 不存在（主程序还没跑过）' } }
    $secs = Read-StarDeskAssistIni $ini
    if ($secs.Count -eq 0) { return [ordered]@{ ok = $false; note = 'ini 里没有段' } }
    $last = $secs[$secs.Count - 1]
    $kv = $last.kv
    $hexId = ([string]$kv['id']).ToUpper()
    $entMap = Get-StarDeskEntropyMap
    $entropy = [string]$entMap[$hexId]
    if (-not $entropy) {
        return [ordered]@{ ok = $false; id = $hexId
            note = "entropy 表里没有 id=$hexId（表内 $($entMap.Count) 条；需客户端登录后下载，1.4.2 不落盘）" }
    }
    $enc = Protect-StarDeskCode $Code $entropy
    if ((Unprotect-StarDeskCode $enc -Entropies @($entropy)) -ne $Code) {
        return [ordered]@{ ok = $false; id = $hexId; note = 'DPAPI 加密自检失败' }
    }
    # 只带应用自己会写的键 + 固定密码两项。多余键（has_code / remote_assist_entropy 等）一律不带。
    # verify_type：0=Temporary Code Only  1=Custom Code Only（固定密码）  2=Use Both Codes
    $out = [ordered]@{}
    foreach ($k in @('code', 'refresh_type', 'last_refresh_time', 'id', 'version', 'enable_remote', 'connect_type')) {
        if ($kv.Contains($k)) { $out[$k] = [string]$kv[$k] }
    }
    if (-not $out['id'])            { $out['id'] = $hexId }
    if (-not $out['enable_remote']) { $out['enable_remote'] = '1' }
    if (-not $out['connect_type'])  { $out['connect_type'] = '0' }
    $out['verify_type'] = '1'
    $out['customize_code'] = $enc
    $lines = @(('[' + $last.name + ']'))
    foreach ($k in $out.Keys) { $lines += ('{0}={1}' -f $k, $out[$k]) }
    Write-StarDeskTextNoBom $ini (($lines -join "`r`n") + "`r`n")
    Log ("固定密码已写入: $ini (section=$($last.name) id=$hexId 单段/无BOM, entropy 命中, verify_type=1)")
    return [ordered]@{ ok = $true; note = "已写入（id=$hexId，单段，entropy 命中，verify_type=1）"; path = $ini; id = $hexId }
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
        if ($r -and ($r.hexId -or $r.deviceId)) { Say ("取设备身份成功（ini）: " + $r.path); return $r }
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
$hexId = ''; $entropy = ''; $entropyFound = $false; $sectionCount = 0
$signedIn = $false; $restoredBy = ''; $loginExported = $false
$passwordKind = ''; $tempCode = ''

if ($exe) {
    $version = Get-StarDeskVersion $exe
    Log ("installPath=$exe version=$version")
    if (-not $DryRun) {
        # ================================================================ 登录凭证：先还原，再启动
        # ★ 登录凭证 = user_info.ini 的 token（JWT）。2026-12-19 实测：15 天后、跨重启、
        #   跨版本升级（1.4.2 → 2.0.1）仍能自动登录。它不是 cookie —— StarDesk 不生成
        #   WebView2 Cookies，只认 token。
        # ★ 顺序铁律：还原必须在主程序启动**之前**（运行中 ini 被占用）。
        # ★ 只在「本机没有 token」时才还原，有就不动 —— 避免用旧包盖掉更新的 token。
        $pdDir  = Join-Path $env:ProgramData 'StarDesk'
        $uiFile = Join-Path $pdDir 'user_info.ini'
        $acFile = Join-Path $pdDir 'remote_assist_code.ini'
        if (Test-StarDeskToken $uiFile) {
            $restoredBy = 'present'
            Say '本机已有登录凭证（token），直接复用'
        } else {
            $loginZip = Join-Path $stateDir 'stardesk-login.zip'
            $rst = Join-Path $PSScriptRoot 'restore-stardesk-login.ps1'
            if ((Test-Path -LiteralPath $loginZip) -and (Test-Path -LiteralPath $rst)) {
                try {
                    & $rst -Zip $loginZip -SysDir $sysDir -Quiet
                    if ($LASTEXITCODE -eq 0) { $restoredBy = 'zip'; Say '登录凭证已从 stardesk-login.zip 还原（token）' }
                    else { Say ("登录态包还原失败（rc=$LASTEXITCODE）") }
                } catch { Say ('还原包异常: ' + $_.Exception.Message) }
            }
            if (-not $restoredBy) {
                Warn '本机没有 token、也没有登录态包：主程序会停在登录页。'
                Warn '在有桌面的机器登录后跑 export-stardesk-login.ps1，把 zip 放到 <sysdir>\_state\stardesk-login.zip'
            }
        }

        $sessionId = Start-StarDeskInteractive -Exe $exe

        # ---------------------------------------------------------------- 等登录 + 拿当前内部码与 entropy
        #   entropy 表在 2.0.1 客户端登录后才落盘（cache\config_<userId>.json），所以这里等它。
        $readIdent = {
            $r = Get-StarDeskIdentityFromIni
            if ($r) { return $r }
            return [ordered]@{ numberId = ''; hexId = ''; deviceId = ''; uuid = ''; code = ''; customizeCode = ''
                              verifyType = ''; sections = 0; path = ''; source = 'none' }
        }
        $ident = & $readIdent
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $ProbeSeconds) {
            if (-not $entropy) {
                $ident = & $readIdent
                $hexId = ([string]$ident.hexId).ToUpper()
                $entMap = Get-StarDeskEntropyMap
                $entropy = [string]$entMap[$hexId]
                if ($entropy) { break }
            }
            Start-Sleep -Seconds 3
        }
        $ident = & $readIdent
        $hexId        = ([string]$ident.hexId).ToUpper()
        $numberId     = [string]$ident.numberId
        $deviceId     = [string]$ident.deviceId
        $uuid         = [string]$ident.uuid
        $codeSource   = [string]$ident.source
        $configPath   = [string]$ident.path
        $sectionCount = [int]$ident.sections
        if (-not $entropy) { $entMap = Get-StarDeskEntropyMap; $entropy = [string]$entMap[$hexId] }
        $entropyFound = [bool]$entropy
        $signedIn = Test-StarDeskToken $uiFile
        Say ("内部码 id=$hexId  段数=$sectionCount  entropy=$(if ($entropyFound) { '命中' } else { '缺失' })  登录=$(if ($signedIn) { '是' } else { '否' })")
        if (-not $signedIn) { Warn '未登录：token 缺失或已失效，无法自动取验证码' }

        # ---------------------------------------------------------------- 固定密码（无人值守的关键）
        #   customize_code 必须用「当前 id 的 entropy」加密应用才认。应用只在启动时读 ini，
        #   所以流程是：停主程序 → 写单段 → 重新拉起 → 复核有没有被它推翻。
        if (-not $NoSetCode) {
            $st = Get-StarDeskCodeState -Ini $acFile -Entropy $entropy -Custom $CustomCode
            $tempCode = [string]$st.tempCode
            if ($st.effective) {
                $codeSet = [ordered]@{ ok = $true; note = "已生效（id=$hexId, verify_type=1）" }
            } elseif (-not $entropy) {
                $codeSet = [ordered]@{ ok = $false; note = "entropy 表里没有 id=$hexId（客户端没登录或不是 2.0.1，拿不到加密密钥）" }
            } else {
                Say '写入固定密码：停服务与主程序 → 写 ini → 重新拉起'
                Stop-StarDeskStack
                $codeSet = Set-StarDeskFixedCode -Code $CustomCode
                Start-Sleep -Seconds 2
                Start-StarDeskServiceSafe
                Start-Sleep -Seconds 3
                $sessionId = Start-StarDeskInteractive -Exe $exe
                Start-Sleep -Seconds 5
                # 复核：重启后 id 变了 / 多出一段 / verify_type 被改，都说明应用没收下
                $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
                do {
                    $ident  = & $readIdent
                    $hexNow = ([string]$ident.hexId).ToUpper()
                    $entMap = Get-StarDeskEntropyMap
                    $entropy = [string]$entMap[$hexNow]
                    if ($entropy -or $sw2.Elapsed.TotalSeconds -gt 30) { break }
                    Start-Sleep -Seconds 3
                } while ($true)
                $hexId = $hexNow
                $sectionCount = [int]$ident.sections
                $deviceId = [string]$ident.deviceId
                $st = Get-StarDeskCodeState -Ini $acFile -Entropy $entropy -Custom $CustomCode
                $tempCode = [string]$st.tempCode
                if ($codeSet.ok -and $st.effective) {
                    $codeSet.note = "已写入并确认生效（id=$hexId，单段）"
                } elseif ($codeSet.ok) {
                    $codeSet.note = "已写入但未能确认（id=$hexId 段数=$sectionCount verify_type=$($st.verifyType)）"
                }
            }
        } else {
            $codeSet = [ordered]@{ ok = $false; note = '已跳过（NoSetCode）' }
            $st = Get-StarDeskCodeState -Ini $acFile -Entropy $entropy -Custom $CustomCode
            $tempCode = [string]$st.tempCode
        }

        # ---------------------------------------------------------------- 对外给的验证码
        #   固定密码生效就用固定密码；否则给临时验证码（用 entropy 从 code 解出来）。
        $fixedCode = ''
        $stFinal = Get-StarDeskCodeState -Ini $acFile -Entropy $entropy -Custom $CustomCode
        if ($stFinal.effective) {
            $fixedCode = $CustomCode; $passwordKind = 'custom'; $codeSource = 'custom'
        } elseif ($stFinal.tempCode) {
            $fixedCode = $stFinal.tempCode; $passwordKind = 'temp'; $codeSource = 'temp-code'
        } else {
            $tempCode = ''
        }
        $entropyFound = [bool]$entropy

        # ---------------------------------------------------------------- 登录凭证回存（下次开机直接复用）
        if ($signedIn) {
            $exp = Join-Path $PSScriptRoot 'export-stardesk-login.ps1'
            $zipOut = Join-Path $stateDir 'stardesk-login.zip'
            if (Test-Path -LiteralPath $exp) {
                try {
                    & $exp -OutZip $zipOut -Quiet *> $null
                    if (Test-Path -LiteralPath $zipOut) { $loginExported = $true; Say "登录凭证已回存 $zipOut" }
                } catch { Log ('回存登录凭证异常: ' + $_.Exception.Message) }
            }
        }
    }
} else {
    Warn ("StarDesk 不可用: " + $install.note)
}

# 判定：已登录 + 固定密码确认生效 = OK；只有临时验证码 / 未登录 = PARTIAL
#   ★ 界面「设备 ID」是 9 位纯数字（xxx xxx xxx），只在界面标签和主控端设备列表里，不落盘。
#     云机无头、点不开「远程支持」页，所以 numberId 在云机上恒为空 —— 这不是故障，
#     用同账号的设备列表连接即可。ini 的 id 是十六进制内部码（hexId），不等于设备 ID。
$state = if ($exe -and $signedIn -and $passwordKind -eq 'custom') { 'OK' }
         elseif ($exe)                                            { 'PARTIAL' }
         else                                                     { 'FAIL' }

$idLine = if ($numberId) { "  设备 ID    : $numberId" }
          else { '  设备 ID    : (界面数字 ID 不落盘，无头环境取不到 —— 请从同账号设备列表连接)' }
$pwLine = if ($passwordKind -eq 'custom') { "  固定密码   : $fixedCode" }
          elseif ($passwordKind -eq 'temp') { "  临时验证码 : $fixedCode（本次开机有效）" }
          else { '  验证码     : (未取到)' }
$howTo1 = "  >> 怎么连：主控端 StarDesk 登录同一账号 → 设备列表里点这台机器 → 输入上面的验证码"
$howTo2 = '     （或：远程支持页输入「设备 ID + 验证码」；设备 ID 在云机界面的远程支持页上）'

# ---------------------------------------------------------------- 打印
Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  StarDesk 远程控制连接信息" -ForegroundColor Cyan
Write-Host "  账户       : $rdpUser（StarDesk 连的是控制台会话）" -ForegroundColor Cyan
Write-Host "  机器       : $machineLabel" -ForegroundColor Cyan
if ($mi.ip) { Write-Host "  Tailscale  : $($mi.ip)" -ForegroundColor DarkGray }
Write-Host $idLine -ForegroundColor Yellow
Write-Host $pwLine -ForegroundColor Yellow
Write-Host $howTo1 -ForegroundColor Magenta
if (-not $numberId) { Write-Host $howTo2 -ForegroundColor DarkGray }
if ($hexId)    { Write-Host "  内部码     : $hexId（十六进制，不是设备 ID；用户不用输）" -ForegroundColor DarkGray }
if ($deviceId) { Write-Host "  设备标识   : $deviceId（服务端标识，用户不用输）" -ForegroundColor DarkGray }
Write-Host "  取码来源   : $codeSource $(if ($configPath) { "（$configPath）" })" -ForegroundColor DarkGray
if ($uuid) { Write-Host "  uuid       : $uuid" -ForegroundColor DarkGray }
Write-Host "  版本       : $version" -ForegroundColor DarkGray
Write-Host "  会话       : $sessionId" -ForegroundColor DarkGray
Write-Host "  安装       : $($install.note)"
Write-Host "  验证码设置 : $($codeSet.note)" -ForegroundColor DarkGray
$loginTxt = if ($signedIn) {
    if ($loginExported) { '已登录（token，已回存，下次开机直接复用）' } else { '已登录（token）' }
} else { '未登录' }
Write-Host "  登录凭证   : $loginTxt" -ForegroundColor $(if ($signedIn) { 'Green' } else { 'Yellow' })
Write-Host "  状态       : $state" -ForegroundColor $(if ($state -eq 'OK') { 'Green' } elseif ($state -eq 'PARTIAL') { 'Yellow' } else { 'Red' })
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""

Log ("state=$state account=$rdpUser machine=$machineLabel numberId=$numberId hexId=$hexId deviceId=$deviceId uuid=$uuid passwordKind=$passwordKind codeSource=$codeSource entropy=$entropyFound sections=$sectionCount signedIn=$signedIn restoredBy=$restoredBy loginExported=$loginExported version=$version session=$sessionId install=$($install.note) codeSet=$($codeSet.note)")
Write-Status ([ordered]@{
    state            = $state
    account          = $rdpUser
    machine          = $machineLabel
    machineName      = $mi.name
    machineIp        = $mi.ip
    machineSource    = $mi.source
    numberId         = $numberId
    hexId            = $hexId
    deviceId         = $deviceId
    uuid             = $uuid
    password         = $fixedCode
    verificationCode = $fixedCode
    passwordKind     = $passwordKind
    passwordSet      = [bool]$codeSet.ok
    passwordNote     = $codeSet.note
    signedIn         = [bool]$signedIn
    loginNote        = $(if ($signedIn) { 'token 有效（user_info.ini）' } else { '无 token' })
    loginRestoredBy  = $restoredBy
    loginExported    = [bool]$loginExported
    loginZip         = (Join-Path $stateDir 'stardesk-login.zip')
    entropyFound     = [bool]$entropyFound
    iniSections      = $sectionCount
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
if ($hexId)        { Set-GhEnv "STARDESK_HEX_ID=$hexId" }
if ($deviceId)     { Set-GhEnv "STARDESK_DEVICE_LONG=$deviceId" }
if ($uuid)         { Set-GhEnv "STARDESK_UUID=$uuid" }
if ($fixedCode)    { Set-GhEnv "STARDESK_CODE=$fixedCode" }
Set-GhEnv "STARDESK_CODE_KIND=$passwordKind"
Set-GhEnv "STARDESK_CODE_SOURCE=$codeSource"

# ---------------------------------------------------------------- 桌面 / 状态目录文本
try {
    $infoLines = @(
        'StarDesk 远程控制连接信息（设备列表 / 设备 ID + 验证码）'
        ''
        "  账户      : $rdpUser"
        "  机器      : $machineLabel"
        $idLine
        $pwLine
        ''
        $howTo1
        if (-not $numberId) { $howTo2 }
        ''
        '  ── 以下为排查信息，连接不需要 ──'
        "  运行器名 : $env:COMPUTERNAME（云机每次开机都变，别记它）"
        "  Tailscale: $($mi.ip)"
        "  内部码   : $hexId（十六进制，不是设备 ID）"
        "  设备标识 : $deviceId（服务端标识，用户不用输）"
        "  取码来源 : $codeSource"
        "  配置文件 : $configPath"
        "  uuid     : $uuid"
        "  版本     : $version"
        "  会话     : $sessionId"
        "  状态     : $state"
        "  安装     : $($install.note)"
        "  验证码设置: $($codeSet.note)"
        "  登录凭证 : $loginTxt"
        ''
        '（本文件由开机流程 0c1 步自动生成）'
    )
    $infoLines = @($infoLines | ForEach-Object { [string]$_ })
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
        $idLine
        $pwLine
        ''
        $howTo1
        if (-not $numberId) { $howTo2 }
        ''
        '-- 由 GitHub Actions 自动发送'
    )
    $body = (($bodyLines | ForEach-Object { [string]$_ }) -join "`r`n")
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
