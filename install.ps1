<#
.SYNOPSIS
    在 Windows PowerShell 5.1+ 上安装 Defect Resolution skill。

.DESCRIPTION
    把本仓库的 skill 复制到 Claude Code 的 skills 目录，并做环境体检。

    为什么需要它：
      本 skill 的取证脚本用 Bash 写成（Git for Windows 自带 Git Bash）。
      Windows 上直接用 PowerShell 跑不了 .sh，所以安装时必须：
        1) 定位 Git Bash（Git for Windows 安装包里的 bash.exe）
        2) 把它所在的 bin 目录写进用户 PATH（或至少告诉 Claude Code 去哪找）
        3) 验证 git / bash / python 都可用

    幂等：重复运行会覆盖更新，不会产生副本。

.PARAMETER Target
    安装目标目录。默认 %USERPROFILE%\.claude\skills\defect-resolution

.PARAMETER Scope
    User（默认，只装给当前用户）或 AllUsers（装到 ProgramData，需要管理员）

.PARAMETER Force
    即使目标已存在也覆盖（默认行为就是覆盖，此参数用于显式确认）

.PARAMETER NoPath
    不修改用户 PATH（只做安装与体检）

.PARAMETER Uninstall
    卸载：删除安装目录并移除 PATH 条目

.NOTES
    安全边界：
      * 安装与卸载都会先做目标目录安全校验（Normalize-InstallTarget +
        Test-SafeInstallTarget）。磁盘根目录、用户主目录、系统目录、
        源码仓库本身/其父目录/其内部目录一律拒绝。
      * 卸载必须能在目标目录里找到本工具写的 .install-info.json，
        否则只提示不删除 —— 绝不因为"目录里有个同名文件"就递归删除。
      * PATH 只移除**本工具自己添加**的条目（依据安装元数据里的
        addedToPath 与 bashBinDir），且在删除目录**之前**处理。

.EXAMPLE
    .\install.ps1
    # 安装到当前用户并自动配置 PATH

.EXAMPLE
    .\install.ps1 -Scope AllUsers
    # 为所有用户安装（需要管理员权限）

.EXAMPLE
    .\install.ps1 -Uninstall
    # 卸载
#>

[CmdletBinding()]
param(
    [string] $Target,
    [ValidateSet('User', 'AllUsers')]
    [string] $Scope = 'User',
    [switch] $Force,
    [switch] $NoPath,
    [switch] $Uninstall
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------------------
# 输出辅助
# ---------------------------------------------------------------------------
function Write-Ok   { param($m) Write-Host "[OK]   $m" -ForegroundColor Green }
function Write-Info { param($m) Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Write-Warn2{ param($m) Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Write-Err  { param($m) Write-Host "[FAIL] $m" -ForegroundColor Red }
function Write-Step { param($m) Write-Host ""; Write-Host "==> $m" -ForegroundColor Magenta }

# ---------------------------------------------------------------------------
# 路径：把 Unix 风格的 Git Bash 路径转成 Windows 路径，反之亦然
# ---------------------------------------------------------------------------
function ConvertTo-WindowsPath {
    param([string] $Path)
    if (-not $Path) { return $Path }
    $p = $Path -replace '\\', '/'
    if ($p -match '^([A-Za-z]):/(.*)$') {
        return "$($Matches[1]):\" + ($Matches[2] -replace '/', '\')
    }
    # /c/Users/... -> C:\Users\...
    if ($p -match '^/([A-Za-z])/(.*)$') {
        return "$($Matches[1]):\" + ($Matches[2] -replace '/', '\')
    }
    return $Path
}

function ConvertTo-BashPath {
    param([string] $Path)
    if (-not $Path) { return $Path }
    $full = $Path
    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { }
    if ($full -match '^([A-Za-z]):\\(.*)$') {
        return "/$($Matches[1].ToLower())/" + ($Matches[2] -replace '\\', '/')
    }
    return ($full -replace '\\', '/')
}

# ---------------------------------------------------------------------------
# 安装目标目录的安全校验
#
# 为什么需要：-Target 是用户可控的，而卸载会对它执行
# `Remove-Item -Recurse -Force`。如果用户（或脚本）误传了 C:\ 、用户主目录、
# 系统目录或源码仓库本身，一次卸载就会删掉不该删的东西 —— 且不可逆。
#
# 三道防线：
#   1. Normalize-InstallTarget  把路径规范化（绝对化 + 去掉尾部分隔符 +
#      解析符号链接/Junction），消除「同一目录的多种写法」。
#   2. Test-SafeInstallTarget   拒绝一切危险目标（磁盘根、用户主目录、
#      系统目录、源码仓库本身/父目录/内部目录）。
#   3. Test-ManagedInstallDirectory  卸载时校验 .install-info.json，
#      确认这个目录确实是本工具安装的，才允许删除。
# ---------------------------------------------------------------------------

function Normalize-InstallTarget {
    <#
        把目标路径规范化成可比对的绝对路径。
        - 绝对化（相对路径基于当前目录解析）
        - 去掉尾部的 '\' 与 '/'（根目录 C:\ 除外）
        - 解析 Reparse Point（Junction / 符号链接）到真实目标 ——
          否则 "C:\safe" 指向 "C:\" 时可以绕过根目录检查
    #>
    param([string] $Path)
    if (-not $Path) { return $null }

    $full = $null
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
    } catch {
        Write-Err "目标路径无效：$Path —— $($_.Exception.Message)"
        return $null
    }
    if (-not $full) { return $null }

    # 去掉尾部分隔符，但保留盘符根（C:\ 与 C:）
    while ($full.Length -gt 3 -and ($full.EndsWith('\') -or $full.EndsWith('/'))) {
        $full = $full.Substring(0, $full.Length - 1)
    }
    $full = $full -replace '/', '\'

    # 解析符号链接 / Junction：取它指向的真实路径。
    # 只在路径**存在**时解析；不存在时保持原样（后续会创建它）。
    try {
        if (Test-Path -LiteralPath $full) {
            $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
            if ($item.PSObject.Properties['Target'] -and $item.Target) {
                $target = $item.Target
                if ($target -is [System.Array]) { $target = $target[0] }
                if ($target -and -not [System.IO.Path]::IsPathRooted($target)) {
                    $target = Join-Path (Split-Path -Parent $full) $target
                }
                if ($target) {
                    $resolved = [System.IO.Path]::GetFullPath($target)
                    while ($resolved.Length -gt 3 -and ($resolved.EndsWith('\') -or $resolved.EndsWith('/'))) {
                        $resolved = $resolved.Substring(0, $resolved.Length - 1)
                    }
                    $full = $resolved
                }
            }
        }
    } catch {
        # 解析失败不致命 —— 后续 Test-SafeInstallTarget 仍会做字符串级检查
    }
    return $full
}

function Test-PathIsUnder {
    <#
        $Child 是否在 $Parent 之内（含 $Parent 本身）。
        大小写不敏感（Windows 语义）。$Parent 必须已规范化。
    #>
    param([string] $Child, [string] $Parent)
    if (-not $Child -or -not $Parent) { return $false }
    $c = $Child.TrimEnd('\')
    $p = $Parent.TrimEnd('\')
    if ($c -ieq $p) { return $true }
    return $c.StartsWith($p + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-SafeInstallTarget {
    <#
        目标目录是否**安全**（可以安装 / 可以删除）。
        返回 $true 表示安全；$false 表示危险，必须拒绝执行。
        危险目标一律是硬失败（exit 1），不是"警告后继续"。
    #>
    param(
        [string] $Target,
        [string] $RepoRoot
    )
    if (-not $Target) {
        Write-Err "目标目录为空，拒绝执行。"
        return $false
    }

    # ① 磁盘根目录：C:\ D:\ \\server\share\
    $driveRoot = $false
    if ($Target -match '^([A-Za-z]):\\?$') { $driveRoot = $true }
    if ($Target -match '^\\\\[^\\]+\\[^\\]+\\?$') { $driveRoot = $true }   # UNC 共享根
    if ($driveRoot) {
        Write-Err "拒绝操作磁盘根目录：$Target"
        Write-Host "        这是灾难性误操作（会删除整个盘），已中止。" -ForegroundColor Yellow
        return $false
    }

    # ② 用户主目录本身（以及 systemdrive 根）
    #    注意：变量名**不能**叫 $home —— PowerShell 的 $HOME 是只读常量，
    #    在函数里赋值会直接抛"无法覆盖变量 HOME"错误。
    $userHome = $null
    try { $userHome = [System.IO.Path]::GetFullPath($env:USERPROFILE) } catch { }
    if ($userHome) {
        $userHome = $userHome.TrimEnd('\')
        if ($Target.TrimEnd('\') -ieq $userHome) {
            Write-Err "拒绝操作用户主目录：$Target"
            Write-Host "        主目录不是安装目标，请用子目录（如 $userHome\.claude\skills\defect-resolution）。" -ForegroundColor Yellow
            return $false
        }
    }
    $sysRoot = $env:SystemDrive
    if ($sysRoot) {
        $sysRootFull = "$sysRoot\"
        if ($Target -ieq $sysRootFull -or $Target -ieq $sysRoot) {
            Write-Err "拒绝操作系统盘根目录：$Target"
            return $false
        }
    }

    # ③ Windows 系统目录 / 重要程序目录
    $protected = @(
        $env:SystemRoot,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        $env:System32,
        $env:WINDIR,
        "$env:SystemRoot\System32",
        "$env:SystemRoot\SysWOW64"
    )
    foreach ($p in $protected) {
        if (-not $p) { continue }
        try { $pn = [System.IO.Path]::GetFullPath($p) } catch { continue }
        if ($Target.TrimEnd('\') -ieq $pn.TrimEnd('\')) {
            Write-Err "拒绝操作系统目录：$Target"
            Write-Host "        系统目录不是安装目标，已中止。" -ForegroundColor Yellow
            return $false
        }
    }

    # ④ 与源码仓库的关系：本身 / 父目录 / 内部目录 全部拒绝。
    #    源码仓库里可能有用户的未提交工作，删掉就找不回来了。
    if ($RepoRoot) {
        try {
            $repoNorm = Normalize-InstallTarget $RepoRoot
            if ($repoNorm) {
                if ($Target.TrimEnd('\') -ieq $repoNorm.TrimEnd('\')) {
                    Write-Err "拒绝把源码仓库目录当作安装目标：$Target"
                    Write-Host "        这会覆盖/删除你的源码。已中止。" -ForegroundColor Yellow
                    return $false
                }
                if (Test-PathIsUnder $Target $repoNorm) {
                    Write-Err "拒绝把安装目标放在源码仓库内部：$Target"
                    Write-Host "        源码仓库（$repoNorm）内不允许安装，以免破坏用户工作区。" -ForegroundColor Yellow
                    return $false
                }
                if (Test-PathIsUnder $repoNorm $Target) {
                    Write-Err "拒绝把源码仓库的父目录当作安装目标：$Target"
                    Write-Host "        卸载时会递归删除该目录，源码仓库（$repoNorm）会被一并删除。已中止。" -ForegroundColor Yellow
                    return $false
                }
            }
        } catch {
            Write-Warn2 "无法判定目标与源码仓库的关系：$($_.Exception.Message)"
        }
    }
    return $true
}

function Test-ManagedInstallDirectory {
    <#
        目标目录是否是**本工具管理的**安装目录。
        判据：目录里存在 .install-info.json，且其中的 targetDir 与当前目标一致。
        没有有效标记 → 返回 $false（调用方不得递归删除）。
    #>
    param([string] $Target)
    if (-not $Target -or -not (Test-Path -LiteralPath $Target)) { return $false }
    $metaPath = Join-Path $Target '.install-info.json'
    if (-not (Test-Path -LiteralPath $metaPath)) { return $false }
    try {
        $meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json
        if (-not $meta) { return $false }
        # 元数据必须自洽：targetDir 与实际目录一致
        if ($meta.PSObject.Properties.Name -contains 'targetDir' -and $meta.targetDir) {
            $mt = Normalize-InstallTarget $meta.targetDir
            if ($mt -and ($mt.TrimEnd('\') -ine $Target.TrimEnd('\'))) { return $false }
        }
        # 必须有 skill 的标志性文件，否则不是本工具装的
        $hasSkill = Test-Path -LiteralPath (Join-Path $Target 'SKILL.md')
        if (-not $hasSkill) { return $false }
        return $true
    } catch {
        # 元数据损坏 → 安全降级：视为"非本工具管理"，不删
        Write-Warn2 "安装元信息无法解析（视为非本工具管理的目录，不删除）：$($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# 环境探测
# ---------------------------------------------------------------------------
function Get-GitBash {
    <#
        定位 Git Bash。优先级：
          1) PATH 里的 bash.exe 且它属于 Git for Windows（目录含 usr\bin）
          2) 常见安装路径（GitHubDesktop / VS Code / Git for Windows）
          3) 注册表
        返回 bash.exe 的完整路径，找不到则返回 $null
    #>
    $candidates = New-Object System.Collections.Generic.List[string]

    # 1) PATH 上的 bash
    foreach ($b in @('bash.exe')) {
        $cmd = Get-Command $b -ErrorAction SilentlyContinue
        if ($cmd) { $candidates.Add($cmd.Source) }
    }

    # 2) 常见安装位置
    $known = @(
        "$env:ProgramFiles\Git\bin\bash.exe",
        "${env:ProgramFiles(x86)}\Git\bin\bash.exe",
        "$env:LOCALAPPDATA\Programs\Git\bin\bash.exe",
        "$env:LOCALAPPDATA\GitHubDesktop\app-*\resources\app\git\cmd\bash.exe",
        "$env:ProgramFiles\Microsoft VS Code\resources\app\extensions\git\dist\git-bash.exe",
        "$env:LOCALAPPDATA\Programs\Microsoft VS Code\resources\app\extensions\git\dist\git-bash.exe"
    )
    foreach ($k in $known) {
        if ($k -like '*`**') {
            Get-ChildItem -Path $k -ErrorAction SilentlyContinue | ForEach-Object { $candidates.Add($_.FullName) }
        } else {
            $candidates.Add($k)
        }
    }

    # 3) 注册表
    foreach ($key in @(
        'HKLM:\SOFTWARE\GitForWindows',
        'HKCU:\SOFTWARE\GitForWindows'
    )) {
        try {
            $v = (Get-ItemProperty -Path $key -ErrorAction Stop).InstallPath
            if ($v) { $candidates.Add((Join-Path $v 'bin\bash.exe')) }
        } catch { }
    }

    foreach ($c in $candidates) {
        if (-not $c) { continue }
        if (-not (Test-Path -LiteralPath $c)) { continue }
        # Git Bash 的判定：同级目录应有 usr\bin 或 ..\usr\bin
        $dir = Split-Path -Parent $c
        if ((Test-Path (Join-Path $dir 'usr\bin')) -or
            (Test-Path (Join-Path (Split-Path -Parent $dir) 'usr\bin'))) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    return $null
}

function Get-ToolPath {
    param([string] $Name, [string[]] $Extra = @())
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($e in $Extra) {
        if (Test-Path -LiteralPath $e) { return (Resolve-Path -LiteralPath $e).Path }
    }
    return $null
}

function Test-CommandRuns {
    param([string] $Exe, [string[]] $CmdArgs)
    try {
        & $Exe @CmdArgs 2>&1 | Out-Null
        return $LASTEXITCODE -eq 0
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# PATH 管理（用户级）
# ---------------------------------------------------------------------------
function Get-UserPath {
    $raw = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($null -eq $raw) { return @() }
    return @($raw -split ';' | Where-Object { $_ -ne '' })
}

function Set-UserPathEntries {
    param([string[]] $Entries, [string[]] $Remove)
    $current = Get-UserPath
    $result = New-Object System.Collections.Generic.List[string]

    foreach ($p in $current) {
        # 移除旧条目（大小写不敏感）
        $hit = $false
        foreach ($r in $Remove) {
            if ($p.TrimEnd('\') -ieq $r.TrimEnd('\')) { $hit = $true; break }
        }
        if (-not $hit) { $result.Add($p) }
    }
    foreach ($e in $Entries) {
        $dup = $false
        foreach ($p in $result) {
            if ($p.TrimEnd('\') -ieq $e.TrimEnd('\')) { $dup = $true; break }
        }
        if (-not $dup) { $result.Add($e) }
    }
    [Environment]::SetEnvironmentVariable('Path', ($result -join ';'), 'User')
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
$repoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$skillName = 'defect-resolution'

if (-not $Target) {
    if ($Scope -eq 'AllUsers') {
        $Target = Join-Path $env:ProgramData ".claude\skills\$skillName"
    } else {
        $Target = Join-Path $env:USERPROFILE ".claude\skills\$skillName"
    }
}
$Target = ConvertTo-WindowsPath $Target

Write-Host ""
Write-Host "  Defect Resolution —— Windows 安装程序" -ForegroundColor Cyan
Write-Host "  仓库：$repoRoot" -ForegroundColor DarkGray
Write-Host "  目标：$Target" -ForegroundColor DarkGray
Write-Host ""

# --- 目标目录安全校验（安装与卸载共用）----------------------------------------
# 规范化 → 拒绝危险目标。危险目标一律**硬失败**，不做"警告后继续"。
$Target = Normalize-InstallTarget $Target
if (-not $Target) {
    Write-Host ""
    Write-Host "目标目录无效，已中止。" -ForegroundColor Red
    exit 1
}
if (-not (Test-SafeInstallTarget -Target $Target -RepoRoot $repoRoot)) {
    Write-Host ""
    Write-Host "已中止：目标目录不安全，未做任何改动。" -ForegroundColor Red
    exit 1
}

# --- 卸载 ---
if ($Uninstall) {
    Write-Step "卸载"

    # ① **先**读安装元信息 —— 旧实现先删目录再读元信息，
    #    结果元数据已经不存在，无法判断 PATH 是不是本工具加的。
    $meta = $null
    $metaPath = Join-Path $Target '.install-info.json'
    if (Test-Path -LiteralPath $metaPath) {
        try {
            $meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json
        } catch {
            Write-Warn2 "安装元信息已损坏（$($_.Exception.Message)）—— 无法判断 PATH 归属，将**保留** PATH 条目。"
            $meta = $null
        }
    } else {
        Write-Info "未找到安装元信息 .install-info.json"
    }

    # ② 路径元信息（不依赖当前 Git Bash 安装位置 —— 用户可能已经移动/升级过 Git）
    $origBashBinDir = $null
    $weAddedPath = $false
    if ($meta) {
        if ($meta.PSObject.Properties.Name -contains 'bashBinDir' -and $meta.bashBinDir) {
            $origBashBinDir = $meta.bashBinDir
        }
        if ($meta.PSObject.Properties.Name -contains 'addedToPath' -and $meta.addedToPath -eq $true) {
            $weAddedPath = $true
        }
    }

    # ③ 删除目录 —— 必须是本工具管理的目录才删
    $deleted = $false
    if (Test-Path -LiteralPath $Target) {
        if (Test-ManagedInstallDirectory -Target $Target) {
            try {
                Remove-Item -LiteralPath $Target -Recurse -Force
                Write-Ok "已删除 $Target"
                $deleted = $true
            } catch {
                Write-Err "删除失败：$($_.Exception.Message)"
            }
        } else {
            Write-Err "该目录不是本工具的安装目录（缺少有效的 .install-info.json）—— 已**拒绝**递归删除。"
            Write-Host "        如确认要删除，请手动处理：$Target" -ForegroundColor DarkGray
        }
    } else {
        Write-Info "目标目录不存在，跳过"
    }

    # ④ PATH 清理 —— 依据**原始元信息**，而不是当前探测到的 Git Bash 位置。
    #    用户升级/移动了 Git for Windows 之后，当前 bash.exe 的目录已经变了，
    #    但当初加进 PATH 的是老目录 —— 必须按元信息里的原始值清理。
    if ($weAddedPath -and $origBashBinDir) {
        $current = Get-UserPath
        $present = $false
        foreach ($p in $current) {
            if ($p.TrimEnd('\') -ieq $origBashBinDir.TrimEnd('\')) { $present = $true; break }
        }
        if ($present) {
            Set-UserPathEntries -Entries @() -Remove @($origBashBinDir)
            Write-Ok "已从用户 PATH 移除 Git Bash 目录：$origBashBinDir"
        } else {
            Write-Info "用户 PATH 中已无该条目，无需清理：$origBashBinDir"
        }
    } elseif ($meta) {
        # 元数据说不是本工具加的 → 保留（用户自己配的，别动）
        Write-Info "保留 PATH 中的 Git Bash 目录（不是本工具添加的，或由用户自行配置）"
        if ($origBashBinDir) {
            Write-Host "        如需手动移除：$origBashBinDir" -ForegroundColor DarkGray
        }
    } else {
        Write-Warn2 "没有可靠的安装元信息，**不改动** PATH（无法判断哪条是本工具加的）"
    }

    Write-Host ""
    if ($deleted) {
        Write-Host "卸载完成。" -ForegroundColor Green
    } else {
        Write-Host "卸载未删除任何文件（见上方原因）。" -ForegroundColor Yellow
    }
    Write-Host ""
    exit 0
}

# --- 1. 环境体检 ---
Write-Step "1/5 环境体检"

$gitExe = Get-ToolPath 'git.exe' @("$env:ProgramFiles\Git\cmd\git.exe", "${env:ProgramFiles(x86)}\Git\cmd\git.exe")
if (-not $gitExe) {
    Write-Err "找不到 git.exe"
    Write-Host ""
    Write-Host "请先安装 Git for Windows：" -ForegroundColor Yellow
    Write-Host "  https://git-scm.com/download/win" -ForegroundColor Cyan
    Write-Host "安装时勾选「Git from the command line」，然后重新运行本脚本。" -ForegroundColor Yellow
    exit 1
}
Write-Ok "git: $gitExe"

$gitBash = Get-GitBash
if (-not $gitBash) {
    Write-Err "找不到 Git Bash（bash.exe）"
    Write-Host ""
    Write-Host "本 skill 的取证脚本用 Bash 写成，需要 Git for Windows 自带的 Git Bash。" -ForegroundColor Yellow
    Write-Host "请确认已安装 Git for Windows：https://git-scm.com/download/win" -ForegroundColor Cyan
    Write-Host "若装在非常规位置，可把 bash.exe 所在目录加入 PATH 后重试。" -ForegroundColor Yellow
    exit 1
}
Write-Ok "bash: $gitBash"

$pythonExe = Get-ToolPath 'python.exe' @("$env:LOCALAPPDATA\Programs\Python\Python314\python.exe")
if (-not $pythonExe) { $pythonExe = Get-ToolPath 'python3.exe' }
if (-not $pythonExe) {
    $py = Get-Command 'py.exe' -ErrorAction SilentlyContinue
    if ($py) { $pythonExe = $py.Source }
}
if (-not $pythonExe) {
    Write-Warn2 "找不到 Python —— 符号抽取器 extract_symbols.py 将不可用"
    Write-Host "        其余取证脚本（纯 Bash + git）不受影响。建议安装 Python 3.8+：https://python.org" -ForegroundColor DarkGray
} else {
    Write-Ok "python: $pythonExe"
}

# git 版本与仓库完整性能力
try {
    $gv = (& $gitExe --version) -join ' '
    Write-Info $gv
} catch { }

# --- 2. 安装文件 ---
Write-Step "2/5 安装 skill 文件"

# 优先在**临时目录**里准备文件，全部成功后再搬到正式目录 ——
# 避免中途失败留下"半安装"状态（文件拷了一半、元信息没写）。
$staging = $null
$items = @('SKILL.md', 'scripts', 'references', '.claude-plugin', 'LICENSE', 'README.md')
try {
    $staging = Join-Path ([System.IO.Path]::GetTempPath()) ("dr-stage-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $staging -Force | Out-Null

    $copied = 0
    foreach ($item in $items) {
        $src = Join-Path $repoRoot $item
        if (-not (Test-Path -LiteralPath $src)) {
            Write-Warn2 "跳过（源不存在）：$item"
            continue
        }
        $dst = Join-Path $staging $item
        try {
            Copy-Item -LiteralPath $src -Destination $dst -Recurse -Force
            $copied++
            Write-Ok "已准备 $item"
        } catch {
            throw "准备 $item 失败：$($_.Exception.Message)"
        }
    }
    if ($copied -eq 0) {
        throw "没有任何文件被复制（源码仓库 $repoRoot 里找不到 skill 文件）"
    }
} catch {
    Write-Err "准备安装文件失败：$($_.Exception.Message)"
    if ($staging -and (Test-Path -LiteralPath $staging)) {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Host ""
    Write-Host "已中止：未修改目标目录。" -ForegroundColor Red
    exit 1
}

# 正式目录：先建出来，再把 staging 的内容搬进去
if (-not (Test-Path -LiteralPath $Target)) {
    try {
        New-Item -ItemType Directory -Path $Target -Force | Out-Null
        Write-Ok "已创建目标目录"
    } catch {
        Write-Err "无法创建目标目录 $Target ：$($_.Exception.Message)"
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        exit 1
    }
}
foreach ($item in $items) {
    $src = Join-Path $staging $item
    if (-not (Test-Path -LiteralPath $src)) { continue }
    $dst = Join-Path $Target $item
    try {
        if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
        Copy-Item -LiteralPath $src -Destination $dst -Recurse -Force
    } catch {
        Write-Err "安装 $item 失败：$($_.Exception.Message)"
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        exit 1
    }
}
Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
Write-Ok "skill 文件安装完成"

# --- 3. 配置 PATH ---
Write-Step "3/5 配置 PATH"
$binDir = Split-Path -Parent $gitBash
$addedToPath = $false
if ($NoPath) {
    Write-Info "已按 -NoPath 跳过 PATH 修改"
    Write-Host "        Claude Code 仍可通过绝对路径调用脚本。" -ForegroundColor DarkGray
} elseif ($Scope -eq 'AllUsers') {
    # AllUsers 装到 ProgramData，但**不**改机器级 PATH ——
    # 改机器级 PATH 需要管理员权限，而且会影响所有用户的会话；
    # 静默地拿用户级 PATH 顶替同样是错的（那不是"所有用户"的配置）。
    # 明确告知用户该怎么做。
    Write-Info "AllUsers 模式：已安装到 $Target，但**未修改**任何 PATH。"
    Write-Host "        机器级 PATH 需要管理员权限且会影响所有用户，本脚本不自动修改。" -ForegroundColor DarkGray
    Write-Host "        如需让所有用户都能用，请由管理员把 Git Bash 目录加入系统 PATH：" -ForegroundColor DarkGray
    Write-Host "          $binDir" -ForegroundColor DarkGray
} else {
    $userPath = Get-UserPath
    $already = $false
    foreach ($p in $userPath) {
        if ($p.TrimEnd('\') -ieq $binDir.TrimEnd('\')) { $already = $true; break }
    }
    if ($already) {
        Write-Ok "PATH 已包含 Git Bash 目录：$binDir"
    } else {
        Set-UserPathEntries -Entries @($binDir) -Remove @()
        $addedToPath = $true
        Write-Ok "已把 Git Bash 目录加入用户 PATH：$binDir"
        Write-Host "        （新开的终端才会生效；当前会话可用 `$env:Path = `$env:Path + ';$binDir' 立即生效）" -ForegroundColor DarkGray
    }
}

# --- 4. 写入安装元信息 ---
Write-Step "4/5 写入安装元信息"
# 元信息是卸载时唯一的依据 —— 必须写全：
#   bashBinDir  原始的 Git Bash 目录（用户之后升级/移动了 Git，也要按这个清理 PATH）
#   addedToPath 本次安装**是否真的**添加了 PATH 条目（卸载只删这一条）
#   scope       安装作用域（User / AllUsers）
#   targetDir   目标目录（卸载时校验"这个目录确实是本工具的"）
$meta = [ordered]@{
    installedAt   = (Get-Date).ToString('o')
    version       = '0.1.0'
    repoRoot      = $repoRoot
    bashPath      = $gitBash
    bashBinDir    = $binDir
    addedToPath   = $addedToPath
    scope         = $Scope
    gitPath       = $gitExe
    pythonPath    = $pythonExe
    targetDir     = $Target
    psVersion     = $PSVersionTable.PSVersion.ToString()
}
try {
    # 用 UTF8（无 BOM）写。PS 5.1 的 -Encoding UTF8 会带 BOM，
    # 而 ConvertFrom-Json 能读带 BOM 的文件，所以这里无碍；
    # 但为保持与其他 JSON 一致，显式用 UTF8 并去掉 BOM。
    $json = $meta | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText((Join-Path $Target '.install-info.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok "已写入 .install-info.json"
} catch {
    Write-Warn2 "写入元信息失败（不影响功能，但卸载时将无法自动清理 PATH）：$($_.Exception.Message)"
}

# --- 5. 自检 ---
Write-Step "5/5 安装自检"
$selfTestOk = $true

# 5a) skill 结构
foreach ($need in @('SKILL.md', 'scripts\collect.sh', 'scripts\verify.sh', 'scripts\version_bisect.sh')) {
    $p = Join-Path $Target $need
    if (Test-Path -LiteralPath $p) {
        Write-Ok "存在 $need"
    } else {
        Write-Err "缺失 $need"
        $selfTestOk = $false
    }
}

# 5b) 脚本可执行（在 Git Bash 里跑一次 --help 级别检查）
#     用 bash <script> --help 而不是 bash -lc "..."，避免引号嵌套问题
$probe = Join-Path $Target 'scripts\anchor.sh'
if (Test-Path -LiteralPath $probe) {
    try {
        $out = & $gitBash (ConvertTo-BashPath $probe) --help 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "脚本可被 Git Bash 正常执行"
        } else {
            Write-Err "脚本执行异常（exit=$LASTEXITCODE）"
            Write-Host ($out | Select-Object -First 5) -ForegroundColor DarkGray
            $selfTestOk = $false
        }
    } catch {
        Write-Err "脚本执行抛异常：$($_.Exception.Message)"
        $selfTestOk = $false
    }
}

# 5c) 冒烟测试（跑真实回归套件里的一个场景）
#     注意：不要用 bash -lc "..." 内嵌复杂引号 —— 分号等字符会被 shell 提前解释。
#     改为把脚本写到临时文件，再用 bash <file> <args...> 调用。
$testScript = Join-Path $Target 'scripts\collect.sh'
if ($selfTestOk -and (Test-Path -LiteralPath $testScript)) {
    $smoke = @'
D=$(mktemp -d) || exit 1
cd "$D" || exit 1
git init -q -b main . >/dev/null 2>&1
git config user.email t@t
git config user.name t
mkdir -p src
printf 'int f(void){return 1;}\n' > src/a.c
git add -A >/dev/null 2>&1
git commit -qm v1 >/dev/null 2>&1
git tag v1.0
printf 'int f(void){return 2;}\n' > src/a.c
git commit -qam fix >/dev/null 2>&1
git tag v2.0
# 用法：collect.sh <repo> <A> <B> [选项] —— repo 必须是第一个位置参数
OUT=$(bash "$1" "$D" v1.0 v2.0 --path src/a.c --sym "return 2;" --min-weight 2 2>&1)
if echo "$OUT" | grep -q 'CAND|'; then
  echo SMOKE_OK
else
  echo "$OUT" | tail -20
  echo SMOKE_FAIL
fi
cd /; rm -rf "$D"
'@
    $tmpProbe = Join-Path $env:TEMP "dr_smoke_$([guid]::NewGuid().ToString('N')).sh"
    # 用 ASCII 写，避免 Git Bash 读 UTF-8 无 BOM 出问题
    Set-Content -LiteralPath $tmpProbe -Value $smoke -Encoding ASCII
    try {
        # 用 bash <script> <arg> 而不是 bash -lc "..."，避免引号嵌套问题
        $res = & $gitBash $tmpProbe (ConvertTo-BashPath $testScript) 2>&1
        if ($res -match 'SMOKE_OK') {
            Write-Ok "取证管线冒烟测试通过"
        } else {
            Write-Err "冒烟测试未通过"
            Write-Host ($res | Select-Object -First 10) -ForegroundColor DarkGray
            $selfTestOk = $false
        }
    } catch {
        Write-Err "冒烟测试异常：$($_.Exception.Message)"
        $selfTestOk = $false
    } finally {
        Remove-Item -LiteralPath $tmpProbe -Force -ErrorAction SilentlyContinue
    }
}

# --- 完成 ---
Write-Host ""
if ($selfTestOk) {
    Write-Host "  安装成功。" -ForegroundColor Green
    Write-Host ""
    Write-Host "  使用方式（重启 Claude Code 后生效）：" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "   帮我确认这个 bug 是在哪个版本、哪次提交修好的：" -ForegroundColor White
    Write-Host "   仓库：<本地目录 或 https://github.com/yanyan2015/defect-resolution.git>" -ForegroundColor DarkGray
    Write-Host "   问题版本：v1.0.0   修复版本：v2.0.0" -ForegroundColor DarkGray
    Write-Host "   报错：<粘贴错误日志>" -ForegroundColor DarkGray
    Write-Host "   出问题的地方：<文件:行范围>" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  手动调用脚本（在 PowerShell 里）：" -ForegroundColor Cyan
    $example = "& '$gitBash' '$((ConvertTo-BashPath (Join-Path $Target 'scripts\collect.sh')))' <repo> v1.0 v2.0 --path <file>"
    Write-Host "   $example" -ForegroundColor DarkGray
    Write-Host ""
    exit 0
} else {
    Write-Host "  安装完成，但自检未全部通过。" -ForegroundColor Yellow
    Write-Host "  请把上面的 [FAIL] 信息反馈到 https://github.com/yanyan2015/defect-resolution/issues" -ForegroundColor Yellow
    Write-Host ""
    exit 1
}
