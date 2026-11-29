# test/installer-safety.ps1 —— PowerShell 安装器的安全回归测试。
#
# 覆盖：
#   1. 危险目标必须被拒绝（磁盘根 / 用户主目录 / 系统目录 / 源码仓库本身/
#      源码仓库父目录 / 源码仓库内部目录），且**不能删除其中任何文件**。
#   2. 正常安装 → 卸载必须能删干净。
#   3. 卸载必须校验 .install-info.json：目录里没有有效标记就不许递归删除。
#   4. PATH 生命周期：只删本工具添加的条目；用户原有的必须保留。
#   5. 幂等：重复安装不产生重复目录 / 重复 PATH。
#
# 用法：powershell -ExecutionPolicy Bypass -File test/installer-safety.ps1
#      pwsh        -ExecutionPolicy Bypass -File test/installer-safety.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# 控制台按 UTF-8 输出 —— 否则中文提示在 CI 日志里是乱码，
# 下面的 -match 断言会跟着失效。
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Installer = Join-Path $RepoRoot 'install.ps1'

$script:PASS = 0
$script:FAIL = 0
$script:FAILED = @()

function Ok   { param($m) $script:PASS++; Write-Host "  [OK]   $m" -ForegroundColor Green }
function Bad  { param($m) $script:FAIL++; $script:FAILED += $m; Write-Host "  [FAIL] $m" -ForegroundColor Red }
function Info { param($m) Write-Host "  [INFO] $m" -ForegroundColor DarkGray }

function Assert-True { param($cond, $msg)
  if ($cond) { Ok $msg } else { Bad $msg } }

function Assert-Equal { param($a, $b, $msg)
  if ("$a" -eq "$b") { Ok "$msg" } else { Bad "$msg (期望 '$b'，实际 '$a')" } }

# 断言输出里含有其中任一关键词。
#
# 编码坑：子进程输出经过 PowerShell 的管道后，中文可能被按当前代码页解码，
# 变成乱码 —— 这时直接 -match 中文会永远失败（假阴性）。
# 所以这里做**双重匹配**：先按原样匹配，再把文本按 UTF-8 重新解码后匹配。
# 只要任一路径命中即算通过。
function Test-OutputHas {
    param([string] $Output, [string[]] $Patterns)
    if (-not $Output) { return $false }
    $variants = @($Output)
    try {
        # 乱码形态：把当前字符集解出来的字节再按 UTF-8 解一次
        $variants += [System.Text.Encoding]::UTF8.GetString(
            [System.Text.Encoding]::Default.GetBytes($Output))
        # 反向：把 UTF-8 字节按默认字符集解一次（输出本来就是 UTF-8 时）
        $variants += [System.Text.Encoding]::Default.GetString(
            [System.Text.Encoding]::UTF8.GetBytes($Output))
    } catch { }
    foreach ($v in $variants) {
        foreach ($p in $Patterns) {
            if ($v -and $v.Contains($p)) { return $true }
        }
    }
    return $false
}

# 跑安装器，返回 { code, output }
#
# 注意 1：安装器会把错误写到 stderr（Write-Host [FAIL] ...）。
#   在 $ErrorActionPreference='Stop' 下，PowerShell 会把 native command 的
#   stderr 输出当成终止错误 —— 所以这里显式放宽，并把 stderr 合并进 output。
# 注意 2：子进程要用 UTF-8 输出，否则中文提示传回来是乱码，-match 断言会失效。
#   通过 [Console]::OutputEncoding 传环境给子进程是最稳的做法。
function Invoke-Installer {
    param([string[]] $InstallerArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Installer @InstallerArgs 2>&1 | Out-String
    } finally {
        $ErrorActionPreference = $prev
    }
    return @{ code = $LASTEXITCODE; output = $out }
}

Write-Host ""
Write-Host "=== Defect Resolution —— PowerShell 安装器安全回归测试 ===" -ForegroundColor Cyan
Write-Host "仓库: $RepoRoot" -ForegroundColor DarkGray

# ---------------------------------------------------------------------------
# 场景 1：危险目标必须被拒绝
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "场景 1：危险目标拒绝" -ForegroundColor Magenta

$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("dr-safety-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null

# 用户主目录：必须用**真实的** %USERPROFILE%（安装器只拒绝真实主目录本身）。
# 在里面放一个哨兵文件，验证它不会被删。
$userHome = $env:USERPROFILE
$sentinel = Join-Path $userHome "dr-safety-sentinel.txt"
Set-Content -LiteralPath $sentinel -Value "must not be deleted" -Encoding ASCII

# 源码仓库的"内部目录"哨兵
$repoParent = Split-Path -Parent $RepoRoot
$repoChild = Join-Path $RepoRoot "test"
$repoChildSentinel = Join-Path $repoChild "KEEP_ME.txt"
Set-Content -LiteralPath $repoChildSentinel -Value "must not be deleted" -Encoding ASCII

$dangerCases = @(
    @{ name = '磁盘根目录 C:\';            target = 'C:\' },
    @{ name = '用户主目录';                 target = $userHome },
    @{ name = '系统目录 System32';          target = "$env:SystemRoot\System32" },
    @{ name = 'Program Files';              target = $env:ProgramFiles },
    @{ name = '源码仓库本身';               target = $RepoRoot },
    @{ name = '源码仓库父目录';             target = $repoParent },
    @{ name = '源码仓库内部目录';           target = $repoChild }
)

foreach ($c in $dangerCases) {
    # 安装必须被拒绝
    $r = Invoke-Installer @('-Target', $c.target, '-NoPath')
    Assert-True ($r.code -ne 0) "安装拒绝：$($c.name)"
    Assert-True (Test-OutputHas $r.output @('拒绝', '不安全', '已中止')) "安装拒绝给出明确原因：$($c.name)"

    # 卸载也必须被拒绝
    $r2 = Invoke-Installer @('-Target', $c.target, '-Uninstall', '-NoPath')
    Assert-True ($r2.code -ne 0) "卸载拒绝：$($c.name)"
    Assert-True (Test-OutputHas $r2.output @('拒绝', '不安全', '已中止')) "卸载拒绝给出明确原因：$($c.name)"
}

# 哨兵文件必须还在
Assert-True (Test-Path -LiteralPath $sentinel) "用户主目录里的文件未被删除"
Assert-True (Test-Path -LiteralPath $repoChildSentinel) "源码仓库里的文件未被删除"
Remove-Item -LiteralPath $repoChildSentinel -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $sentinel -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# 场景 2：正常安装 → 卸载
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "场景 2：正常安装与卸载" -ForegroundColor Magenta

$target = Join-Path $sandbox "install-target"
$r = Invoke-Installer @('-Target', $target, '-NoPath')
Assert-Equal $r.code 0 "正常安装退出码为 0"
Assert-True (Test-Path -LiteralPath (Join-Path $target 'SKILL.md')) "SKILL.md 已安装"
Assert-True (Test-Path -LiteralPath (Join-Path $target 'scripts\collect.sh')) "scripts 已安装"
Assert-True (Test-Path -LiteralPath (Join-Path $target '.install-info.json')) "安装元信息已写入"

# 幂等：再装一次
$r = Invoke-Installer @('-Target', $target, '-NoPath')
Assert-Equal $r.code 0 "重复安装退出码为 0"
Assert-True (Test-Path -LiteralPath (Join-Path $target 'SKILL.md')) "重复安装后文件仍在"

# 卸载
$r = Invoke-Installer @('-Target', $target, '-Uninstall', '-NoPath')
Assert-Equal $r.code 0 "卸载退出码为 0"
Assert-True (-not (Test-Path -LiteralPath $target)) "卸载后目标目录已删除"

# ---------------------------------------------------------------------------
# 场景 3：卸载必须校验安装标记
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "场景 3：卸载只清理自己管理的目录" -ForegroundColor Magenta

# 一个"看起来像但不是"本工具装的目录 —— 不该被删
$alien = Join-Path $sandbox "alien-dir"
New-Item -ItemType Directory -Path $alien -Force | Out-Null
$alienFile = Join-Path $alien "user-data.txt"
Set-Content -LiteralPath $alienFile -Value "user data" -Encoding ASCII

$r = Invoke-Installer @('-Target', $alien, '-Uninstall', '-NoPath')
Assert-True (Test-OutputHas $r.output @('不是本工具的安装目录', '拒绝')) "无安装标记时明确拒绝删除"
Assert-True (Test-Path -LiteralPath $alienFile) "无安装标记的目录未被删除"

# 有 .install-info.json 但内容指向别的目录 —— 仍不该删
$alien2 = Join-Path $sandbox "alien-dir2"
New-Item -ItemType Directory -Path $alien2 -Force | Out-Null
Set-Content -LiteralPath (Join-Path $alien2 '.install-info.json') -Value '{"targetDir":"C:\\somewhere\\else","addedToPath":false}' -Encoding ASCII
$alien2File = Join-Path $alien2 "user-data.txt"
Set-Content -LiteralPath $alien2File -Value "user data" -Encoding ASCII

$r = Invoke-Installer @('-Target', $alien2, '-Uninstall', '-NoPath')
Assert-True (Test-Path -LiteralPath $alien2File) "元信息与目标不匹配的目录未被删除"

# 损坏的元信息 —— 安全降级，不删
$alien3 = Join-Path $sandbox "alien-dir3"
New-Item -ItemType Directory -Path $alien3 -Force | Out-Null
Set-Content -LiteralPath (Join-Path $alien3 '.install-info.json') -Value '{ this is not json' -Encoding ASCII
$alien3File = Join-Path $alien3 "user-data.txt"
Set-Content -LiteralPath $alien3File -Value "user data" -Encoding ASCII

$r = Invoke-Installer @('-Target', $alien3, '-Uninstall', '-NoPath')
Assert-True (Test-Path -LiteralPath $alien3File) "元信息损坏时未删除目录（安全降级）"
Assert-True (Test-OutputHas $r.output @('损坏', '无法解析', '保留')) "元数据损坏时给出说明"

# ---------------------------------------------------------------------------
# 场景 4：PATH 生命周期
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "场景 4：PATH 生命周期" -ForegroundColor Magenta

function Get-UserPathEntries {
    $raw = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($null -eq $raw) { return @() }
    return @($raw -split ';' | Where-Object { $_ -ne '' })
}

$userPathBefore = Get-UserPathEntries
$fakeBinDir = Join-Path $sandbox "fake-git-bash\bin"
New-Item -ItemType Directory -Path $fakeBinDir -Force | Out-Null

# 造一个"本工具管理的"安装目录，元信息说 addedToPath=true 且 bashBinDir=用户自己的目录
# （用一个用户 PATH 里**本来就有**的目录来测"不该被删"的情况）
$preExisting = if ($userPathBefore.Count -gt 0) { $userPathBefore[0] } else { $fakeBinDir }

$managed = Join-Path $sandbox "managed-dir"
New-Item -ItemType Directory -Path $managed -Force | Out-Null
Set-Content -LiteralPath (Join-Path $managed 'SKILL.md') -Value "# skill" -Encoding ASCII
$metaJson = @{
    installedAt = (Get-Date).ToString('o')
    version     = '0.1.0'
    repoRoot    = $RepoRoot
    bashPath    = (Join-Path $preExisting 'bash.exe')
    bashBinDir  = $preExisting
    addedToPath = $false          # ← 关键：不是本工具加的
    scope       = 'User'
    targetDir   = $managed
    psVersion   = $PSVersionTable.PSVersion.ToString()
} | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText((Join-Path $managed '.install-info.json'), $metaJson, (New-Object System.Text.UTF8Encoding($false)))

$r = Invoke-Installer @('-Target', $managed, '-Uninstall', '-NoPath')
$userPathAfter = Get-UserPathEntries
Assert-True (-not (Test-Path -LiteralPath $managed)) "受管目录被正常删除"
Assert-True (Test-OutputHas $r.output @('保留', '不是本工具添加')) "addedToPath=false 时保留 PATH"
Assert-Equal ($userPathAfter.Count) ($userPathBefore.Count) "PATH 条目数量未变"

# ---------------------------------------------------------------------------
# 场景 5：AllUsers 不应改当前用户 PATH
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "场景 5：AllUsers 作用域" -ForegroundColor Magenta

$target2 = Join-Path $sandbox "allusers-target"
$userPathBefore2 = Get-UserPathEntries
$r = Invoke-Installer @('-Target', $target2, '-Scope', 'AllUsers', '-NoPath')
$userPathAfter2 = Get-UserPathEntries
Assert-Equal ($userPathAfter2.Count) ($userPathBefore2.Count) "AllUsers 模式未修改用户 PATH"
Assert-True (Test-Path -LiteralPath (Join-Path $target2 'SKILL.md')) "AllUsers 模式仍完成安装"

# 清理
Invoke-Installer @('-Target', $target2, '-Uninstall', '-NoPath') | Out-Null
Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "────────────────────────────────────────" -ForegroundColor DarkGray
if ($script:FAIL -eq 0) {
    Write-Host "全部通过  ($($script:PASS) 通过)" -ForegroundColor Green
    Write-Host "────────────────────────────────────────" -ForegroundColor DarkGray
    exit 0
} else {
    Write-Host "有失败  ($($script:PASS) 通过, $($script:FAIL) 失败)" -ForegroundColor Red
    foreach ($f in $script:FAILED) { Write-Host "  - $f" -ForegroundColor Red }
    Write-Host "────────────────────────────────────────" -ForegroundColor DarkGray
    exit 1
}
