<#
.SYNOPSIS
  安装 StarDesk 并打印 / 邮件它的「连接信息」—— 与 UU远程 同款的「设备 ID + 验证码」通道。

.DESCRIPTION
  为什么换它：UU远程（网易 GameViewer）2026 年起收费。StarDesk 的 Remote Assist
  提供同款「设备 ID + 验证码」连接模型，且免费。

  ★ StarDesk 的本质差异（决定了本脚本的形态，改之前必读）：
    1. StarDesk **没有公开 CLI**，取不到 `--get-id` / `--password` 这种入口，
       设备 ID 与验证码只能「读配置」或「读界面」。
    2. StarDesk **没有固定密码**，Remote Assist 的验证码是**会话级/一次性**的
       （官方原文：treat the verification code like a one-time key），
       关掉/重启 StarDesk 会重新生成。所以本脚本每次都重新探测，不缓存旧码。
    3. 因此连接模型与 UU远程 同款：主控端输入「设备 ID + 验证码」即可连，
       不需要两边登录同一个账号。

  取码三级降级（任何一级成功即停，全失败也绝不阻断开机）：
    ① 配置探测   Read-StarDeskIdentityFromConfig
                 扫 %APPDATA% / %LOCALAPPDATA% / %LOCALAPPDATA%\Programs /
                 systemprofile / LocalService / %PROGRAMDATA% 下的 StarDesk 目录，
                 只读 json/ini/toml/conf/cfg，JSON 解析失败再正则兜底。
    ② 剪贴板探测 Invoke-StarDeskCopyProbe
                 用 UI Automation 找 StarDesk 主窗口里的「复制 / 分享 / Copy / Share」
                 按钮并 Invoke，再读剪贴板，从复制的原文里正则抠出 ID + 验证码。
                 这条最贴近官方行为（官方帮助中心就是让你点「复制」再发给对方）。
    ③ 控件树探测 Read-StarDeskIdentityFromUia
                 遍历 UIA 控件树，取 Name/AutomationId 含「验证码 / Verification Code」
                 的 Text 控件的相邻文本，或 ValuePattern.Value。
    全部失败 → state=PARTIAL，邮件/桌面 txt 明确写「请到机器上打开 StarDesk 查看」。

  安装策略（分层，全部 fail-soft）：
    ① 已装？ 多候选路径 + 有界扫描（Depth 3）→ 跳过安装
    ② winget install --id Stardesk.Stardesk --exact --silent
       （已装最新版退出码 -1978335189 也算成功）
    ③ winget 失败且配了 CLOUDRDP_STARDESK_URL → 下载官方安装包 + NSIS `/S`
    ④ 拉起主程序（UIA 需要窗口；无窗口就取不到码）

.NOTES
  环境变量：
    CLOUDRDP_SYS_DIR        系统目录（日志 / 状态 JSON 落这里），默认 D:\cloudrdp-sys
    CLOUDRDP_STARDESK_URL   官方安装包直链（可选，覆盖 winget 兜底用）
    RDP_USERNAME            被控账户（默认 a）
    MAIL_*                  与 0e 步同一套 SMTP（默认不发信，0e 合并；-Mail 才单独发）
  退出码：始终 0（安装 / 取码 / 发信失败都不阻断开机）。
  状态写 <sysdir>\_state\stardesk.json，并透出 STARDESK_* 到 GITHUB_ENV。
  开关：-SkipInstall / -NoSetCode（跳过取码）/ -NoMail / -Mail / -DryRun / -RefreshOnly。
  日志：默认 <sysdir>\_state\stardesk.log（用 -LogPath 覆盖）。

  ★ 0c1 必须用 SYSTEM 计划任务跑（per-machine 安装 + 被控账户 a 的会话），
    但 **SYSTEM 任务不继承 step 的环境变量** —— 所以 windows-rdp.yml 的包装脚本里
    会显式 `$env:XXX = '...'` 赋值，否则 CLOUDRDP_SYS_DIR / GITHUB_ENV /
    CLOUDRDP_STARDESK_URL 全是空。
#>
[CmdletBinding()]
param(
    [string]$InstallDir = '',
    [string]$DataDir    = $(if ($env:CLOUDRDP_DATA_DIR) { [string]$env:CLOUDRDP_DATA_DIR } else { 'D:\a\cloud-rdp' }),
    [string]$LogPath    = '',
    [string]$MailTo     = '',
    # 官方安装包直链（未文档化，留空则只走 winget；由仓库变量 CLOUDRDP_STARDESK_URL 覆盖）
    [string]$InstallerUrl = $(if ($env:CLOUDRDP_STARDESK_URL) { [string]$env:CLOUDRDP_STARDESK_URL } else { '' }),
    # 等主程序出窗口的上限（秒）—— UIA 必须有窗口
    [int]$ProbeSeconds  = 45,
    [switch]$SkipInstall,
    [switch]$NoSetCode,
    [switch]$NoMail,
    [switch]$Mail,
    [switch]$DryRun,
    # 只重读 ID / 验证码，不装不启（真机排查 / 0c1b 重探测用）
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
    # GITHUB_ENV 必须是 UTF-8（机器名里可能带中文，用 ascii 会变成问号）
    if ($env:GITHUB_ENV) { try { $kv | Out-File $env:GITHUB_ENV -Append -Encoding utf8 } catch { } }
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
    $cands = New-Object System.Collections.Generic.List[string]
    if ($InstallDir) { $cands.Add((Join-Path $InstallDir 'StarDesk.exe')) }
    foreach ($b in @($env:LOCALAPPDATA, $env:APPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $b) { continue }
        $cands.Add((Join-Path $b 'StarDesk\StarDesk.exe'))
        $cands.Add((Join-Path $b 'Programs\StarDesk\StarDesk.exe'))
    }
    if ($DataDir) { $cands.Add((Join-Path $DataDir 'StarDesk\StarDesk.exe')) }
    foreach ($p in $cands) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    # 有界扫描兜底（安装器可能装到奇怪位置；Depth 3 足够，别把磁盘扫穿）
    foreach ($r in @($env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $r -or -not (Test-Path -LiteralPath $r)) { continue }
        try {
            $hit = Get-ChildItem -LiteralPath $r -Recurse -Depth 3 -File -Filter 'StarDesk.exe' -ErrorAction SilentlyContinue |
                   Select-Object -First 1
            if ($hit) { return $hit.FullName }
        } catch { }
    }
    # ★ 必须 `,@(...)`：PowerShell 会把单元素数组解包成标量，调用方 `.Count` 就炸了
    return ,@()
}

function Install-StarDeskViaWinget {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) { return [ordered]@{ ok = $false; note = 'winget 不可用' } }
    $wout = Join-Path $env:TEMP ('sd-winget-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.log')
    Say '通过 winget 安装 StarDesk（Stardesk.Stardesk）...'
    try {
        $args = @(
            'install', '--id', 'Stardesk.Stardesk', '--exact', '--silent',
            '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity',
            '--log', $wout
        )
        $p = Start-Process -FilePath $winget.Source -ArgumentList $args -NoNewWindow -PassThru -ErrorAction Stop
        # 装机 + 依赖可能十几分钟；这里给 15 分钟，超时就 Kill 让后续探测兜底
        if (-not $p.WaitForExit(900000)) { try { $p.Kill() } catch { } ; return [ordered]@{ ok = $false; note = 'winget 超时（15 分钟）' } }
        $code = $p.ExitCode
        Log ("winget exit=$code log=$wout")
        # 0          = 成功
        # -1978335189 = APPINSTALLER_CLI_ERROR_UPDATE_NOT_APPLICABLE（已是最新版）
        if ($code -eq 0 -or $code -eq -1978335189) {
            return [ordered]@{ ok = $true; note = "winget 安装成功（exit=$code）" }
        }
        return [ordered]@{ ok = $false; note = "winget 失败（exit=$code，日志 $wout）" }
    } catch {
        return [ordered]@{ ok = $false; note = ('winget 异常: ' + $_.Exception.Message) }
    }
}

function Install-StarDeskViaDownload {
    if ([string]::IsNullOrWhiteSpace($InstallerUrl)) {
        return [ordered]@{ ok = $false; note = '未配置 CLOUDRDP_STARDESK_URL，无直链可下' }
    }
    $tmp = Join-Path $env:TEMP 'stardesk_setup.exe'
    try {
        Say ("下载 StarDesk：" + $InstallerUrl)
        Invoke-WebRequest -Uri $InstallerUrl -OutFile $tmp -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
        if ((Get-Item -LiteralPath $tmp).Length -lt 2MB) {
            return [ordered]@{ ok = $false; note = '下载文件小于 2MB，疑似失败' }
        }
        Say '静默安装 StarDesk（NSIS /S）...'
        # ★ 不用 -Wait：NSIS 在 SYSTEM / session 0 下主进程可能不退出，-Wait 会挂到超时。
        #   正确做法：只轮询 exe 是否落盘（最多 5 分钟），出现即认为装好。
        Start-Process -FilePath $tmp -ArgumentList '/S' -ErrorAction SilentlyContinue | Out-Null
        $ok = $false
        for ($k = 0; $k -lt 60; $k++) {
            Start-Sleep -Seconds 5
            $found = Find-StarDeskExe
            if ($found -and $found.Count -gt 0) { $ok = $true; break }
        }
        Log ("下载安装轮询 exe=" + $ok)
        if ($ok) { return [ordered]@{ ok = $true; note = '官方安装包 /S 安装成功' } }
        return [ordered]@{ ok = $false; note = '静默安装后找不到 StarDesk.exe' }
    } catch {
        return [ordered]@{ ok = $false; note = ('下载/静默安装失败: ' + $_.Exception.Message) }
    }
}

function Install-StarDesk {
    $exe = Find-StarDeskExe
    if ($exe -and $exe.Count -gt 0) { return [ordered]@{ ok = $true; exe = [string]$exe[0]; note = '已安装，跳过安装' } }
    if ($SkipInstall)  { return [ordered]@{ ok = $false; exe = ''; note = '未安装，且 -SkipInstall' } }
    if ($RefreshOnly)  { return [ordered]@{ ok = $false; exe = ''; note = '-RefreshOnly，跳过安装' } }
    if ($DryRun)       { return [ordered]@{ ok = $false; exe = ''; note = '-DryRun，跳过安装' } }

    $r = Install-StarDeskViaWinget
    Say ("winget 结果：" + $r.note)
    $exe = Find-StarDeskExe
    if (-not ($exe -and $exe.Count -gt 0)) {
        Say 'winget 未装成，尝试官方直链兜底...'
        $r2 = Install-StarDeskViaDownload
        Log ("直链兜底：" + $r2.note)
        $exe = Find-StarDeskExe
        if (-not ($exe -and $exe.Count -gt 0)) {
            return [ordered]@{ ok = $false; exe = ''; note = ($r.note + ' / ' + $r2.note) }
        }
        return [ordered]@{ ok = $true; exe = [string]$exe[0]; note = $r2.note }
    }
    return [ordered]@{ ok = $true; exe = [string]$exe[0]; note = $r.note }
}

function Start-StarDesk([string]$exe) {
    try {
        $p = Get-Process -Name 'StarDesk' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $p) {
            Say '拉起 StarDesk 主程序（UIA 取码需要窗口）...'
            Start-Process -FilePath $exe -ErrorAction SilentlyContinue | Out-Null
        }
        # 等主窗口出现（有窗口才谈得上 UIA）
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $ProbeSeconds) {
            $p = Get-Process -Name 'StarDesk' -ErrorAction SilentlyContinue |
                 Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($p) { Log ("窗口就绪 pid=" + $p.Id + " elapsed=" + [int]$sw.Elapsed.TotalSeconds + "s"); return $p.Id }
            Start-Sleep -Seconds 2
        }
        Log ("等待窗口超时（${ProbeSeconds}s）")
        $p = Get-Process -Name 'StarDesk' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($p) { return $p.Id }
    } catch { Log ("拉起 StarDesk 异常: " + $_.Exception.Message) }
    return 0
}

# ---------------------------------------------------------------- ① 配置探测
function Get-StarDeskConfigRoots {
    $roots = New-Object System.Collections.Generic.List[string]
    $users = New-Object System.Collections.Generic.List[string]
    if ($env:USERPROFILE) { $users.Add($env:USERPROFILE) }
    if ($env:SystemDrive) {
        $users.Add((Join-Path $env:SystemDrive 'Windows\System32\config\systemprofile'))
        $users.Add((Join-Path $env:SystemDrive 'Windows\ServiceProfiles\LocalService'))
    }
    foreach ($u in $users) {
        # ★ -ErrorAction SilentlyContinue 是必须的：SYSTEM 以外的账户探测
        #   C:\Windows\System32\config\systemprofile 会抛 Access denied，
        #   在 EAP=Continue 下不中断但会把 GHA 日志刷成红色错误块（2026-12-04 实测）。
        if (-not $u -or -not (Test-Path -LiteralPath $u -ErrorAction SilentlyContinue)) { continue }
        $roots.Add((Join-Path $u 'AppData\Roaming\StarDesk'))
        $roots.Add((Join-Path $u 'AppData\Local\StarDesk'))
        $roots.Add((Join-Path $u 'AppData\Local\Programs\StarDesk'))
    }
    if ($env:PROGRAMDATA) { $roots.Add((Join-Path $env:PROGRAMDATA 'StarDesk')) }
    return ,@($roots | Where-Object { $_ } | Select-Object -Unique)
}

function Read-StarDeskIdentityFromConfig {
    $roots = Get-StarDeskConfigRoots
    $idPat   = '(?i)(device[_\s-]?id|设备\s*ID)[^0-9]{0,16}(\d{6,12})'
    $codePat = '(?i)(verif\w*[_\s-]*code|验证码)[^A-Z0-9]{0,16}([A-Z0-9]{6,12})'
    $idKey   = '(?i)^(device[_-]?id|deviceid|id|uid)$'
    $codeKey = '(?i)^(verification[_-]?code|verify[_-]?code|code|password)$'
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r -ErrorAction SilentlyContinue)) { continue }
        $files = @()
        try {
            $files = @(Get-ChildItem -LiteralPath $r -Recurse -Depth 2 -File -ErrorAction SilentlyContinue |
                       Where-Object { $_.Length -gt 0 -and $_.Length -le 2MB -and
                                      $_.Extension -match '^\.(json|ini|toml|conf|cfg|txt)$' })
        } catch { }
        foreach ($f in $files) {
            $raw = ''
            try { $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 -ErrorAction Stop } catch { continue }
            if ([string]::IsNullOrWhiteSpace($raw)) { continue }
            $dev = ''
            $code = ''
            # JSON 优先（结构化最准）
            # ★ 必须**递归**取值：StarDesk 这类 Electron/Tauri 应用的配置几乎都是
            #   { "settings": { "deviceId": ... }, "remote": {...} } 的嵌套结构，
            #   只扫顶层属性会一个都命中不了（2026-12-04 本地实测）。
            if ($f.Extension -eq '.json') {
                try {
                    $o = $raw | ConvertFrom-Json -ErrorAction Stop
                    $stack = New-Object System.Collections.Generic.Stack[object]
                    $stack.Push($o)
                    while ($stack.Count -gt 0 -and (-not $dev -or -not $code)) {
                        $cur = $stack.Pop()
                        if ($null -eq $cur) { continue }
                        if ($cur -is [string] -or $cur -is [ValueType]) { continue }
                        foreach ($p in @($cur.PSObject.Properties)) {
                            $v = $p.Value
                            if ($null -eq $v) { continue }
                            if ($v -is [string] -or $v -is [ValueType]) {
                                if (-not $dev  -and $p.Name -match $idKey)   { $dev  = [string]$v }
                                if (-not $code -and $p.Name -match $codeKey) { $code = [string]$v }
                            } else { $stack.Push($v) }
                        }
                    }
                } catch { }
            }
            # 正则兜底（ini/toml/或 JSON 解析失败）
            if (-not $dev)  { $m = [regex]::Match($raw, $idPat);   if ($m.Success) { $dev  = $m.Groups[2].Value } }
            if (-not $code) { $m = [regex]::Match($raw, $codePat); if ($m.Success) { $code = $m.Groups[2].Value } }
            if ($dev -or $code) {
                Log ("配置命中: $($f.FullName) deviceId=$dev code=$code")
                return [ordered]@{ deviceId = $dev; code = $code; path = $f.FullName; source = 'config' }
            }
        }
    }
    return $null
}

# ---------------------------------------------------------------- ② 剪贴板探测（官方「复制」按钮）
function Read-ClipboardText {
    try {
        $t = Get-Clipboard -Raw -ErrorAction Stop
        if ($null -ne $t -and $t.Trim().Length -gt 0) { return [string]$t }
    } catch { }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        return [string][System.Windows.Forms.Clipboard]::GetText()
    } catch { }
    return ''
}
function Get-DescendantByCondition($root, $cond) {
    try { return @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) } catch { return @() }
}
function Invoke-StarDeskCopyProbe([int]$procId) {
    if ($procId -le 0) { return $null }
    try { Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes -ErrorAction SilentlyContinue } catch { return $null }
    try {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $pc = New-Object System.Windows.Automation.PropertyCondition(
                  [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
        $wins = @($root.FindAll([System.Windows.Automation.TreeScope]::Children, $pc))
        if ($wins.Count -eq 0) { Log '剪贴板探测：没找到 StarDesk 顶层窗口'; return $null }
        $btnCond = New-Object System.Windows.Automation.PropertyCondition(
                       [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                       [System.Windows.Automation.ControlType]::Button)
        $btns = @()
        foreach ($w in $wins) { $btns += Get-DescendantByCondition $w $btnCond }
        Log ("剪贴板探测：窗口 $($wins.Count) 个，按钮 $($btns.Count) 个")
        $hits = @()
        foreach ($b in $btns) {
            $n = ([string]$b.Current.Name) + ' ' + ([string]$b.Current.AutomationId)
            if ($n -match '(?i)复制|分享|copy|share|剪贴') { $hits += $b }
        }
        Log ("剪贴板探测：命中复制类按钮 " + $hits.Count + " 个")
        foreach ($b in $hits) {
            try {
                $before = Read-ClipboardText
                $ip = $b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                $ip.Invoke()
                Start-Sleep -Milliseconds 800
                $txt = Read-ClipboardText
                if ([string]::IsNullOrWhiteSpace($txt) -or $txt -eq $before) { continue }
                Log ("剪贴板内容: " + ($txt -replace "`r?`n", ' | '))
                $m = [regex]::Match($txt, '(?is)device\s*id\s*[:：]?\s*(\d{6,12}).{0,120}?(?:verification|verify)\s*code\s*[:：]?\s*([A-Z0-9]{6,12})')
                if (-not $m.Success) {
                    $m = [regex]::Match($txt, '(?is)设备\s*ID\s*[:：]?\s*(\d{6,12}).{0,120}?验证码\s*[:：]?\s*([A-Z0-9]{6,12})')
                }
                if ($m.Success) {
                    return [ordered]@{ deviceId = $m.Groups[1].Value; code = $m.Groups[2].Value; path = 'clipboard'; source = 'clipboard' }
                }
                # 只抠到一半也算（ID 单独出现）
                $mid = [regex]::Match($txt, '(?i)(?:device\s*id|设备\s*ID)\s*[:：]?\s*(\d{6,12})')
                $mcd = [regex]::Match($txt, '(?i)(?:verification|verify)\s*code\s*[:：]?\s*([A-Z0-9]{6,12})|验证码\s*[:：]?\s*([A-Z0-9]{6,12})')
                if ($mid.Success -or $mcd.Success) {
                    return [ordered]@{
                        deviceId = $(if ($mid.Success) { $mid.Groups[1].Value } else { '' })
                        code     = $(if ($mcd.Success) { if ($mcd.Groups[1].Value) { $mcd.Groups[1].Value } else { $mcd.Groups[2].Value } } else { '' })
                        path     = 'clipboard'
                        source   = 'clipboard'
                    }
                }
            } catch { Log ("Invoke 复制按钮失败: " + $_.Exception.Message) }
        }
    } catch { Log ("剪贴板探测异常: " + $_.Exception.Message) }
    return $null
}

# ---------------------------------------------------------------- ③ UIA 控件树探测
function Read-StarDeskIdentityFromUia([int]$procId) {
    if ($procId -le 0) { return $null }
    try { Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes -ErrorAction SilentlyContinue } catch { return $null }
    try {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $pc = New-Object System.Windows.Automation.PropertyCondition(
                  [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
        $wins = @($root.FindAll([System.Windows.Automation.TreeScope]::Children, $pc))
        if ($wins.Count -eq 0) { return $null }

        $all = @()
        foreach ($w in $wins) {
            try { $all += @($w.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                                       [System.Windows.Automation.Condition]::TrueCondition)) } catch { }
        }
        Log ("UIA 探测：控件 " + $all.Count + " 个")

        # 收集所有可读文本（Name / Value），带上序号，后面按「标签 → 下一个值」抠
        $texts = New-Object System.Collections.Generic.List[object]
        foreach ($e in $all) {
            $name = ''
            try { $name = [string]$e.Current.Name } catch { }
            $val = ''
            try {
                $vp = $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                if ($vp) { $val = [string]$vp.Current.Value }
            } catch { }
            $t = if ($name) { $name } else { $val }
            if ([string]::IsNullOrWhiteSpace($t)) { continue }
            $texts.Add([pscustomobject]@{ text = $t.Trim(); value = $val })
        }

        $dev = ''
        $code = ''
        for ($i = 0; $i -lt $texts.Count; $i++) {
            $t = $texts[$i].text
            if (-not $dev -and $t -match '(?i)(device\s*id|设备\s*ID)') {
                # 同格带值：「设备 ID：123456789」
                $m = [regex]::Match($t, '(\d{6,12})')
                if ($m.Success) { $dev = $m.Groups[1].Value }
                elseif ($i + 1 -lt $texts.Count) {
                    $m2 = [regex]::Match($texts[$i + 1].text, '^(\d{6,12})$')
                    if ($m2.Success) { $dev = $m2.Groups[1].Value }
                }
            }
            if (-not $code -and $t -match '(?i)(verification\s*code|verify\s*code|验证码)') {
                $m = [regex]::Match($t, '([A-Z0-9]{6,12})')
                if ($m.Success -and $m.Groups[1].Value -notmatch '(?i)^(CODE|VERIFY)$') { $code = $m.Groups[1].Value }
                elseif ($i + 1 -lt $texts.Count) {
                    $m2 = [regex]::Match($texts[$i + 1].text, '^([A-Z0-9]{6,12})$')
                    if ($m2.Success) { $code = $m2.Groups[1].Value }
                }
            }
        }
        # 全文本再来一次「ID 在前、码在后」的宽松匹配
        if (-not $dev -or -not $code) {
            $joined = ($texts | ForEach-Object { $_.text }) -join ' '
            if (-not $dev) {
                $m = [regex]::Match($joined, '(?i)(?:device\s*id|设备\s*ID)[^0-9]{0,16}(\d{6,12})')
                if ($m.Success) { $dev = $m.Groups[1].Value }
            }
            if (-not $code) {
                $m = [regex]::Match($joined, '(?i)(?:verification\s*code|verify\s*code|验证码)[^A-Z0-9]{0,16}([A-Z0-9]{6,12})')
                if ($m.Success) { $code = $m.Groups[1].Value }
            }
        }
        if ($dev -or $code) {
            return [ordered]@{ deviceId = $dev; code = $code; path = 'uia'; source = 'uia' }
        }
    } catch { Log ("UIA 探测异常: " + $_.Exception.Message) }
    return $null
}

# ---------------------------------------------------------------- 三级串联
function Get-StarDeskIdentity([int]$procId) {
    if ($NoSetCode) { return [ordered]@{ deviceId = ''; code = ''; path = ''; source = 'skipped' } }

    $r = Read-StarDeskIdentityFromConfig
    if ($r -and $r.deviceId -and $r.code) { Say ("取码成功（配置）: " + $r.path); return $r }

    $r2 = Invoke-StarDeskCopyProbe -procId $procId
    if ($r2 -and $r2.deviceId -and $r2.code) { Say '取码成功（剪贴板）'; return $r2 }

    $r3 = Read-StarDeskIdentityFromUia -procId $procId
    if ($r3 -and $r3.deviceId -and $r3.code) { Say '取码成功（UIA 控件树）'; return $r3 }

    # 部分成功的合并（ID 和码可能来自不同级）
    $dev  = ''
    $code = ''
    $src  = 'none'
    $path = ''
    foreach ($cand in @($r, $r2, $r3)) {
        if (-not $cand) { continue }
        if (-not $dev  -and $cand.deviceId) { $dev  = $cand.deviceId; $src = $cand.source; $path = $cand.path }
        if (-not $code -and $cand.code)     { $code = $cand.code;     if ($src -eq 'none') { $src = $cand.source; $path = $cand.path } }
    }
    if (-not $dev -and -not $code) { $src = 'none' }
    return [ordered]@{ deviceId = $dev; code = $code; path = $path; source = $src }
}

# ---------------------------------------------------------------- 主流程
$mi = Get-SDMachineIdentity
$machineOverride = if ($env:CLOUDRDP_STARDESK_MACHINE) { [string]$env:CLOUDRDP_STARDESK_MACHINE } else { '' }
$machineLabel = if ($machineOverride) { $machineOverride } else { "$rdpUser ($($mi.label))" }

$install = Install-StarDesk
$exe = [string]$install.exe
$deviceId = ''
$verifyCode = ''
$codeSource = 'none'
$configPath = ''
$procId = 0
$version = ''

if ($exe) {
    try { $version = [string](Get-Item -LiteralPath $exe).VersionInfo.FileVersion } catch { }
    Log ("installPath=$exe version=$version")
    if (-not $DryRun) {
        $procId = Start-StarDesk -exe $exe
        $ident  = Get-StarDeskIdentity -procId $procId
        $deviceId   = [string]$ident.deviceId
        $verifyCode = [string]$ident.code
        $codeSource = [string]$ident.source
        $configPath = [string]$ident.path
    }
} else {
    Warn ("StarDesk 不可用: " + $install.note)
}

$state = if ($exe -and $deviceId -and $verifyCode) { 'OK' }
         elseif ($exe -and $deviceId)             { 'PARTIAL' }
         else                                     { 'FAIL' }

# ---------------------------------------------------------------- 打印
Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  StarDesk 远程控制连接信息" -ForegroundColor Cyan
Write-Host "  账户       : $rdpUser（StarDesk 连的是控制台会话）" -ForegroundColor Cyan
Write-Host "  机器       : $machineLabel" -ForegroundColor Cyan
if ($mi.ip) { Write-Host "  Tailscale  : $($mi.ip)" -ForegroundColor DarkGray }
Write-Host "  设备 ID    : $(if ($deviceId)   { $deviceId }   else { '(未取到)' })" -ForegroundColor Yellow
Write-Host "  验证码     : $(if ($verifyCode) { $verifyCode } else { '(未取到，请到机器上打开 StarDesk 查看)' })" -ForegroundColor Yellow
Write-Host "  取码来源   : $codeSource $(if ($configPath) { "（$configPath）" })" -ForegroundColor DarkGray
Write-Host "  >> 怎么用：主控端装 StarDesk → 远程支持 → 输入「设备 ID + 验证码」" -ForegroundColor Magenta
Write-Host "  >> 注意：验证码是会话级的，重启/刷新 StarDesk 后会变，连不上就回机器重看" -ForegroundColor DarkGray
Write-Host "  版本       : $version" -ForegroundColor DarkGray
Write-Host "  安装       : $($install.note)"
Write-Host "  状态       : $state" -ForegroundColor $(if ($state -eq 'OK') { 'Green' } elseif ($state -eq 'PARTIAL') { 'Yellow' } else { 'Red' })
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""

Log ("state=$state account=$rdpUser machine=$machineLabel deviceId=$deviceId code=$verifyCode codeSource=$codeSource version=$version install=$($install.note)")
Write-Status ([ordered]@{
    state            = $state
    account          = $rdpUser
    machine          = $machineLabel
    machineName      = $mi.name
    machineIp        = $mi.ip
    machineSource    = $mi.source
    deviceId         = $deviceId
    verificationCode = $verifyCode
    codeSource       = $codeSource
    configPath       = $configPath
    version          = $version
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
if ($verifyCode)   { Set-GhEnv "STARDESK_CODE=$verifyCode" }
Set-GhEnv "STARDESK_CODE_SOURCE=$codeSource"

# ---------------------------------------------------------------- 桌面 / 状态目录文本
try {
    $infoLines = @(
        "StarDesk 远程控制连接信息（设备 ID + 验证码）"
        ""
        "  账户      : $rdpUser"
        "  机器      : $machineLabel"
        "  设备 ID   : $(if ($deviceId)   { $deviceId }   else { '(未取到)' })"
        "  验证码    : $(if ($verifyCode) { $verifyCode } else { '(未取到，请打开 StarDesk → 远程支持 查看)' })"
        ""
        "怎么连：主控端装 StarDesk → 远程支持 → 输入上面的「设备 ID + 验证码」。"
        "注意：验证码是会话级的，重启或刷新 StarDesk 后会变，连不上就回机器重看。"
        ""
        "  ── 以下为排查信息，连接不需要 ──"
        "  运行器名 : $env:COMPUTERNAME（云机每次开机都变，别记它）"
        "  Tailscale: $($mi.ip)"
        "  取码来源 : $codeSource"
        "  配置文件 : $configPath"
        "  版本     : $version"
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
        "  设备 ID   : $(if ($deviceId)   { $deviceId }   else { '(未取到)' })"
        "  验证码    : $(if ($verifyCode) { $verifyCode } else { '(未取到，请到机器上打开 StarDesk 查看)' })"
        ''
        '怎么连：装 StarDesk 客户端 → 远程支持 → 输入「设备 ID + 验证码」。'
        '注意：验证码是会话级的，重启 StarDesk 后会变。'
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
    } else { Warn "找不到 send-mail.ps1，跳过发信" }
}

Write-Host "EXIT=0"
exit 0
