# 共用函数：加载配置、日志、端口/隧道检测。
# 所有脚本通过 ` . "$PSScriptRoot\common.ps1" ` 引入（点源，变量与函数落在调用方作用域）。

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Path $PSScriptRoot -Parent
$ConfigPath = Join-Path $RepoRoot 'config.local.ps1'
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "缺少 config.local.ps1。请先复制 config.example.ps1 为 config.local.ps1 并按实际环境填写。"
}
. $ConfigPath

$LogDir = Join-Path $RepoRoot 'logs'
$RuntimeDir = Join-Path $RepoRoot 'runtime'
New-Item -ItemType Directory -Force -Path $LogDir, $RuntimeDir | Out-Null

$RelayScript = Join-Path $RepoRoot 'plugin\relay\relay.py'
$RelayKeyFile = Join-Path $RuntimeDir 'relay-key.txt'
$DesktopPortFile = Join-Path $RuntimeDir 'desktop-web-port.txt'
$TunnelPidFile = Join-Path $RuntimeDir 'tunnel.pid'

function Write-DshLog {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$File = 'watchdog.log'
    )
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath (Join-Path $LogDir $File) -Value $line -Encoding UTF8
    Write-Host $line
}

function Test-PortListening {
    # 用一次 TCP 连接探测端口（不依赖 WMI/CIM）。
    # 注意：Get-NetTCPConnection 在部分机器/上下文里会「拒绝访问」并静默返回空，
    # 会让看护逻辑误判端口未监听，从而反复重启中继与隧道。
    param(
        [Parameter(Mandatory = $true)][int]$Port,
        [string]$Address = '127.0.0.1',
        [int]$TimeoutMs = 800
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($Address, $Port)
        if (-not $task.Wait($TimeoutMs)) { return $false }
        return [bool]$client.Connected
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-PythonExe {
    # 返回可用的 Python 解释器（配置里的 $PythonExe 优先，其次 PATH 上的 python）
    if ($PythonExe) {
        $cmd = Get-Command $PythonExe -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    $fallback = Get-Command python -ErrorAction SilentlyContinue
    if ($fallback) { return $fallback.Source }
    throw "找不到 Python。请安装 Python 3.9+ 并加入 PATH，或在 config.local.ps1 里设置 `$PythonExe。"
}

function Get-RelayKey {
    # 读取中继密钥（与跳板机 Caddy 的 X-Dsh-Relay-Key 一致）；缺失时生成
    if (Test-Path -LiteralPath $RelayKeyFile) {
        $value = (Get-Content -LiteralPath $RelayKeyFile -Raw -ErrorAction SilentlyContinue).Trim()
        if ($value) { return $value }
    }
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'.ToCharArray()
    $value = -join (1..40 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    Set-Content -LiteralPath $RelayKeyFile -Value $value -NoNewline -Encoding ASCII
    return $value
}

function Get-RelayProcesses {
    # 监听中继端口的进程即本项目的中继（用 netstat 解析，避免 CIM 被拒绝访问）
    $pattern = ':{0}\s+\S+\s+LISTENING\s+(\d+)' -f $LocalPort
    $ids = @(netstat -ano -p tcp | ForEach-Object {
        if ($_ -match $pattern) { [int]$Matches[1] }
    } | Sort-Object -Unique)
    return @($ids | ForEach-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
}

function Get-DesktopWebPort {
    # 读取 DSH 桌面进程 Web GUI 端口（由 get-dsh-web-port.ps1 探测写入）
    if (-not (Test-Path -LiteralPath $DesktopPortFile)) { return $null }
    $text = (Get-Content -LiteralPath $DesktopPortFile -Raw -ErrorAction SilentlyContinue).Trim()
    if ($text -match '^\d+$') { return [int]$text }
    return $null
}

function Get-TunnelPid {
    # 隧道进程 PID（start-tunnel.ps1 写入）；CIM 命令行查询不可用时也能判断隧道是否存活
    if (-not (Test-Path -LiteralPath $TunnelPidFile)) { return $null }
    $text = (Get-Content -LiteralPath $TunnelPidFile -Raw -ErrorAction SilentlyContinue).Trim()
    if ($text -match '^\d+$') { return [int]$text }
    return $null
}

function Get-TunnelProcesses {
    # 找到本项目的 SSH 反向隧道进程（优先 PID 文件，其次按 -R 转发参数匹配）。
    # 统一返回带 ProcessId 的对象：Stop-TunnelProcesses 等调用方都按它取号，
    # 混用 System.Diagnostics.Process（只有 Id）会让 Stop-Process 收到 $null。
    $tunnelPid = Get-TunnelPid
    if ($tunnelPid) {
        $proc = Get-Process -Id $tunnelPid -ErrorAction SilentlyContinue
        if ($proc -and $proc.ProcessName -eq 'ssh') {
            return @([pscustomobject]@{ ProcessId = $proc.Id; Name = $proc.ProcessName })
        }
        Remove-Item -LiteralPath $TunnelPidFile -ErrorAction SilentlyContinue
    }
    $needleNoSpace = "127.0.0.1:$RemotePort`:127.0.0.1:$LocalPort"
    Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.CommandLine -and
            $_.CommandLine.Contains($needleNoSpace) -and
            $_.CommandLine.Contains($SshHost)
        }
}

function Test-RemoteTunnelPort {
    # 端到端探测：从跳板机经隧道请求一次本机中继（带 X-Dsh-Relay-Key），返回 200 才算可用。
    # 只查 `ss` 端口的旧实现会把「ssh 客户端已死、sshd 仍占着端口」误判为正常，
    # 于是看护永远不重建，站点一直 502。
    # 远端命令作为单个参数交给 ssh（内层用单引号），不要用管道喂 stdin：
    # PowerShell 管道补的 CR 会拼进 URL，且留给 ssh 的 stdin 会让调用方等到超时。
    $key = Get-RelayKey
    $probe = "curl -s -o /dev/null -w '%{http_code}' --max-time 8 " +
        "-H 'X-Dsh-Relay-Key: $key' http://127.0.0.1:$RemotePort/"
    try {
        $out = & ssh -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR $SshHost $probe 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        return (($out -join '') -match '200')
    } catch {
        return $false
    }
}

function Clear-StaleRemoteTunnel {
    # 跳板机端口被一条「客户端已死」的旧 sshd 会话占着时，杀掉它释放端口，
    # 否则新建的 ssh -R 必然因端口占用而启动失败。
    $command = 'pid=$(ss -lntp 2>/dev/null | grep ' + "':$RemotePort '" +
        ' | grep -o ' + "'pid=[0-9]*'" + ' | head -n1 | cut -d= -f2); ' +
        'if [ -n "$pid" ]; then kill -9 "$pid" && echo killed:$pid; else echo none; fi'
    try {
        $out = & ssh -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR $SshHost $command 2>&1
        return (($out -join ' ') -match 'killed:')
    } catch {
        return $false
    }
}

function Stop-TunnelProcesses {
    $procs = @(Get-TunnelProcesses)
    foreach ($p in $procs) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $TunnelPidFile -ErrorAction SilentlyContinue
    return $procs.Count
}

function Stop-RelayProcesses {
    $procs = @(Get-RelayProcesses)
    foreach ($p in $procs) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    return $procs.Count
}
