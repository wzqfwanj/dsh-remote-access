# 安装：注册「登录自启」（当前用户启动文件夹 + HKCU Run），并立即启动看护进程。
# 说明：本机不是管理员环境时无法写「任务计划程序」，所以用当前用户级自启；
#       看护进程负责「桌面 Web 端口探测 + 本机中继 + SSH 反向隧道」的断线重连。
# 用法：powershell -ExecutionPolicy Bypass -File scripts\install.ps1
[CmdletBinding()]
param()

. "$PSScriptRoot\common.ps1"

$watchdog = Join-Path $PSScriptRoot 'watchdog.ps1'
$supervise = Join-Path $PSScriptRoot 'supervise.cmd'
$template = Join-Path $RepoRoot 'deploy\startup.vbs.template'
if (-not (Test-Path -LiteralPath $template)) { throw "缺少启动器模板：$template" }
if (-not (Test-Path -LiteralPath $supervise)) { throw "缺少看护循环脚本：$supervise" }

# 0) 准备中继密钥（Caddy 端配置的 X-Dsh-Relay-Key 必须与它一致）
$key = Get-RelayKey
Write-DshLog "中继密钥已就绪（runtime\relay-key.txt）；跳板机 Caddy 需配置相同的 X-Dsh-Relay-Key" 'relay.log'

# 1) 生成 VBS 启动器到当前用户「启动」文件夹（启动 supervise.cmd 循环，watchdog 退出后自动重启）
$vbs = (Get-Content -LiteralPath $template -Raw -Encoding UTF8).Replace('__SUPERVISE_CMD__', $supervise)
$startupDir = [Environment]::GetFolderPath('Startup')
$vbsPath = Join-Path $startupDir 'DSH-Web-Remote.vbs'
Set-Content -LiteralPath $vbsPath -Value $vbs -Encoding ASCII
Write-DshLog "已写入登录自启：$vbsPath（通过 supervise.cmd 循环保活）" 'relay.log'

# 2) 额外写 HKCU Run（双保险；watchdog 自身有单实例保护，不会重复运行）
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
try {
    New-Item -Path $runKey -Force | Out-Null
    Set-ItemProperty -Path $runKey -Name 'DSH-Web-Remote' -Value ('wscript.exe "{0}"' -f $vbsPath)
    Write-DshLog "已写入 HKCU Run 自启项 DSH-Web-Remote" 'relay.log'
} catch {
    Write-DshLog "写入 HKCU Run 失败（不影响启动文件夹自启）：$($_.Exception.Message)" 'relay.log'
}

# 3) 立即启动看护循环（wscript 隐藏窗口；用户正常运行时进程独立于终端）
Start-Process -FilePath 'wscript.exe' -ArgumentList ('"{0}"' -f $vbsPath) -WindowStyle Hidden
Write-DshLog "已启动看护循环，等待服务就绪…" 'relay.log'

Start-Sleep -Seconds 15
& (Join-Path $PSScriptRoot 'status.ps1')
