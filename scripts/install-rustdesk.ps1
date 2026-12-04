<#
.SYNOPSIS
  安装 RustDesk 并打印 / 邮件它的「连接信息」—— 替代收费的 UU远程，作为远程连接通道。

.DESCRIPTION
  为什么换它：UU远程（网易 GameViewer）2026 年起收费。RustDesk 开源免费，
  且与 Tailscale 组合后，画面数据走 Tailscale 的 WireGuard 加密网络，优先直连，
  不必经过 RustDesk 官方中继服务器（教程核心）。

  直连原理（教程）：
    Tailscale 负责组网（100.x.x.x 虚拟地址 + NAT 打洞 + DERP 兜底）；
    RustDesk 只负责画面和控制，开「允许 IP 直接访问」（direct-server=Y）后，
    主控端输入 100.x IP 即可直连，RustDesk 业务服务器不参与画面传输。
    判断直连：`tailscale ping <目标>`，看到 100.x 地址=直连，看到 DERP=中继。

  ★ 关键实现（2026-12-03 真机踩坑）：
    RustDesk 服务跑在 LocalService 账户，配置在
      C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\
    GitHub Actions 的 0c1 是 runneradmin 运行 —— 直接 `rustdesk.exe --password` 会读
    runneradmin 的空配置（日志：Empty source config, skipped），**密码根本不生效**。
    所以 CLI（--password / --get-id）必须用 **SYSTEM 计划任务**执行，才会写到服务级配置。

  安装策略（分层，全部 fail-soft，绝不阻断开机）：
    ① 已装？ C:\Program Files\RustDesk\rustdesk.exe → 跳过下载
    ② GitHub Releases API 取最新 windows x86_64 资产 → 下载 rustdesk_setup.exe
    ③ --silent-install（装系统服务）→ 确保服务 Running
    ④ SYSTEM 执行 --password <固定码> / --get-id
    ⑤ 写服务级 RustDesk2.toml 的 [options]：direct-server=Y / direct-access-port=21118
    ⑥ 重启服务让直连配置生效

.NOTES
  环境变量：
    CLOUDRDP_DATA_DIR         数据目录（兜底用），默认 D:\a\cloud-rdp
    CLOUDRDP_RUSTDESK_CODE    固定密码（默认 a1234567；需 8~16 位含字母和数字）
    CLOUDRDP_RUSTDESK_MACHINE 机器标识覆盖（mail-test 单跑用）
    RDP_USERNAME              被控账户（默认 a）
    GITHUB_TOKEN              读 GitHub Releases API 用（认证限流 5000/h）
    MAIL_*                    与 0e 步同一套 SMTP（默认不发信，0e 合并；-Mail 才单独发）
  退出码：始终 0（安装/发信失败都不阻断开机）。
  状态写 <sysdir>\_state\rustdesk.json，并透出 RUSTDESK_REMOTE=OK|PARTIAL|FAIL 到 GITHUB_ENV。
  开关：CLOUDRDP_RUSTDESK_INSTALL=0 → 只读现有信息、不装；-SkipInstall / -NoSetCode / -NoMail / -Mail / -DryRun。
  日志：默认 <sysdir>\_state\rustdesk.log（用 -LogPath 覆盖）。
#>
[CmdletBinding()]
param(
    [string]$InstallDir = 'C:\Program Files\RustDesk',
    [string]$DataDir    = $(if ($env:CLOUDRDP_DATA_DIR) { [string]$env:CLOUDRDP_DATA_DIR } else { 'D:\a\cloud-rdp' }),
    [string]$LogPath    = '',
    [string]$MailTo     = '',
    # 固定密码：8~16 位、字母+数字都要有（RustDesk 要求；a1234567 符合）
    [string]$CustomCode = $(if ($env:CLOUDRDP_RUSTDESK_CODE) { [string]$env:CLOUDRDP_RUSTDESK_CODE } else { 'a1234567' }),
    [switch]$SkipInstall,
    [switch]$NoSetCode,
    [switch]$NoMail,
    [switch]$Mail,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------- 路径 / 日志
$sysDir = if ($env:CLOUDRDP_SYS_DIR) { [string]$env:CLOUDRDP_SYS_DIR }
          elseif (Test-Path 'D:\') { 'D:\cloudrdp-sys' } else { 'C:\cloudrdp-sys' }
$stateDir = Join-Path $sysDir '_state'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
if ([string]::IsNullOrWhiteSpace($LogPath)) { $LogPath = Join-Path $stateDir 'rustdesk.log' }
$StatusFile = Join-Path $stateDir 'rustdesk.json'
$DirectPort = '21118'

function Say([string]$m)  { Write-Host "[0c1] $m" }
function Warn([string]$m) { Write-Host "[0c1] $m" -ForegroundColor Yellow }
function Log([string]$m) {
    try { ("{0} {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m) |
            Out-File -LiteralPath $LogPath -Append -Encoding utf8 } catch { }
}
function Set-GhEnv([string]$kv) {
    if ($env:GITHUB_ENV) { try { $kv | Out-File $env:GITHUB_ENV -Append -Encoding ascii } catch { } }
}
function Write-Status($obj) {
    try { ($obj | ConvertTo-Json -Depth 6) | Out-File -LiteralPath $StatusFile -Encoding UTF8 -Force }
    catch { Log ("写状态 JSON 失败: " + $_.Exception.Message) }
}

$rdpUser = if ($env:RDP_USERNAME) { [string]$env:RDP_USERNAME } else { 'a' }

# ---------------------------------------------------------------- 机器标识（账户 a + Tailscale，不用随机 runnervmXXXX）
function Find-Tailscale {
    foreach ($p in @(
        'C:\Program Files\Tailscale\tailscale.exe',
        'C:\Program Files (x86)\Tailscale\tailscale.exe'
    )) { if (Test-Path -LiteralPath $p) { return $p } }
    $c = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return ''
}
function Get-RDMachineIdentity {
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
function Find-RustDeskExe {
    $cands = @(
        (Join-Path $InstallDir 'rustdesk.exe'),
        "$env:LOCALAPPDATA\Programs\RustDesk\rustdesk.exe",
        "$env:ProgramFiles\RustDesk\rustdesk.exe",
        "${env:ProgramFiles(x86)}\RustDesk\rustdesk.exe"
    )
    foreach ($p in $cands) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
    return ''
}

function Get-RustDeskLatestUrl {
    # ★ 不要 return ,@(...) —— 那会返回「单元素数组包数组」，$pair[0] 变成数组再 [string] 成 "url name"。
    #   用普通数组返回，调用方分别赋值。
    $headers = @{ 'User-Agent' = 'cloud-rdp-rustdesk' }
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        $headers['Authorization'] = 'Bearer ' + $env:GITHUB_TOKEN
    }
    try {
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/rustdesk/rustdesk/releases/latest' `
                                 -Headers $headers -TimeoutSec 30 -ErrorAction Stop
        $asset = $rel.assets | Where-Object {
            $_.name -match 'x86_64' -and $_.name -match '\.exe$' -and $_.name -notmatch 'nightly'
        } | Select-Object -First 1
        if ($asset) { return [pscustomobject]@{ url = [string]$asset.browser_download_url; name = [string]$asset.name } }
    } catch { Log ("releases API 失败: " + $_.Exception.Message) }
    return $null
}

function Ensure-RustDeskService {
    foreach ($n in @('RustDesk', 'rustdesk')) {
        $svc = Get-Service -Name $n -ErrorAction SilentlyContinue
        if ($svc) {
            if ($svc.Status -ne 'Running') {
                try { Start-Service -Name $n -ErrorAction SilentlyContinue } catch { }
                Start-Sleep -Seconds 3
            }
            $svc = Get-Service -Name $n -ErrorAction SilentlyContinue
            return ($svc -and $svc.Status -eq 'Running')
        }
    }
    return $false
}

function Restart-RustDeskService {
    foreach ($n in @('RustDesk', 'rustdesk')) {
        $svc = Get-Service -Name $n -ErrorAction SilentlyContinue
        if ($svc) {
            try { Restart-Service -Name $n -Force -ErrorAction SilentlyContinue } catch { }
            Start-Sleep -Seconds 4
            return $true
        }
    }
    return $false
}

# ★ CLI 必须以 SYSTEM 运行，才会读写服务级配置（LocalService 账户）
#   实现：写临时包装 ps1 → schtasks 创建 SYSTEM 一次性任务 → 运行 → 等输出 → 清理
function Invoke-RustDeskCliAsSystem {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$CliArgs,
        [int]$TimeoutSec = 90
    )
    # ★ 若当前已是 SYSTEM（例如本脚本本身由 SYSTEM 任务拉起），直接调用即可 ——
    #   SYSTEM 里再 schtasks 建 SYSTEM 任务会因任务名/权限失败。
    try {
        $who = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        if ($who -eq 'NT AUTHORITY\SYSTEM' -or $who -eq 'NT AUTHORITY\LOCAL SERVICE') {
            # ★ 不用 & 等待：CLI 万一挂起脚本就死。Start-Process + WaitForExit 超时 Kill。
            $cliOut = Join-Path $env:TEMP ("rd-cli-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".out")
            try {
                $cp = Start-Process -FilePath $Exe -ArgumentList $CliArgs -NoNewWindow -RedirectStandardOutput $cliOut -RedirectStandardError ($cliOut + '.err') -PassThru -ErrorAction Stop
                if (-not $cp.WaitForExit($TimeoutSec * 1000)) { try { $cp.Kill() } catch { } }
            } catch { }
            $r = ((Get-Content -LiteralPath $cliOut -Raw -ErrorAction SilentlyContinue) | Out-String).Trim()
            Log ("CLI(SYSTEM direct) " + ($CliArgs -join ' ') + " => " + ($r -replace "`r?`n", ' | '))
            return $r
        }
    } catch { }

    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $wrap = Join-Path $env:TEMP ("rd-cli-$tag.ps1")
    $outF = Join-Path $env:TEMP ("rd-cli-$tag.out")
    $argLine = ($CliArgs | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ' '
    $lines = @(
        '$ErrorActionPreference = "Continue"'
        ("& '" + ($Exe -replace "'", "''") + "' " + $argLine + " *> '" + ($outF -replace "'", "''") + "'")
        '"EXIT=$LASTEXITCODE" | Out-File -FilePath "' + $outF + '" -Append -Encoding utf8'
    )
    try {
        $lines | Out-File -LiteralPath $wrap -Encoding UTF8
        $tn = "CloudRDP-RustDeskCli-$tag"
        # ★ 用 Register-ScheduledTask（不是 schtasks.exe）——
        #   0b2 的 CloudRDP-UUHandover 就是用它，能活过 GHA 的 step/job object；
        #   而 schtasks.exe 的 /tr 引号在 pwsh 里容易错，任务起了但命令没跑，白等超时。
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
                    -Argument ("-NoProfile -ExecutionPolicy Bypass -File `"" + $wrap + "`"")
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $tn -Action $action -Principal $principal -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $tn -ErrorAction Stop
        # ★ 等待条件是 EXIT= 完成标记（*> 重定向一启动就建空文件，只判 Test-Path 会提前放行）
        for ($i = 0; $i -lt $TimeoutSec; $i++) {
            Start-Sleep -Seconds 1
            if ((Test-Path -LiteralPath $outF) -and (Select-String -LiteralPath $outF -Pattern '^EXIT=' -Quiet)) { Start-Sleep -Seconds 1; break }
        }
        Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $outF) {
            $r = ((Get-Content -LiteralPath $outF -Raw -ErrorAction SilentlyContinue) | Out-String).Trim()
            if (-not [string]::IsNullOrWhiteSpace($r)) { return $r }
        }
        # 兜底：schtasks 未产出结果时直接调用（可能写不到服务配置，但不让脚本崩）
        try { return ((& $Exe @CliArgs 2>&1 | Out-String).Trim()) } catch { return '' }
    } catch {
        Log ("SYSTEM CLI 执行异常: " + $_.Exception.Message)
        return ''
    } finally {
        Remove-Item -LiteralPath $wrap, $outF -Force -ErrorAction SilentlyContinue
    }
}

function Install-RustDesk {
    $exe = Find-RustDeskExe
    if ($exe) { return [ordered]@{ ok = $true; exe = $exe; note = '已安装，跳过下载' } }
    if ($SkipInstall) { return [ordered]@{ ok = $false; exe = ''; note = '未安装，且 -SkipInstall' } }
    if ($env:CLOUDRDP_RUSTDESK_INSTALL -eq '0') {
        return [ordered]@{ ok = $false; exe = ''; note = 'CLOUDRDP_RUSTDESK_INSTALL=0，跳过安装' }
    }

    $asset = Get-RustDeskLatestUrl
    if (-not $asset -or -not $asset.url) {
        return [ordered]@{ ok = $false; exe = ''; note = '取不到 RustDesk 最新下载地址' }
    }
    $tmp = Join-Path $env:TEMP 'rustdesk_setup.exe'
    try {
        Say ("下载 RustDesk：" + $asset.name)
        Invoke-WebRequest -Uri $asset.url -OutFile $tmp -UseBasicParsing -TimeoutSec 180 -ErrorAction Stop
        if ((Get-Item -LiteralPath $tmp).Length -lt 5MB) {
            return [ordered]@{ ok = $false; exe = ''; note = '下载文件小于 5MB，疑似失败' }
        }
        Say '静默安装 RustDesk（--silent-install）...'
        # ★ 不用 -Wait：真机实测（SYSTEM / session 0）下 NSIS 安装器主进程不退出，
        #   -Wait 会永不返回 —— 这就是 0c1 之前卡满 20 分钟超时的真正原因。
        # ★ 也不要 WaitForExit 超时后 Kill：Kill 会把装到一半的安装打断（exe 落不了盘）。
        #   正确做法：只轮询 exe 是否出现（最多 5 分钟），出现即认为装好，让安装进程自行收尾。
        $instSw = [System.Diagnostics.Stopwatch]::StartNew()
        Start-Process -FilePath $tmp -ArgumentList '--silent-install' -ErrorAction SilentlyContinue | Out-Null
        $instOk = $false
        for ($k = 0; $k -lt 60; $k++) {
            Start-Sleep -Seconds 5
            if (Find-RustDeskExe) { $instOk = $true; break }
        }
        Log ("安装轮询 exe=" + $instOk + " elapsed=" + [int]$instSw.Elapsed.TotalSeconds + "s")
        Start-Sleep -Seconds 5
    } catch {
        return [ordered]@{ ok = $false; exe = ''; note = ('下载/静默安装失败: ' + $_.Exception.Message) }
    }

    $exe = Find-RustDeskExe
    if (-not $exe) { return [ordered]@{ ok = $false; exe = ''; note = '静默安装后找不到 rustdesk.exe' } }
    # ★ 不用 & 等待：SYSTEM 下 --install-service 装完服务后主进程不退出（Spawn new window），
    #   & 会无限挂起（2026-12-04 真机：服务已 RUNNING、脚本仍卡死在这一行）。
    #   改 Start-Process + 轮询服务注册，120s 超时直接 Kill（服务装完即达标，进程无所谓）。
    try {
        Start-Process -FilePath $exe -ArgumentList '--install-service' -ErrorAction SilentlyContinue | Out-Null
        for ($k2 = 0; $k2 -lt 24; $k2++) {
            Start-Sleep -Seconds 5
            $sv = (sc.exe query RustDesk 2>&1 | Out-String)
            if ($sv -match 'RUNNING' -or $sv -match '4  ') { break }
        }
        Get-Process -Name 'rustdesk' -ErrorAction SilentlyContinue | ForEach-Object { $_.Kill() }
    } catch { }
    Start-Sleep -Seconds 3
    return [ordered]@{ ok = $true; exe = $exe; note = ('已安装 ' + $asset.name) }
}

# ---------------------------------------------------------------- 直连配置（教程核心：direct-server=Y）
function Get-RustDeskConfigDir {
    # 服务运行时配置在 LocalService 账户下；找不到再退回当前用户 APPDATA
    $svc = 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config'
    if (Test-Path -LiteralPath $svc) { return $svc }
    if ($env:APPDATA) {
        $u = Join-Path $env:APPDATA 'RustDesk\config'
        if (Test-Path -LiteralPath $u) { return $u }
    }
    return $svc
}

function Set-RustDeskDirectAccess {
    $dir = Get-RustDeskConfigDir
    $toml = Join-Path $dir 'RustDesk2.toml'
    try { New-Item -ItemType Directory -Force -Path $dir | Out-Null } catch { }
    $wanted = [ordered]@{
        'direct-server'       = 'Y'
        'direct-access-port'  = $DirectPort
        'approve-mode'        = 'password'
        'verification-method' = 'use-permanent-password'
    }
    $lines = @()
    if (Test-Path -LiteralPath $toml) {
        $lines = @(Get-Content -LiteralPath $toml -Encoding UTF8 -ErrorAction SilentlyContinue)
    }
    $hasOptions = $false
    foreach ($l in $lines) { if ([string]$l -match '^\s*\[options\]') { $hasOptions = $true; break } }
    if (-not $hasOptions) {
        # ★ 真机踩坑：原 toml 末尾可能没有换行，直接 += '[options]' 会贴到上一行
        #   （unlock_pin = ''[options] → 被 TOML 当成值的一部分，直连配置失效）。
        if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[-1])) { $lines += '' }
        $lines += '[options]'
    }
    $changed = $false
    foreach ($k in $wanted.Keys) {
        $v = $wanted[$k]
        $pat = '^\s*' + [regex]::Escape($k) + '\s*='
        $idx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ([string]$lines[$i] -match $pat) { $idx = $i; break }
        }
        $newLine = "$k = '$v'"
        if ($idx -ge 0) {
            if ([string]$lines[$idx] -ne $newLine) { $lines[$idx] = $newLine; $changed = $true }
        } else {
            $lines += $newLine
            $changed = $true
        }
    }
    if ($changed -or -not (Test-Path -LiteralPath $toml)) {
        try {
            $lines | Out-File -LiteralPath $toml -Encoding UTF8 -Force
            Log ("直连配置已写入: $toml (direct-server=Y port=$DirectPort)")
        } catch {
            Log ("直连配置写入失败: " + $_.Exception.Message)
            return $false
        }
    } else {
        Log ("直连配置已存在: $toml")
    }
    try {
        New-NetFirewallRule -DisplayName 'RustDesk Direct' -Direction Inbound -Protocol TCP `
            -LocalPort $DirectPort -Action Allow -ErrorAction SilentlyContinue | Out-Null
    } catch { }
    return $true
}

# ---------------------------------------------------------------- 主流程
$mi = Get-RDMachineIdentity
$machineOverride = if ($env:CLOUDRDP_RUSTDESK_MACHINE) { [string]$env:CLOUDRDP_RUSTDESK_MACHINE } else { '' }
$machineLabel = if ($machineOverride) { $machineOverride } else { "$rdpUser ($($mi.label))" }

$install = Install-RustDesk
$exe = [string]$install.exe
$deviceId = ''
$passwordSet = $false
$directOk = $false
$version = ''
$cliNote = ''

if ($exe) {
    try {
        $vOut = Join-Path $env:TEMP ('rd-ver-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.out')
        $vp = Start-Process -FilePath $exe -ArgumentList '--version' -NoNewWindow -RedirectStandardOutput $vOut -PassThru -ErrorAction SilentlyContinue
        if ($vp -and -not $vp.WaitForExit(15000)) { try { $vp.Kill() } catch { } }
        $version = ((Get-Content -LiteralPath $vOut -Raw -ErrorAction SilentlyContinue) | Out-String).Trim()
    } catch { }
    $svcOk = Ensure-RustDeskService
    Log ("service running=" + $svcOk + " version=" + $version)

    if (-not $NoSetCode -and -not $DryRun) {
        # 固定密码：SYSTEM 执行才写服务级配置
        $pwOut = Invoke-RustDeskCliAsSystem -Exe $exe -CliArgs @('--password', $CustomCode) -TimeoutSec 45
        $passwordSet = ($pwOut -match 'Done|EXIT=0')
        $cliNote = "password out=" + ($pwOut -replace "`r?`n", ' | ')
        Say ("固定密码设置结果：" + $(if ($passwordSet) { 'OK' } else { 'FAIL' }) + "（$($pwOut -replace "`r?`n",' ')）")
        Log $cliNote
    } else { $passwordSet = $true }

    # 设备 ID：优先 SYSTEM CLI，其次读服务级配置里的 enc_id 解码结果
    for ($i = 1; $i -le 2; $i++) {
        $idOut = Invoke-RustDeskCliAsSystem -Exe $exe -CliArgs @('--get-id') -TimeoutSec 30
        Log ("get-id out=" + ($idOut -replace "`r?`n", ' | '))
        if ($idOut -match '([A-Za-z0-9]{6,20})') { $deviceId = $Matches[1]; break }
        Start-Sleep -Seconds 2
    }

    $directOk = Set-RustDeskDirectAccess
    Restart-RustDeskService | Out-Null
} else {
    Warn ("RustDesk 不可用: " + $install.note)
}

$state = if ($exe -and $deviceId -and $passwordSet -and $directOk) { 'OK' }
         elseif ($exe -and ($deviceId -or $passwordSet)) { 'PARTIAL' }
         else { 'FAIL' }

# ---------------------------------------------------------------- 打印
Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  RustDesk 远程控制连接信息" -ForegroundColor Cyan
Write-Host "  账户       : $rdpUser（RustDesk 连的是控制台会话）" -ForegroundColor Cyan
Write-Host "  机器       : $machineLabel" -ForegroundColor Cyan
if ($mi.ip)  { Write-Host "  Tailscale  : $($mi.ip)  ← 主控端填这个 IP 直连" -ForegroundColor Yellow }
Write-Host "  设备 ID    : $(if ($deviceId) { $deviceId } else { '(未取到)' })" -ForegroundColor Yellow
Write-Host "  固定密码   : $CustomCode" -ForegroundColor Yellow
Write-Host "  直连端口   : $DirectPort（TCP，已在服务端开 direct-server=Y）" -ForegroundColor DarkGray
Write-Host "  >> 怎么用：主控端装 RustDesk → 输 $($mi.ip) → 输密码 $CustomCode" -ForegroundColor Magenta
Write-Host "  >> 直连判断：tailscale ping 看到 100.x 地址=直连；看到 DERP=中继（慢）" -ForegroundColor DarkGray
Write-Host "  版本       : $version" -ForegroundColor DarkGray
Write-Host "  安装       : $($install.note)"
Write-Host "  状态       : $state" -ForegroundColor $(if ($state -eq 'OK') { 'Green' } elseif ($state -eq 'PARTIAL') { 'Yellow' } else { 'Red' })
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""

Log ("state=$state account=$rdpUser machine=$machineLabel deviceId=$deviceId passwordSet=$passwordSet direct=$directOk version=$version install=$($install.note)")
Write-Status ([ordered]@{
    state = $state; account = $rdpUser
    machine = $machineLabel; machineName = $mi.name; machineIp = $mi.ip; machineSource = $mi.source
    deviceId = $deviceId; password = $CustomCode; passwordSet = [bool]$passwordSet
    directServer = [bool]$directOk; directPort = $DirectPort; tailscaleIp = $mi.ip
    version = $version; installOk = [bool]$install.ok; installNote = $install.note
    installPath = $exe; cliNote = $cliNote; updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
})
Set-GhEnv "RUSTDESK_REMOTE=$state"
Set-GhEnv "RUSTDESK_ACCOUNT=$rdpUser"
if ($machineLabel) { Set-GhEnv "RUSTDESK_MACHINE=$machineLabel" }
if ($mi.ip)        { Set-GhEnv "RUSTDESK_TS_IP=$($mi.ip)" }
if ($deviceId)     { Set-GhEnv "RUSTDESK_ID=$deviceId" }
Set-GhEnv "RUSTDESK_PASSWORD=$CustomCode"
Set-GhEnv "RUSTDESK_DIRECT=$directOk"

# ---------------------------------------------------------------- 桌面 / 状态目录文本
try {
    $infoLines = @(
        "RustDesk 远程控制连接信息（替代收费的 UU远程）"
        ""
        "  账户      : $rdpUser"
        "  机器      : $machineLabel"
        "  Tailscale : $($mi.ip)  ← 主控端填这个 IP 直连"
        "  设备 ID   : $deviceId"
        "  固定密码  : $CustomCode"
        "  直连端口  : TCP $DirectPort"
        ""
        "怎么连：主控端装 RustDesk → 输入 $($mi.ip) → 输密码 $CustomCode。"
        "直连判断：tailscale ping 看到 100.x 地址=直连；看到 DERP=中继（会卡）。"
        "原理：Tailscale 组网+打洞，RustDesk 只传画面/控制，数据不经厂商服务器。"
        ""
        "  ── 以下为排查信息，连接不需要 ──"
        "  运行器名: $env:COMPUTERNAME（云机每次开机都变，别记它）"
        "  版本     : $version"
        "  状态     : $state"
        "  安装     : $($install.note)"
        ""
        "（本文件由开机流程 0c1 步自动生成）"
    )
    $cands = New-Object System.Collections.Generic.List[string]
    if ($env:PUBLIC)      { $cands.Add((Join-Path $env:PUBLIC      'Desktop\_CloudRDP_RustDesk连接信息.txt')) }
    if ($env:USERPROFILE) { $cands.Add((Join-Path $env:USERPROFILE 'Desktop\_CloudRDP_RustDesk连接信息.txt')) }
    $cands.Add((Join-Path $stateDir 'rustdesk-info.txt'))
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
    Say $(if ($Mail) { '已跳过发信（NoMail/DryRun）' } else { '未单独发信（RustDesk 段已并进 0e 的连接信息邮件）' })
}
else {
    $bodyLines = @(
        'CloudRDP 备用通道已就绪，现在就能连。'
        ''
        "  机器      : $machineLabel"
        "  Tailscale : $($mi.ip)"
        "  设备 ID   : $deviceId"
        "  固定密码  : $CustomCode"
        ''
        "怎么连：装 RustDesk 客户端 → 填 $($mi.ip) → 输固定密码。"
        ''
        '-- 由 GitHub Actions 自动发送'
    )
    $body = ($bodyLines -join "`r`n")
    $mailScript = Join-Path $PSScriptRoot 'send-mail.ps1'
    if (Test-Path -LiteralPath $mailScript) {
        Say "发送 RustDesk 连接信息到邮箱（日志：$LogPath）"
        try {
            & $mailScript -Subject "CloudRDP 备用通道信息" -BodyText $body -MailTo $MailTo -LogPath $LogPath
        } catch { Warn "邮件发送异常：$($_.Exception.Message)" }
    } else { Warn "找不到 send-mail.ps1，跳过发信" }
}

exit 0
