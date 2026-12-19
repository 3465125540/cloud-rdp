<#
.SYNOPSIS
  从本机（有真实桌面、已登录 StarDesk 的机器）提取登录态，打包成可迁移的 zip。

.DESCRIPTION
  ★ 为什么是「token」而不是「cookie」（2026-12-04 实测）：
    1. StarDesk 的登录态真正起作用的是
         C:\ProgramData\StarDesk\user_info.ini 里的 `token=`（JWT，约 695 字符）。
       主程序启动时读它 → sendReqAutoLogin → 日志出现
         `is_login_success:1` / `bAutoLoginSuccess:1`
       即自动登录成功，**不需要再收验证码**。
    2. WebView2 的 Cookies 目录在本机根本没生成（界面是 Qt 原生窗口 + 内嵌
       WebView2，但登录走 IPC/私有协议，不落 Cookie 库）。
       所以别去找 Cookies，找 token。
    3. `remote_assist_code.ini` 里的 `code`（固定密码）是 **DPAPI 密文**，
       密钥绑「机器 + 账户」，**跨机解不开**；目标机启动时会自己重新生成。
       能跨机带过去的只有：deviceId / token / userId / 数字 id。

  提取内容（4 处，缺一不可）：
    · C:\ProgramData\StarDesk\user_info.ini        ← token / deviceId / userId（核心）
    · C:\ProgramData\StarDesk\cache\config_<userId>.json ← DPAPI entropy 对照表（2.0.1 才有，固定密码靠它）
    · （remote_assist_code.ini 只读出来展示：id 是 8 位十六进制内部码，不是界面上的设备 ID）
    · C:\ProgramData\StarDesk\config.ini / user_setting.ini / channel_data.json
    · %LOCALAPPDATA%\StarDesk\setting_<userId>.ini  ← 登录态标记

.PARAMETER OutZip
  输出 zip 路径，默认 <桌面>\stardesk-login.zip

.EXAMPLE
  .\export-stardesk-login.ps1
  .\export-stardesk-login.ps1 -OutZip D:\a\_temp\stardesk-login.zip
#>
[CmdletBinding()]
param(
    [string]$OutZip = $(Join-Path ([Environment]::GetFolderPath('Desktop')) 'stardesk-login.zip'),
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
function Say([string]$m) { if (-not $Quiet) { Write-Host "[export] $m" } }

$pd = Join-Path $env:ProgramData 'StarDesk'
if (-not (Test-Path -LiteralPath $pd)) {
    Write-Host "[export] 找不到 $pd —— StarDesk 没装或没运行过" -ForegroundColor Red
    exit 3
}

# ---- 1. 校验登录态 ----
$ui = Join-Path $pd 'user_info.ini'
if (-not (Test-Path -LiteralPath $ui)) { Write-Host '[export] 缺 user_info.ini（从未登录）' -ForegroundColor Red; exit 2 }

$token = ''; $deviceId = ''; $userId = ''
foreach ($ln in (Get-Content -LiteralPath $ui -Encoding UTF8 -ErrorAction SilentlyContinue)) {
    $s = ([string]$ln).Trim()
    if ($s -match '^token=(.+)$')    { $token    = $Matches[1].Trim() }
    if ($s -match '^deviceId=(.+)$') { $deviceId = $Matches[1].Trim() }
    if ($s -match '^userId=(.+)$')   { $userId   = $Matches[1].Trim() }
}
if (-not $token) {
    Write-Host '[export] user_info.ini 里没有 token —— 还没登录成功' -ForegroundColor Red
    Write-Host '         先在界面里点 Continue with Email → 收验证码 → 登录，再跑本脚本。' -ForegroundColor Yellow
    exit 2
}
Say ("token 长度 = {0}" -f $token.Length)
Say ("deviceId   = {0}" -f $deviceId)
Say ("userId     = {0}" -f $userId)

# JWT 里能读到签发时间，用来判断新旧
try {
    $p = $token.Split('.')[1].Replace('-','+').Replace('_','/')
    while ($p.Length % 4) { $p += '=' }
    $j = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
    $iat = [DateTimeOffset]::FromUnixTimeSeconds([int64]$j.iat).ToLocalTime()
    Say ("签发时间   = {0}" -f $iat.ToString('yyyy-MM-dd HH:mm:ss'))
    Say ("client_id  = {0}" -f $j.client_id)
} catch { }

# ---- 2. 数字设备 ID ----
$ac = Join-Path $pd 'remote_assist_code.ini'
$hexCode = ''
if (Test-Path -LiteralPath $ac) {
    $sect = ''
    foreach ($ln in (Get-Content -LiteralPath $ac -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        $s = ([string]$ln).Trim()
        if ($s -match '^\[(.+)\]$') { $sect = $Matches[1]; continue }
        if ($s -match '^id=(.+)$')  { $hexCode = $Matches[1].Trim().ToUpper() }
    }
    Say ("内部码(id) = {0}（section={1}；不是界面设备 ID）" -f $hexCode, $sect)
}

# ---- 3. 打包 ----
$stage = Join-Path ([System.IO.Path]::GetTempPath()) ('sdlogin-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stage | Out-Null

try {
    # /MAX:256KB：LocalAppData 里有一张 862KB 的运营图片，与登录无关；去掉后整包只有几 KB，
    #           才能塞进 GitHub Secret（上限 48KB）让工作流每次开机自动投放。
    $d1 = Join-Path $stage 'ProgramData_StarDesk'
    New-Item -ItemType Directory -Force -Path $d1 | Out-Null
    & robocopy $pd $d1 /E /R:1 /W:1 /MAX:262144 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
    Say ("ProgramData 复制 rc=" + $LASTEXITCODE)

    $la = Join-Path $env:LOCALAPPDATA 'StarDesk'
    if (Test-Path -LiteralPath $la) {
        $d2 = Join-Path $stage 'LocalAppData_StarDesk'
        New-Item -ItemType Directory -Force -Path $d2 | Out-Null
        & robocopy $la $d2 /E /R:1 /W:1 /MAX:262144 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
        Say ("LocalAppData 复制 rc=" + $LASTEXITCODE)
    }

    # 附带一份人读摘要，方便排查
    @(
        "StarDesk 登录态导出"
        ""
        "  导出时间   : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        "  导出机器   : $env:COMPUTERNAME"
        "  deviceId   : $deviceId"
        "  内部码(id) : $hexCode（十六进制，不是界面上的设备 ID）"
        "  userId     : $userId"
        "  token 长度 : $($token.Length)"
        ""
        "  还原方法：解压后把 ProgramData_StarDesk\* 覆盖到目标机 C:\ProgramData\StarDesk\"
        "            把 LocalAppData_StarDesk\* 覆盖到目标机 %LOCALAPPDATA%\StarDesk\"
        "            **必须在主程序启动前**覆盖；还原脚本会跳过 remote_assist_code.ini（各机器用自己的协助码）"
        ""
        "  注意：remote_assist_code.ini 里的 code 是 DPAPI 密文，跨机无效，"
        "        目标机会自己重新生成；能跨机带过去的是 token / deviceId。"
    ) | Out-File -LiteralPath (Join-Path $stage 'README.txt') -Encoding UTF8

    $dir = Split-Path $OutZip -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Remove-Item -LiteralPath $OutZip -Force -ErrorAction SilentlyContinue
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $OutZip -Force -ErrorAction Stop
    $sz = (Get-Item -LiteralPath $OutZip).Length
    Say ("已生成 {0}（{1:N0} B）" -f $OutZip, $sz)

    Write-Host ""
    Write-Host "==========================================" -ForegroundColor Green
    Write-Host "  StarDesk 登录态已导出" -ForegroundColor Cyan
    Write-Host "  内部码(id) : $hexCode（十六进制；界面设备 ID 不落盘）" -ForegroundColor Yellow
    Write-Host "  deviceId   : $deviceId" -ForegroundColor DarkGray
    Write-Host "  userId     : $userId" -ForegroundColor DarkGray
    Write-Host "  包         : $OutZip" -ForegroundColor Yellow
    Write-Host "==========================================" -ForegroundColor Green
    Write-Host ""
    exit 0
} catch {
    Write-Host ("[export] 打包失败: " + $_.Exception.Message) -ForegroundColor Red
    exit 1
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
}
