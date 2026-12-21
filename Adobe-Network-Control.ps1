#Requires -Version 5.1
<#
.SYNOPSIS
    一键禁止 Adobe 相关软件和服务通过 Windows 防火墙出站联网，并可完整撤回。

.DESCRIPTION
    原理：为发现的 Adobe 可执行文件创建“出站阻止”防火墙规则。
    不修改 hosts、不卸载软件、不删除文件、不禁用或停止服务、不结束进程。
    撤回时只删除由本脚本创建、名称以 AdobeNetBlock-v1- 开头的规则。

.PARAMETER Undo
    撤回：删除本脚本创建的全部 Adobe 出站阻止规则。

.PARAMETER Status
    查看本脚本创建的规则及当前状态（只读，不需要管理员权限）。

.PARAMETER DryRun
    演练：只扫描、只显示将执行的操作，不修改防火墙（可与 -Undo 搭配）。

.PARAMETER Pause
    操作结束后等待按 Enter（供 .cmd 启动器使用）。

.PARAMETER NoElevate
    不自动请求管理员权限（用于测试或受控环境）。

.EXAMPLE
    .\Adobe-Network-Control.ps1

.EXAMPLE
    .\Adobe-Network-Control.ps1 -Undo

.EXAMPLE
    .\Adobe-Network-Control.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [switch]$Undo,
    [switch]$Status,
    [switch]$DryRun,
    [switch]$Pause,
    [switch]$NoElevate
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:RulePrefix = 'AdobeNetBlock-v1-'
$script:RuleGroup = 'AdobeNetBlock-v1'
$script:RuleDescription = 'Outbound network block for an Adobe executable. Managed by Adobe-Network-Control.ps1. Remove with -Undo.'

# ---------------------------------------------------------------------------
# 输出辅助
# ---------------------------------------------------------------------------

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host $Text -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Text)
    Write-Host $Text -ForegroundColor Green
}

function Write-Warn {
    param([string]$Text)
    Write-Host $Text -ForegroundColor Yellow
}

function Write-Bad {
    param([string]$Text)
    Write-Host $Text -ForegroundColor Red
}

function Wait-IfRequested {
    if (-not $Pause) { return }
    Write-Host ''
    try {
        [void](Read-Host '按 Enter 键关闭窗口')
    } catch {
        # 没有交互式标准输入时直接返回。
    }
}

# ---------------------------------------------------------------------------
# 权限与路径辅助
# ---------------------------------------------------------------------------

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-IsAdministrator {
    if (-not (Test-IsAdministrator)) {
        throw '此操作需要管理员权限。请右键以管理员身份运行 PowerShell，或直接双击随附的 .cmd 启动器。'
    }
}

function ConvertTo-CleanFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $clean = $Path.Trim().Trim('"')
    if ($clean.StartsWith('\??\')) { $clean = $clean.Substring(4) }
    try {
        $full = [IO.Path]::GetFullPath($clean)
    } catch {
        return $null
    }
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full
}

function Test-SafeScanRoot {
    param([string]$Path)
    $full = ConvertTo-CleanFullPath $Path
    if ([string]::IsNullOrWhiteSpace($full)) { return $false }

    # 绝不递归扫描磁盘根目录或系统/用户配置的顶层目录。
    if ($full.Length -le 3) { return $false }
    $pf86 = ${env:ProgramFiles(x86)}
    $protected = @(
        $env:WINDIR,
        $env:ProgramFiles,
        $pf86,
        $(if ($env:ProgramFiles) { Join-Path $env:ProgramFiles 'Common Files' }),
        $(if ($pf86) { Join-Path $pf86 'Common Files' }),
        $env:ProgramData,
        $env:USERPROFILE,
        $env:LOCALAPPDATA,
        $env:APPDATA,
        (Join-Path $env:SystemDrive 'Users')
    )
    foreach ($item in $protected) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        $cleanItem = ConvertTo-CleanFullPath $item
        if ([string]::IsNullOrWhiteSpace($cleanItem)) { continue }
        if ($full.Equals($cleanItem, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        # 候选目录若是某个受保护目录的祖先（例如 C:\ 或 C:\Users），也拒绝。
        if ($cleanItem.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    if ($full.StartsWith($env:WINDIR + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $true
}

function Test-AdobeFileMetadata {
    param([string]$Path)
    try {
        $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    } catch {
        return $false
    }
    if ($info.CompanyName -match '^\s*Adobe(\.|\s|,|$)') { return $true }
    if ($info.ProductName -match '^\s*Adobe(\b|\.)') { return $true }
    return $false
}

function Test-AdobeBrandedExecutablePath {
    param([string]$Path)
    $dir = [IO.Path]::GetDirectoryName($Path)
    if ([string]::IsNullOrEmpty($dir)) { return $false }
    foreach ($segment in ($dir -split '\\')) {
        if ($segment.StartsWith('Adobe', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-AdobeBrandedAncestor {
    # 返回路径中层级最高的、名称以 Adobe 开头的目录，例如 D:\Tools\Adobe\PS -> D:\Tools\Adobe。
    param([string]$Path)
    $dir = [IO.Path]::GetDirectoryName($Path)
    $best = $null
    while (-not [string]::IsNullOrEmpty($dir)) {
        $leaf = [IO.Path]::GetFileName($dir)
        if ($leaf.StartsWith('Adobe', [StringComparison]::OrdinalIgnoreCase)) { $best = $dir }
        $parent = [IO.Path]::GetDirectoryName($dir)
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $dir) { break }
        $dir = $parent
    }
    return $best
}

function Get-ExecutableFromCommandLine {
    # 从服务 ImagePath、DisplayIcon 等字符串中提取可执行文件路径。
    param([string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    $text = $CommandLine.Trim()
    $text = [Environment]::ExpandEnvironmentVariables($text)
    $exe = $null
    if ($text.StartsWith('"')) {
        $end = $text.IndexOf('"', 1)
        if ($end -gt 1) { $exe = $text.Substring(1, $end - 1) }
    } else {
        $m = [regex]::Match($text, '^(.*?\.exe)(?=[,\s]|$)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($m.Success) { $exe = $m.Groups[1].Value }
    }
    if ([string]::IsNullOrWhiteSpace($exe)) { return $null }
    $exe = $exe.Trim().Trim('"')
    if ($exe.StartsWith('\??\')) { $exe = $exe.Substring(4) }
    if ($exe.StartsWith('\\?\')) { $exe = $exe.Substring(4) }
    if ($exe.StartsWith('\SystemRoot\', [StringComparison]::OrdinalIgnoreCase)) {
        $exe = Join-Path $env:SystemRoot $exe.Substring(12)
    } elseif ($exe.StartsWith('SystemRoot\', [StringComparison]::OrdinalIgnoreCase)) {
        $exe = Join-Path $env:SystemRoot $exe.Substring(11)
    }
    return $exe
}

function Add-AdobeScanRoot {
    param(
        [hashtable]$Roots,
        [string]$Path,
        [bool]$TrustAll
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $clean = [Environment]::ExpandEnvironmentVariables($Path.Trim().Trim('"'))
    $full = ConvertTo-CleanFullPath $clean
    if ([string]::IsNullOrWhiteSpace($full)) { return }
    if (-not (Test-SafeScanRoot $full)) { return }
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { return }
    if ($Roots.ContainsKey($full)) {
        if ($TrustAll) { $Roots[$full] = $true }
    } else {
        $Roots[$full] = $TrustAll
    }
}

function Add-AdobeExecutableCandidate {
    param(
        [hashtable]$Executables,
        [string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $full = ConvertTo-CleanFullPath $Path
    if ([string]::IsNullOrWhiteSpace($full)) { return }
    if ([IO.Path]::GetExtension($full) -ine '.exe') { return }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return }
    $Executables[$full] = $full
}

# ---------------------------------------------------------------------------
# 发现 Adobe 可执行文件
# ---------------------------------------------------------------------------

function Get-AdobeExecutables {
    $roots = @{}        # 目录 -> 是否信任整棵目录树
    $executables = @{}  # 规范化路径 -> 真实路径（键不区分大小写，自动去重）

    # 1) 常见安装位置：整个目录都属于 Adobe。
    $knownDirs = @()
    if ($env:ProgramFiles) {
        $knownDirs += (Join-Path $env:ProgramFiles 'Adobe')
        $knownDirs += (Join-Path $env:ProgramFiles 'Common Files\Adobe')
    }
    $pf86 = ${env:ProgramFiles(x86)}
    if ($pf86) {
        $knownDirs += (Join-Path $pf86 'Adobe')
        $knownDirs += (Join-Path $pf86 'Common Files\Adobe')
    }
    foreach ($base in @($env:ProgramData, $env:LOCALAPPDATA, $env:APPDATA)) {
        if ($base) { $knownDirs += (Join-Path $base 'Adobe') }
    }
    if ($env:LOCALAPPDATA) {
        $knownDirs += (Join-Path $env:LOCALAPPDATA 'Programs\Adobe')
    }
    foreach ($dir in $knownDirs) {
        Add-AdobeScanRoot -Roots $roots -Path $dir -TrustAll $true
    }

    # 2) 卸载注册表：能发现装在 D:\...、其他自定义目录或非默认盘符的 Adobe 应用。
    $uninstallKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($key in $uninstallKeys) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $key -ErrorAction SilentlyContinue)) {
            $publisher = [string]$sub.GetValue('Publisher', $null)
            $displayName = [string]$sub.GetValue('DisplayName', $null)
            if (-not ($publisher -match '(?i)Adobe' -or $displayName -match '(?i)Adobe|Acrobat|Creative Cloud')) {
                continue
            }

            $location = [string]$sub.GetValue('InstallLocation', $null)
            if (-not [string]::IsNullOrWhiteSpace($location)) {
                $location = [Environment]::ExpandEnvironmentVariables($location.Trim().Trim('"'))
                if ($location -match '(?i)\.exe$') {
                    Add-AdobeExecutableCandidate -Executables $executables -Path $location
                } else {
                    # 有明确产品名的条目通常直接指向产品目录；无产品名的组件条目
                    # 常指向父目录（例如 D:\PS），此时只选取其中带 Adobe 标识的程序。
                    $isProductEntry = -not [string]::IsNullOrWhiteSpace($displayName)
                    Add-AdobeScanRoot -Roots $roots -Path $location -TrustAll $isProductEntry
                }
            }

            $displayIcon = [string]$sub.GetValue('DisplayIcon', $null)
            if (-not [string]::IsNullOrWhiteSpace($displayIcon)) {
                $iconExe = Get-ExecutableFromCommandLine $displayIcon
                if ($iconExe) {
                    Add-AdobeExecutableCandidate -Executables $executables -Path $iconExe
                    $ancestor = Get-AdobeBrandedAncestor $iconExe
                    if ($ancestor) { Add-AdobeScanRoot -Roots $roots -Path $ancestor -TrustAll $true }
                }
            }
        }
    }

    # 3) App Paths：应用注册的主程序路径。
    $appPathKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
    )
    foreach ($key in $appPathKeys) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $key -ErrorAction SilentlyContinue)) {
            $registeredExe = [string]$sub.GetValue('', $null)
            if ([string]::IsNullOrWhiteSpace($registeredExe)) { continue }
            $full = ConvertTo-CleanFullPath ([Environment]::ExpandEnvironmentVariables($registeredExe.Trim().Trim('"')))
            if ([string]::IsNullOrWhiteSpace($full)) { continue }
            if ([IO.Path]::GetExtension($full) -ine '.exe') { continue }
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            if ((Test-AdobeBrandedExecutablePath $full) -or (Test-AdobeFileMetadata $full)) {
                Add-AdobeExecutableCandidate -Executables $executables -Path $full
                $ancestor = Get-AdobeBrandedAncestor $full
                if ($ancestor) { Add-AdobeScanRoot -Roots $roots -Path $ancestor -TrustAll $true }
            }
        }
    }

    # 4) 正在运行的进程：覆盖便携版、未正常注册或改名安装目录的 Adobe 程序。
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        $procPath = $null
        try { $procPath = $proc.Path } catch { continue }
        if ([string]::IsNullOrWhiteSpace($procPath)) { continue }
        $full = ConvertTo-CleanFullPath $procPath
        if ([string]::IsNullOrWhiteSpace($full)) { continue }
        if ([IO.Path]::GetExtension($full) -ine '.exe') { continue }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        if ((Test-AdobeBrandedExecutablePath $full) -or (Test-AdobeFileMetadata $full)) {
            Add-AdobeExecutableCandidate -Executables $executables -Path $full
            $ancestor = Get-AdobeBrandedAncestor $full
            if ($ancestor) { Add-AdobeScanRoot -Roots $roots -Path $ancestor -TrustAll $true }
        }
    }

    # 5) 系统服务：覆盖 Adobe 更新、正版验证、同步等后台服务。
    $servicesKey = 'HKLM:\SYSTEM\CurrentControlSet\Services'
    foreach ($svc in @(Get-ChildItem -LiteralPath $servicesKey -ErrorAction SilentlyContinue)) {
        $imagePath = [string]$svc.GetValue('ImagePath', $null)
        if ([string]::IsNullOrWhiteSpace($imagePath)) { continue }
        $exe = Get-ExecutableFromCommandLine $imagePath
        if ([string]::IsNullOrWhiteSpace($exe)) { continue }
        $full = ConvertTo-CleanFullPath $exe
        if ([string]::IsNullOrWhiteSpace($full)) { continue }
        if ([IO.Path]::GetExtension($full) -ine '.exe') { continue }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        if ((Test-AdobeBrandedExecutablePath $full) -or (Test-AdobeFileMetadata $full)) {
            Add-AdobeExecutableCandidate -Executables $executables -Path $full
            $ancestor = Get-AdobeBrandedAncestor $full
            if ($ancestor) { Add-AdobeScanRoot -Roots $roots -Path $ancestor -TrustAll $true }
        }
    }

    # 6) 递归扫描目录。Adobe 自己的安装目录内，所有 .exe 都视为 Adobe 相关
    #    （包括随附的 node.exe、WebView、辅助服务等，它们也可能联网）。
    foreach ($root in @($roots.Keys)) {
        $trustAll = [bool]$roots[$root]
        $files = @(Get-ChildItem -LiteralPath $root -Filter '*.exe' -File -Recurse -Force -ErrorAction SilentlyContinue)
        foreach ($file in $files) {
            $full = ConvertTo-CleanFullPath $file.FullName
            if ([string]::IsNullOrWhiteSpace($full)) { continue }
            if ([IO.Path]::GetExtension($full) -ine '.exe') { continue }
            if ($trustAll -or (Test-AdobeBrandedExecutablePath $full) -or (Test-AdobeFileMetadata $full)) {
                $executables[$full] = $full
            }
        }
    }

    return @($executables.Values | Sort-Object)
}

# ---------------------------------------------------------------------------
# Windows 防火墙规则管理
# ---------------------------------------------------------------------------

function Assert-FirewallAvailable {
    foreach ($commandName in @('Get-NetFirewallRule', 'New-NetFirewallRule', 'Remove-NetFirewallRule')) {
        if ($null -eq (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
            throw "找不到 $commandName。请确认系统是 Windows 10/11（或 Server 2016+），且 NetSecurity 模块可用。"
        }
    }
    foreach ($serviceName in @('MpsSvc', 'BFE')) {
        $svc = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
        if ($null -eq $svc -or $svc.Status -ne 'Running') {
            throw "Windows 防火墙依赖服务 $serviceName 未运行。请先启用 Windows Defender Firewall 后重试。"
        }
    }
}

function Get-AdobeRuleName {
    param([string]$ProgramPath)
    $normalized = (ConvertTo-CleanFullPath $ProgramPath).ToLowerInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized))
    } finally {
        $sha.Dispose()
    }
    $hex = ([BitConverter]::ToString($hash)).Replace('-', '').Substring(0, 24).ToLowerInvariant()
    return $script:RulePrefix + $hex
}

function Get-ManagedAdobeRules {
    # 双保险：只认本脚本独有的名称前缀，绝不碰其他防火墙规则。
    $all = @(Get-NetFirewallRule -ErrorAction Stop)
    $managed = @($all | Where-Object {
        $_.Name -and $_.Name.StartsWith($script:RulePrefix, [StringComparison]::OrdinalIgnoreCase)
    })
    return $managed
}

function Get-RuleProgramPath {
    param($Rule)
    try {
        $filters = @(Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $Rule -ErrorAction Stop)
        if ($filters.Count -gt 0) { return [string]$filters[0].Program }
    } catch {
        # 仅用于显示；读取失败时返回空字符串。
    }
    return ''
}

function Test-AdobeRuleHealthy {
    param($Rule, [string]$ProgramPath)
    if ([string]$Rule.Direction -ne 'Outbound') { return $false }
    if ([string]$Rule.Action -ne 'Block') { return $false }
    if ([string]$Rule.Enabled -notin @('True', '1')) { return $false }
    if ([string]$Rule.Profile -ne 'Any') { return $false }
    $appFilters = @(Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $Rule -ErrorAction Stop)
    if ($appFilters.Count -ne 1) { return $false }
    if (-not [string]::Equals([string]$appFilters[0].Program, $ProgramPath, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    try {
        $portFilters = @(Get-NetFirewallPortFilter -AssociatedNetFirewallRule $Rule -ErrorAction Stop)
        if ($portFilters.Count -ge 1 -and [string]$portFilters[0].Protocol -ne 'Any') { return $false }
    } catch {
        return $false
    }
    return $true
}

function New-AdobeBlockRule {
    param([string]$ProgramPath)
    $ruleName = Get-AdobeRuleName $ProgramPath
    $displayName = 'AdobeNetBlock - ' + [IO.Path]::GetFileName($ProgramPath)
    return New-NetFirewallRule `
        -Name $ruleName `
        -DisplayName $displayName `
        -Description $script:RuleDescription `
        -Group $script:RuleGroup `
        -Direction Outbound `
        -Action Block `
        -Program $ProgramPath `
        -Protocol Any `
        -Profile Any `
        -Enabled 'True' `
        -ErrorAction Stop
}

function Set-AdobeBlock {
    param([string[]]$Executables)

    $desired = @{}
    foreach ($exe in $Executables) {
        $desired[(Get-AdobeRuleName $exe)] = $exe
    }

    $existing = @{}
    foreach ($rule in @(Get-ManagedAdobeRules)) { $existing[$rule.Name] = $rule }

    $created = @()
    $kept = 0
    $removed = 0
    $failed = @()

    # 先处理应存在的规则：新程序则新建；已有规则若被改动则修复。
    foreach ($name in @($desired.Keys)) {
        $program = $desired[$name]
        if ($existing.ContainsKey($name)) {
            $healthy = $false
            try { $healthy = Test-AdobeRuleHealthy -Rule $existing[$name] -ProgramPath $program } catch { $healthy = $false }
            if ($healthy) {
                $kept++
                continue
            }
            try {
                Remove-NetFirewallRule -Name $name -ErrorAction Stop | Out-Null
                $removed++
                $existing.Remove($name)
            } catch {
                $failed += ("修复 {0} 失败：{1}" -f $program, $_.Exception.Message)
                continue
            }
        }
        try {
            $null = New-AdobeBlockRule -ProgramPath $program
            $created += $program
        } catch {
            $failed += ("创建 {0} 失败：{1}" -f $program, $_.Exception.Message)
        }
    }

    # 再清理不再对应任何已发现 Adobe 程序的旧规则（例如卸载或升级后路径改变）。
    foreach ($name in @($existing.Keys)) {
        if ($desired.ContainsKey($name)) { continue }
        try {
            Remove-NetFirewallRule -Name $name -ErrorAction Stop | Out-Null
            $removed++
        } catch {
            $failed += ("移除过期规则 {0} 失败：{1}" -f $name, $_.Exception.Message)
        }
    }

    return [pscustomobject]@{
        DesiredCount = $desired.Count
        Created      = $created
        Kept         = $kept
        Removed      = $removed
        Failed       = $failed
    }
}

function Remove-AdobeBlock {
    $existing = @(Get-ManagedAdobeRules)
    $removedRules = @()
    $failed = @()

    foreach ($rule in $existing) {
        $program = Get-RuleProgramPath -Rule $rule
        try {
            Remove-NetFirewallRule -Name $rule.Name -ErrorAction Stop | Out-Null
            $removedRules += [pscustomobject]@{ Name = $rule.Name; Program = $program }
        } catch {
            $failed += ("移除 {0} 失败：{1}" -f $rule.Name, $_.Exception.Message)
        }
    }

    $remaining = @(Get-ManagedAdobeRules)
    return [pscustomobject]@{
        RemovedRules = $removedRules
        Failed       = $failed
        Remaining    = $remaining.Count
    }
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

function Invoke-AdobeNetworkControl {
    param([string]$Action, [bool]$IsDryRun)

    Write-Host ''
    Write-Host '==============================================================' -ForegroundColor DarkGray
    Write-Host '              Adobe 联网控制  |  Windows 防火墙' -ForegroundColor Cyan
    Write-Host '==============================================================' -ForegroundColor DarkGray
    Write-Host '原理：仅为 Adobe 可执行文件添加“出站阻止”规则；不修改 hosts，'
    Write-Host '      不卸载程序、不禁用服务、不结束进程。撤回只删除本脚本的规则。'

    if ($Action -eq 'Block') {
        $executables = @(Get-AdobeExecutables)
        Write-Section ("发现阶段：共找到 {0} 个 Adobe 相关可执行文件" -f $executables.Count)
        if ($executables.Count -eq 0) {
            Write-Warn '未发现 Adobe 可执行文件，未对防火墙做任何修改。'
            Write-Host '如果确实安装了 Adobe：请先启动一次相关程序后重试，或以管理员身份运行；'
            Write-Host '若安装在非常规位置，也请确认安装目录仍存在。'
            return 2
        }
        for ($i = 0; $i -lt $executables.Count; $i++) {
            Write-Host ("  {0,3}. {1}" -f ($i + 1), $executables[$i])
        }

        if ($IsDryRun) {
            Write-Section '[DryRun 演练模式] 未修改任何防火墙规则。'
            Write-Host ("正式运行时会为以上 {0} 个程序分别创建一条出站阻止规则。" -f $executables.Count)
            return 0
        }

        Assert-IsAdministrator
        Assert-FirewallAvailable
        Write-Section '执行阶段：正在写入 Windows 防火墙出站阻止规则...'
        $result = Set-AdobeBlock -Executables $executables
        Write-Host ("  新建规则：{0} 条；原本已生效：{1} 条；清理/重建：{2} 条。" -f $result.Created.Count, $result.Kept, $result.Removed)
        if (@($result.Failed).Count -gt 0 -or $result.Created.Count + $result.Kept -ne $result.DesiredCount) {
            foreach ($message in @($result.Failed)) { Write-Bad ("  [失败] " + $message) }
            $final = @(Get-ManagedAdobeRules)
            Write-Bad ("未完全成功：目标 {0} 条，当前仅 {1} 条规则存在。可重新运行本脚本修复，或运行撤回。" -f $result.DesiredCount, $final.Count)
            return 1
        }

        $final = @(Get-ManagedAdobeRules)
        Write-Section ("完成：{0} 个 Adobe 可执行文件已被禁止出站联网，{1} 条规则生效。" -f $executables.Count, $final.Count)
        Write-Host '规则立即生效并持续到撤回；全部网络配置文件（域/专用/公用）均适用。'
        Write-Host '撤回方法：双击“恢复Adobe联网.cmd”，或在 PowerShell 中运行：'
        Write-Host '    .\Adobe-Network-Control.ps1 -Undo'
        Write-Warn '提示：脚本不会关闭已打开的 Adobe 程序；若程序已有活动连接，重启该程序可确保立即断开。'
        return 0
    }

    if ($Action -eq 'Undo') {
        Assert-FirewallAvailable
        if ($IsDryRun) {
            $rules = @(Get-ManagedAdobeRules)
            Write-Section ("[DryRun 演练] 将删除本脚本创建的 {0} 条规则（不会影响任何其他规则）：" -f $rules.Count)
            foreach ($rule in $rules) {
                $program = Get-RuleProgramPath -Rule $rule
                if ([string]::IsNullOrWhiteSpace($program)) { $program = '(无法读取程序路径) ' + $rule.Name }
                Write-Host ("  - {0}" -f $program)
            }
            return 0
        }

        Assert-IsAdministrator
        $before = @(Get-ManagedAdobeRules)
        if ($before.Count -eq 0) {
            Write-Section '撤回：当前没有由本脚本创建的规则，无需修改。'
            return 0
        }
        Write-Section ("撤回：正在删除本脚本创建的全部 {0} 条规则..." -f $before.Count)
        $result = Remove-AdobeBlock
        foreach ($item in @($result.RemovedRules)) {
            $display = $item.Program
            if ([string]::IsNullOrWhiteSpace($display)) { $display = '(已移除规则) ' + $item.Name }
            Write-Host ("  已移除：{0}" -f $display)
        }
        if (@($result.Failed).Count -gt 0 -or $result.Remaining -ne 0) {
            foreach ($message in @($result.Failed)) { Write-Bad ("  [失败] " + $message) }
            Write-Bad ("撤回未完成：仍有 {0} 条本脚本规则存在，请重新运行撤回。" -f $result.Remaining)
            return 1
        }
        Write-Section ("撤回完成：已删除 {0} 条规则，所有由本脚本添加的联网限制均已解除。" -f $result.RemovedRules.Count)
        Write-Host 'Adobe 程序及其服务恢复正常联网；其他防火墙规则未被改动。'
        return 0
    }

    # Status：只读查看。
    Assert-FirewallAvailable
    $rules = @(Get-ManagedAdobeRules)
    Write-Section ("当前状态：本脚本管理的规则共 {0} 条" -f $rules.Count)
    if ($rules.Count -eq 0) {
        Write-Host '  没有发现 AdobeNetBlock-v1-* 规则，Adobe 联网限制当前未启用。'
        return 0
    }
    $enabledCount = 0
    $index = 0
    foreach ($rule in $rules) {
        $index++
        $program = Get-RuleProgramPath -Rule $rule
        if ([string]::IsNullOrWhiteSpace($program)) { $program = '(无法读取程序路径) ' + $rule.Name }
        $state = if ([string]$rule.Enabled -eq 'True') { '已启用' } else { '未启用' }
        if ([string]$rule.Enabled -eq 'True') { $enabledCount++ }
        Write-Host ("  {0,3}. [{1}] {2}" -f $index, $state, $program)
    }
    Write-Host ''
    if ($enabledCount -eq $rules.Count) {
        Write-Ok ("Adobe 联网限制处于启用状态：{0} 条规则，全部已启用。" -f $enabledCount)
    } else {
        Write-Warn ("已启用 {0} 条，未启用 {1} 条。可重新运行禁止操作以修复规则。" -f $enabledCount, ($rules.Count - $enabledCount))
    }
    return 0
}

# ---------------------------------------------------------------------------
# 入口：非管理员执行“禁止/撤回”时自动请求 UAC 提权；状态查看保持只读不提权。
# ---------------------------------------------------------------------------

if ($Undo -and $Status) {
    Write-Bad '参数冲突：-Undo 与 -Status 不能同时使用。'
    exit 1
}

$action = if ($Undo) { 'Undo' } elseif ($Status) { 'Status' } else { 'Block' }
$needsElevation = ($action -eq 'Block' -or $action -eq 'Undo') -and -not $DryRun -and -not $NoElevate

if ($needsElevation -and -not (Test-IsAdministrator)) {
    $hostExe = (Get-Process -Id $PID).Path
    $argLine = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
    if ($action -eq 'Undo') { $argLine += ' -Undo' }
    if ($DryRun) { $argLine += ' -DryRun' }
    if ($Pause) { $argLine += ' -Pause' }
    try {
        # 新的管理员窗口会独立运行；原窗口在派发成功后退出。
        Start-Process -FilePath $hostExe -Verb RunAs -ArgumentList $argLine -ErrorAction Stop | Out-Null
        exit 0
    } catch {
        Write-Bad ''
        Write-Bad ('无法获得管理员权限（可能取消了 UAC 提示）：' + $_.Exception.Message)
        Wait-IfRequested
        exit 1
    }
}

$exitCode = 1
try {
    $exitCode = Invoke-AdobeNetworkControl -Action $action -IsDryRun ([bool]$DryRun)
} catch {
    Write-Bad ''
    Write-Bad ('[错误] ' + $_.Exception.Message)
    $exitCode = 1
} finally {
    Wait-IfRequested
}
exit $exitCode
