<#
.SYNOPSIS
  保存 StarDesk 登录态（cookie）—— 供「登录一次，以后开机免验证」使用。

.DESCRIPTION
  为什么需要这个脚本：
    1. StarDesk 登录态在 WebView2 的 Cookies 里
       （AppData\Local\StarDesk\EBWebView\...\Network\Cookies）。
    2. 云机每次开机都是全新 VM，不保存 = 每次都要重新登录。
    3. **后台无法代替人登录**（2026-12-04 实测结论）：
       · 无头会话里 SetCursorPos 恒返回 (0,0)、GetWindowRect=0x0、ClientRect=0x0
         → 该会话没有输入队列，鼠标/键盘注入全部无效；
       · UIA 的 InvokePattern 对 Qt QLabel 是假成功（返回 OK 但界面不变）；
       · PostMessage 发 WM_LBUTTONDOWN 也不生效（Qt 走内部事件循环）；
       · StarDesk 的 /api/v1/login/* 走网关签名，空参一律 422 且响应体为空。
       ⇒ 唯一可行路径：**人通过 RDP 登录一次**，本脚本负责把 cookie 存下来。

  三种用法：
    ① 自动（推荐）：-Watch 模式，每 30 秒查一次，一发现登录态立刻保存并退出。
       0c1 步会把本脚本挂成开机任务，登录后自动落盘。
    ② 手动：RDP 登录后双击桌面「保存 StarDesk 登录态」快捷方式。
    ③ 单次：-Once，查一次就返回（CI / 排查用）。

  保存位置：<CLOUDRDP_SYS_DIR>\_state\stardesk-login\
  该目录已被 sync-up / 快照机制带上 139 云盘，下次开机由 install-stardesk.ps1
  在**主程序启动之前**还原（主程序一跑 Cookies 就被独占，那时还原必失败）。

.NOTES
  退出码：0=已保存 / 2=等待中（Watch 超时未登录）/ 3=环境不满足
  开关：-Watch -TimeoutMinutes 30 -Once -Quiet
#>
[CmdletBinding()]
param(
    [string]$SysDir = $(if ($env:CLOUDRDP_SYS_DIR) { [string]$env:CLOUDRDP_SYS_DIR }
                          elseif (Test-Path 'D:\') { 'D:\cloudrdp-sys' } else { 'C:\cloudrdp-sys' }),
    [int]$TimeoutMinutes = 30,
    [int]$IntervalSeconds = 30,
    [switch]$Watch,
    [switch]$Once,
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'

$stateDir = Join-Path $SysDir '_state'
$dest     = Join-Path $stateDir 'stardesk-login'
$logFile  = Join-Path $stateDir 'stardesk-login.log'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null

function L([string]$m) {
    $line = "{0} {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
    try { $line | Out-File -LiteralPath $logFile -Append -Encoding utf8 } catch { }
    if (-not $Quiet) { Write-Host "[sdlogin] $m" }
}

# ---------------------------------------------------------------- 找 WebView2 用户数据目录
function Get-WebViewDirs {
    $out = New-Object System.Collections.Generic.List[string]
    $roots = New-Object System.Collections.Generic.List[string]
    # 机器级（SYSTEM / 服务）与用户级都要看：谁先登录就落在谁那
    if ($env:LOCALAPPDATA) { $roots.Add($env:LOCALAPPDATA) }
    foreach ($u in @("$env:SystemDrive\Users\a", "$env:SystemDrive\Users\runneradmin")) {
        if (Test-Path -LiteralPath $u -ErrorAction SilentlyContinue) {
            $roots.Add((Join-Path $u 'AppData\Local'))
        }
    }
    $roots.Add("$env:SystemDrive\Windows\system32\config\systemprofile\AppData\Local")
    $roots.Add("$env:SystemDrive\Windows\ServiceProfiles\LocalService\AppData\Local")

    foreach ($r in ($roots | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $r -ErrorAction SilentlyContinue)) { continue }
        $sd = Join-Path $r 'StarDesk'
        if (-not (Test-Path -LiteralPath $sd -ErrorAction SilentlyContinue)) { continue }
        foreach ($n in @('EBWebView', 'WebView2', 'StarDesk.exe.WebView2')) {
            $p = Join-Path $sd $n
            if (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue) { $out.Add($p) }
        }
        # 兜底：任何含 Network\Cookies 的子目录
        Get-ChildItem -LiteralPath $sd -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if (Test-Path -LiteralPath (Join-Path $_.FullName 'Network\Cookies') -ErrorAction SilentlyContinue) {
                $out.Add($_.FullName)
            }
        }
    }
    return ,@($out | Select-Object -Unique)
}

function Get-LoginCookies {
    $ck = New-Object System.Collections.Generic.List[string]
    foreach ($d in (Get-WebViewDirs)) {
        foreach ($rel in @('Network\Cookies', 'Cookies')) {
            $p = Join-Path $d $rel
            if (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue) { $ck.Add($p) }
        }
    }
    return ,@($ck)
}

function Save-LoginState {
    $dirs = Get-WebViewDirs
    $cookies = Get-LoginCookies
    if ($cookies.Count -eq 0) { return [ordered]@{ ok = $false; note = '没有找到 WebView2 Cookies（尚未登录）' } }
    $total = 0
    foreach ($c in $cookies) {
        try { $total += (Get-Item -LiteralPath $c).Length } catch { }
    }
    # 空库通常 < 20KB；有真实登录态会明显更大
    if ($total -lt 20480) {
        return [ordered]@{ ok = $false; note = ("Cookies 仅 {0:N0}B，疑似空库（登录后才会变大）" -f $total) }
    }

    try {
        New-Item -ItemType Directory -Force -Path $dest -ErrorAction SilentlyContinue | Out-Null
        $n = 0
        foreach ($d in $dirs) {
            $leaf = Split-Path $d -Leaf
            $t = Join-Path $dest $leaf
            # /E 合并（不删目标多余文件）；Cookies 被占用时 robocopy 会跳过，用 /B 备份模式提高成功率
            & robocopy $d $t /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
            if ($LASTEXITCODE -lt 8) { $n++ }
        }
        if ($n -eq 0) { return [ordered]@{ ok = $false; note = 'robocopy 全部失败（Cookies 被主程序独占？）' } }
        L ("已保存登录态：{0} 个目录，Cookies 共 {1:N0}B -> {2}" -f $n, $total, $dest)
        return [ordered]@{ ok = $true; note = ("已保存 {0} 个目录（{1:N0}B）" -f $n, $total) }
    } catch {
        return [ordered]@{ ok = $false; note = ('保存失败: ' + $_.Exception.Message) }
    }
}

# ---------------------------------------------------------------- 主流程
L ("start; SysDir=$SysDir Watch=$Watch Once=$Once Timeout=${TimeoutMinutes}min")

if ($Once -or -not $Watch) {
    $r = Save-LoginState
    L ("结果: ok={0} note={1}" -f $r.ok, $r.note)
    if ($r.ok) { exit 0 } else { exit 2 }
}

# Watch 模式：等用户 RDP 登录后自动保存
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$tries = 0
while ((Get-Date) -lt $deadline) {
    $tries++
    $r = Save-LoginState
    if ($r.ok) {
        L ("登录态已捕获（第 {0} 次检测）：{1}" -f $tries, $r.note)
        exit 0
    }
    if ($tries % 10 -eq 1) { L ("等待登录…（第 {0} 次）{1}" -f $tries, $r.note) }
    Start-Sleep -Seconds $IntervalSeconds
}

L ("超时（{0} 分钟）仍未检测到登录态" -f $TimeoutMinutes)
exit 2
