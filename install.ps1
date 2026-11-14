#Requires -Version 5.1
<#
.SYNOPSIS
    Installs the Catppuccin Mocha PowerShell setup for the current user.

.DESCRIPTION
    Copies the PowerShell profile to $PROFILE (for the shell running this script), the
    PoshKit modules next to it in the Modules folder, and the fastfetch files
    (config, launcher script, ASCII art) to ~/.config/fastfetch.
    Existing files that differ from the new ones are backed up first
    (<name>.bak-<yyyyMMdd-HHmmss>). Nothing is deleted.

    When fastfetch or the JetBrainsMono Nerd Font is missing, the installer tries to
    install it with winget. This needs winget (App Installer) and internet access; if
    either is unavailable it prints the manual command instead.

    Run it once in each shell you use (Windows PowerShell 5.1 and PowerShell 7), because
    each one has its own profile location.

.PARAMETER IncludeTerminalSettings
    Also replace the Windows Terminal settings.json with the one from this repository.
    Off by default because it overwrites your current Windows Terminal configuration
    (a backup is created first).

.EXAMPLE
    .\install.ps1

.EXAMPLE
    .\install.ps1 -WhatIf

.EXAMPLE
    .\install.ps1 -IncludeTerminalSettings
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$IncludeTerminalSettings
)

$ErrorActionPreference = 'Stop'

$repoRoot     = $PSScriptRoot
$profileDest  = $PROFILE.CurrentUserCurrentHost
$moduleRoot   = Join-Path (Split-Path -Parent $profileDest) 'Modules'
$fastfetchDir = Join-Path $HOME '.config/fastfetch'

# Get-FileHash honors the caller's -WhatIf in Windows PowerShell 5.1 and returns
# nothing, which would make every file look unchanged. Hash with .NET instead.
function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            return [System.BitConverter]::ToString($sha256.ComputeHash($stream)).Replace('-', '')
        }
        finally {
            $sha256.Dispose()
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Install-File {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Source)) {
        throw "Source file not found: $Source"
    }

    $destinationDir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $destinationDir)) {
        if ($PSCmdlet.ShouldProcess($destinationDir, 'Create directory')) {
            New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
        }
    }

    if (Test-Path -LiteralPath $Destination) {
        $sourceHash      = Get-FileSha256 -Path $Source
        $destinationHash = Get-FileSha256 -Path $Destination
        if ($sourceHash -eq $destinationHash) {
            Write-Host "  unchanged  $Destination"
            return
        }

        $backup = '{0}.bak-{1}' -f $Destination, (Get-Date -Format 'yyyyMMdd-HHmmss')
        if ($PSCmdlet.ShouldProcess($Destination, "Back up to $backup")) {
            Copy-Item -LiteralPath $Destination -Destination $backup
            Write-Host "  backup     $backup"
        }
    }

    if ($PSCmdlet.ShouldProcess($Destination, 'Install file')) {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
        # Files downloaded from the internet carry a "blocked" flag that RemoteSigned rejects.
        try {
            Unblock-File -LiteralPath $Destination -ErrorAction Stop
        }
        catch {
            Write-Verbose "Unblock-File skipped for ${Destination}: $($_.Exception.Message)"
        }
        Write-Host "  installed  $Destination"
    }
}

# Checks both font registry views. The DEVCOM package registers values such as
# "JetBrainsMono NF Bold (TrueType)" backed by JetBrainsMonoNerdFont-Bold.ttf files.
function Test-NerdFontInstalled {
    $fontKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
        'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Fonts'
    )

    foreach ($key in $fontKeys) {
        if (-not (Test-Path -LiteralPath $key)) { continue }

        $fonts = (Get-ItemProperty -Path $key).PSObject.Properties
        foreach ($font in $fonts) {
            if ($font.Name -in @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) {
                continue
            }
            if ($font.Name -like 'JetBrainsMono NF*' -or
                [string]$font.Value -like '*JetBrainsMonoNerdFont*') {
                return $true
            }
        }
    }

    return $false
}

# winget adds new folders to the user PATH, but an already running process keeps its
# old copy. Merge the current machine and user PATH so freshly installed tools are found.
function Update-SessionPath {
    $entries = @($env:PATH -split ';')

    $storedPaths = @(
        [Environment]::GetEnvironmentVariable('Path', 'Machine')
        [Environment]::GetEnvironmentVariable('Path', 'User')
    ) | Where-Object { $_ }

    foreach ($storedPath in $storedPaths) {
        foreach ($entry in $storedPath -split ';') {
            if ($entry -and $entries -notcontains $entry) {
                $entries += $entry
            }
        }
    }

    $wingetLinks = Join-Path $env:LOCALAPPDATA 'Microsoft/WinGet/Links'
    if ((Test-Path -LiteralPath $wingetLinks) -and $entries -notcontains $wingetLinks) {
        $entries += $wingetLinks
    }

    $env:PATH = $entries -join ';'
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Name
    )

    $winget = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $winget) {
        Write-Warning "$Name is missing and winget is unavailable. Install it manually: winget install --id $Id -e"
        return
    }

    if (-not $PSCmdlet.ShouldProcess($Name, "Install with winget ($Id)")) {
        return
    }

    Write-Host "  installing  $Name ($Id)"
    & $winget.Source install --id $Id --exact --source winget --accept-package-agreements --accept-source-agreements

    if ($LASTEXITCODE -eq 0) {
        Write-Host "  installed   $Name"
    }
    else {
        Write-Warning "Could not install $Name (winget exit code $LASTEXITCODE). Install it manually: winget install --id $Id -e"
    }
}

Write-Host ''
Write-Host "Installing for PowerShell $($PSVersionTable.PSVersion) ($($Host.Name))"
Write-Host ''

# 1. Dependencies: only run winget when something is missing.
Write-Host 'Dependencies'

if (Get-Command fastfetch -CommandType Application -ErrorAction SilentlyContinue) {
    Write-Host '  present     fastfetch'
}
else {
    Write-Host '  missing     fastfetch'
    Install-WingetPackage -Id 'Fastfetch-cli.Fastfetch' -Name 'fastfetch'
    Update-SessionPath
    if (-not (Get-Command fastfetch -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Warning 'fastfetch was installed but is not visible in this session yet. Restart your terminal.'
    }
}

if (Test-NerdFontInstalled) {
    Write-Host '  present     JetBrainsMono Nerd Font'
}
else {
    Write-Host '  missing     JetBrainsMono Nerd Font'
    Install-WingetPackage -Id 'DEVCOM.JetBrainsMonoNerdFont' -Name 'JetBrainsMono Nerd Font'
}

# 2. PowerShell profile
Write-Host 'PowerShell profile'
Install-File -Source (Join-Path $repoRoot 'profile/Microsoft.PowerShell_profile.ps1') -Destination $profileDest

# 3. PowerShell modules. The loader imports them from .\Modules next to the profile.
Write-Host ''
Write-Host 'PowerShell modules'
foreach ($moduleDir in Get-ChildItem -LiteralPath (Join-Path $repoRoot 'profile/Modules') -Directory) {
    $moduleFile = Join-Path $moduleDir.FullName "$($moduleDir.Name).psm1"
    Install-File -Source $moduleFile -Destination (Join-Path $moduleRoot "$($moduleDir.Name)/$($moduleDir.Name).psm1")
}

# 4. fastfetch config, launcher and ASCII art
Write-Host ''
Write-Host 'fastfetch files'
Install-File -Source (Join-Path $repoRoot 'fastfetch/config.jsonc')            -Destination (Join-Path $fastfetchDir 'config.jsonc')
Install-File -Source (Join-Path $repoRoot 'fastfetch/fastfetch-random.ps1')    -Destination (Join-Path $fastfetchDir 'fastfetch-random.ps1')
foreach ($art in Get-ChildItem -LiteralPath (Join-Path $repoRoot 'fastfetch/ascii') -Filter '*.txt' -File) {
    Install-File -Source $art.FullName -Destination (Join-Path $fastfetchDir "ascii/$($art.Name)")
}

# 5. Windows Terminal settings (opt-in)
if ($IncludeTerminalSettings) {
    Write-Host ''
    Write-Host 'Windows Terminal settings'

    $terminalDirs = @(
        (Join-Path $env:LOCALAPPDATA 'Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState')
        (Join-Path $env:LOCALAPPDATA 'Packages/Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe/LocalState')
        (Join-Path $env:LOCALAPPDATA 'Microsoft/Windows Terminal')
    )
    $terminalDir = $terminalDirs | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

    if ($terminalDir) {
        Install-File -Source (Join-Path $repoRoot 'windows-terminal/settings.json') -Destination (Join-Path $terminalDir 'settings.json')
    }
    else {
        Write-Warning 'Windows Terminal settings folder not found. Copy windows-terminal/settings.json manually.'
    }
}

# 6. Final checks
Write-Host ''
if (-not (Get-Command fastfetch -CommandType Application -ErrorAction SilentlyContinue)) {
    Write-Warning 'fastfetch is not available in this session. Restart your terminal after the installation.'
}
Write-Host 'Done. Restart your terminal to load the profile and the Nerd Font.'
Write-Host ''
