# pua 技能安装器（Windows / PowerShell 5.1+）
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File install-pua.ps1          # 交互菜单
#   powershell -ExecutionPolicy Bypass -File install-pua.ps1 install  # 安装 / 补装
#   powershell -ExecutionPolicy Bypass -File install-pua.ps1 upgrade  # 从 GitHub 拉最新后刷新
#   powershell -ExecutionPolicy Bypass -File install-pua.ps1 uninstall
#   powershell -ExecutionPolicy Bypass -File install-pua.ps1 status
#
# 参数：
#   -Agents claude-code,codex   指定 agent（all / detected / 逗号列表）
#   -Yes                        全部用默认值，不交互
#   -Force                      已装的也重装一遍
#   -Purge                      卸载时连 ~\.agents\skills\pua* 与本地源码一起删
#   -Source <dir>               指定本地 pua 仓库根目录（跳过下载）
#   -Archive <url>              指定 zip 分发包地址
#
# 技能源头统一放在 %USERPROFILE%\.agents\skills，用目录联接（Junction）分发到
# 各 agent 的 skills 目录，不需要管理员权限。

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Action = '',
    [string]$Agents = '',
    [switch]$Yes,
    [switch]$Force,
    [switch]$Purge,
    [string]$Source = '',
    [string]$Archive = 'https://github.com/tanweai/pua/archive/refs/heads/main.zip'
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 基础配置
# 统一按当前系统分隔符拼路径：Windows 用 `\`，其它系统自动转成 `/`（方便跨平台自测）
function Join-Sub {
    param([string]$Base, [string]$Rel)
    $p = $Base
    foreach ($seg in ($Rel -split '[\\/]+')) {
        if ($seg) { $p = Join-Path $p $seg }
    }
    return $p
}

$script:HomeDir = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$script:PuaSrc = if ($Source) { $Source } else { Join-Sub $script:HomeDir '.local\share\pua-src\pua-main' }
$script:Archive = $Archive
$script:Shared = Join-Sub $script:HomeDir '.agents\skills'
$script:StateDir = Join-Sub $script:HomeDir '.local\state\pua'
$script:StateFile = Join-Sub $script:StateDir 'state.env'

$script:Selected = @()

$script:Registry = @(
    [pscustomobject]@{ Id = 'claude-code'; Label = 'Claude Code';     Detect = '.claude';         Mode = 'plugin（/pua:* 命令 + hooks + subagent）' },
    [pscustomobject]@{ Id = 'codex';       Label = 'Codex';           Detect = '.codex';          Mode = '共享目录直读 + /prompts:pua' },
    [pscustomobject]@{ Id = 'opencode';    Label = 'opencode';        Detect = '.config\opencode'; Mode = '软链到 skills + /pua 命令（不读共享目录）' },
    [pscustomobject]@{ Id = 'pi';          Label = 'pi';              Detect = '.pi';             Mode = '共享目录直读 + pi 扩展' },
    [pscustomobject]@{ Id = 'omp';         Label = 'OMP (Oh My Pi)';  Detect = '.omp';            Mode = '共享目录直读 + pi 兼容扩展' },
    [pscustomobject]@{ Id = 'minimax';     Label = 'MiniMax Code';    Detect = '.minimax';        Mode = '共享目录直读（无需安装文件）' },
    [pscustomobject]@{ Id = 'trae-cn';     Label = 'Trae CN';         Detect = '.trae-cn';        Mode = '软链到 ~\.trae-cn\skills' },
    [pscustomobject]@{ Id = 'antigravity'; Label = 'Antigravity CLI'; Detect = '.gemini';         Mode = '软链到 ~\.gemini\config\skills（App/CLI/IDE 共用）' },
    [pscustomobject]@{ Id = 'qoder-cn';    Label = 'Qoder CN';        Detect = '.qoder-cn';       Mode = '软链到 ~\.qoder-cn\skills' },
    [pscustomobject]@{ Id = 'workbuddy';   Label = 'WorkBuddy';       Detect = '.workbuddy';      Mode = '软链到 ~\.workbuddy\skills' }
)

# ---------------------------------------------------------------- 输出
function Write-Log  { param([string]$m) Write-Host $m }
function Write-Ok   { param([string]$m) Write-Host "+ $m" -ForegroundColor Green }
function Write-Warn { param([string]$m) Write-Host "! $m" -ForegroundColor Yellow }
function Write-Err  { param([string]$m) Write-Host "x $m" -ForegroundColor Red }
function Write-Step { param([string]$m) Write-Host "`n> $m" -ForegroundColor Cyan }

function Fail {
    param([string]$m)
    Write-Err $m
    exit 1
}

# ---------------------------------------------------------------- 注册表辅助
function Get-AgentMeta {
    param([string]$Id)
    foreach ($a in $script:Registry) { if ($a.Id -eq $Id) { return $a } }
    return $null
}

function Get-AgentLabel {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if ($a) { return $a.Label } else { return $Id }
}

function Get-AgentMode {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if ($a) { return $a.Mode } else { return '' }
}

function Get-HomePath {
    param([string]$Rel)
    return (Join-Sub $script:HomeDir $Rel)
}

# 同一 agent 可能要往多个 skills 目录放软链（Antigravity 只写 config\skills）
function Get-AgentSkillsDirs {
    param([string]$Id)
    switch ($Id) {
        'opencode'    { return @(Get-HomePath '.config\opencode\skills') }
        'trae-cn'     { return @(Get-HomePath '.trae-cn\skills') }
        'antigravity' { return @(Get-HomePath '.gemini\config\skills') }
        'qoder-cn'    { return @(Get-HomePath '.qoder-cn\skills') }
        'workbuddy'   { return @(Get-HomePath '.workbuddy\skills') }
        default       { return @() }
    }
}

# 只清理、不再写入的历史目录
function Get-AgentStaleDirs {
    param([string]$Id)
    switch ($Id) {
        'antigravity' { return @(Get-HomePath '.gemini\skills', (Get-HomePath '.gemini\antigravity\skills')) }
        default       { return @() }
    }
}

function Test-AgentDetected {
    param([string]$Id)
    if ($Id -eq 'claude-code') {
        if (Test-Path -LiteralPath (Get-HomePath '.claude')) { return $true }
        if (Get-Command claude -ErrorAction SilentlyContinue) { return $true }
        return $false
    }
    $a = Get-AgentMeta $Id
    if (-not $a) { return $false }
    return (Test-Path -LiteralPath (Get-HomePath $a.Detect))
}

function Test-LinkExists {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return $false }
    return [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
}

function Test-AgentInstalled {
    param([string]$Id)
    switch ($Id) {
        'claude-code' {
            if (Get-Command claude -ErrorAction SilentlyContinue) {
                $out = & claude plugin list 2>$null | Out-String
                if ($out -match 'pua@pua-skills') { return $true }
            }
            return (Test-Path -LiteralPath (Get-HomePath '.claude\skills\pua'))
        }
        'codex'    { return (Test-Path -LiteralPath (Get-HomePath '.codex\prompts\pua.md')) }
        'pi'       { return (Test-Path -LiteralPath (Get-HomePath '.pi\agent\extensions\pua')) }
        'omp'      { return (Test-Path -LiteralPath (Get-HomePath '.omp\agent\extensions\pua')) }
        'minimax'  { return (Test-Path -LiteralPath (Join-Path $script:Shared 'pua')) }
        default {
            foreach ($d in (Get-AgentSkillsDirs $Id)) {
                if (Test-Path -LiteralPath (Join-Path $d 'pua')) { return $true }
            }
            return $false
        }
    }
}

function Get-AgentState {
    param([string]$Id)
    if (Test-AgentInstalled $Id) {
        switch ($Id) {
            'claude-code' { return '已安装 · plugin' }
            'codex'       { return '已安装 · 提示词' }
            'opencode'    { return '已安装 · 软链' }
            'pi'          { return '已安装 · 扩展' }
            'omp'         { return '已安装 · 扩展' }
            'minimax'     { return '已安装 · 直读' }
            default       { return '已安装 · 软链' }
        }
    }
    if (Test-AgentDetected $Id) { return '未安装' }
    return '未检测到'
}

# ---------------------------------------------------------------- 源码
function Get-RepoVersion {
    $p = Join-Path $script:PuaSrc 'plugin.json'
    if (-not (Test-Path -LiteralPath $p)) { return 'unknown' }
    try {
        return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json).version
    } catch {
        return 'unknown'
    }
}

function Save-Source {
    if (Test-Path -LiteralPath (Join-Path $script:PuaSrc 'plugin.json')) { return }
    Write-Step "本地无源码，正在下载 $script:Archive"
    if (-not (Get-Command Invoke-WebRequest -ErrorAction SilentlyContinue)) {
        Fail '需要 Invoke-WebRequest（PowerShell 5.1 自带）'
    }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("pua-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $zip = Join-Path $tmp 'pua.zip'
        Invoke-WebRequest -Uri $script:Archive -OutFile $zip -UseBasicParsing
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
        $root = Get-ChildItem -LiteralPath $tmp -Directory | Where-Object {
            Test-Path -LiteralPath (Join-Path $_.FullName 'plugin.json')
        } | Select-Object -First 1
        if (-not $root) { Fail '下载的包结构不认识（找不到 plugin.json）' }
        $parent = Split-Path -Parent $script:PuaSrc
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        if (Test-Path -LiteralPath $script:PuaSrc) { Remove-Item -LiteralPath $script:PuaSrc -Recurse -Force }
        Move-Item -LiteralPath $root.FullName -Destination $script:PuaSrc
        Write-Ok "源码已就位：$script:PuaSrc"
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Update-Source {
    Write-Step '更新源码'
    if (Test-Path -LiteralPath (Join-Path $script:PuaSrc '.git')) {
        if (Get-Command git -ErrorAction SilentlyContinue) {
            & git -C $script:PuaSrc fetch --depth 1 origin main 2>$null | Out-Null
            & git -C $script:PuaSrc pull --ff-only origin main 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Write-Ok "git pull 完成：$(Get-RepoVersion)"
                return
            }
            Write-Warn 'git 更新失败，回退到分发包'
        }
    }
    try {
        if (Test-Path -LiteralPath $script:PuaSrc) { Remove-Item -LiteralPath $script:PuaSrc -Recurse -Force }
        Save-Source
        Write-Ok "源码已更新：$(Get-RepoVersion)"
    } catch {
        Write-Warn "拉取最新源码失败，继续用本地副本：$script:PuaSrc"
    }
}

# ---------------------------------------------------------------- 软链工具
function Remove-SkillLink {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        # 只删链接本身，不碰目标目录里的内容
        if ($item.PSIsContainer) {
            [System.IO.Directory]::Delete($Path)
        } else {
            [System.IO.File]::Delete($Path)
        }
    } else {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

function New-SkillLink {
    param([string]$Link, [string]$Target)
    Remove-SkillLink $Link
    try {
        New-Item -ItemType Junction -Path $Link -Target $Target -ErrorAction Stop | Out-Null
        # 部分文件系统（FAT/exFAT、部分同步盘）会静默失败，这里兜底校验一次
        if (-not (Test-Path -LiteralPath $Link)) { throw 'Junction 未生成' }
        return 'link'
    } catch {
        try {
            Copy-Item -LiteralPath $Target -Destination $Link -Recurse -Force -ErrorAction Stop
            return 'copy'
        } catch {
            return 'fail'
        }
    }
}

function New-FileLink {
    param([string]$Link, [string]$Target)
    Remove-SkillLink $Link
    try {
        New-Item -ItemType HardLink -Path $Link -Target $Target -ErrorAction Stop | Out-Null
    } catch {
        Copy-Item -LiteralPath $Target -Destination $Link -Force
        Write-Warn "  硬链接失败，已改为复制：$(Split-Path -Leaf $Link)"
    }
}

# ---------------------------------------------------------------- 共享目录
function Copy-SharedSkills {
    $codexDir = Join-Path $script:PuaSrc 'codex'
    if (-not (Test-Path -LiteralPath $codexDir)) { Fail "源码不完整：缺少 codex\ 目录" }
    if (-not (Test-Path -LiteralPath $script:Shared)) {
        New-Item -ItemType Directory -Path $script:Shared -Force | Out-Null
    }
    $n = 0
    foreach ($d in Get-ChildItem -LiteralPath $codexDir -Directory -Filter 'pua*') {
        $dest = Join-Path $script:Shared $d.Name
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
        Copy-Item -LiteralPath $d.FullName -Destination $dest -Recurse -Force
        $n++
    }
    Write-Ok "共享技能已同步：$script:Shared（$n 个，codex 版）"
}

function Add-SharedLinks {
    param([string]$Dest)
    if (-not (Test-Path -LiteralPath $Dest)) {
        New-Item -ItemType Directory -Path $Dest -Force | Out-Null
    }
    $n = 0; $copied = 0; $failed = 0
    foreach ($d in Get-ChildItem -LiteralPath $script:Shared -Directory -Filter 'pua*' -ErrorAction SilentlyContinue) {
        switch (New-SkillLink (Join-Path $Dest $d.Name) $d.FullName) {
            'link' { $n++ }
            'copy' { $copied++ }
            default { $failed++ }
        }
    }
    Write-Log "  $n 条软链 -> $Dest"
    if ($copied -gt 0) { Write-Warn "  $copied 个改为复制（该目录不支持联接，升级时会刷新）" }
    if ($failed -gt 0) { Write-Warn "  $failed 个创建失败（权限或占用）" }
}

function Remove-SharedLinks {
    param([string]$Dest)
    if (-not (Test-Path -LiteralPath $Dest)) { return }
    $n = 0
    foreach ($d in Get-ChildItem -LiteralPath $Dest -Directory -Filter 'pua*' -ErrorAction SilentlyContinue) {
        if (Test-LinkExists $d.FullName) {
            Remove-SkillLink $d.FullName
            $n++
        }
    }
    if ($n -gt 0) { Write-Log "  清理 $n 条旧软链" }
}

# ---------------------------------------------------------------- 各 agent 安装
function Install-ClaudeCode {
    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
        Write-Warn '未找到 claude CLI，退化为 skills 直读（没有 /pua:* 命令和 hooks）'
        Add-SharedLinks (Get-HomePath '.claude\skills')
        return
    }
    try { & claude plugin marketplace add $script:PuaSrc 2>$null | Out-Null } catch { }
    & claude plugin install pua@pua-skills -y --json 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "Claude Code：plugin pua@pua-skills 已装（$(Get-RepoVersion)）"
    } else {
        Write-Warn 'plugin 安装失败，检查 claude plugin list'
    }
    $legacy = Get-HomePath '.claude\skills\pua'
    if (Test-LinkExists $legacy) { Remove-SkillLink $legacy }
}

function Install-Codex {
    $dir = Get-HomePath '.codex\prompts'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    New-FileLink (Join-Path $dir 'pua.md') (Join-Sub $script:PuaSrc 'commands\pua.md')
    Remove-SharedLinks (Get-HomePath '.codex\skills')
    Write-Ok 'Codex：直读共享目录 + /prompts:pua'
}

function Install-Opencode {
    $cmdDir = Get-HomePath '.config\opencode\command'
    if (-not (Test-Path -LiteralPath $cmdDir)) { New-Item -ItemType Directory -Path $cmdDir -Force | Out-Null }
    New-FileLink (Join-Path $cmdDir 'pua.md') (Join-Sub $script:PuaSrc 'commands\pua.md')
    Add-SharedLinks (Get-HomePath '.config\opencode\skills')
    Write-Ok 'opencode：软链到 skills（不读共享目录）+ /pua 命令'
}

function Install-PiExtension {
    param([string]$AgentId, [string]$BasePath, [string]$Note)
    $extDir = Join-Sub $BasePath 'agent\extensions'
    if (-not (Test-Path -LiteralPath $extDir)) { New-Item -ItemType Directory -Path $extDir -Force | Out-Null }
    $dest = Join-Path $extDir 'pua'
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Copy-Item -LiteralPath (Join-Sub $script:PuaSrc 'pi\pua') -Destination $dest -Recurse -Force
    Remove-SharedLinks (Join-Sub $BasePath 'agent\skills')
    Write-Ok "$(Get-AgentLabel $AgentId)：$Note"
}

function Install-Minimax {
    Remove-SharedLinks (Get-HomePath '.minimax\skills')
    Write-Ok 'MiniMax Code：直读共享目录（无需安装文件）'
}

function Install-SharedLinks {
    param([string]$Id)
    foreach ($d in (Get-AgentSkillsDirs $Id)) { Add-SharedLinks $d }
    foreach ($s in (Get-AgentStaleDirs $Id)) { Remove-SharedLinks $s }
    $count = @(Get-ChildItem -LiteralPath $script:Shared -Directory -Filter 'pua*' -ErrorAction SilentlyContinue).Count
    Write-Ok "$(Get-AgentLabel $Id)：已软链 $count 个 pua* 技能"
}

function Install-Agent {
    param([string]$Id)
    switch ($Id) {
        'claude-code' { Install-ClaudeCode }
        'codex'       { Install-Codex }
        'opencode'    { Install-Opencode }
        'pi'          { Install-PiExtension 'pi' (Get-HomePath '.pi') '直读共享目录 + /pua-on /pua-off /pua-status /pua-reset' }
        'omp'         { Install-PiExtension 'omp' (Get-HomePath '.omp') '直读共享目录 + 扩展' }
        'minimax'     { Install-Minimax }
        default       { Install-SharedLinks $Id }
    }
}

# ---------------------------------------------------------------- 各 agent 卸载
function Uninstall-ClaudeCode {
    if (Get-Command claude -ErrorAction SilentlyContinue) {
        $out = & claude plugin list 2>$null | Out-String
        if ($out -match 'pua@pua-skills') {
            & claude plugin uninstall pua@pua-skills -y 2>$null | Out-Null
        }
    }
    $legacy = Get-HomePath '.claude\skills\pua'
    if (Test-LinkExists $legacy) { Remove-SkillLink $legacy }
    Write-Ok 'Claude Code：plugin 与直读软链已移除'
}

function Uninstall-Codex {
    $p = Get-HomePath '.codex\prompts\pua.md'
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    Write-Ok 'Codex：/prompts:pua 已移除'
}

function Uninstall-Opencode {
    $p = Get-HomePath '.config\opencode\command\pua.md'
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    Remove-SharedLinks (Get-HomePath '.config\opencode\skills')
    Write-Ok 'opencode：软链与 /pua 命令已移除'
}

function Uninstall-PiExtension {
    param([string]$AgentId, [string]$BasePath)
    $dest = Join-Sub $BasePath 'agent\extensions\pua'
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Remove-SharedLinks (Join-Sub $BasePath 'agent\skills')
    Write-Ok "$(Get-AgentLabel $AgentId)：扩展与软链已移除"
}

function Uninstall-Agent {
    param([string]$Id)
    switch ($Id) {
        'claude-code' { Uninstall-ClaudeCode }
        'codex'       { Uninstall-Codex }
        'opencode'    { Uninstall-Opencode }
        'pi'          { Uninstall-PiExtension 'pi' (Get-HomePath '.pi') }
        'omp'         { Uninstall-PiExtension 'omp' (Get-HomePath '.omp') }
        'minimax'     {
            Remove-SharedLinks (Get-HomePath '.minimax\skills')
            Write-Ok 'MiniMax Code：无安装文件（仅清理历史软链）'
        }
        default {
            foreach ($d in (Get-AgentSkillsDirs $Id)) { Remove-SharedLinks $d }
            foreach ($s in (Get-AgentStaleDirs $Id)) { Remove-SharedLinks $s }
            Write-Ok "$(Get-AgentLabel $Id)：pua* 软链已移除（目录与其它技能保留）"
        }
    }
}

# ---------------------------------------------------------------- 状态
function Get-DetectedAgents {
    $out = @()
    foreach ($a in $script:Registry) { if (Test-AgentDetected $a.Id) { $out += $a.Id } }
    return $out
}

function Get-InstalledAgents {
    $out = @()
    foreach ($a in $script:Registry) { if (Test-AgentInstalled $a.Id) { $out += $a.Id } }
    return $out
}

function Save-State {
    param([string[]]$AgentIds)
    if (-not (Test-Path -LiteralPath $script:StateDir)) {
        New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
    }
    $lines = @(
        "PUA_VERSION=$(Get-RepoVersion)",
        "PUA_AGENTS=`"$($AgentIds -join ' ')`"",
        "PUA_SOURCE=`"$script:PuaSrc`"",
        "PUA_UPDATED_AT=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    )
    Set-Content -LiteralPath $script:StateFile -Value $lines -Encoding UTF8
}

function Show-Status {
    Write-Log ''
    Write-Log 'pua 技能状态'
    Write-Log '----------------------------------------------'
    if (Test-Path -LiteralPath (Join-Path $script:PuaSrc 'plugin.json')) {
        Write-Log "源码：$script:PuaSrc（$(Get-RepoVersion)）"
    } else {
        Write-Log '源码：未下载'
    }
    $sharedCount = @(Get-ChildItem -LiteralPath $script:Shared -Directory -Filter 'pua*' -ErrorAction SilentlyContinue).Count
    if ($sharedCount -gt 0) {
        Write-Log "共享目录：$script:Shared（$sharedCount 个技能）"
    } else {
        Write-Log '共享目录：未安装'
    }
    Write-Log ''
    $i = 0
    foreach ($a in $script:Registry) {
        $i++
        Write-Host ("  [{0,2}] {1} —— {2}" -f $i, $a.Label, (Get-AgentState $a.Id))
        Write-Log  ("        {0}" -f $a.Mode)
    }
    Write-Log ''
}

# ---------------------------------------------------------------- 交互多选
function Read-MenuKey {
    $key = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
    switch ($key.VirtualKeyCode) {
        38 { return 'up' }
        40 { return 'down' }
        36 { return 'home' }
        35 { return 'end' }
        32 { return 'space' }
        13 { return 'enter' }
        27 { return 'quit' }
    }
    $c = [string]$key.Character
    if ($c -eq 'a' -or $c -eq 'A') { return 'all' }
    if ($c -eq 'q' -or $c -eq 'Q') { return 'quit' }
    if ($c -eq 'k' -or $c -eq 'K') { return 'up' }
    if ($c -eq 'j' -or $c -eq 'J') { return 'down' }
    return 'other'
}

function Test-Interactive {
    if ([Console]::IsInputRedirected) { return $false }
    if (-not [Environment]::UserInteractive) { return $false }
    return $true
}

# 中文/全角字符占两列，按显示宽度计算才不会有行尾残影
function Get-DisplayWidth {
    param([string]$Text)
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ([int][char]$ch -ge 0x2E80) { $w += 2 } else { $w += 1 }
    }
    return $w
}

# 统一走 Host 的光标 API：Write-Host 和 RawUI 是同一套缓冲区，混用 [Console] 会错位
function Set-CursorPos {
    param([int]$X, [int]$Y)
    try {
        $Host.UI.RawUI.CursorPosition = New-Object System.Management.Automation.Host.Coordinates($X, $Y)
        return $true
    } catch {
        return $false
    }
}

# 逐行绝对定位覆盖绘制；返回 $false 表示定位失败，调用方需清屏重画
function Draw-Menu {
    param([string[]]$Ids, [hashtable]$States, [int]$Cur, [hashtable]$Checked, [int]$Top)
    $width = 60
    try { $width = [Math]::Max(40, $Host.UI.RawUI.WindowSize.Width - 2) } catch { }
    if (-not (Set-CursorPos 0 $Top)) { return $false }
    for ($i = 0; $i -lt $Ids.Count; $i++) {
        if ($i -gt 0 -and -not (Set-CursorPos 0 ($Top + $i))) { return $false }
        $mark = '  '
        if ($i -eq $Cur) { $mark = '> ' }
        $box = '[ ]'
        if ($Checked.ContainsKey($Ids[$i])) { $box = '[x]' }
        $text = ' {0}{1} {2} · {3}' -f $mark, $box, (Get-AgentLabel $Ids[$i]), $States[$Ids[$i]]
        while ($text.Length -gt 0 -and (Get-DisplayWidth $text) -gt $width) {
            $text = $text.Substring(0, $text.Length - 1)
        }
        $pad = $width - (Get-DisplayWidth $text)
        if ($pad -gt 0) { $text = $text + (' ' * $pad) }
        $color = 'Gray'
        if ($i -eq $Cur) { $color = 'Cyan' }
        elseif ($Checked.ContainsKey($Ids[$i])) { $color = 'Green' }
        Write-Host $text -ForegroundColor $color
    }
    return $true
}

# 返回选中的 agent id 数组；用户放弃则返回空数组
function Select-Agents {
    param([string]$Act, [string]$Hint, [string[]]$Preselect)

    $ids = @($script:Registry | ForEach-Object { $_.Id })
    $states = @{}
    foreach ($id in $ids) { $states[$id] = Get-AgentState $id }

    $checked = @{}
    foreach ($p in $Preselect) { if ($p) { $checked[$p] = $true } }

    if (-not (Test-Interactive)) {
        # 非交互回退：序号输入
        Show-Status
        $defText = ($Preselect -join ',')
        Write-Log "请选择 agent（序号，逗号分隔；a=全部；回车=默认 $defText）"
        $ans = Read-Host
        if ([string]::IsNullOrWhiteSpace($ans)) { return $Preselect }
        if ($ans -eq 'a' -or $ans -eq 'A') { return $ids }
        $picked = @()
        foreach ($tok in ($ans -split ',')) {
            $t = $tok.Trim()
            if ($t -notmatch '^\d+$') { Fail "无效输入：$t" }
            $idx = [int]$t - 1
            if ($idx -lt 0 -or $idx -ge $ids.Count) { Fail "序号越界：$t" }
            if ($picked -notcontains $ids[$idx]) { $picked += $ids[$idx] }
        }
        if ($picked.Count -eq 0) { Fail '没有选择任何 agent' }
        return $picked
    }

    $keyHint = '  方向键移动 · 空格 选择/取消 · a 全选/清空 · 回车 确认 · q 放弃'
    Write-Log ''
    Write-Log "  $Hint"
    Write-Host $keyHint -ForegroundColor DarkGray
    $top = 0
    try { $top = $Host.UI.RawUI.CursorPosition.Y } catch { }
    # 底部空间不够时先滚动出足够行数，避免菜单被顶到窗口外
    try {
        $room = $Host.UI.RawUI.BufferSize.Height - 1 - $top
        if ($room -lt $ids.Count) {
            for ($z = 0; $z -lt ($ids.Count - $room); $z++) { Write-Host '' }
            $top = $Host.UI.RawUI.CursorPosition.Y - $ids.Count
            if ($top -lt 0) { $top = 0 }
        }
    } catch { }
    $cur = 0

    while ($true) {
        if (-not (Draw-Menu $ids $states $cur $checked $top)) {
            # 光标定位失败（窗口太小/缓冲不够）时清屏重画，保证不串行
            Clear-Host
            Write-Log ''
            Write-Log "  $Hint"
            Write-Host $keyHint -ForegroundColor DarkGray
            try { $top = $Host.UI.RawUI.CursorPosition.Y } catch { $top = 0 }
            [void](Draw-Menu $ids $states $cur $checked $top)
        }
        $k = Read-MenuKey
        switch ($k) {
            'up'    { $cur--; if ($cur -lt 0) { $cur = $ids.Count - 1 } }
            'down'  { $cur++; if ($cur -ge $ids.Count) { $cur = 0 } }
            'home'  { $cur = 0 }
            'end'   { $cur = $ids.Count - 1 }
            'space' {
                $id = $ids[$cur]
                if ($checked.ContainsKey($id)) { $checked.Remove($id) } else { $checked[$id] = $true }
            }
            'all'   {
                if ($checked.Count -ge $ids.Count) { $checked = @{} }
                else { $checked = @{}; foreach ($id in $ids) { $checked[$id] = $true } }
            }
            'quit'  { return @() }
            'enter' { break }
        }
        if ($k -eq 'enter') { break }
    }

    $result = @()
    foreach ($id in $ids) { if ($checked.ContainsKey($id)) { $result += $id } }
    return $result
}

# ---------------------------------------------------------------- 动作
function Invoke-Install {
    Write-Step '安装 pua 技能'
    Save-Source
    Copy-SharedSkills

    $preselect = @()
    foreach ($a in $script:Registry) {
        if ((Test-AgentDetected $a.Id) -and -not (Test-AgentInstalled $a.Id)) { $preselect += $a.Id }
    }
    if ($preselect.Count -eq 0) { $preselect = Get-DetectedAgents }

    if ($Agents) {
        $selected = Resolve-AgentsSpec $Agents
    } elseif ($Yes) {
        if ($preselect.Count -eq 0) { Fail '没有可安装的 agent' }
        $selected = $preselect
    } else {
        $selected = Select-Agents 'install' '选择要安装的 agent（空格勾选，可多选）' $preselect
        if ($selected.Count -eq 0) { Fail '已取消（没有做任何修改）' }
    }

    foreach ($id in $selected) {
        if ((Test-AgentInstalled $id) -and -not $Force) {
            if ($id -eq 'minimax') {
                Write-Log '  MiniMax Code 直读共享目录，无需额外安装文件'
            } else {
                Write-Log "  $(Get-AgentLabel $id) 已安装，跳过（-Force 可强制重装）"
            }
            continue
        }
        Install-Agent $id
    }

    Save-State (Get-InstalledAgents)
    Write-Log ''
    Write-Ok '安装完成，重启对应 Agent 生效。'
    if ((Get-InstalledAgents) -contains 'claude-code') {
        Write-Log '  Claude Code：/pua:pua /pua:p7 /pua:p9 /pua:p10 /pua:on /pua:off /pua:flavor ...'
    }
    Write-Log '  其它 agent：$pua、$pua-on、$pua-p9、$pua-flavor ...'
}

function Invoke-Upgrade {
    Write-Step '升级 pua 技能'
    Save-Source
    Update-Source
    Copy-SharedSkills

    $installed = Get-InstalledAgents
    if ($Agents) {
        $selected = Resolve-AgentsSpec $Agents
    } elseif ($Yes) {
        $selected = if ($installed.Count -gt 0) { $installed } else { Get-DetectedAgents }
    } else {
        $preselect = if ($installed.Count -gt 0) { $installed } else { Get-DetectedAgents }
        $selected = Select-Agents 'upgrade' '选择要升级的 agent' $preselect
        if ($selected.Count -eq 0) { Fail '已取消（没有做任何修改）' }
    }

    foreach ($id in $selected) {
        if ($id -eq 'claude-code') {
            if (Get-Command claude -ErrorAction SilentlyContinue) {
                & claude plugin marketplace update pua-skills 2>$null | Out-Null
                & claude plugin update pua@pua-skills 2>$null | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    & claude plugin install pua@pua-skills -y --json 2>$null | Out-Null
                }
                Write-Ok "Claude Code：plugin 已更新到 $(Get-RepoVersion)"
            } else {
                Add-SharedLinks (Get-HomePath '.claude\skills')
                Write-Ok 'Claude Code：直读软链已刷新'
            }
            continue
        }
        Install-Agent $id
    }
    Save-State (Get-InstalledAgents)
    Write-Log ''
    Write-Ok "升级完成（$(Get-RepoVersion)）。重启对应 Agent 生效。"
}

function Invoke-Uninstall {
    Write-Step '卸载 pua 技能'
    $installed = Get-InstalledAgents

    if ($Agents) {
        $selected = Resolve-AgentsSpec $Agents
    } elseif ($Yes) {
        if ($installed.Count -eq 0) { Write-Warn '没有检测到已安装的 agent'; return }
        $selected = $installed
    } else {
        if ($installed.Count -eq 0) { Write-Warn '没有检测到已安装的 agent'; return }
        $selected = Select-Agents 'uninstall' '选择要卸载的 agent' $installed
        if ($selected.Count -eq 0) { Fail '已取消（没有做任何修改）' }
    }

    foreach ($id in $selected) { Uninstall-Agent $id }

    $doPurge = [bool]$Purge
    if (-not $doPurge -and (Test-Interactive)) {
        $ans = Read-Host "是否同时删除共享目录 $script:Shared\pua* ？ [y/N]"
        if ($ans -match '^(y|Y|yes|YES)$') { $doPurge = $true }
    }
    if ($doPurge) {
        foreach ($d in Get-ChildItem -LiteralPath $script:Shared -Directory -Filter 'pua*' -ErrorAction SilentlyContinue) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
        }
        Write-Ok '共享技能已删除'
        if ((Test-Interactive) -and -not $Yes) {
            $ans = Read-Host "是否同时删除本地源码 $script:PuaSrc ？ [y/N]"
            if ($ans -match '^(y|Y|yes|YES)$') {
                if (Test-Path -LiteralPath $script:PuaSrc) { Remove-Item -LiteralPath $script:PuaSrc -Recurse -Force }
                Write-Ok '源码已删除'
            }
        }
    }
    if (Test-Path -LiteralPath $script:StateFile) { Remove-Item -LiteralPath $script:StateFile -Force }
    Write-Log ''
    Write-Ok '卸载完成。'
}

function Resolve-AgentsSpec {
    param([string]$Spec)
    switch ($Spec) {
        'all'      { return @($script:Registry | ForEach-Object { $_.Id }) }
        'detected' { return Get-DetectedAgents }
    }
    $out = @()
    foreach ($tok in ($Spec -split ',')) {
        $t = $tok.Trim()
        if (-not $t) { continue }
        if (-not (Get-AgentMeta $t)) { Fail "未知 agent：$t（可用：$($script:Registry.Id -join ' ')）" }
        $out += $t
    }
    if ($out.Count -eq 0) { Fail '没有指定任何 agent' }
    return $out
}

# ---------------------------------------------------------------- 主流程
$valid = @('', 'install', 'upgrade', 'uninstall', 'status')
if ($valid -notcontains $Action.ToLower()) {
    Fail "未知动作：$Action（可用 install / upgrade / uninstall / status）"
}
$Action = $Action.ToLower()

if (-not $Action) {
    Write-Log ''
    Write-Log "pua 技能安装器  ·  共享目录 $script:Shared"
    Write-Log '----------------------------------------------'
    Write-Log '  1) 安装 / 补装'
    Write-Log '  2) 升级（从 GitHub 拉最新）'
    Write-Log '  3) 卸载'
    Write-Log '  4) 查看状态'
    Write-Log '  0) 退出'
    $choice = Read-Host '请选择 [1]'
    if ([string]::IsNullOrWhiteSpace($choice)) { $choice = '1' }
    switch ($choice) {
        '1' { $Action = 'install' }
        '2' { $Action = 'upgrade' }
        '3' { $Action = 'uninstall' }
        '4' { $Action = 'status' }
        '0' { exit 0 }
        default { Fail "无效选择：$choice" }
    }
}

switch ($Action) {
    'install'   { Invoke-Install }
    'upgrade'   { Invoke-Upgrade }
    'uninstall' { Invoke-Uninstall }
    'status'    { Show-Status }
}