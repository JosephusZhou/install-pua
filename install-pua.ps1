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
#   -Purge                      卸载时连 ~\.agents\skills\pua* 与本地源码一起删（仅全量卸载生效）
#   -DryRun                     只打印将要执行的改动，不落盘任何文件
#   -Source <dir>               指定本地 pua 仓库根目录（跳过下载）
#   -Archive <url>              指定 zip 分发包地址
#
# 技能真源统一放在 %USERPROFILE%\.agents\skills（公共全局目录）。13 款 agent 中有
# 10 款原生扫描该目录，对它们不写入任何技能文件：
#
#   直读公共目录（10 款，均不写技能文件）
#     minimax、antigravity、trae-cn、trae、qoder-cn、qoder   无附加物
#     opencode                                               额外保留 /pua 命令文件
#     codex                                                  额外写 ~\.codex\prompts\pua.md
#     pi / omp                                               额外写扩展
#   不读公共目录（3 款）
#     claude-code   → plugin（只认 claude CLI，缺 CLI 时告警并跳过）
#     workbuddy     → 目录联接到 ~\.workbuddy\skills
#     workbuddy-ai  → 目录联接到 ~\.workbuddy-ai\skills
#
# 检测口径：只认 PATH 中的可执行文件（Get-Command 自带 PATHEXT 处理）与已安装的
# 应用程序（.exe / .lnk / 开始菜单 / 安装目录），配置目录不算安装证据。
#
# 落盘优先用目录联接（Junction），不需要管理员权限。

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Action = '',
    [string]$Agents = '',
    [switch]$Yes,
    [switch]$Force,
    [switch]$Purge,
    [switch]$DryRun,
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

# PS 6+ 的 $IsWindows 是只读自动变量，给它赋值会报「无法覆盖变量 IsWindows」。
# 所以结果存到独立名字 $script:PuaIsWindows，$IsWindows 只读不写。
# PS 5.1 没有这个变量，按 Windows 处理（本脚本本来就是 Windows 专用）。
$script:PuaIsWindows = $true
if ($PSVersionTable.PSVersion.Major -ge 6) { $script:PuaIsWindows = [bool]$IsWindows }
$script:DryRun = [bool]$DryRun
$script:PurgeExplicit = [bool]$Purge

$script:Selected = @()

# 每条记录一个 agent。字段与 install-pua.sh 的注册表逐条对应：
#   Clis       PATH 中的可执行文件名（Get-Command 自带 PATHEXT 处理）
#   MacApps    应用基础名（不含 .app/.exe/.lnk），Windows 上按同名推导
#   Universal  是否原生扫描 ~/.agents/skills；true 则不写任何技能文件
#   PrivateDir 非直读时的私有技能目录（相对家目录）
#   Extra      附加落盘物：prompts / command / extension / plugin
#   LegacyDirs 历史版本写过、现在只清不写的私有技能目录
$script:Registry = @(
    [pscustomobject]@{ Id = 'claude-code';  Label = 'Claude Code';     Clis = @('claude');              MacApps = @();              Universal = $false; PrivateDir = '';                     Extra = @('plugin');    LegacyDirs = @('.claude\skills') },
    [pscustomobject]@{ Id = 'codex';        Label = 'Codex';           Clis = @('codex');               MacApps = @();              Universal = $true;  PrivateDir = '';                     Extra = @('prompts');   LegacyDirs = @('.codex\skills') },
    [pscustomobject]@{ Id = 'opencode';     Label = 'opencode';        Clis = @('opencode');            MacApps = @();              Universal = $true;  PrivateDir = '';                     Extra = @('command');   LegacyDirs = @('.config\opencode\skills') },
    [pscustomobject]@{ Id = 'pi';           Label = 'pi';              Clis = @('pi');                  MacApps = @();              Universal = $true;  PrivateDir = '';                     Extra = @('extension'); LegacyDirs = @('.pi\agent\skills') },
    [pscustomobject]@{ Id = 'omp';          Label = 'OMP (Oh My Pi)';  Clis = @('omp');                 MacApps = @();              Universal = $true;  PrivateDir = '';                     Extra = @('extension'); LegacyDirs = @('.omp\agent\skills') },
    [pscustomobject]@{ Id = 'minimax';      Label = 'MiniMax Code';    Clis = @('mcode', 'mcode-tools'); MacApps = @();              Universal = $true;  PrivateDir = '';                     Extra = @();            LegacyDirs = @('.minimax\skills') },
    [pscustomobject]@{ Id = 'trae-cn';      Label = 'Trae CN';         Clis = @('trae');                MacApps = @('Trae CN');     Universal = $true;  PrivateDir = '';                     Extra = @();            LegacyDirs = @('.trae-cn\skills') },
    [pscustomobject]@{ Id = 'trae';         Label = 'Trae';            Clis = @();                      MacApps = @('Trae');        Universal = $true;  PrivateDir = '';                     Extra = @();            LegacyDirs = @('.trae\skills') },
    [pscustomobject]@{ Id = 'antigravity';  Label = 'Antigravity CLI'; Clis = @('agy');                 MacApps = @('Antigravity'); Universal = $true;  PrivateDir = '';                     Extra = @();            LegacyDirs = @('.gemini\config\skills', '.gemini\skills', '.gemini\antigravity\skills') },
    [pscustomobject]@{ Id = 'qoder-cn';     Label = 'Qoder CN';        Clis = @('qoder');               MacApps = @('Qoder CN');    Universal = $true;  PrivateDir = '';                     Extra = @();            LegacyDirs = @('.qoder-cn\skills') },
    [pscustomobject]@{ Id = 'qoder';        Label = 'Qoder';           Clis = @();                      MacApps = @('Qoder');       Universal = $true;  PrivateDir = '';                     Extra = @();            LegacyDirs = @('.qoder\skills') },
    [pscustomobject]@{ Id = 'workbuddy';    Label = 'WorkBuddy';       Clis = @('workbuddy');           MacApps = @('WorkBuddy');   Universal = $false; PrivateDir = '.workbuddy\skills';    Extra = @();            LegacyDirs = @() },
    [pscustomobject]@{ Id = 'workbuddy-ai'; Label = 'WorkBuddy AI';    Clis = @();                      MacApps = @('WorkBuddy AI'); Universal = $false; PrivateDir = '.workbuddy-ai\skills'; Extra = @();            LegacyDirs = @() }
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

# ---------------------------------------------------------------- 变更原语
# 所有会动文件系统的操作都走这里：预览模式只打印计划，一个字节都不落盘。
function Write-Plan { param([string]$m) Write-Log "  [预览] $m" }

function Invoke-Mkdir {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { return }
    if ($script:DryRun) { Write-Plan "创建目录 $Path"; return }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
}

function Invoke-RemoveTree {
    param([string]$Path)
    if ($script:DryRun) { Write-Plan "删除 $Path"; return }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

function Invoke-RemoveLink {
    param([string]$Path)
    if ($script:DryRun) { Write-Plan "删除 $Path"; return }
    Remove-SkillLink $Path
}

function Invoke-CopyFile {
    param([string]$Src, [string]$Dest)
    if ($script:DryRun) { Write-Plan "写入 $Dest"; return }
    Copy-Item -LiteralPath $Src -Destination $Dest -Force
}

function Invoke-CopyDir {
    param([string]$Src, [string]$Dest)
    if ($script:DryRun) { Write-Plan "复制目录 $Src -> $Dest"; return }
    Copy-Item -LiteralPath $Src -Destination $Dest -Recurse -Force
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

# 附加落盘物的人话描述
function Get-ExtraDesc {
    param([string]$Kind)
    switch ($Kind) {
        'prompts'   { return '提示词 /prompts:pua' }
        'command'   { return '/pua 命令' }
        'extension' { return '扩展' }
        'plugin'    { return 'plugin（/pua:* 命令 + hooks + subagent）' }
        default     { return $Kind }
    }
}

# 安装形态说明（由注册表字段推导，不写死 agent id）
function Get-AgentMode {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return '' }
    $extra = if ($a.Extra.Count -gt 0) { Get-ExtraDesc $a.Extra[0] } else { '' }

    if (-not $a.Universal) {
        if ($a.PrivateDir) {
            $s = '软链到 ~\' + $a.PrivateDir
            if ($extra) { $s += " + $extra" }
            return $s
        }
        if ($extra) { return $extra }
        return '不读共享目录'
    }
    if ($extra) { return "直读共享目录 + $extra" }
    return '直读共享目录（无需安装文件）'
}

function Get-HomePath {
    param([string]$Rel)
    return (Join-Sub $script:HomeDir $Rel)
}

# 附加落盘物的固定落点（每种附加物只对应一款 agent）
function Get-ExtraTargetPath {
    param([string]$Kind)
    switch ($Kind) {
        'prompts' { return (Get-HomePath '.codex\prompts\pua.md') }
        'command' { return (Get-HomePath '.config\opencode\command\pua.md') }
        default   { return $null }
    }
}

function Get-ExtensionDir {
    param([string]$Id)
    return (Get-HomePath ".$Id\agent\extensions\pua")
}

# 该 agent 是否需要写文件（有附加落盘物或私有技能目录）。
# 直读且无附加物的 agent 一个字节都不写，列出但不可勾选。
function Test-AgentWritesFiles {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return $false }
    if ($a.Extra.Count -gt 0) { return $true }
    if ($a.PrivateDir) { return $true }
    return $false
}

function Get-AgentPrivateDir {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a -or -not $a.PrivateDir) { return $null }
    return (Get-HomePath $a.PrivateDir)
}

function Get-AgentLegacyDirs {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return @() }
    return @($a.LegacyDirs | Where-Object { $_ } | ForEach-Object { Get-HomePath $_ })
}

function Test-CliInstalled {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

# Windows 应用不落在统一目录：用户级安装目录、Program Files 与开始菜单快捷方式都要看
function Get-AppSearchDirs {
    if (-not $script:PuaIsWindows) {
        return @('/Applications', (Join-Sub $script:HomeDir 'Applications'))
    }
    $dirs = @()
    if ($env:LOCALAPPDATA) { $dirs += (Join-Path $env:LOCALAPPDATA 'Programs') }
    if ($env:PROGRAMFILES) { $dirs += $env:PROGRAMFILES }
    if (${env:PROGRAMFILES(X86)}) { $dirs += ${env:PROGRAMFILES(X86)} }
    if ($env:APPDATA) { $dirs += (Join-Sub $env:APPDATA 'Microsoft\Windows\Start Menu\Programs') }
    if ($env:PROGRAMDATA) { $dirs += (Join-Sub $env:PROGRAMDATA 'Microsoft\Windows\Start Menu\Programs') }
    return @($dirs | Select-Object -Unique)
}

function Test-AppInstalled {
    param([string]$Name)
    $base = $Name -replace '\.(app|exe|lnk)$', ''
    foreach ($dir in (Get-AppSearchDirs)) {
        if (Test-Path -LiteralPath (Join-Path $dir $Name)) { return $true }
        if (-not $script:PuaIsWindows) { continue }
        if (Test-Path -LiteralPath (Join-Path $dir "$base.lnk")) { return $true }
        if (Test-Path -LiteralPath (Join-Path $dir "$base.exe")) { return $true }
        if (Test-Path -LiteralPath (Join-Path $dir (Join-Path $base "$base.exe"))) { return $true }
    }
    return $false
}

# 检测：只认 PATH 里的可执行文件与已安装的应用程序。
# 配置目录不算安装证据——卸载残留、以及本脚本自己写文件时创建的目录都会被误判。
function Test-AgentDetected {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return $false }
    foreach ($cli in $a.Clis) {
        if (Test-CliInstalled $cli) { return $true }
    }
    foreach ($app in $a.MacApps) {
        if (Test-AppInstalled $app) { return $true }
    }
    return $false
}

# claude-code 只认 CLI：缺 claude 时无论是否被点名都跳过，不写任何文件
function Test-ClaudeCliAvailable {
    return (Test-CliInstalled 'claude')
}

function Test-LinkExists {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return $false }
    return [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
}

function Test-PuaPluginInstalled {
    if (-not (Test-ClaudeCliAvailable)) { return $false }
    $out = & claude plugin list 2>$null | Out-String
    return ($out -match 'pua@pua-skills')
}

# pua 资产是否已就位（只看资产，不看工具装没装）。
# 真源、私有软链、附加落盘物必须全部到位才算就位，
# 否则直读 agent 会在共享目录同步后被误判为已安装，附加物永远装不上。
function Test-AgentWired {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $script:Shared 'pua'))) { return $false }

    if ($a.PrivateDir) {
        if (-not (Test-PrivateDirHasManagedLink $a.PrivateDir)) { return $false }
    }
    foreach ($kind in $a.Extra) {
        if (-not (Test-ExtraIsManaged $kind $Id)) { return $false }
    }
    return $true
}

# 该 agent 是否有自己专属的 pua 资产（私有技能软链或附加落盘物）。
# 直读且无附加物的 agent 没有专属资产——共享目录是大家共用的，不算它的残留。
# 私有目录的判定不依赖本地源码：源码缺失时也不能把有软链的 agent 误判为无残留。
function Test-AgentOwnAssets {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return $false }

    if ($a.PrivateDir) {
        if (Test-PrivateDirHasManagedLink $a.PrivateDir) { return $true }
    }
    foreach ($kind in $a.Extra) {
        if (Test-ExtraIsManaged $kind $Id) { return $true }
    }
    return $false
}

# 该 agent 是否已装 pua：工具装了且资产就位
function Test-AgentInstalled {
    param([string]$Id)
    return ((Test-AgentDetected $Id) -and (Test-AgentWired $Id))
}

# 状态：区分「未检测到」「已检测到但未安装」「已接入」三种。
# 未检测到但有专属资产时标为有残留——只告警，不自动删。
function Get-AgentState {
    param([string]$Id)
    if (Test-AgentDetected $Id) {
        if (Test-AgentWired $Id) { return '已接入' }
        return '未安装'
    }
    if (Test-AgentOwnAssets $Id) { return '未检测到 · 有残留' }
    return '未检测到'
}

# 附加落盘物里已断链的软链（软链在、目标不在）
function Get-BrokenExtraLinks {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return @() }
    $out = @()
    foreach ($kind in $a.Extra) {
        if ($kind -ne 'prompts' -and $kind -ne 'command') { continue }
        $p = Get-ExtraTargetPath $kind
        if ((Test-LinkExists $p) -and -not (Test-Path -LiteralPath $p)) { $out += $p }
    }
    return $out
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
    param([switch]$Force)
    if (-not $Force -and (Test-Path -LiteralPath (Join-Path $script:PuaSrc 'plugin.json'))) { return }
    if ($script:DryRun) {
        Write-Warn '预览模式：本地无源码，跳过下载（加 -Source 指向本地源码可预览同步内容）'
        return
    }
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
    if ($script:DryRun) { Write-Warn '预览模式：跳过更新源码'; return }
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
        # 不预先删除：Save-Source 会先下载校验、成功后才替换。
        # 先删后下载的话，网络一失败本地源码就没了，却还提示「继续用本地副本」。
        Save-Source -Force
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
# 源码里声明的技能清单。只在源码侧枚举，不对目标目录做前缀匹配——
# 否则用户自建的 pua-mine 之类目录会被当成技能处理。
function Get-SkillNames {
    $codexDir = Join-Path $script:PuaSrc 'codex'
    if (-not (Test-Path -LiteralPath $codexDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $codexDir -Directory -Filter 'pua*' | ForEach-Object { $_.Name })
}

# 比较两个路径是否指向同一位置。
# Windows 路径不区分大小写，用 -eq 会把「大小写不同但同一个目录」判成不一样，
# 导致旧链接被误认为不是安装器建的而跳过刷新与清理；其它平台保持大小写敏感。
function Test-PathEqual {
    param([string]$A, [string]$B)
    if (-not $A -or -not $B) { return $false }
    $a2 = $A.TrimEnd('\', '/')
    $b2 = $B.TrimEnd('\', '/')
    if ($script:PuaIsWindows) { return ($a2 -ieq $b2) }
    return ($a2 -ceq $b2)
}

function Test-SameContent {
    param([string]$A, [string]$B)
    try {
        return ((Get-FileHash -LiteralPath $A -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $B -Algorithm SHA256).Hash)
    } catch { return $false }
}

function Test-DirSameContent {
    param([string]$A, [string]$B)
    $aMap = @{}
    foreach ($f in (Get-ChildItem -LiteralPath $A -Recurse -File -Force)) {
        $aMap[$f.FullName.Substring($A.Length).TrimStart('\', '/')] = $f.FullName
    }
    $bMap = @{}
    foreach ($f in (Get-ChildItem -LiteralPath $B -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $bMap[$f.FullName.Substring($B.Length).TrimStart('\', '/')] = $f.FullName
    }
    if ($aMap.Count -ne $bMap.Count) { return $false }
    foreach ($rel in $aMap.Keys) {
        if (-not $bMap.ContainsKey($rel)) { return $false }
        if (-not (Test-SameContent $aMap[$rel] $bMap[$rel])) { return $false }
    }
    return $true
}

# 私有技能目录里是否存在指向真源的托管链接（扫目录，不依赖源码里的技能名列表）
function Test-PrivateDirHasManagedLink {
    param([string]$RelDir)
    $dir = Get-HomePath $RelDir
    if (-not (Test-Path -LiteralPath $dir)) { return $false }
    # 整目录软链不能按条目判定，否则会穿透到真源
    if (Test-LinkExists $dir) { return $false }
    foreach ($e in (Get-ChildItem -LiteralPath $dir -Force -Filter 'pua*' -ErrorAction SilentlyContinue)) {
        if (-not (Test-LinkExists $e.FullName)) { continue }
        $cur = $null
        try { $cur = (Get-Item -LiteralPath $e.FullName -Force).Target } catch { }
        if ($cur -and ($cur -like "$script:Shared*")) { return $true }
    }
    return $false
}

# 附加落盘物是否由安装器建立（不是用户自建的同名文件/目录）
function Test-ExtraIsManaged {
    param([string]$Kind, [string]$Id)
    if ($Kind -eq 'prompts' -or $Kind -eq 'command') {
        $p = Get-ExtraTargetPath $Kind
        if (-not (Test-LinkExists $p)) { return $false }
        $cur = $null
        try { $cur = (Get-Item -LiteralPath $p -Force).Target } catch { }
        return (Test-PathEqual $cur (Join-Sub $script:PuaSrc 'commands\pua.md'))
    }
    if ($Kind -eq 'extension') {
        $d = Get-ExtensionDir $Id
        if (-not (Test-Path -LiteralPath $d)) { return $false }
        $srcExt = Join-Sub $script:PuaSrc 'pi\pua'
        # 源码不在了就没法比对，保守当作已存在：宁可少报残留，也不能把它误判成无残留
        if (-not (Test-Path -LiteralPath $srcExt)) { return $true }
        return (Test-DirSameContent $srcExt $d)
    }
    if ($Kind -eq 'plugin') { return (Test-PuaPluginInstalled) }
    return $false
}

# 把一个源码技能目录同步到真源：逐文件比对，只写内容有差异的；
# 目标目录内部不再属于源码的条目会被删除，目录之外的东西一律不碰。
function Sync-SkillDir {
    param([string]$Src, [string]$Dest)

    $srcRel = @{}
    foreach ($f in (Get-ChildItem -LiteralPath $Src -Recurse -File -Force)) {
        $rel = $f.FullName.Substring($Src.Length).TrimStart('\', '/')
        $srcRel[$rel] = $f.FullName
    }

    # 类型冲突预清理：源码里是目录、目标里是文件（或反之）时，先删掉目标里的冲突条目。
    # 冲突条目位于本技能目录内部，属于受管内容；不清理的话后面建目录会失败，
    # 在 $ErrorActionPreference='Stop' 下让整个同步中途夭折。
    if ((Test-Path -LiteralPath $Dest) -and -not (Test-LinkExists $Dest)) {
        foreach ($se in (Get-ChildItem -LiteralPath $Src -Recurse -Force)) {
            $rel = $se.FullName.Substring($Src.Length).TrimStart('\', '/')
            $d = Join-Path $Dest $rel
            if (-not (Test-Path -LiteralPath $d)) { continue }
            $di = Get-Item -LiteralPath $d -Force
            if ($se.PSIsContainer -ne $di.PSIsContainer) { Invoke-RemoveTree $d }
        }
    }

    # 写：源码里有、目标里缺失或内容不同的
    foreach ($rel in $srcRel.Keys) {
        $d = Join-Path $Dest $rel
        if ((Test-Path -LiteralPath $d) -and (Test-SameContent $srcRel[$rel] $d)) { continue }
        if ($script:DryRun) { Write-Plan "写入 $d"; continue }
        $parent = Split-Path -Parent $d
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $srcRel[$rel] -Destination $d -Force
    }

    # 删：目标里有、源码里没有的（只在这一个技能目录内部动手）
    if ((Test-Path -LiteralPath $Dest) -and -not (Test-LinkExists $Dest)) {
        $extras = @(Get-ChildItem -LiteralPath $Dest -Recurse -Force -ErrorAction SilentlyContinue |
            Sort-Object { $_.FullName.Length } -Descending)
        foreach ($e in $extras) {
            $rel = $e.FullName.Substring($Dest.Length).TrimStart('\', '/')
            if ($srcRel.ContainsKey($rel)) { continue }
            if (Test-Path -LiteralPath (Join-Path $Src $rel)) { continue }
            Invoke-RemoveTree $e.FullName
        }
    }
}

function Copy-SharedSkills {
    $codexDir = Join-Path $script:PuaSrc 'codex'
    if (-not (Test-Path -LiteralPath $codexDir)) {
        if ($script:DryRun) { Write-Warn '预览模式：源码不完整（缺少 codex\ 目录），跳过同步预览'; return }
        Fail "源码不完整：缺少 codex\ 目录"
    }
    Invoke-Mkdir $script:Shared
    $n = 0
    foreach ($name in (Get-SkillNames)) {
        Sync-SkillDir (Join-Path $codexDir $name) (Join-Path $script:Shared $name)
        $n++
    }
    if ($script:DryRun) {
        Write-Log "  预览：共 $n 个技能待同步到 $script:Shared"
    } else {
        Write-Ok "共享技能已同步：$script:Shared（$n 个，codex 版）"
    }
}

# ---------------------------------------------------------------- 私有技能链接
# 往私有技能目录里建技能链接。只替换自己建的（指向真源的链接）或空位，
# 遇到无法识别的同名条目保留并告警。
function Link-SkillsInto {
    param([string]$Dest)
    $names = Get-SkillNames
    if ($names.Count -eq 0) {
        if ($script:DryRun) {
            Write-Warn "预览模式：无法枚举技能清单（本地源码缺失：$script:PuaSrc），跳过链接预览"
            return
        }
        Fail "无法枚举技能清单（本地源码缺失：$script:PuaSrc），未建立任何链接"
    }
    Invoke-Mkdir $Dest
    $ok = 0; $skip = 0
    foreach ($name in $names) {
        $link = Join-Path $Dest $name
        $target = Join-Path $script:Shared $name
        if (Test-Path -LiteralPath $link) {
            $cur = $null
            try { $cur = (Get-Item -LiteralPath $link -Force).Target } catch { }
            if ((Test-LinkExists $link) -and (Test-PathEqual $cur $target)) {
                Invoke-RemoveLink $link
            } else {
                Write-Warn "保留 $link：不是指向真源的托管链接"
                $skip++
                continue
            }
        }
        if ($script:DryRun) { Write-Plan "链接 $link -> $target"; $ok++; continue }
        switch (New-SkillLink $link $target) {
            'link'  { $ok++ }
            'copy'  { $ok++; Write-Warn "  $name 改为复制（该目录不支持联接，升级时会刷新）" }
            default { Write-Warn "  $name 创建失败（权限或占用）" }
        }
    }
    Write-Log "  $ok 条链接 -> $Dest"
    if ($skip -gt 0) { Write-Log "  跳过 $skip 个无法识别的同名条目" }
}

# 移除私有技能目录里指向真源的链接；无法识别的同名条目保留并告警
function Unlink-SkillsFrom {
    param([string]$Dest)
    if (-not (Test-Path -LiteralPath $Dest)) { return }
    # 整目录软链不能按条目清理，否则会穿透删掉真源
    if (Test-LinkExists $Dest) { return }
    $n = 0
    foreach ($e in (Get-ChildItem -LiteralPath $Dest -Force -Filter 'pua*' -ErrorAction SilentlyContinue)) {
        $cur = $null
        try { $cur = (Get-Item -LiteralPath $e.FullName -Force).Target } catch { }
        if ((Test-LinkExists $e.FullName) -and (Test-PathEqual $cur (Join-Path $script:Shared $e.Name))) {
            Invoke-RemoveLink $e.FullName
            $n++
        } else {
            Write-Warn "保留 $($e.FullName)：不是指向真源的托管链接"
        }
    }
    if ($n -gt 0) { Write-Log "  移除 $n 条链接：$Dest" }
}

# ---------------------------------------------------------------- 遗留清理
# 清理某个 agent 历史私有技能目录里指向真源的链接。
# 不看检测结果：工具卸载后残留的链接不清掉，同一技能会被加载两遍。
function Clear-LegacyLinksOf {
    param([string]$Id)
    $removed = 0
    foreach ($dir in (Get-AgentLegacyDirs $Id)) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        # 整目录软链不能按条目清理，否则会穿透删掉真源
        if (Test-LinkExists $dir) { continue }
        foreach ($e in (Get-ChildItem -LiteralPath $dir -Force -Filter 'pua*' -ErrorAction SilentlyContinue)) {
            if (-not (Test-LinkExists $e.FullName)) {
                Write-Warn "保留 $($e.FullName)：不是指向真源的托管链接"
                continue
            }
            $cur = $null
            try { $cur = (Get-Item -LiteralPath $e.FullName -Force).Target } catch { }
            if (Test-PathEqual $cur (Join-Path $script:Shared $e.Name)) {
                Invoke-RemoveLink $e.FullName
                $removed++
            } else {
                Write-Warn "保留 $($e.FullName)：不是指向真源的托管链接"
            }
        }
    }
    if ($removed -gt 0) { Write-Log "  $(Get-AgentLabel $Id)：清理 $removed 条历史链接" }
}

function Clear-LegacyLinks {
    foreach ($a in $script:Registry) { Clear-LegacyLinksOf $a.Id }
}

# ---------------------------------------------------------------- 各 agent 安装
function Install-Plugin {
    if ($script:DryRun) { Write-Plan "安装 Claude Code plugin pua@pua-skills（来源 $script:PuaSrc）"; return }
    try { & claude plugin marketplace add $script:PuaSrc 2>$null | Out-Null } catch { }
    & claude plugin install pua@pua-skills -y --json 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "Claude Code：plugin pua@pua-skills 已装（$(Get-RepoVersion)）"
    } else {
        Write-Warn 'plugin 安装失败，检查 claude plugin list'
    }
}

function Install-ExtraFileLink {
    param([string]$Id, [string]$Kind, [string]$Note)
    $dst = Get-ExtraTargetPath $Kind
    $src = Join-Sub $script:PuaSrc 'commands\pua.md'
    if ((Test-Path -LiteralPath $dst) -or (Test-LinkExists $dst)) {
        if (-not (Test-ExtraIsManaged $Kind $Id)) {
            Write-Warn "保留 $dst：不是安装器建立的链接（确认要覆盖请先手动移走）"
            return
        }
    }
    Invoke-Mkdir (Split-Path -Parent $dst)
    if ($script:DryRun) { Write-Plan "链接 $dst -> $src" } else { New-FileLink $dst $src }
    Write-Ok "$(Get-AgentLabel $Id)：$Note -> $dst"
}

function Install-Extras {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return }
    foreach ($kind in $a.Extra) {
        if ($kind -eq 'prompts') {
            Install-ExtraFileLink $Id 'prompts' '提示词链接'
        }
        elseif ($kind -eq 'command') {
            Install-ExtraFileLink $Id 'command' '/pua 命令链接'
        }
        elseif ($kind -eq 'extension') {
            $dst = Get-ExtensionDir $Id
            if ((Test-Path -LiteralPath $dst) -or (Test-LinkExists $dst)) {
                if (-not (Test-ExtraIsManaged 'extension' $Id)) {
                    Write-Warn "保留 $dst：不是安装器建立的扩展目录（确认要覆盖请先手动移走）"
                    continue
                }
            }
            Invoke-Mkdir (Split-Path -Parent $dst)
            Invoke-RemoveTree $dst
            Invoke-CopyDir (Join-Sub $script:PuaSrc 'pi\pua') $dst
            Write-Ok "$(Get-AgentLabel $Id)：扩展 -> $dst"
        }
        elseif ($kind -eq 'plugin') {
            if (Test-ClaudeCliAvailable) { Install-Plugin }
            else { Write-Warn '未找到 claude CLI，Claude Code 跳过（不写入任何文件）' }
        }
    }
}

# 按注册表分发：直读 agent 不写任何技能文件，只写附加落盘物；
# 非直读 agent 在私有技能目录建链接。
function Install-Agent {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return }

    if ($a.PrivateDir) {
        Link-SkillsInto (Get-HomePath $a.PrivateDir)
        Write-Ok "$(Get-AgentLabel $Id)：已链接到 ~\$($a.PrivateDir)"
    }
    if ($a.Universal -and $a.Extra.Count -eq 0) {
        Write-Log "  $(Get-AgentLabel $Id) 直读共享目录，无需安装文件"
    }
    Install-Extras $Id
}

# ---------------------------------------------------------------- 各 agent 卸载
function Uninstall-Extras {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return }
    foreach ($kind in $a.Extra) {
        if ($kind -eq 'prompts' -or $kind -eq 'command') {
            $p = Get-ExtraTargetPath $kind
            if (Test-ExtraIsManaged $kind $Id) { Invoke-RemoveLink $p }
            elseif ((Test-Path -LiteralPath $p) -or (Test-LinkExists $p)) { Write-Warn "保留 $p：不是安装器建立的链接" }
        }
        elseif ($kind -eq 'extension') {
            $dst = Get-ExtensionDir $Id
            if (Test-ExtraIsManaged 'extension' $Id) { Invoke-RemoveTree $dst }
            elseif ((Test-Path -LiteralPath $dst) -or (Test-LinkExists $dst)) { Write-Warn "保留 $dst：不是安装器建立的扩展目录" }
        }
        elseif ($kind -eq 'plugin') {
            if (Test-ClaudeCliAvailable) {
                if ($script:DryRun) { Write-Plan '卸载 Claude Code plugin pua@pua-skills' }
                elseif (Test-PuaPluginInstalled) { & claude plugin uninstall pua@pua-skills -y 2>$null | Out-Null }
            } else {
                Write-Warn '未找到 claude CLI，plugin 需手动卸载：claude plugin uninstall pua@pua-skills'
            }
        }
    }
}

# 只移除安装器建立的产物；无法识别的条目保留并告警
function Uninstall-Agent {
    param([string]$Id)
    $a = Get-AgentMeta $Id
    if (-not $a) { return }
    if ($a.PrivateDir) { Unlink-SkillsFrom (Get-HomePath $a.PrivateDir) }
    Uninstall-Extras $Id
    Clear-LegacyLinksOf $Id
    Write-Ok "$(Get-AgentLabel $Id)：已移除安装器建立的产物"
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

function Get-WiredAgents {
    $out = @()
    foreach ($a in $script:Registry) { if (Test-AgentWired $a.Id) { $out += $a.Id } }
    return $out
}

# 已就位且需要写文件的 agent：升级默认只刷新这些。
# 不写文件的直读 agent 没有专属资产，共享目录已在全局同步里刷新过了。
function Get-WiredWritingAgents {
    $out = @()
    foreach ($a in $script:Registry) {
        if ((Test-AgentWritesFiles $a.Id) -and (Test-AgentWired $a.Id)) { $out += $a.Id }
    }
    return $out
}

function Save-State {
    param([string[]]$AgentIds)
    if ($script:DryRun) { Write-Plan "写入状态文件 $script:StateFile"; return }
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
        Write-Log  ("        {0}" -f (Get-AgentMode $a.Id))
        if ((-not (Test-AgentDetected $a.Id)) -and (Test-AgentOwnAssets $a.Id)) {
            Write-Warn '    本机未检测到该工具，但存在该 agent 专属的 pua 资产残留（未自动删除，确认后可单独卸载）'
        }
        foreach ($broken in (Get-BrokenExtraLinks $a.Id)) {
            Write-Warn "    附加落盘物已断链：$broken（目标不存在，重新安装可修复）"
        }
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
    param([string[]]$Ids, [hashtable]$States, [hashtable]$Selectable, [int]$Cur, [hashtable]$Checked, [int]$Top)
    $width = 60
    try { $width = [Math]::Max(40, $Host.UI.RawUI.WindowSize.Width - 2) } catch { }
    if (-not (Set-CursorPos 0 $Top)) { return $false }
    for ($i = 0; $i -lt $Ids.Count; $i++) {
        if ($i -gt 0 -and -not (Set-CursorPos 0 ($Top + $i))) { return $false }
        $mark = '  '
        if ($i -eq $Cur) { $mark = '> ' }
        $box = '[ ]'
        $dim = $false
        if (-not $Selectable[$Ids[$i]]) { $box = ' - '; $dim = $true }
        elseif ($Checked.ContainsKey($Ids[$i])) { $box = '[x]' }
        $text = ' {0}{1} {2} · {3}' -f $mark, $box, (Get-AgentLabel $Ids[$i]), $States[$Ids[$i]]
        while ($text.Length -gt 0 -and (Get-DisplayWidth $text) -gt $width) {
            $text = $text.Substring(0, $text.Length - 1)
        }
        $pad = $width - (Get-DisplayWidth $text)
        if ($pad -gt 0) { $text = $text + (' ' * $pad) }
        $color = 'Gray'
        if ($dim) { $color = 'DarkGray' }
        elseif ($i -eq $Cur) { $color = 'Cyan' }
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
    $selectable = @{}
    foreach ($id in $ids) {
        $states[$id] = Get-AgentState $id
        $selectable[$id] = (Test-AgentWritesFiles $id)
    }

    $checked = @{}
    foreach ($p in $Preselect) {
        if ($p -and $selectable[$p]) { $checked[$p] = $true }
    }

    if (-not (Test-Interactive)) {
        # 非交互回退：序号输入
        Show-Status
        $defText = ($Preselect -join ',')
        Write-Log "请选择 agent（序号，逗号分隔；a=全部；回车=默认 $defText）"
        $ans = Read-Host
        if ([string]::IsNullOrWhiteSpace($ans)) { return $Preselect }
        if ($ans -eq 'a' -or $ans -eq 'A') {
            $sel = @($ids | Where-Object { $selectable[$_] })
            if ($sel.Count -eq 0) { Fail '没有可处理的 agent' }
            return $sel
        }
        $picked = @()
        foreach ($tok in ($ans -split ',')) {
            $t = $tok.Trim()
            if ($t -notmatch '^\d+$') { Fail "无效输入：$t" }
            $idx = [int]$t - 1
            if ($idx -lt 0 -or $idx -ge $ids.Count) { Fail "序号越界：$t" }
            # 与 TUI 保持一致：不写文件的 agent 不可选
            if (-not $selectable[$ids[$idx]]) {
                Fail "$(Get-AgentLabel $ids[$idx]) 直读共享目录、无需安装文件，不可选"
            }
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
        if (-not (Draw-Menu $ids $states $selectable $cur $checked $top)) {
            # 光标定位失败（窗口太小/缓冲不够）时清屏重画，保证不串行
            Clear-Host
            Write-Log ''
            Write-Log "  $Hint"
            Write-Host $keyHint -ForegroundColor DarkGray
            try { $top = $Host.UI.RawUI.CursorPosition.Y } catch { $top = 0 }
            [void](Draw-Menu $ids $states $selectable $cur $checked $top)
        }
        $k = Read-MenuKey
        switch ($k) {
            'up'    { $cur--; if ($cur -lt 0) { $cur = $ids.Count - 1 } }
            'down'  { $cur++; if ($cur -ge $ids.Count) { $cur = 0 } }
            'home'  { $cur = 0 }
            'end'   { $cur = $ids.Count - 1 }
            'space' {
                $id = $ids[$cur]
                if ($selectable[$id]) {
                    if ($checked.ContainsKey($id)) { $checked.Remove($id) } else { $checked[$id] = $true }
                }
            }
            'all'   {
                $sel = @($ids | Where-Object { $selectable[$_] })
                if ($checked.Count -ge $sel.Count) { $checked = @{} }
                else { $checked = @{}; foreach ($id in $sel) { $checked[$id] = $true } }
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

# 选中的 agent 里未检测到的给出告警，但仍然处理（给装在非常规路径的用户留逃生舱）。
# claude-code 缺 CLI 的情况由安装阶段单独处理，这里不重复告警。
function Write-UndetectedWarnings {
    param([string[]]$Ids)
    foreach ($id in $Ids) {
        if ($id -eq 'claude-code') { continue }
        if (-not (Test-AgentDetected $id)) {
            Write-Warn "$(Get-AgentLabel $id) 本机未检测到（PATH 中无对应可执行文件，也未安装应用），仍按显式点名继续处理"
        }
    }
}

# ---------------------------------------------------------------- 动作
function Invoke-Install {
    Write-Step '安装 pua 技能'
    # 先让用户确认，再动文件系统：状态判定不依赖源码目录，可以安全前置。
    # 否则在 TUI 里按 q 取消时，真源已同步、遗留链接已删，却提示「没有做任何修改」。

    $preselect = @()
    foreach ($a in $script:Registry) {
        if (-not (Test-AgentWritesFiles $a.Id)) { continue }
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
    Write-UndetectedWarnings $selected

    Save-Source
    Copy-SharedSkills
    Write-Step '清理历史遗留链接'
    Clear-LegacyLinks

    foreach ($id in $selected) {
        if ((Test-AgentInstalled $id) -and -not $Force) {
            Write-Log "  $(Get-AgentLabel $id) 已安装，跳过（-Force 可强制重装）"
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
    Write-Step '清理历史遗留链接'
    Clear-LegacyLinks

    $wired = Get-WiredWritingAgents
    if ($Agents) {
        $selected = Resolve-AgentsSpec $Agents
    } elseif ($Yes) {
        $selected = if ($wired.Count -gt 0) { $wired } else { Get-DetectedAgents }
    } else {
        $preselect = if ($wired.Count -gt 0) { $wired } else { Get-DetectedAgents }
        $selected = Select-Agents 'upgrade' '选择要升级的 agent' $preselect
        if ($selected.Count -eq 0) { Fail '已取消（没有做任何修改）' }
    }
    Write-UndetectedWarnings $selected

    foreach ($id in $selected) {
        # 升级不得为未检测到且无资产的 agent 新建文件
        if ((-not (Test-AgentDetected $id)) -and (-not (Test-AgentWired $id))) {
            Write-Warn "$(Get-AgentLabel $id) 未检测到且无 pua 资产，升级跳过（不新建任何文件）"
            continue
        }
        if ($id -eq 'claude-code') {
            if (Test-ClaudeCliAvailable) {
                if ($script:DryRun) {
                    Write-Plan '更新 Claude Code plugin pua@pua-skills'
                } else {
                    & claude plugin marketplace update pua-skills 2>$null | Out-Null
                    & claude plugin update pua@pua-skills 2>$null | Out-Null
                    if ($LASTEXITCODE -ne 0) {
                        & claude plugin install pua@pua-skills -y --json 2>$null | Out-Null
                    }
                    Write-Ok "Claude Code：plugin 已更新到 $(Get-RepoVersion)"
                }
            } else {
                Write-Warn '未找到 claude CLI，Claude Code 跳过（不写入任何文件）'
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
    $wired = Get-WiredAgents

    if ($Agents) {
        $selected = Resolve-AgentsSpec $Agents
    } elseif ($Yes) {
        if ($wired.Count -eq 0) { Write-Warn '没有检测到已接入的 agent'; return }
        $selected = $wired
    } else {
        if ($wired.Count -eq 0) { Write-Warn '没有检测到已接入的 agent'; return }
        $selected = Select-Agents 'uninstall' '选择要卸载的 agent' $wired
        if ($selected.Count -eq 0) { Fail '已取消（没有做任何修改）' }
    }

    # 卸载前先算清楚：卸完之后还有没有 agent 专属的 pua 资产。
    # 还有的话就不能删共享目录与源码，否则它们会显示「已接入」但实际已断链。
    # 只看专属资产：直读且无附加物的 agent 没有专属资产，不应该挡住彻底清理。
    $remaining = @()
    foreach ($a in $script:Registry) {
        if (-not (Test-AgentOwnAssets $a.Id)) { continue }
        if ($selected -contains $a.Id) { continue }
        $remaining += $a.Id
    }
    $full = ($remaining.Count -eq 0)

    foreach ($id in $selected) { Uninstall-Agent $id }

    $doPurge = [bool]$Purge
    if ($doPurge -and -not $full) {
        Write-Warn "--purge 只在全量卸载时生效；仍有 agent 保留专属 pua 资产（$($remaining -join ' ')），已忽略"
        $doPurge = $false
    }
    if ($full -and -not $doPurge -and (Test-Interactive) -and -not $script:DryRun) {
        $ans = Read-Host "是否同时删除共享目录 $script:Shared\pua* ？ [y/N]"
        if ($ans -match '^(y|Y|yes|YES)$') { $doPurge = $true }
    }
    if ($doPurge) {
        $names = Get-SkillNames
        if ($names.Count -eq 0) {
            Write-Warn "无法枚举技能清单（本地源码缺失），共享目录未删除，请手动确认：$script:Shared"
        } else {
            foreach ($name in $names) { Invoke-RemoveTree (Join-Path $script:Shared $name) }
            Write-Ok '共享技能已删除'
        }
        if ($script:DryRun) {
            Write-Plan "删除本地源码 $script:PuaSrc"
        } elseif ($script:PurgeExplicit) {
            Invoke-RemoveTree $script:PuaSrc
            Write-Ok '源码已删除'
        } else {
            $ans = Read-Host "是否同时删除本地源码 $script:PuaSrc ？ [y/N]"
            if ($ans -match '^(y|Y|yes|YES)$') {
                Invoke-RemoveTree $script:PuaSrc
                Write-Ok '源码已删除'
            }
        }
    }

    if ($full) {
        if ($script:DryRun) { Write-Plan "删除状态文件 $script:StateFile" }
        elseif (Test-Path -LiteralPath $script:StateFile) { Remove-Item -LiteralPath $script:StateFile -Force }
    } else {
        Save-State (Get-InstalledAgents)
    }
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