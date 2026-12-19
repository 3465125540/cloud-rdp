<#
.SYNOPSIS
  把 export-stardesk-login.ps1 导出的登录态包还原到本机（云机）。

.DESCRIPTION
  ★ 顺序铁律（违反必失败）：
      1. 先停 StarDesk 主程序 / Server / Healthd / msedgewebview2
         （运行中 ini 与 Cookies 被独占，robocopy 会 rc>=8）
      2. 再覆盖 ProgramData\StarDesk 与 LocalAppData\StarDesk
      3. 最后才重启服务 / 拉起主程序
    所以本脚本**不能在主程序运行时调用**；0c1 里必须在 Start-StarDeskInteractive 之前。

  ★ 还原后会发生什么（2026-12-04 实测）：
    · user_info.ini 的 token 保留 → 主程序启动后
        is_login_success:1 / bAutoLoginSuccess:1 → **免验证码自动登录**
    · remote_assist_code.ini 被服务**整体重写**：id 与 code 都变新
        （code 是 DPAPI 密文，密钥绑机器，跨机解不开 → 服务自行重新生成）
      → 数字设备 ID 会换成目标机自己的，固定密码也要重新写
      → 这两件事由 install-stardesk.ps1 在还原之后负责（它会重写 customize_code）

.PARAMETER Zip
  登录态包路径。

.EXAMPLE
  .\restore-stardesk-login.ps1 -Zip D:\cloudrdp-sys\_state\stardesk-login.zip
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Zip,
    [string]$SysDir = $(if ($env:CLOUDRDP_SYS_DIR) { [string]$env:CLOUDRDP_SYS_DIR }
                          elseif (Test-Path 'D:\') { 'D:\cloudrdp-sys' } else { 'C:\cloudrdp-sys' }),
    [switch]$KeepProcesses,
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
$logDir = Join-Path $SysDir '_state'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir 'stardesk-restore.log'

function L([string]$m) {
    $line = "{0} {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
    try { $line | Out-File -LiteralPath $log -Append -Encoding utf8 } catch { }
    if (-not $Quiet) { Write-Host "[restore] $m" }
}

L ("start; Zip=$Zip KeepProcesses=$KeepProcesses")

if (-not (Test-Path -LiteralPath $Zip)) { L "包不存在: $Zip"; exit 3 }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('sdrestore-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    try {
        Expand-Archive -LiteralPath $Zip -DestinationPath $tmp -Force -ErrorAction Stop
        L '解压 OK'
    } catch {
        L ('解压失败: ' + $_.Exception.Message)
        exit 4
    }

    # ---- 1. 停进程 ----
    if (-not $KeepProcesses) {
        foreach ($n in @('StarDesk', 'StarDeskServer', 'StarDeskHealthd', 'msedgewebview2')) {
            Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
                try { $_.Kill(); L ("  停止 {0} pid={1}" -f $_.ProcessName, $_.Id) } catch { }
            }
        }
        Start-Sleep -Seconds 3
    } else {
        L '  已跳过停进程（KeepProcesses）—— 文件可能被占用'
    }

    # ---- 2. 覆盖 ----
    $ok = 0
    $src1 = Join-Path $tmp 'ProgramData_StarDesk'
    if (Test-Path -LiteralPath $src1) {
        $dst1 = Join-Path $env:ProgramData 'StarDesk'
        New-Item -ItemType Directory -Force -Path $dst1 -ErrorAction SilentlyContinue | Out-Null
        # ★ 不带 remote_assist_code.ini：那是「这台机器自己的」远程协助码（id / 临时码 / 固定密码）。
        #   搬过去会让云机和导出机共用同一个协助码身份（连接会撞车）。
        #   云机必须自己生成 id —— 新 id 的 entropy 会由服务端下发、客户端登录后缓存，
        #   随后 install-stardesk.ps1 用它写固定密码。
        #   带过去的只有：user_info.ini（token / deviceId / userId）、config.ini（uuid）、cache\（entropy 表）。
        & robocopy $src1 $dst1 /E /R:2 /W:1 /XF remote_assist_code.ini /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
        L ("ProgramData 还原 rc=" + $LASTEXITCODE)
        if ($LASTEXITCODE -lt 8) { $ok++ }
    }

    $src2 = Join-Path $tmp 'LocalAppData_StarDesk'
    if (Test-Path -LiteralPath $src2) {
        # 云机主程序跑在 SYSTEM 会话时，用户级目录在 systemprofile 下；两处都铺
        $targets = @()
        if ($env:LOCALAPPDATA) { $targets += (Join-Path $env:LOCALAPPDATA 'StarDesk') }
        $targets += "$env:SystemDrive\Windows\system32\config\systemprofile\AppData\Local\StarDesk"
        foreach ($dst2 in ($targets | Select-Object -Unique)) {
            try {
                New-Item -ItemType Directory -Force -Path $dst2 -ErrorAction SilentlyContinue | Out-Null
                & robocopy $src2 $dst2 /E /R:2 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
                L ("LocalAppData -> $dst2 rc=" + $LASTEXITCODE)
                if ($LASTEXITCODE -lt 8) { $ok++ }
            } catch { L ("  $dst2 失败: " + $_.Exception.Message) }
        }
    }

    # ---- 3. 校验 token ----
    $ui = Join-Path (Join-Path $env:ProgramData 'StarDesk') 'user_info.ini'
    $hasToken = $false; $numId = ''
    if (Test-Path -LiteralPath $ui) {
        foreach ($ln in (Get-Content -LiteralPath $ui -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($ln -match '^token=\S') { $hasToken = $true }
        }
    }
    $ac = Join-Path (Join-Path $env:ProgramData 'StarDesk') 'remote_assist_code.ini'
    if (Test-Path -LiteralPath $ac) {
        foreach ($ln in (Get-Content -LiteralPath $ac -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($ln -match '^id=(.+)$') { $numId = $Matches[1].Trim() }
        }
    }
    L ("还原后：token={0} 数字ID={1}" -f $hasToken, $numId)
    if (-not $hasToken) {
        L '⚠ 没有 token —— 登录态没带过来，目标机仍需重新登录'
        exit 2
    }

    L '完成。接下来由调用方重启服务并拉起主程序（主程序会读 token 自动登录）'
    exit 0
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
