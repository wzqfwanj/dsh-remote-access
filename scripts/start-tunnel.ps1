# 建立/修复到跳板机的 SSH 反向隧道：跳板机 127.0.0.1:$RemotePort → 本机 127.0.0.1:$LocalPort
# 用法：powershell -ExecutionPolicy Bypass -File scripts\start-tunnel.ps1
[CmdletBinding()]
param()

. "$PSScriptRoot\common.ps1"

$existing = @(Get-TunnelProcesses)
if ($existing.Count -gt 0) {
    if (Test-RemoteTunnelPort) {
        Write-DshLog "SSH 反向隧道正常（$SshHost 127.0.0.1:$RemotePort → 本机 127.0.0.1:$LocalPort）" 'tunnel.log'
        return
    }
    Write-DshLog "隧道进程存在但跳板机端口未监听，重建" 'tunnel.log'
    [void](Stop-TunnelProcesses)
    Start-Sleep -Seconds 2
} elseif (Test-RemoteTunnelPort) {
    # 跳板机端口已被一条没记录 PID 的旧隧道占用，而且经隧道真的能拿到 200：
    # 说明它仍可用，再建一条只会端口冲突，跳过。
    Write-DshLog "跳板机 $RemotePort 已被既有隧道提供访问（未记录 PID），跳过重建" 'tunnel.log'
    return
}

# 端口可能被「客户端已死」的旧 sshd 会话占着（探测不到 200）：先释放，否则 -R 启动必然失败
if (-not (Test-RemoteTunnelPort)) {
    if (Clear-StaleRemoteTunnel) {
        Write-DshLog "清理了跳板机上残留的旧隧道会话（端口未响应，客户端已退出）" 'tunnel.log'
    }
}

# 先确认跳板机可达，避免无意义重试刷日志
& ssh -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR $SshHost "true" 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-DshLog "跳板机 $SshHost 连接失败，稍后重试（检查 ~/.ssh/config 与密钥）" 'tunnel.log'
    return
}

$errLog = Join-Path $LogDir 'tunnel.err.log'
if ((Test-Path -LiteralPath $errLog) -and ((Get-Item -LiteralPath $errLog).Length -gt 2MB)) {
    Move-Item -LiteralPath $errLog -Destination "$errLog.old" -Force -ErrorAction SilentlyContinue
}

$sshArgs = @(
    '-N',
    '-o', 'BatchMode=yes',
    '-o', 'ExitOnForwardFailure=yes',
    '-o', 'ConnectTimeout=15',
    '-o', 'ServerAliveInterval=15',
    '-o', 'ServerAliveCountMax=3',
    '-o', 'LogLevel=ERROR',
    '-R', "127.0.0.1:$RemotePort`:127.0.0.1:$LocalPort",
    $SshHost
)

Write-DshLog "建立 SSH 反向隧道：$SshHost 127.0.0.1:$RemotePort → 本机 127.0.0.1:$LocalPort" 'tunnel.log'
$outLog = Join-Path $LogDir 'tunnel.out.log'
# 用 cmd 的 `start /b` 把 ssh 放到后台并重定向到文件：
# `Start-Process -RedirectStandardOutput` 会让 PowerShell 进程在退出前一直等子进程
# 结束（长驻 ssh 就永远不结束），手动执行 start-tunnel 会看起来「卡住」。
$argLine = ($sshArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
$cmdLine = 'start "" /b ssh ' + $argLine + ' >> "' + $outLog + '" 2>> "' + $errLog + '"'
Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $cmdLine -WindowStyle Hidden | Out-Null

# 记录 PID：无需 CIM 命令行查询也能判断隧道是否存活（`start` 拿不到子进程 PID，按命令行匹配）
$sshPid = 0
for ($i = 1; $i -le 10; $i++) {
    Start-Sleep -Milliseconds 300
    $found = @(Get-TunnelProcesses)
    if ($found.Count -gt 0) {
        $sshPid = [int]$found[0].ProcessId
        Set-Content -LiteralPath $TunnelPidFile -Value $sshPid -NoNewline -Encoding ASCII
        break
    }
}

for ($i = 1; $i -le 20; $i++) {
    Start-Sleep -Seconds 1
    # 自己的 ssh 已经退出说明反向转发被占用/失败：跳板机端口可能还由旧隧道占着，
    # 不能再据此判定「就绪」，否则 PID 文件会指向一个死进程，看护将无限重建。
    if ($sshPid -gt 0 -and -not (Get-Process -Id $sshPid -ErrorAction SilentlyContinue)) { break }
    if (Test-RemoteTunnelPort) {
        Write-DshLog "SSH 反向隧道就绪" 'tunnel.log'
        return
    }
}

# 未就绪：清掉这次失败的 ssh 与 PID 文件，下一轮重新建立
foreach ($proc in @(Get-TunnelProcesses)) {
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $TunnelPidFile -ErrorAction SilentlyContinue
$tail = ''
if (Test-Path -LiteralPath $errLog) {
    $tail = ((Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue | Select-Object -Last 3) -join ' | ')
}
Write-DshLog "SSH 反向隧道未就绪（ssh 已退出或被占用），详见 $errLog：$tail" 'tunnel.log'
