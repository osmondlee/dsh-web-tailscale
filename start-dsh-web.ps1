#requires -Version 7.0
<#
.SYNOPSIS
  一键启动：让手机/平板在任意网络下经 Tailscale 加密内网访问并操控本机 dsh Web UI。
  Agent 仍在本机执行。本脚本不改 dsh 源码、不改桌面版实例行为。

  方案（已实测核对）：
    - dsh web 的 --host 在 0.1.0-rc.6 只接受 127.0.0.1 / 0.0.0.0（webserver schema），
      且 CLI 明确拒绝 --host 0.0.0.0 —— 因此"绑 Tailscale IP"在本版本不可行；
    - 正确做法（henlii/dsh-plugins 文档形态）：用 launcher 的 --patch 叠加层把
      webserver 行整体替换为 0.0.0.0（合法配置值），同时挂载 dsh-web-auth 密码插件：
      非回环 /api 与 WebSocket 一律要密码（HttpOnly cookie），回环（127.0.0.1）免密；
    - 叠加层只被本脚本启动的实例加载（dsh --patch <file> web ...），桌面版/普通
      dsh web 实例不受影响；
    - --trusted-host 填"手机地址栏里敲的地址"（本机 Tailscale IP / MagicDNS 域名），
      精确匹配、可重复；
    - 密码来自环境变量 DSH_WEB_AUTH_PASSWORD（脚本注入子进程），
      token 落盘 DSH_WEB_AUTH_TOKEN_FILE，服务重启不踢登录。

  前置条件：
    1) Tailscale 已安装并登录本机（tailscale ip -4 非空），手机加入同一 tailnet；
    2) 已安装 henlii/dsh-plugins 的 dsh-web-auth（本地路径安装，勿用 npm 同名异包）：
         dsh plugin --profile web add "<dsh-plugins 仓库路径>\plugins\dsh-web-auth"
    3) 访问密码：-NewPassword 生成并写入用户环境变量，或 -Password 传入。

  用法示例：
    pwsh -File start-dsh-web.ps1 -InstallAuth     # 首次：生成叠加层（并校验插件已装）
    pwsh -File start-dsh-web.ps1 -NewPassword     # 生成密码并启动
    pwsh -File start-dsh-web.ps1 -Password 'pw'   # 用指定密码启动（不持久化）
    pwsh -File start-dsh-web.ps1 -Status          # 查看状态
    pwsh -File start-dsh-web.ps1 -Stop            # 停止
#>
[CmdletBinding()]
param(
    [int]$Port = 3080,
    [string]$Password = '',
    [switch]$NewPassword,
    [ValidateSet('auto', 'bundled', 'npx', 'dsh', 'pnpm')]
    [string]$Launcher = 'auto',
    [string[]]$ExtraTrustedHosts = @(),
    [string]$WorkDir = '',
    [string]$LogDir = '',
    [int]$TimeoutSec = 90,
    [switch]$SkipHealthCheck,
    [switch]$Stop,
    [switch]$Status,
    [switch]$InstallAuth
)

$ErrorActionPreference = 'Stop'
if ($Port -lt 0 -or $Port -gt 65535) { throw "非法端口: $Port" }

# ---------- 路径 ----------
$DSH_HOME = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }
$ProfileDir = Join-Path $DSH_HOME 'profiles\web'
if (-not $LogDir) { $LogDir = Join-Path $DSH_HOME 'logs' }
$OutLog = Join-Path $LogDir 'dsh-web.out.log'
$ErrLog = Join-Path $LogDir 'dsh-web.err.log'
$PidFile = Join-Path $LogDir 'dsh-web.pid.json'
$TokenFile = Join-Path $DSH_HOME 'web-auth-tokens.json'
$Overlay = Join-Path $DSH_HOME 'web-remote.patch.yml'
if (-not $WorkDir) { $WorkDir = $HOME }

$OverlayText = @'
# dsh web 远程访问叠加层（仅由远程实例加载：dsh --patch <本文件> web ...）
#
# 1) webserver 行整体替换为 0.0.0.0：0.1.0-rc.6 的 webserver schema 只接受
#    127.0.0.1 | 0.0.0.0，CLI 又明确拒绝 --host 0.0.0.0；此处以配置层覆盖为
#    0.0.0.0，配合 dsh-web-auth 密码墙（下面第 2 条）与防火墙限定 Tailscale
#    网段使用。桌面版/普通 dsh web 实例不加载本文件，不受影响。
# 2) 挂载 dsh-web-auth（henlii/dsh-plugins）：非回环 /api 与 WebSocket 需密码
#    登录（HttpOnly cookie），认证后设置/凭据等特权页在内网可用；回环免密。
#    密码取环境变量 DSH_WEB_AUTH_PASSWORD（由启动脚本注入）。
- id: webserver
  config:
    host: '0.0.0.0'
    port: !!js ctx.webStartup.port ?? 3080

- insert:
    - id: web-auth
      name: 'dsh-web-auth'
      config:
        password: !!js process.env.DSH_WEB_AUTH_PASSWORD
        tokenTtlHours: 12
        tokenFile: !!js process.env.DSH_WEB_AUTH_TOKEN_FILE
'@

function Get-RunningInfo {
    if (Test-Path $PidFile) {
        try { return Get-Content $PidFile -Raw | ConvertFrom-Json } catch { }
    }
    return $null
}
function Get-PortOwner {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return [int]$c.OwningProcess }
    return 0
}
function Test-HttpStatus {
    param([string]$Url, [int]$TimeoutMs = 5000)
    try {
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -SkipHttpErrorCheck `
            -TimeoutSec ([Math]::Max(1, [int]($TimeoutMs / 1000))) -ErrorAction Stop
        return [int]$resp.StatusCode
    } catch {
        if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
        return 0
    }
}

# ---------- -Status ----------
if ($Status) {
    $owner = Get-PortOwner
    if ($owner) {
        $info = Get-RunningInfo
        $src = if ($info -and [int]$info.pid -eq $owner) { '（本脚本启动）' } else { '（非本脚本启动）' }
        "运行中: 端口 $Port 由 PID $owner 监听$src"
        if ($info) {
            "  本机免密: http://127.0.0.1:$Port"
            "  手机访问: http://$($info.host):$Port"
            if ($info.tsDns) { "  手机域名: http://$($info.tsDns):$Port" }
            "  启动于:   $($info.startedAt)"
        }
    } else {
        "未运行: 端口 $Port 无监听。"
    }
    exit 0
}

# ---------- -Stop ----------
if ($Stop) {
    $info = Get-RunningInfo
    if ($info -and $info.pid) {
        Stop-Process -Id ([int]$info.pid) -Force -ErrorAction SilentlyContinue
        "已请求停止 PID $($info.pid)。"
        Start-Sleep -Seconds 2
    }
    $owner = Get-PortOwner
    if ($owner) {
        Write-Warning "端口 $Port 仍被 PID $owner 占用（cmd/npx 包装下子进程可能存活），强制结束…"
        Stop-Process -Id $owner -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path $PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
    'dsh web 已停止。'
    exit 0
}

# ---------- -InstallAuth ----------
if ($InstallAuth) {
    $pkg = Join-Path $ProfileDir 'node_modules\dsh-web-auth\package.json'
    if (-not (Test-Path $pkg)) {
        throw 'profile 中尚未安装 dsh-web-auth。请先按 henlii 文档用本地路径安装（npm 上的同名包是另一个插件，勿用）：dsh plugin --profile web add "<dsh-plugins 仓库路径>\plugins\dsh-web-auth"'
    }
    if (Test-Path $Overlay) {
        "叠加层已存在（未改动）: $Overlay"
    } else {
        Set-Content -Path $Overlay -Value $OverlayText -Encoding utf8
        "已生成远程叠加层: $Overlay"
    }
    '下一步：直接运行本脚本（不带 -InstallAuth）启动远程实例。'
    exit 0
}

# ---------- 密码 ----------
if ($NewPassword) {
    $chars = '23456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz'
    $Password = -join (1..24 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    [Environment]::SetEnvironmentVariable('DSH_WEB_AUTH_PASSWORD', $Password, 'User')
    ''
    "已生成访问密码并写入【用户环境变量】DSH_WEB_AUTH_PASSWORD："
    "    $Password"
    '   （新开的终端自动生效；改密可再次 -NewPassword）'
}
if (-not $Password) { $Password = $env:DSH_WEB_AUTH_PASSWORD }
if (-not $Password) {
    throw '未提供访问密码。用 -NewPassword 生成并持久化，或用 -Password ''...'' 传入，或先设置用户环境变量 DSH_WEB_AUTH_PASSWORD。'
}
$env:DSH_WEB_AUTH_PASSWORD = $Password
# token 持久化文件：插件默认路径是 Linux 路径，Windows 上显式指到 DSH_HOME
[Environment]::SetEnvironmentVariable('DSH_WEB_AUTH_TOKEN_FILE', $TokenFile, 'User')
$env:DSH_WEB_AUTH_TOKEN_FILE = $TokenFile

if (-not (Test-Path $Overlay)) {
    throw "缺少远程叠加层 $Overlay。请先运行: pwsh -File $PSCommandPath -InstallAuth"
}

# ---------- Tailscale ----------
$tsExe = @(
    'C:\Program Files\Tailscale\tailscale.exe'
    (Get-Command tailscale.exe -ErrorAction SilentlyContinue).Source
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique -First 1
if (-not $tsExe) {
    throw '未找到 tailscale.exe。请先安装并登录：winget install tailscale.tailscale；tailscale up'
}
$tsIp = (& $tsExe ip -4 2>$null | Select-Object -First 1)
if (-not $tsIp) {
    throw 'Tailscale 未登录或未在线（tailscale ip -4 为空）。请运行: tailscale up 完成登录。'
}
$tsDns = ''
try {
    $st = (& $tsExe status --json 2>$null | ConvertFrom-Json)
    if ($st.Self.DNSName) { $tsDns = ($st.Self.DNSName -replace '\.$', '') }
} catch { }
"Tailscale: IP=$tsIp" + $(if ($tsDns) { "  域名=$tsDns" } else { '' })

# ---------- 端口检查 ----------
$owner = Get-PortOwner
if ($owner) {
    $info = Get-RunningInfo
    if ($info -and $info.pid -and ([int]$info.pid -eq $owner) -and (Get-Process -Id $owner -ErrorAction SilentlyContinue)) {
        "dsh web 已在运行（PID $owner，端口 $Port）。URL: $($info.url)"
        "停止: pwsh -File $PSCommandPath -Stop"
        exit 0
    }
    throw "端口 $Port 已被 PID $owner 占用（非本脚本实例）。请先关闭占用进程，或用 -Port 3081 换端口。"
}

# ---------- 启动命令组装（dsh 启动器 flag 在前；应用 flag 在 web 之后） ----------
$qOverlay = '"' + $Overlay + '"'
$dshArgs = @('web', '--patch', $qOverlay, '--port', "$Port")
$trusted = @($tsIp)
if ($tsDns) { $trusted += $tsDns }
$trusted += $ExtraTrustedHosts
$trusted = $trusted | Select-Object -Unique
foreach ($t in $trusted) { $dshArgs += @('--trusted-host', $t) }

$eacRoot = Join-Path $env:LOCALAPPDATA 'Programs\Deepseek Harness EAC'
$bundledNode = Join-Path $eacRoot 'resources\node\node.exe'
$bundledBin = Join-Path $eacRoot 'resources\app\node_modules\@deepseek-ai\dsh\lib\bin.js'

$start = $null
if ($Launcher -in @('bundled', 'auto')) {
    if ((Test-Path $bundledNode) -and (Test-Path $bundledBin)) {
        # 桌面版自带 node + 自带 dsh（版本与桌面版一致），最稳
        $start = @{ Exe = $bundledNode; Args = @('"' + $bundledBin + '"') + $dshArgs; ViaCmd = $false }
    } elseif ($Launcher -eq 'bundled') {
        throw "未找到桌面版自带运行环境: $bundledNode"
    }
}
if (-not $start -and ($Launcher -in @('npx', 'dsh', 'pnpm', 'auto'))) {
    $candidates = @()
    if ($Launcher -in @('npx', 'auto')) { $candidates += 'npx' }
    if ($Launcher -in @('dsh', 'auto')) { $candidates += 'dsh' }
    if ($Launcher -in @('pnpm', 'auto')) { $candidates += 'pnpm' }
    foreach ($name in $candidates) {
        if (Get-Command $name -ErrorAction SilentlyContinue) {
            $line = switch ($name) {
                'npx' { "npx --yes @deepseek-ai/dsh " + ($dshArgs -join ' ') }
                'dsh' { "dsh " + ($dshArgs -join ' ') }
                'pnpm' { "pnpm dlx @deepseek-ai/dsh " + ($dshArgs -join ' ') }
            }
            $start = @{ Exe = 'cmd.exe'; Args = @('/d', '/s', '/c', $line); ViaCmd = $true }
            break
        }
    }
}
if (-not $start) {
    throw '找不到可用启动器（npx/dsh/pnpm 均不在 PATH，且未找到桌面版自带 node）。请安装 Node.js 22+ 或 pnpm 后重试。'
}

# ---------- 启动 ----------
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
"$(Get-Date -Format o) 启动: $($start.Exe) $($start.Args -join ' ')" | Add-Content -Path $OutLog -Encoding utf8
$proc = Start-Process -FilePath $start.Exe -ArgumentList $start.Args `
    -WorkingDirectory $WorkDir -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog `
    -WindowStyle Hidden -PassThru
$loopUrl = "http://127.0.0.1:$Port"
$tsUrl = "http://${tsIp}:$Port"
@{ pid = $proc.Id; port = $Port; host = $tsIp; tsDns = $tsDns; url = $tsUrl; startedAt = (Get-Date -Format o) } |
    ConvertTo-Json | Set-Content -Path $PidFile -Encoding utf8
"已启动 PID $($proc.Id)。本机免密地址 $loopUrl" + $(if ($tsDns) { "；手机域名 http://${tsDns}:$Port" } else { '' })

# ---------- 健康检查 ----------
if (-not $SkipHealthCheck) {
    "等待服务就绪（最多 ${TimeoutSec}s）…"
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $proc.Refresh()
        if ($proc.HasExited) { break }
        if ((Test-HttpStatus $loopUrl) -eq 200) { $ready = $true; break }
    }
    if (-not $ready) {
        Write-Warning '健康检查未通过。'
        if (Test-Path $ErrLog) { '错误日志尾部:'; Get-Content $ErrLog -Tail 15 }
        exit 1
    }
    "页面 OK: GET $loopUrl -> 200"
    $authStatus = Test-HttpStatus "$tsUrl/api/auth/status"
    switch ($authStatus) {
        401 { '认证墙 OK: /api/auth/status -> 401（非回环未登录被拒；dsh-web-auth 已生效）' }
        200 { Write-Warning '/api/auth/status -> 200：非回环请求被放行，插件可能未生效，请检查叠加层。' }
        503 { throw 'dsh-web-auth 已挂载但未配置密码（503）。请用 -NewPassword / -Password 设置后重启。' }
        404 { Write-Warning '/api/auth/status -> 404：dsh-web-auth 未挂载。请确认已安装插件且叠加层存在（-InstallAuth）。' }
        default { Write-Warning "/api/auth/status -> $authStatus（异常状态，请查日志）" }
    }
}

# ---------- 汇总 ----------
''
'==== dsh web 远程访问已就绪 ===='
"本机免密:   $loopUrl"
"手机访问:   $tsUrl" + $(if ($tsDns) { "  或  http://${tsDns}:$Port" } else { '' })
"访问密码:   " + $(if ($NewPassword) { '见上方输出（已持久化到用户环境变量 DSH_WEB_AUTH_PASSWORD）' }
    elseif ($Password) { '本次传入（未持久化）' } else { '来自环境变量 DSH_WEB_AUTH_PASSWORD' })
"日志:       $OutLog  /  $ErrLog"
"停止:       pwsh -File $PSCommandPath -Stop"
''
'说明: 实例监听 0.0.0.0（叠加层注入），但非回环 /api 与 WebSocket 全部在密码墙之后；'
'      手机打开地址会先看到"访问需要密码"登录卡片，登录后即可操控本机 dsh。'

$fw = Get-NetFirewallRule -DisplayName 'dsh web (Tailscale)*' -ErrorAction SilentlyContinue
if (-not $fw) {
    ''
    '提示: 未发现入站防火墙放行规则。建议用【管理员】PowerShell 执行（仅对 Tailscale 网段 100.64.0.0/10 开放本端口，局域网设备不可达）:'
    "  New-NetFirewallRule -DisplayName 'dsh web (Tailscale)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress 100.64.0.0/10"
}
