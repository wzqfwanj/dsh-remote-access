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
    # 跳板机端口已被一条没记录 PID 的旧隧道占用：再建一条必然因端口冲突失败，
    # 会变成「每 20 秒重建一次」的抖动，这里直接跳过。
    Write-DshLog "跳板机 $RemotePort 已在监听（隧道由既有进程提供，未记录 PID），跳过重建" 'tunnel.log'
    return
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
# stdout/stderr 都重定向，避免长驻的 ssh 继承调用方管道句柄（否则父脚本会一直等 EOF）
$sshProcess = Start-Process -FilePath 'ssh' -ArgumentList $sshArgs `
    -RedirectStandardOutput $outLog -RedirectStandardError $errLog -WindowStyle Hidden -PassThru
if ($sshProcess) {
    # 记录 PID：无需 CIM 命令行查询也能判断隧道是否存活
    Set-Content -LiteralPath $TunnelPidFile -Value $sshProcess.Id -NoNewline -Encoding ASCII
}

for ($i = 1; $i -le 20; $i++) {
    Start-Sleep -Seconds 1
    # 自己的 ssh 已经退出说明反向转发被占用/失败：跳板机端口可能还由旧隧道占着，
    # 不能再据此判定「就绪」，否则 PID 文件会指向一个死进程，看护将无限重建。
    if ($sshProcess -and $sshProcess.HasExited) { break }
    if (Test-RemoteTunnelPort) {
        Write-DshLog "SSH 反向隧道就绪" 'tunnel.log'
        return
    }
}

# 未就绪：清掉这次失败的 ssh 与 PID 文件，下一轮重新建立
if ($sshProcess -and -not $sshProcess.HasExited) {
    Stop-Process -Id $sshProcess.Id -Force -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $TunnelPidFile -ErrorAction SilentlyContinue
$tail = ''
if (Test-Path -LiteralPath $errLog) {
    $tail = ((Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue | Select-Object -Last 3) -join ' | ')
}
Write-DshLog "SSH 反向隧道未就绪（ssh 已退出或被占用），详见 $errLog：$tail" 'tunnel.log'
