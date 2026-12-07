#Requires -Version 7.0
<#
.SYNOPSIS
    Installs or updates the Parallels RAS Proxmox CFP PowerShell provider from GitHub.
.DESCRIPTION
    Downloads from the public main branch, validates syntax and version,
    backs up the existing provider script, stops RAS Provider Service,
    installs the script and starts the service. Restores the previous script
    if installation or service start fails.

    It never overwrites the local Proxmox-RAS-CFP-Config.json or runtime state.
    Requires the existing provider PS1, with the exact expected filename, to
    be present in -InstallDirectory before downloading or restarting services.
    The default script folder is C:\CFP Script; override with -InstallDirectory.

    By default, an installed version newer than GitHub is not downgraded.
    Use -AllowDowngrade to override. The deployment filename stays fixed:
    Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1.
    The RAS Provider Service is restarted even when the file is unchanged.
.EXAMPLE
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-Update-Proxmox-CFP.ps1 -InstallDirectory 'C:\CFP Script'
.EXAMPLE
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-Update-Proxmox-CFP.ps1 -InstallDirectory 'C:\CPF Script' -AllowDowngrade
.NOTES
    Author     : Parallels
    Modified by: Presales Paul Fisher
#>
[CmdletBinding()]
param(
    [string]$InstallDirectory = 'C:\CFP Script',
    [string]$ServiceName = 'RAS Provider Service',
    [string]$Repository = 'pfish3r/parallels-ras-proxmox-cfp-provider',
    [string]$Branch = 'main',
    [switch]$AllowDowngrade
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptName = 'Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1'
$sourceUrl = 'https://raw.githubusercontent.com/{0}/{1}/src/{2}' -f $Repository,$Branch,$scriptName

if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Open PowerShell 7 as Administrator and run this installer again.'
}

# Check the service before making any changes.
$service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if (-not $service) {
    $service = Get-Service -DisplayName $ServiceName -ErrorAction SilentlyContinue
}
if (-not $service) {
    throw "RAS service '$ServiceName' was not found. Pass -ServiceName with the actual service name."
}
if (@($service).Count -ne 1) {
    throw "Multiple services matched '$ServiceName'. Specify the exact service name."
}

$targetDir = [IO.Path]::GetFullPath($InstallDirectory)
$target = Join-Path $targetDir $scriptName

# Confirm the expected name and the existing provider file before stopping any service.
Write-Host "Expected provider script name: $scriptName" -ForegroundColor Cyan
Write-Host "Checking existing provider path: $target"
if (-not (Test-Path -LiteralPath $targetDir -PathType Container)) {
    throw "Provider folder does not exist: '$targetDir'. Specify the correct -InstallDirectory."
}
if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
    $otherScripts = @(Get-ChildItem -LiteralPath $targetDir -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    $foundText = if ($otherScripts.Count -gt 0) { $otherScripts -join ', ' } else { '(none)' }
    throw "Expected provider script NOT FOUND: '$target'. Found PS1 files: $foundText. Check -InstallDirectory and the provider filename. Nothing was replaced or restarted."
}
if ((Split-Path -Path $target -Leaf) -cne $scriptName) {
    throw "Unexpected provider filename: '$target'. Expected exactly '$scriptName'."
}
Write-Host "Confirmed: existing provider script found with correct filename." -ForegroundColor Green

$hadExisting = $true
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupPath = "$target.backup-$stamp"

function Get-ProviderVersion([string]$FilePath) {
    if (-not (Test-Path -LiteralPath $FilePath)) { return $null }
    $source = Get-Content -LiteralPath $FilePath -Raw -ErrorAction Stop
    if ($source -match '(?m)^\s*\$script:ProviderScriptVersion\s*=\s*[''\"](\d+(?:\.\d+){1,3})[''\"]') {
        return [version]$Matches[1]
    }
    return $null
}

$tempFile = Join-Path $env:TEMP ("ras-cfp-download-" + [guid]::NewGuid().ToString('N') + '.ps1')
$stoppedService = $false
$replaced = $false

try {
    Write-Host "Downloading: $sourceUrl" -ForegroundColor Cyan
    Invoke-WebRequest -Uri $sourceUrl -OutFile $tempFile -MaximumRedirection 3 -ErrorAction Stop

    if ((Get-Item -LiteralPath $tempFile).Length -lt 1000) {
        throw 'Downloaded script is unexpectedly small; refusing to install.'
    }
    $downloadText = Get-Content -LiteralPath $tempFile -Raw
    if ($downloadText -notmatch 'ProviderScriptVersion' -or $downloadText -notmatch 'Set-StrictMode') {
        throw 'Downloaded file does not look like the expected provider script.'
    }

    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        $tempFile, [ref]$tokens, [ref]$parseErrors
    )
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw ("Downloaded script has PowerShell syntax errors: " + (($parseErrors | ForEach-Object Message) -join '; '))
    }

    $remoteVersion = Get-ProviderVersion -FilePath $tempFile
    $localVersion = Get-ProviderVersion -FilePath $target
    if (-not $remoteVersion) { throw 'No provider version found in the downloaded script.' }

    Write-Host "GitHub version: $remoteVersion"
    Write-Host "Installed version: $(if ($localVersion) { $localVersion } else { 'Not installed or unknown' })"

    if ($hadExisting -and -not $localVersion -and -not $AllowDowngrade) {
        throw 'Installed script version cannot be determined. Use -AllowDowngrade to explicitly replace it.'
    }
    if ($localVersion -and $remoteVersion -lt $localVersion -and -not $AllowDowngrade) {
        throw "Refusing downgrade from $localVersion to $remoteVersion. Publish your newer script first, or specify -AllowDowngrade."
    }

    $remoteHash = (Get-FileHash -LiteralPath $tempFile -Algorithm SHA256).Hash
    if ($hadExisting) {
        $localHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($remoteHash -eq $localHash) {
            Write-Host "Already current: $scriptName (SHA256 match)." -ForegroundColor Green
            Write-Host "Restarting RAS provider service as requested."
            $service.Refresh()
            if ($service.Status -ne 'Stopped') {
                Stop-Service -Name $service.Name -ErrorAction Stop
                (Get-Service -Name $service.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
            }
            Start-Service -Name $service.Name -ErrorAction Stop
            (Get-Service -Name $service.Name).WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
            Write-Host "RAS Provider Service restarted successfully." -ForegroundColor Green
            return
        }
    }

    # A backup is made before the service is stopped.
    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    if ($hadExisting) {
        Copy-Item -LiteralPath $target -Destination $backupPath -Force
        Write-Host "Backup: $backupPath"
    }

    $service.Refresh()
    if ($service.Status -ne 'Stopped') {
        Write-Host "Stopping service: $($service.Name)"
        Stop-Service -Name $service.Name -ErrorAction Stop
        (Get-Service -Name $service.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
        $stoppedService = $true
    }

    # Replace only the existing PS1 at the exact verified filename.
    # Local credentials, configs, logs and state are untouched.
    Copy-Item -LiteralPath $tempFile -Destination $target -Force
    $replaced = $true

    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
        throw "Provider script missing after update: $target"
    }
    Write-Host "Verified deployed filename: $(Split-Path -Path $target -Leaf)" -ForegroundColor Green

    $installedHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
    if ($installedHash -ne $remoteHash) { throw 'Installed file checksum mismatch.' }

    Write-Host "Starting service: $($service.Name)"
    Start-Service -Name $service.Name -ErrorAction Stop
    (Get-Service -Name $service.Name).WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
    $stoppedService = $false

    Write-Host "Installed $scriptName version $remoteVersion successfully." -ForegroundColor Green
    Write-Host "Path: $target"
    Write-Host "SHA256: $remoteHash"
    Write-Host 'Configuration and JSON state files were not changed.'
}
catch {
    $initialError = $_.Exception.Message
    Write-Warning "Update failed: $initialError"

    if ($replaced) {
        try {
            $current = Get-Service -Name $service.Name -ErrorAction SilentlyContinue
            if ($current -and $current.Status -ne 'Stopped') {
                Stop-Service -Name $service.Name -ErrorAction Stop
                (Get-Service -Name $service.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
            }
            if ($hadExisting -and $backupPath -and (Test-Path -LiteralPath $backupPath)) {
                Copy-Item -LiteralPath $backupPath -Destination $target -Force
                Write-Warning 'Restored previously installed provider script.'
            } elseif (-not $hadExisting -and (Test-Path -LiteralPath $target)) {
                Remove-Item -LiteralPath $target -Force
            }
        }
        catch {
            Write-Warning "Rollback failed: $($_.Exception.Message). Inspect the script manually."
        }
    }

    try {
        $current = Get-Service -Name $service.Name -ErrorAction Stop
        if ($current.Status -ne 'Running') {
            Start-Service -Name $service.Name -ErrorAction Stop
            (Get-Service -Name $service.Name).WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
            Write-Warning 'RAS Provider Service restarted after update failure.'
        }
    }
    catch {
        Write-Warning "Unable to start RAS Provider Service: $($_.Exception.Message)"
    }

    throw "Provider update did not complete: $initialError"
}
finally {
    Remove-Item -LiteralPath $tempFile -ErrorAction SilentlyContinue
}
