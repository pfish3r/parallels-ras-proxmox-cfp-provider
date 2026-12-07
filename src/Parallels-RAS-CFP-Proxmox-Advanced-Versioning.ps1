# Parallels RAS Proxmox CFP Provider - v2.4.2.1 API-only native snapshot provider
<#  
.SYNOPSIS  
    Parallels RAS Custom Provider Script for Proxmox VE - Native Snapshot Versioning
.DESCRIPTION  
    This script implements a custom provider for Parallels RAS to integrate with Proxmox VE.

    CURRENT PROVIDER MODEL:
    - The RAS source template remains a normal Proxmox VM.
    - RAS template versions map to native Proxmox snapshots on that VM.
    - New RAS hosts are cloned from the selected native Proxmox snapshot.
    - VM removal/recreate is handled through the Proxmox API.
    - Recreate can preserve the original VM network adapter configuration.
    - Maintenance mode waits for Proxmox rollback locks before starting the VM.

    REQUIRED SOURCE VM MODEL:
    - Use a normal Proxmox VM.
    - Do not convert the source VM into a Proxmox template.
    - The VM must support Proxmox snapshots.

    RUNTIME STATE FILES:
    The provider creates local JSON state files beside the script for template state,
    version mapping, clone tracking, maintenance state, and recreate network preservation.

    This script requires PowerShell 7 or later.
.NOTES  
    File Name  : Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1
    Author     : Parallels
    Modified by: Presales Paul Fisher
    Based on   : Parallels-RAS-CFP-Proxmox-Advanced.ps1
    Modified   : Native Proxmox snapshot versioning for Parallels RAS
#>

Set-StrictMode -Version Latest

$script:ProviderScriptVersion = '2.4.2.1'
$script:ProviderProtocolVersion = '1.0.0' # CFP protocol version. Do not use script release version here.
$script:ProviderScriptBuildDate = '2026-06-15'

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$script:ScriptDirectory = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:LegacyStateDirectory = 'C:\CFP Scripts'
$script:CloneStateFileName = 'Proxmox-RAS-CloneState.json'
$script:VersionRegistryFileName = 'Proxmox-RAS-VersionRegistry.json'
$script:MaintenanceStateFileName = 'Proxmox-RAS-MaintenanceState.json'
$script:TemplateLogicalStateFileName = 'Proxmox-RAS-TemplateState.json'
$script:RecreateMacStateFileName = 'Proxmox-RAS-RecreateMacState.json'
$script:NativeSnapshotVersioning = $true # v2.3.x: keep RAS templates as Proxmox VMs and use native Proxmox VM snapshots.
$script:CloneStatePath       = Join-Path $script:ScriptDirectory $script:CloneStateFileName
$script:VersionRegistryPath  = Join-Path $script:ScriptDirectory $script:VersionRegistryFileName
$script:MaintenanceStatePath = Join-Path $script:ScriptDirectory $script:MaintenanceStateFileName
$script:TemplateLogicalStatePath = Join-Path $script:ScriptDirectory $script:TemplateLogicalStateFileName
$script:RecreateMacStatePath = Join-Path $script:ScriptDirectory $script:RecreateMacStateFileName
$script:TreatStopAsDeleteForTrackedClones = $false
$script:AutoStartCompletedTrackedClones = $false
$script:PreserveMacOnRecreate = $true
$script:PreserveMacStateTtlMinutes = 240
$script:PostCloneRebootEnabled = $false # Optional: reboot each newly provisioned clone once after first IP detection.
$script:PostCloneRebootMethod = 'reboot' # reboot or reset. reset is a fallback if reboot fails.
$script:PostCloneRebootSettleSeconds = 60 # Minimum wait after issuing post-clone reboot before completing provisioning.

if ($Host.Name -notmatch 'ISE') {
    [Console]::InputEncoding = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
}

$stdout = [Console]::OpenStandardOutput()
$writer = New-Object System.IO.StreamWriter($stdout, [System.Text.Encoding]::UTF8)
$writer.AutoFlush = $true

$script:ProviderNamePrefix = 'Proxmox:'
$script:LogPath = Join-Path $script:ScriptDirectory 'Proxmox-RAS-Provider.log'
$script:ProviderConfigPath = Join-Path $script:ScriptDirectory 'Proxmox-RAS-CFP-Config.json'
$script:ProviderStartupMarkerPath = Join-Path $script:ScriptDirectory 'Proxmox-RAS-Provider-Startup.marker'
$script:LogLevel = 'Error' # Error, Warn, Info, Debug. Default is Error to reduce provider log volume.
$script:ProxmoxSession = $null
$script:TaskContext = @{}

$script:ErrorCodes = @{
    ParseError     = -32700
    MethodNotFound = -32601
    InvalidParams  = -32602
    InternalError  = -32603
}

function Get-ProviderLogLevelRank {
    param([string]$Level)

    switch -Regex ([string]$Level) {
        '^(Error)$' { return 0 }
        '^(Warn|Warning)$' { return 1 }
        '^(Info|Information)$' { return 2 }
        '^(Debug|Verbose|Trace)$' { return 3 }
        default { return 0 }
    }
}

function Get-InferredLogLevel {
    param([string]$Message)

    if ([string]::IsNullOrWhiteSpace($Message)) {
        return 'Debug'
    }

    # Keep real provider failures in Error-only mode.
    # Avoid logging normal polling chatter, successful OUT responses, guest-list/get noise, and benign guest-agent misses.
    if ($Message -match '^OUT:\s*\{"error"' -or
        $Message -match '^OUT-FALLBACK:' -or
        $Message -match '(?i)\b(permission denied|bad permissions|failed to convert|failed to create|failed to delete|failed to revert|failed to start|failed to serialize|json parse failed|parse failed|certificate bypass init failed)\b' -or
        $Message -match '(?i)\b(Start attempt .*failed|VERSION-CREATE .*failed|MAINTENANCE: failed|STATE: failed|Failed to load|Failed to save|Failed to read)\b') {
        return 'Error'
    }

    if ($Message -match '(?i)\b(warning|warn|deferred|not found|not running|no qemu guest agent configured|guest agent interface query failed)\b') {
        return 'Warn'
    }

    return 'Debug'
}

function Write-DebugLog {
    param(
        [string]$Message,
        [ValidateSet('Error','Warn','Info','Debug')]
        [string]$Level = ''
    )

    try {
        $configuredLevel = if ([string]::IsNullOrWhiteSpace([string]$script:LogLevel)) { 'Error' } else { [string]$script:LogLevel }
        $effectiveLevel = if ([string]::IsNullOrWhiteSpace($Level)) { Get-InferredLogLevel -Message $Message } else { $Level }

        $configuredRank = Get-ProviderLogLevelRank -Level $configuredLevel
        $effectiveRank = Get-ProviderLogLevelRank -Level $effectiveLevel

        if ($effectiveRank -gt $configuredRank) {
            return
        }

        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
        $versionPrefix = if (-not [string]::IsNullOrWhiteSpace([string]$script:ProviderScriptVersion)) { "[v$($script:ProviderScriptVersion)] " } else { '' }
        $levelPrefix = "[$effectiveLevel] "
        Add-Content -Path $script:LogPath -Value "$timestamp $versionPrefix$levelPrefix$Message" -Encoding UTF8
    }
    catch {
        # Never emit logging failures to stdout
    }
}

function Write-ProviderStatusLog {
    param([string]$Message)

    try {
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
        Add-Content -Path $script:LogPath -Value "$timestamp [v$($script:ProviderScriptVersion)] [Status] $Message" -Encoding UTF8
    }
    catch {
        # Never emit logging failures to stdout
    }
}

function Write-ProviderStartupStatus {
    try {
        $processId = $PID
        $identityName = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $scriptPath = if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
        $configExists = Test-Path -LiteralPath $script:ProviderConfigPath
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'

        # This intentionally bypasses LogLevel filtering so Error-only logging still records script version/startup.
        Add-Content -Path $script:LogPath -Value "$timestamp [v$($script:ProviderScriptVersion)] [Status] PROVIDER-START: version=[$($script:ProviderScriptVersion)] pid=[$processId] identity=[$identityName] script=[$scriptPath] config=[$($script:ProviderConfigPath)] config_exists=[$configExists] log_level=[$($script:LogLevel)] native_snapshot_versioning=[$($script:NativeSnapshotVersioning)] provider_mode=[api_only] delete_method=[api] stop_as_delete_tracked_clones=[$($script:TreatStopAsDeleteForTrackedClones)] auto_start_completed_tracked_clones=[$($script:AutoStartCompletedTrackedClones)] preserve_mac_on_recreate=[$($script:PreserveMacOnRecreate)] preserve_mac_ttl_minutes=[$($script:PreserveMacStateTtlMinutes)] rollback_lock_wait_on_start=[True]" -Encoding UTF8
    }
    catch {
        # Never emit logging failures to stdout
    }
}

function Get-CloneStateEntryByTaskId {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TaskId
    )

    $all = Get-CloneStateAll

    foreach ($key in $all.Keys) {
        $entry = $all[$key]

        if ($null -ne $entry -and
            $entry.PSObject.Properties.Name -contains 'task_id' -and
            [string]$entry.task_id -eq [string]$TaskId) {

            $ctx = @{}
            foreach ($p in $entry.PSObject.Properties) {
                $ctx[$p.Name] = $p.Value
            }

            if (-not $ctx.ContainsKey('type')) {
                $ctx.type = 'clone'
            }

            if (-not $ctx.ContainsKey('clone_id')) {
                $ctx.clone_id = [string]$key
            }

            Write-DebugLog "CLONE STATE FOUND BY TASK ID for task [$TaskId], clone VM [$($ctx.clone_id)]"
            return $ctx
        }
    }

    Write-DebugLog "CLONE STATE NOT FOUND BY TASK ID for task [$TaskId]"
    return $null
}


function Ensure-StateFileMigrated {
    param(
        [Parameter(Mandatory=$true)][string]$CurrentPath,
        [Parameter(Mandatory=$true)][string]$FileName
    )

    try {
        if (Test-Path -LiteralPath $CurrentPath) { return }

        $legacyPath = Join-Path $script:LegacyStateDirectory $FileName
        if ($CurrentPath -eq $legacyPath) { return }
        if (-not (Test-Path -LiteralPath $legacyPath)) { return }

        $dir = Split-Path -Path $CurrentPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }

        Copy-Item -LiteralPath $legacyPath -Destination $CurrentPath -Force
        Write-DebugLog "STATE: migrated [$legacyPath] to script directory [$CurrentPath]"
    }
    catch {
        Write-DebugLog "STATE: failed to migrate state file [$FileName]: $($_.Exception.Message)"
    }
}

function Get-CloneState {
    try {
        Ensure-StateFileMigrated -CurrentPath $script:CloneStatePath -FileName $script:CloneStateFileName
        if (-not (Test-Path -LiteralPath $script:CloneStatePath)) {
            return @{}
        }

        $raw = Get-Content -LiteralPath $script:CloneStatePath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return @{}
        }

        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        $state = @{}

        foreach ($p in $obj.PSObject.Properties) {
            $entry = @{}
            foreach ($ep in $p.Value.PSObject.Properties) {
                $entry[$ep.Name] = $ep.Value
            }
            $state[$p.Name] = $entry
        }

        return $state
    }
    catch {
        Write-DebugLog "Failed to load clone state: $($_.Exception.Message)"
        return @{}
    }
}

function Save-CloneState {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$State
    )

    try {
        $dir = Split-Path -Path $script:CloneStatePath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }

        $json = $State | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $script:CloneStatePath -Value $json -Encoding UTF8
    }
    catch {
        Write-DebugLog "Failed to save clone state: $($_.Exception.Message)"
    }
}

function Set-CloneStateEntry {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId,

        [Parameter(Mandatory = $true)]
        [hashtable]$Entry
    )

    $state = Get-CloneState
    $state[[string]$VmId] = $Entry
    Save-CloneState -State $state
}

function Get-CloneStateAll {
    try {
        if (-not (Test-Path $script:CloneStatePath)) {
            return @{}
        }

        $raw = Get-Content $script:CloneStatePath -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return @{}
        }

        $data = $raw | ConvertFrom-Json -ErrorAction Stop

        # Convert PSCustomObject → Hashtable
        $ht = @{}
        foreach ($prop in $data.PSObject.Properties) {
            $ht[$prop.Name] = $prop.Value
        }

        return $ht
    }
    catch {
        Write-DebugLog "Failed to read clone state file: $($_.Exception.Message)"
        return @{}
    }
}

function Get-CloneStateEntry {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $all = Get-CloneStateAll

    # Direct match
    if ($all.ContainsKey($VmId)) {
        return $all[$VmId]
    }

    # Fallback: match by clone_id
    foreach ($key in $all.Keys) {
        $entry = $all[$key]

        if ($null -ne $entry -and
            $entry.PSObject.Properties.Name -contains 'clone_id' -and
            [string]$entry.clone_id -eq [string]$VmId) {

            Write-DebugLog "CLONE STATE MATCHED via clone_id for VM [$VmId] (key [$key])"
            return $entry
        }
    }

    return $null
}

function Remove-CloneStateEntry {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $state = Get-CloneState
    if ($state.ContainsKey([string]$VmId)) {
        $state.Remove([string]$VmId)
        Save-CloneState -State $state
    }
}

function Remove-CloneStateEntriesForIds {
    param([string[]]$VmIds)

    if ($null -eq $VmIds -or $VmIds.Count -eq 0) { return }

    $state = Get-CloneState
    $changed = $false
    $idSet = @{}

    foreach ($id in $VmIds) {
        if (-not [string]::IsNullOrWhiteSpace([string]$id)) {
            $idSet[[string]$id] = $true
        }
    }

    foreach ($key in @($state.Keys)) {
        $entry = $state[$key]
        $remove = $false

        if ($idSet.ContainsKey([string]$key)) {
            $remove = $true
        }

        if (-not $remove -and $null -ne $entry) {
            foreach ($field in @('id','vmid','newid','clone_id','version_vm_id','template_vm_id','base_template_id','source_vm_id')) {
                if ($entry.ContainsKey($field) -and $idSet.ContainsKey([string]$entry[$field])) {
                    $remove = $true
                    break
                }
            }
        }

        if ($remove) {
            $state.Remove($key)
            $changed = $true
            Write-DebugLog "STATE-CLEANUP: removed clone-state entry [$key]"
        }
    }

    if ($changed) {
        Save-CloneState -State $state
    }
}

function Send-Response {
    param(
        [Parameter(Mandatory = $true)]
        [object]$ResponseObject
    )

    try {
        $json = $ResponseObject | ConvertTo-Json -Compress -Depth 20
        $writer.WriteLine($json)
        Write-DebugLog "OUT: $json"
    }
    catch {
        $fallback = @{
            error = @{
                code    = $script:ErrorCodes.InternalError
                message = "$($script:ProviderNamePrefix) Failed to serialize response: $($_.Exception.Message)"
            }
        } | ConvertTo-Json -Compress -Depth 10

        $writer.WriteLine($fallback)
        Write-DebugLog "OUT-FALLBACK: $fallback"
    }
}

function New-ErrorResponse {
    param(
        [int]$Code,
        [string]$Message
    )

    return @{
        error = @{
            code    = $Code
            message = $Message
        }
    }
}

function ConvertFrom-JsonSafe {
    param([string]$InputLine)

    try {
        return $InputLine | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-DebugLog "JSON parse failed: $($_.Exception.Message)"
        return $null
    }
}

function Test-RequiredFields {
    param(
        [object]$Data,
        [string[]]$RequiredFields
    )

    foreach ($field in $RequiredFields) {
        $keys = $field -split '\.'
        $value = $Data

        foreach ($key in $keys) {
            if ($null -ne $value -and $value.PSObject.Properties.Name -contains $key) {
                $value = $value.$key
            }
            else {
                return "$($script:ProviderNamePrefix) Missing field: $field"
            }
        }
    }

    return $null
}

function Initialize-CertificateBypass {
    try {
        if ($PSVersionTable.PSEdition -eq 'Core') {
            return
        }

        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        [System.Net.ServicePointManager]::SecurityProtocol = `
            [System.Net.SecurityProtocolType]::Tls12 -bor `
            [System.Net.SecurityProtocolType]::Tls11 -bor `
            [System.Net.SecurityProtocolType]::Tls
    }
    catch {
        Write-DebugLog "Certificate bypass init failed: $($_.Exception.Message)"
    }
}

function Get-Session {
    if ($null -eq $script:ProxmoxSession) {
        throw 'Session not initialized'
    }

    if ([string]::IsNullOrWhiteSpace($script:ProxmoxSession.host)) {
        throw 'Session host missing'
    }

    if ($null -eq $script:ProxmoxSession.header) {
        throw 'Session header missing'
    }

    return $script:ProxmoxSession
}

function Get-ProxmoxBaseUrl {
    param([hashtable]$Session)
    return ("https://{0}" -f $Session.host).TrimEnd('/')
}

function Invoke-ProxmoxRestMethod {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Uri,

        [Parameter(Mandatory = $true)]
        [hashtable]$Headers,

        [Parameter(Mandatory = $true)]
        [ValidateSet('GET', 'POST', 'PUT', 'DELETE')]
        [string]$Method,

        [object]$Body = $null
    )

    $irmParams = @{
        Uri         = $Uri
        Headers     = $Headers
        Method      = $Method
        ErrorAction = 'Stop'
    }

    if ($PSVersionTable.PSEdition -eq 'Core') {
        $irmParams.SkipCertificateCheck = $true
        $irmParams.SkipHeaderValidation = $true
    }

    if ($null -ne $Body) {
        $irmParams.Body = $Body
    }

    Write-DebugLog "HTTP $Method $Uri"

    try {
        return Invoke-RestMethod @irmParams
    }
    catch {
        Write-DebugLog "HTTP failure: $($_.Exception.Message)"
        throw
    }
}

function ConvertTo-ProxmoxQueryString {
    param([hashtable]$Parameters)

    if ($null -eq $Parameters -or $Parameters.Count -eq 0) {
        return ''
    }

    $pairs = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Parameters.Keys) {
        $value = $Parameters[$key]
        if ($null -eq $value) { continue }

        if ($value -is [bool]) {
            $value = if ($value) { '1' } else { '0' }
        }

        $encodedKey = [System.Uri]::EscapeDataString([string]$key)
        $encodedValue = [System.Uri]::EscapeDataString([string]$value)
        [void]$pairs.Add("$encodedKey=$encodedValue")
    }

    if ($pairs.Count -eq 0) {
        return ''
    }

    return '?' + ($pairs -join '&')
}

function Invoke-ProxmoxApi {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('GET', 'POST', 'DELETE', 'PUT')]
        [string]$Method,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [hashtable]$Body
    )

    $session = Get-Session
    $base = Get-ProxmoxBaseUrl -Session $session
    $uri = ($base.TrimEnd('/') + '/' + $Path.TrimStart('/'))

    if ($Method -eq 'GET') {
        return Invoke-ProxmoxRestMethod -Uri $uri -Headers $session.header -Method GET
    }

    if ($Method -eq 'DELETE') {
        if ($null -ne $Body -and $Body.Count -gt 0) {
            $uri = $uri + (ConvertTo-ProxmoxQueryString -Parameters $Body)
        }

        return Invoke-ProxmoxRestMethod -Uri $uri -Headers $session.header -Method DELETE
    }

    if ($null -eq $Body) {
        $Body = @{}
    }

    return Invoke-ProxmoxRestMethod -Uri $uri -Headers $session.header -Method $Method -Body $Body
}

function Get-ProxmoxClusterVMs {
    $resp = Invoke-ProxmoxApi -Method GET -Path '/api2/json/cluster/resources?type=vm'
    return @($resp.data)
}

function Get-ProxmoxVmNode {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $clusterVMs = Get-ProxmoxClusterVMs
    $vm = $clusterVMs | Where-Object { [string]$_.vmid -eq [string]$VmId } | Select-Object -First 1

    if ($null -eq $vm) {
        throw "VM [$VmId] not found in cluster"
    }

    if ([string]::IsNullOrWhiteSpace($vm.node)) {
        throw "VM [$VmId] has no node information"
    }

    return $vm
}

function Map-ProxmoxStateToRasState {
    param([string]$State)

    $normalized = if ($null -ne $State) { $State.ToString().Trim().ToLowerInvariant() } else { 'unknown' }

    switch ($normalized) {
        'running' { return 'powered_on' }
        'stopped' { return 'powered_off' }
        'paused' { return 'suspended' }
        'suspended' { return 'suspended' }
        'shutdown' { return 'powering_off' }
        'halting' { return 'powering_off' }
        'prelaunch' { return 'powering_on' }
        default { return 'powered_off' }
    }
}

function Get-ProxmoxVmCurrentStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Node,

        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $resp = Invoke-ProxmoxApi -Method GET -Path "/api2/json/nodes/$Node/qemu/$VmId/status/current"
    return $resp.data
}

function Get-ProxmoxVmConfig {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Node,

        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $resp = Invoke-ProxmoxApi -Method GET -Path "/api2/json/nodes/$Node/qemu/$VmId/config"
    return $resp.data
}

function Get-ProxmoxVmGuestAgentInterfaces {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Node,

        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    try {
        $resp = Invoke-ProxmoxApi -Method GET -Path "/api2/json/nodes/$Node/qemu/$VmId/agent/network-get-interfaces"
        if ($null -ne $resp.data.result) {
            return @($resp.data.result)
        }
        return @($resp.data)
    }
    catch {
        Write-DebugLog "Guest agent interface query failed for VM [$VmId]: $($_.Exception.Message)"
        return @()
    }
}

function Get-ProxmoxVmNetworkData {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Node,

        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $ipv4Set = New-Object 'System.Collections.Generic.HashSet[string]'
    $macSet = New-Object 'System.Collections.Generic.HashSet[string]'

    $interfaces = Get-ProxmoxVmGuestAgentInterfaces -Node $Node -VmId $VmId

    foreach ($iface in $interfaces) {
        $mac = $null
        if ($iface.PSObject.Properties.Name -contains 'hardware-address') {
            $mac = [string]$iface.'hardware-address'
        }

        $ipAddresses = @($iface.'ip-addresses')
        foreach ($ip in $ipAddresses) {
            $type = [string]$ip.'ip-address-type'
            $addr = [string]$ip.'ip-address'

            if ($type -eq 'ipv4' -and
                -not [string]::IsNullOrWhiteSpace($addr) -and
                $addr -ne '127.0.0.1' -and
                $addr -notmatch '^169\.254\.') {

                [void]$ipv4Set.Add($addr)

                if (-not [string]::IsNullOrWhiteSpace($mac)) {
                    [void]$macSet.Add($mac.ToUpperInvariant())
                }
            }
        }
    }

    try {
        $cfg = Get-ProxmoxVmConfig -Node $Node -VmId $VmId
        foreach ($prop in $cfg.PSObject.Properties) {
            if ($prop.Name -match '^net\d+$' -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
                $m = [regex]::Match([string]$prop.Value, '([0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5})')
                if ($m.Success) {
                    [void]$macSet.Add($m.Groups[1].Value.ToUpperInvariant())
                }
            }
        }
    }
    catch {
        Write-DebugLog "Config MAC lookup failed for VM [$VmId]: $($_.Exception.Message)"
    }

    return @{
        IPv4Addresses = @($ipv4Set | Select-Object -First 3)
        MacAddresses  = @($macSet  | Select-Object -First 3)
    }
}

function Get-ProxmoxVmOsType {
    param(
        [object]$CurrentStatus,
        [object]$Config
    )

    if ($null -ne $CurrentStatus -and $CurrentStatus.PSObject.Properties.Name -contains 'ostype') {
        if (-not [string]::IsNullOrWhiteSpace([string]$CurrentStatus.ostype)) {
            return [string]$CurrentStatus.ostype
        }
    }

    if ($null -ne $Config -and $Config.PSObject.Properties.Name -contains 'ostype') {
        if (-not [string]::IsNullOrWhiteSpace([string]$Config.ostype)) {
            return [string]$Config.ostype
        }
    }

    return 'unknown'
}

function Get-ProxmoxVmIsTemplate {
    param([object]$Config)

    if ($null -ne $Config -and $Config.PSObject.Properties.Name -contains 'template') {
        try {
            return ([int]$Config.template -eq 1)
        }
        catch {
            return $false
        }
    }

    return $false
}


function Wait-ProxmoxVmTemplateState {
    param(
        [Parameter(Mandatory=$true)][string]$Node,
        [Parameter(Mandatory=$true)][string]$VmId,
        [Parameter(Mandatory=$true)][bool]$ExpectedIsTemplate,
        [int]$TimeoutSeconds = 20
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastState = $null

    do {
        try {
            $cfg = Get-ProxmoxVmConfig -Node $Node -VmId $VmId
            $lastState = Get-ProxmoxVmIsTemplate -Config $cfg

            if ($lastState -eq $ExpectedIsTemplate) {
                Write-DebugLog "GUEST-CONVERT: VM [$VmId] template state confirmed as [$ExpectedIsTemplate]"
                return $true
            }
        }
        catch {
            Write-DebugLog "GUEST-CONVERT: template state check failed for VM [$VmId]: $($_.Exception.Message)"
        }

        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    Write-DebugLog "GUEST-CONVERT: timeout waiting for VM [$VmId] template state [$ExpectedIsTemplate]; last state [$lastState]" -Level Error
    return $false
}

function Ensure-MaintenanceVmIsStartable {
    param(
        [Parameter(Mandatory=$true)][string]$Node,
        [Parameter(Mandatory=$true)][string]$VmId
    )

    $cfg = Get-ProxmoxVmConfig -Node $Node -VmId $VmId
    $isTemplateNow = Get-ProxmoxVmIsTemplate -Config $cfg

    if (-not $isTemplateNow) {
        return
    }

    Write-DebugLog "MAINTENANCE: VM [$VmId] is still a template immediately before start; forcing template=0 and waiting"
    $null = Invoke-ProxmoxApi -Method PUT -Path "/api2/json/nodes/$Node/qemu/$VmId/config" -Body @{ template = 0 }

    $ok = Wait-ProxmoxVmTemplateState -Node $Node -VmId $VmId -ExpectedIsTemplate $false -TimeoutSeconds 20
    if (-not $ok) {
        throw "VM [$VmId] is still marked as a template after conversion wait; refusing start"
    }
}


function Get-TemplateLogicalState {
    try {
        Ensure-StateFileMigrated -CurrentPath $script:TemplateLogicalStatePath -FileName $script:TemplateLogicalStateFileName
        if (-not (Test-Path -LiteralPath $script:TemplateLogicalStatePath)) { return @{} }
        $raw = Get-Content -LiteralPath $script:TemplateLogicalStatePath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        $state = @{}
        foreach ($p in $obj.PSObject.Properties) {
            $entry = @{}
            foreach ($ep in $p.Value.PSObject.Properties) { $entry[$ep.Name] = $ep.Value }
            $state[$p.Name] = $entry
        }
        return $state
    }
    catch {
        Write-DebugLog "TEMPLATE-STATE: failed to load state: $($_.Exception.Message)" -Level Error
        return @{}
    }
}

function Save-TemplateLogicalState {
    param([hashtable]$State)

    try {
        $dir = Split-Path -Path $script:TemplateLogicalStatePath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }

        $json = $State | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $script:TemplateLogicalStatePath -Value $json -Encoding UTF8
    }
    catch {
        Write-DebugLog "TEMPLATE-STATE: failed to save state: $($_.Exception.Message)" -Level Error
    }
}

function Set-LogicalTemplateState {
    param(
        [Parameter(Mandatory = $true)][string]$VmId,
        [Parameter(Mandatory = $true)][bool]$IsTemplate
    )

    if (-not $script:NativeSnapshotVersioning) { return }

    $state = Get-TemplateLogicalState
    $state[[string]$VmId] = @{
        vm_id       = [string]$VmId
        is_template = [bool]$IsTemplate
        updated_utc = (Get-Date).ToUniversalTime().ToString('o')
    }
    Save-TemplateLogicalState -State $state
    Write-ProviderStatusLog "NATIVE-SNAPSHOT: logical template state for VM [$VmId] set to [$IsTemplate]"
}

function Get-LogicalTemplateStateForVm {
    param(
        [Parameter(Mandatory = $true)][string]$VmId,
        [Parameter(Mandatory = $true)][bool]$Fallback
    )

    if (-not $script:NativeSnapshotVersioning) { return $Fallback }

    try {
        $state = Get-TemplateLogicalState
        if ($state.ContainsKey([string]$VmId) -and $state[[string]$VmId].ContainsKey('is_template')) {
            return [System.Convert]::ToBoolean($state[[string]$VmId].is_template)
        }
    }
    catch {
        Write-DebugLog "TEMPLATE-STATE: failed resolving logical state for VM [$VmId]: $($_.Exception.Message)" -Level Warn
    }

    return $Fallback
}

function Get-ProxmoxVmSnapshotList {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId
    )

    $resp = Invoke-ProxmoxApi -Method GET -Path "/api2/json/nodes/$Node/qemu/$VmId/snapshot"
    if ($null -eq $resp -or -not ($resp.PSObject.Properties.Name -contains 'data') -or $null -eq $resp.data) {
        return @()
    }

    return @($resp.data)
}

function Test-ProxmoxVmSnapshotExists {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId,
        [Parameter(Mandatory = $true)][string]$SnapshotName
    )

    foreach ($snapshot in @(Get-ProxmoxVmSnapshotList -Node $Node -VmId $VmId)) {
        foreach ($field in @('name','snapname')) {
            if ($snapshot.PSObject.Properties.Name -contains $field -and [string]$snapshot.$field -eq [string]$SnapshotName) {
                return $true
            }
        }
    }

    return $false
}

function Get-ProxmoxVmRawPowerState {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId
    )

    $current = Get-ProxmoxVmCurrentStatus -Node $Node -VmId $VmId
    if ($null -ne $current) {
        if ($current.PSObject.Properties.Name -contains 'qmpstatus' -and -not [string]::IsNullOrWhiteSpace([string]$current.qmpstatus)) {
            return [string]$current.qmpstatus
        }
        if ($current.PSObject.Properties.Name -contains 'status' -and -not [string]::IsNullOrWhiteSpace([string]$current.status)) {
            return [string]$current.status
        }
    }

    return 'unknown'
}

function Wait-ProxmoxVmRasState {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId,
        [Parameter(Mandatory = $true)][string]$ExpectedRasState,
        [int]$TimeoutSeconds = 60
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        try {
            $raw = Get-ProxmoxVmRawPowerState -Node $Node -VmId $VmId
            $ras = Map-ProxmoxStateToRasState -State $raw
            if ($ras -eq $ExpectedRasState) {
                return $true
            }
        }
        catch {
            Write-DebugLog "NATIVE-SNAPSHOT: wait for VM [$VmId] state [$ExpectedRasState] failed: $($_.Exception.Message)" -Level Warn
        }

        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)

    return $false
}

function Stop-ProxmoxVmBeforeSnapshotRollback {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId
    )

    $raw = Get-ProxmoxVmRawPowerState -Node $Node -VmId $VmId
    $ras = Map-ProxmoxStateToRasState -State $raw
    if ($ras -eq 'powered_off') {
        return
    }

    Write-ProviderStatusLog "NATIVE-SNAPSHOT: stopping VM [$VmId] before snapshot rollback"
    try {
        $null = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$Node/qemu/$VmId/status/shutdown" -Body @{}
        if (Wait-ProxmoxVmRasState -Node $Node -VmId $VmId -ExpectedRasState 'powered_off' -TimeoutSeconds 90) {
            return
        }
    }
    catch {
        Write-DebugLog "NATIVE-SNAPSHOT: graceful shutdown failed for VM [$VmId]: $($_.Exception.Message)" -Level Warn
    }

    Write-ProviderStatusLog "NATIVE-SNAPSHOT: forcing stop for VM [$VmId] before snapshot rollback"
    $null = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$Node/qemu/$VmId/status/stop" -Body @{}
    $null = Wait-ProxmoxVmRasState -Node $Node -VmId $VmId -ExpectedRasState 'powered_off' -TimeoutSeconds 45
}


function ConvertTo-RasGuestObject {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $clusterVm = Get-ProxmoxVmNode -VmId $VmId
    $node = [string]$clusterVm.node

    $current = $null
    $config = $null
    $network = $null

    try {
        $current = Get-ProxmoxVmCurrentStatus -Node $node -VmId $VmId
    }
    catch {
        Write-DebugLog "Current status lookup failed for VM [$VmId]: $($_.Exception.Message)"
    }

    try {
        $config = Get-ProxmoxVmConfig -Node $node -VmId $VmId
    }
    catch {
        Write-DebugLog "Config lookup failed for VM [$VmId]: $($_.Exception.Message)"
    }

    try {
        $network = Get-ProxmoxVmNetworkData -Node $node -VmId $VmId
    }
    catch {
        Write-DebugLog "Network lookup failed for VM [$VmId]: $($_.Exception.Message)"
        $network = @{
            IPv4Addresses = @()
            MacAddresses  = @()
        }
    }

    $rawState = 'unknown'
    if ($null -ne $current) {
        if ($current.PSObject.Properties.Name -contains 'qmpstatus' -and -not [string]::IsNullOrWhiteSpace([string]$current.qmpstatus)) {
            $rawState = [string]$current.qmpstatus
        }
        elseif ($current.PSObject.Properties.Name -contains 'status' -and -not [string]::IsNullOrWhiteSpace([string]$current.status)) {
            $rawState = [string]$current.status
        }
    }

    $name = $null
    if ($null -ne $current -and $current.PSObject.Properties.Name -contains 'name' -and -not [string]::IsNullOrWhiteSpace([string]$current.name)) {
        $name = [string]$current.name
    }
    elseif ($null -ne $clusterVm -and $clusterVm.PSObject.Properties.Name -contains 'name' -and -not [string]::IsNullOrWhiteSpace([string]$clusterVm.name)) {
        $name = [string]$clusterVm.name
    }
    else {
        $name = "VM-$VmId"
    }

    $osType = Get-ProxmoxVmOsType -CurrentStatus $current -Config $config
    $isTemplate = Get-ProxmoxVmIsTemplate -Config $config
    $reportedIsTemplate = Get-LogicalTemplateStateForVm -VmId $VmId -Fallback $isTemplate

    $guestObject = @{
        id            = [string]$VmId
        name          = $name
        provider      = 'Proxmox'
        node          = $node
        state         = (Map-ProxmoxStateToRasState -State $rawState)
        power_state   = $rawState
        host_os       = $osType
        ip            = $(if ($network.IPv4Addresses.Count -gt 0) { $network.IPv4Addresses[0] } else { $null })
        ip_addresses  = @($network.IPv4Addresses)
        mac_addresses = @($network.MacAddresses)
        is_template   = $reportedIsTemplate
        type          = 'Virtual Machine'
    }

    Write-DebugLog ("GUEST VMID={0}; Name={1}; Node={2}; State={3}; Template={4}; IPs={5}" -f `
            $guestObject.id,
        $guestObject.name,
        $guestObject.node,
        $guestObject.state,
        $guestObject.is_template,
        ($guestObject.ip_addresses -join ',')
    )

    return $guestObject
}

function Get-TrackedCloneContextByVmId {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    foreach ($key in @($script:TaskContext.Keys)) {
        $ctx = $script:TaskContext[$key]
        if ($null -ne $ctx -and
            $ctx.ContainsKey('type') -and
            [string]$ctx.type -eq 'clone' -and
            $ctx.ContainsKey('clone_id') -and
            [string]$ctx.clone_id -eq [string]$VmId) {

            Write-DebugLog "TRACKED CLONE FOUND IN MEMORY for VM [$VmId]"
            return @{
                task_id = $key
                context = $ctx
            }
        }
    }

    $persisted = Get-CloneStateEntry -VmId $VmId
    if ($null -ne $persisted) {
        $ctx = @{}
        foreach ($p in $persisted.PSObject.Properties) {
            $ctx[$p.Name] = $p.Value
        }

        if (-not $ctx.ContainsKey('type')) {
            $ctx.type = 'clone'
        }

        if (-not $ctx.ContainsKey('clone_id')) {
            $ctx.clone_id = [string]$VmId
        }

        Write-DebugLog "TRACKED CLONE FOUND IN FILE for VM [$VmId]"
        return @{
            task_id = $null
            context = $ctx
        }
    }

    Write-DebugLog "TRACKED CLONE NOT FOUND for VM [$VmId]"
    return $null
}

function Start-ProxmoxVmIfNeeded {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $clusterVm = Get-ProxmoxVmNode -VmId $VmId
    $node = [string]$clusterVm.node
    $current = Get-ProxmoxVmCurrentStatus -Node $node -VmId $VmId

    $rawState = ''
    if ($current.PSObject.Properties.Name -contains 'qmpstatus' -and -not [string]::IsNullOrWhiteSpace([string]$current.qmpstatus)) {
        $rawState = [string]$current.qmpstatus
    }
    elseif ($current.PSObject.Properties.Name -contains 'status' -and -not [string]::IsNullOrWhiteSpace([string]$current.status)) {
        $rawState = [string]$current.status
    }

    $rasState = Map-ProxmoxStateToRasState -State $rawState

    if ($rasState -eq 'powered_on' -or $rasState -eq 'powering_on') {
        return @{
            started       = $false
            pending       = $false
            node          = $node
            raw_state     = $rawState
            ras_state     = $rasState
            task_id       = $null
            error_message = $null
        }
    }

    try {
        $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$VmId/status/start" -Body @{}
        $startTaskId = $null
        if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
            $startTaskId = [string]$resp.data
        }

        Write-DebugLog "Issued start for VM [$VmId], start task id=[$startTaskId]"

        return @{
            started       = $true
            pending       = $false
            node          = $node
            raw_state     = $rawState
            ras_state     = $rasState
            task_id       = $startTaskId
            error_message = $null
        }
    }
    catch {
        $msg = $_.Exception.Message
        Write-DebugLog "Start attempt for VM [$VmId] failed: $msg"

        if ($msg -match "can't lock file" -or $msg -match 'got timeout' -or $msg -match 'VM is locked') {
            return @{
                started       = $false
                pending       = $true
                node          = $node
                raw_state     = $rawState
                ras_state     = $rasState
                task_id       = $null
                error_message = $msg
            }
        }

        throw
    }
}

function Invoke-ProxmoxVmProvisioningReboot {
    param(
        [Parameter(Mandatory = $true)][string]$VmId
    )

    $clusterVm = Get-ProxmoxVmNode -VmId $VmId
    $node = [string]$clusterVm.node
    $preferredAction = if ([string]::IsNullOrWhiteSpace([string]$script:PostCloneRebootMethod)) { 'reboot' } else { [string]$script:PostCloneRebootMethod }
    $preferredAction = $preferredAction.Trim().ToLowerInvariant()
    if ($preferredAction -notin @('reboot','reset')) { $preferredAction = 'reboot' }

    $actions = @($preferredAction)
    if ($preferredAction -ne 'reset') {
        $actions += 'reset'
    }

    $lastError = $null
    foreach ($action in $actions) {
        try {
            Write-ProviderStatusLog "PROVISIONING-REBOOT: submitting [$action] for clone VM [$VmId]"
            $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$VmId/status/$action" -Body @{}
            $taskId = $null
            if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
                $taskId = [string]$resp.data
            }

            return @{
                submitted = $true
                node      = $node
                action    = $action
                task_id   = $taskId
            }
        }
        catch {
            $lastError = $_.Exception.Message
            Write-DebugLog "PROVISIONING-REBOOT: [$action] failed for clone VM [$VmId]: $lastError" -Level Warn
        }
    }

    throw "Post-clone reboot/reset failed for VM [$VmId]: $lastError"
}

function Test-PostCloneRebootReadyForCompletion {
    param(
        [Parameter(Mandatory = $true)][string]$VmId,
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][object]$Guest,
        [string]$TaskId = ''
    )

    if (-not $script:PostCloneRebootEnabled) {
        return $true
    }

    if (-not $Context.ContainsKey('post_clone_reboot_issued')) { $Context.post_clone_reboot_issued = $false }
    if (-not $Context.ContainsKey('post_clone_reboot_completed')) { $Context.post_clone_reboot_completed = $false }

    try { $Context.post_clone_reboot_issued = [System.Convert]::ToBoolean($Context.post_clone_reboot_issued) } catch { $Context.post_clone_reboot_issued = $false }
    try { $Context.post_clone_reboot_completed = [System.Convert]::ToBoolean($Context.post_clone_reboot_completed) } catch { $Context.post_clone_reboot_completed = $false }

    if ($Context.post_clone_reboot_completed) {
        return $true
    }

    $hasIp = ($null -ne $Guest.ip_addresses -and @($Guest.ip_addresses).Count -gt 0)
    $isPoweredOn = ([string]$Guest.state -eq 'powered_on')

    if (-not $Context.post_clone_reboot_issued) {
        if ($isPoweredOn -and $hasIp) {
            $rebootInfo = Invoke-ProxmoxVmProvisioningReboot -VmId $VmId
            $Context.post_clone_reboot_issued = $true
            $Context.post_clone_reboot_completed = $false
            $Context.post_clone_reboot_action = [string]$rebootInfo.action
            $Context.post_clone_reboot_task_id = [string]$rebootInfo.task_id
            $Context.post_clone_reboot_issued_utc = (Get-Date).ToUniversalTime().ToString('o')
            $Context.post_clone_reboot_not_before_utc = (Get-Date).ToUniversalTime().AddSeconds([int]$script:PostCloneRebootSettleSeconds).ToString('o')
            Write-ProviderStatusLog "PROVISIONING-REBOOT: issued [$($Context.post_clone_reboot_action)] for clone VM [$VmId], task=[$($Context.post_clone_reboot_task_id)], settle_seconds=[$($script:PostCloneRebootSettleSeconds)]"
        }

        return $false
    }

    if ($Context.ContainsKey('post_clone_reboot_not_before_utc') -and -not [string]::IsNullOrWhiteSpace([string]$Context.post_clone_reboot_not_before_utc)) {
        try {
            $notBefore = ([datetime]::Parse([string]$Context.post_clone_reboot_not_before_utc)).ToUniversalTime()
            if ([datetime]::UtcNow -lt $notBefore) {
                Write-DebugLog "PROVISIONING-REBOOT: waiting for settle period for clone VM [$VmId] until [$($notBefore.ToString('o'))]"
                return $false
            }
        }
        catch {
            Write-DebugLog "PROVISIONING-REBOOT: failed to parse settle timestamp for clone VM [$VmId]: $($_.Exception.Message)" -Level Warn
        }
    }

    if ($isPoweredOn -and $hasIp) {
        $Context.post_clone_reboot_completed = $true
        $Context.post_clone_reboot_completed_utc = (Get-Date).ToUniversalTime().ToString('o')
        Write-ProviderStatusLog "PROVISIONING-REBOOT: clone VM [$VmId] is back online with IP after post-clone reboot"
        return $true
    }

    return $false
}

function Get-RasGuestObjectForCloneAwareFlow {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VmId
    )

    $guest = ConvertTo-RasGuestObject -VmId $VmId
    $tracked = Get-TrackedCloneContextByVmId -VmId $VmId

    if ($null -eq $tracked) {
        Write-DebugLog "CLONE-AWARE FLOW: no tracked clone context for VM [$VmId]"
        return $guest
    }

    Write-DebugLog "CLONE-AWARE FLOW: tracked clone context found for VM [$VmId]"

    $ctx = $tracked.context

    if (-not $ctx.ContainsKey('start_issued')) {
        $ctx.start_issued = $false
    }

    if (-not $ctx.ContainsKey('start_pending')) {
        $ctx.start_pending = $false
    }

    if (-not $ctx.ContainsKey('start_retry_count')) {
        $ctx.start_retry_count = 0
    }

    if (-not $ctx.ContainsKey('creation_completed')) {
        $ctx.creation_completed = $false
    }

    try {
        $ctx.start_issued = [System.Convert]::ToBoolean($ctx.start_issued)
    }
    catch {
        $ctx.start_issued = $false
    }

    try {
        $ctx.start_pending = [System.Convert]::ToBoolean($ctx.start_pending)
    }
    catch {
        $ctx.start_pending = $false
    }

    try {
        $ctx.creation_completed = [System.Convert]::ToBoolean($ctx.creation_completed)
    }
    catch {
        $ctx.creation_completed = $false
    }

    try {
        $ctx.start_retry_count = [int]$ctx.start_retry_count
    }
    catch {
        $ctx.start_retry_count = 0
    }

    $ctxType = if ($ctx.ContainsKey('type')) { [string]$ctx.type } else { '' }
    $guestIsTemplate = $false
    try {
        $guestIsTemplate = [System.Convert]::ToBoolean($guest.is_template)
    }
    catch {
        $guestIsTemplate = $false
    }

    # Internal version images are Proxmox templates. They must never be started.
    # RAS may poll guests/get for the internal version VM after snapshot creation; report its state only.
    if ($ctxType -eq 'version_create' -or $guestIsTemplate) {
        Write-DebugLog "CLONE-AWARE FLOW: VM [$VmId] is tracked type [$ctxType] and template=[$guestIsTemplate]; not issuing start."
        if ($ctx.ContainsKey('phase') -and [string]$ctx.phase -eq 'completed') {
            $ctx.creation_completed = $true
        }

        if ($null -ne $tracked.task_id) {
            $script:TaskContext[$tracked.task_id] = $ctx
        }

        Set-CloneStateEntry -VmId $VmId -Entry $ctx
        Write-DebugLog "CLONE-AWARE FLOW RESULT for VM [$VmId]: state=[$($guest.state)] power_state=[$($guest.power_state)]"
        return $guest
    }

    # Treat real tracked clones as provisioning candidates until they are fully ready.
    # Once a clone has completed provisioning, do not auto-start it again unless explicitly enabled.
    # This prevents RAS delete/remove workflows and manual Proxmox power-off actions from being undone by polling.
    if ($guest.state -eq 'powered_off' -or $guest.state -eq 'powering_off') {
        if ($ctx.creation_completed -and -not $script:AutoStartCompletedTrackedClones) {
            Write-DebugLog "CLONE-AWARE FLOW: completed tracked clone VM [$VmId] is powered off; auto-start is disabled, reporting stopped."
            $ctx.start_pending = $false
            Set-CloneStateEntry -VmId $VmId -Entry $ctx
            return $guest
        }

        $ctxName = if ($ctx.ContainsKey('name')) { [string]$ctx.name } else { [string]$guest.name }
        [void](Apply-RecreateMacToCloneIfAvailable -VmId $VmId -Name $ctxName -Context $ctx)

        $startInfo = Start-ProxmoxVmIfNeeded -VmId $VmId
        $ctx.start_retry_count = [int]$ctx.start_retry_count + 1
        $ctx.clone_node = $startInfo.node

        if ($startInfo.started) {
            $ctx.start_issued = $true
            $ctx.start_pending = $false
            $ctx.start_task_id = $startInfo.task_id
            Write-DebugLog "Clone-aware get: VM [$VmId] was off, start issued."
        }
        elseif ($startInfo.pending) {
            $ctx.start_pending = $true
            Write-DebugLog "Clone-aware get: VM [$VmId] still locked, start deferred."
        }

        $guest.state = 'powering_on'
        $guest.power_state = 'starting'
    }
    elseif ($guest.state -eq 'powered_on') {
        $hasIp = ($null -ne $guest.ip_addresses -and @($guest.ip_addresses).Count -gt 0)

        if ($hasIp) {
            $readyAfterReboot = Test-PostCloneRebootReadyForCompletion -VmId $VmId -Context $ctx -Guest $guest -TaskId ([string]$tracked.task_id)
            if ($readyAfterReboot) {
                $ctx.creation_completed = $true
                Write-DebugLog "Clone-aware get: VM [$VmId] is powered on and has IP(s) [$($guest.ip_addresses -join ',')]."
            }
            else {
                $guest.state = 'powering_on'
                $guest.power_state = 'starting'
                Write-DebugLog "Clone-aware get: VM [$VmId] is waiting for configured post-clone reboot."
            }
        }
        else {
            $guest.state = 'powering_on'
            $guest.power_state = 'starting'
            Write-DebugLog "Clone-aware get: VM [$VmId] is powered on but has no IP yet. Reporting powering_on."
        }
    }
    else {
        Write-DebugLog "Clone-aware get: VM [$VmId] currently in state [$($guest.state)]."
    }

    if ($null -ne $tracked.task_id) {
        $script:TaskContext[$tracked.task_id] = $ctx
    }

    Set-CloneStateEntry -VmId $VmId -Entry $ctx

    Write-DebugLog "CLONE-AWARE FLOW RESULT for VM [$VmId]: state=[$($guest.state)] power_state=[$($guest.power_state)]"

    return $guest
}

function Get-ControlAction {
    param([Parameter(Mandatory = $true)][string]$Control)

    switch ($Control.Trim().ToLowerInvariant()) {
        'start' { return 'start' }
        'stop' { return 'shutdown' }
        'reset' { return 'reset' }
        'restart' { return 'reboot' }
        'reboot' { return 'reboot' }
        'delete' { return 'delete' }
        'suspend' { return 'suspend' }
        default { return $null }
    }
}

function Get-ProxmoxNextVmId {
    $resp = Invoke-ProxmoxApi -Method GET -Path '/api2/json/cluster/nextid'
    return [string]$resp.data
}

function Get-ProxmoxTaskNodeFromUpid {
    param([string]$Upid)

    if ([string]::IsNullOrWhiteSpace($Upid)) {
        throw 'Task id is empty'
    }

    $parts = $Upid -split ':'
    if ($parts.Count -lt 3 -or $parts[0] -ne 'UPID') {
        throw "Invalid Proxmox task id format: $Upid"
    }

    return $parts[1]
}

function Get-ProxmoxTaskStatus {
    param([string]$TaskId)

    $node = Get-ProxmoxTaskNodeFromUpid -Upid $TaskId
    $escapedTaskId = [System.Uri]::EscapeDataString($TaskId)
    $resp = Invoke-ProxmoxApi -Method GET -Path "/api2/json/nodes/$node/tasks/$escapedTaskId/status"
    return $resp.data
}

function New-TaskResultState {
    param([object]$TaskStatus)

    if ($null -eq $TaskStatus) {
        return @{
            state = 'failed'
            error = @{
                code    = 1
                message = 'Task status unavailable'
            }
        }
    }

    $status = ''
    if ($TaskStatus.PSObject.Properties.Name -contains 'status' -and $TaskStatus.status) {
        $status = [string]$TaskStatus.status
    }

    $exitStatus = $null
    if ($TaskStatus.PSObject.Properties.Name -contains 'exitstatus') {
        $exitStatus = [string]$TaskStatus.exitstatus
    }

    if ($status -eq 'running') {
        return @{ state = 'running' }
    }

    if ($status -eq 'stopped' -and $exitStatus -eq 'OK') {
        return @{ state = 'completed' }
    }

    $msg = if (-not [string]::IsNullOrWhiteSpace($exitStatus)) { $exitStatus } else { 'Unknown task failure' }
    return @{
        state = 'failed'
        error = @{
            code    = 1
            message = $msg
        }
    }
}

function Wait-ProxmoxTaskCompleted {
    param(
        [Parameter(Mandatory = $true)][string]$TaskId,
        [int]$TimeoutSeconds = 180,
        [string]$Description = 'Proxmox task'
    )

    if ([string]::IsNullOrWhiteSpace($TaskId)) {
        return
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $status = Get-ProxmoxTaskStatus -TaskId $TaskId
        $result = New-TaskResultState -TaskStatus $status

        if ($result.state -eq 'completed') {
            Write-DebugLog "$Description [$TaskId] completed successfully"
            return
        }

        if ($result.state -eq 'failed') {
            $msg = 'Unknown task failure'
            if ($result.ContainsKey('error') -and $result.error.ContainsKey('message')) {
                $msg = [string]$result.error.message
            }
            throw "$Description failed: $msg"
        }

        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)

    throw "$Description did not complete within $TimeoutSeconds seconds"
}

function Wait-ProxmoxVmLockCleared {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId,
        [int]$TimeoutSeconds = 60,
        [string]$Reason = 'operation'
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    do {
        try {
            $config = Get-ProxmoxVmConfig -Node $Node -VmId $VmId

            if ($null -eq $config -or
                -not ($config.PSObject.Properties.Name -contains 'lock') -or
                [string]::IsNullOrWhiteSpace([string]$config.lock)) {
                return $true
            }

            Write-DebugLog "VM [$VmId] still has Proxmox lock [$($config.lock)]. Waiting before [$Reason]." -Level Debug
        }
        catch {
            $msg = $_.Exception.Message

            # If the VM has disappeared while waiting, treat that as safe.
            if ($msg -match '(?i)(does not exist|not found|no such vm|configuration file.*does not exist)') {
                return $true
            }

            Write-DebugLog "VM [$VmId] lock check failed before [$Reason]: $msg" -Level Warn
        }

        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)

    return $false
}

function Stop-ProxmoxVmBeforeDelete {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId
    )

    $raw = Get-ProxmoxVmRawPowerState -Node $Node -VmId $VmId
    $rasState = Map-ProxmoxStateToRasState -State $raw

    if ($rasState -ne 'powered_off') {
        Write-ProviderStatusLog "DELETE: VM [$VmId] is [$rasState]; forcing stop before delete/recreate"

        try {
            $stopResp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$Node/qemu/$VmId/status/stop" -Body @{}
            $stopTaskId = $null

            if ($null -ne $stopResp -and $stopResp.PSObject.Properties.Name -contains 'data') {
                $stopTaskId = [string]$stopResp.data
            }

            if (-not [string]::IsNullOrWhiteSpace($stopTaskId)) {
                Write-ProviderStatusLog "DELETE: stop task submitted for VM [$VmId], task=[$stopTaskId]"
                Wait-ProxmoxTaskCompleted -TaskId $stopTaskId -TimeoutSeconds 120 -Description "Stop VM [$VmId] before delete"
            }
        }
        catch {
            $msg = $_.Exception.Message

            # Stop can race with another shutdown/stop request during RAS recreate. Accept already-stopped style messages.
            if ($msg -match '(?i)(not running|already stopped|is not running|status.*stopped)') {
                Write-DebugLog "DELETE: stop for VM [$VmId] returned already-stopped message: $msg" -Level Debug
            }
            else {
                throw
            }
        }

        if (-not (Wait-ProxmoxVmRasState -Node $Node -VmId $VmId -ExpectedRasState 'powered_off' -TimeoutSeconds 90)) {
            $afterRaw = Get-ProxmoxVmRawPowerState -Node $Node -VmId $VmId
            $afterRas = Map-ProxmoxStateToRasState -State $afterRaw
            throw "VM [$VmId] is still [$afterRas] after stop request; refusing to delete running VM"
        }
    }
    else {
        Write-DebugLog "DELETE: VM [$VmId] is already powered off before delete" -Level Debug
    }

    if (-not (Wait-ProxmoxVmLockCleared -Node $Node -VmId $VmId -TimeoutSeconds 60)) {
        throw "VM [$VmId] still has a Proxmox lock after stopping; refusing to delete until lock clears"
    }

    Write-ProviderStatusLog "DELETE: VM [$VmId] confirmed powered off and unlocked; proceeding with Proxmox destroy"
}

function Invoke-ProxmoxApiDeleteVm {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId
    )

    $attempts = @(
        @{
            name = 'purge-and-destroy-unreferenced-disks'
            body = @{ purge = 1; 'destroy-unreferenced-disks' = 1 }
        },
        @{
            name = 'purge-only'
            body = @{ purge = 1 }
        },
        @{
            name = 'no-parameters'
            body = $null
        }
    )

    $lastError = $null

    foreach ($attempt in $attempts) {
        try {
            Write-ProviderStatusLog "DELETE: submitting Proxmox API destroy for VM [$VmId], attempt=[$($attempt.name)]"
            $resp = Invoke-ProxmoxApi -Method DELETE -Path "/api2/json/nodes/$Node/qemu/$VmId" -Body $attempt.body

            $deleteTaskId = $null
            if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
                $deleteTaskId = [string]$resp.data
            }

            if (-not [string]::IsNullOrWhiteSpace($deleteTaskId)) {
                Write-ProviderStatusLog "DELETE: Proxmox destroy task submitted for VM [$VmId], task=[$deleteTaskId], attempt=[$($attempt.name)]"
                Wait-ProxmoxTaskCompleted -TaskId $deleteTaskId -TimeoutSeconds 180 -Description "Delete VM [$VmId]"
            }
            else {
                Write-ProviderStatusLog "DELETE: Proxmox destroy returned no task id for VM [$VmId], attempt=[$($attempt.name)]; verifying removal"
            }

            return
        }
        catch {
            $lastError = $_
            $msg = $_.Exception.Message

            if ($msg -match '400' -and $msg -match 'Parameter verification failed') {
                Write-DebugLog "DELETE: Proxmox API destroy attempt [$($attempt.name)] rejected parameter set for VM [$VmId]: $msg" -Level Warn
                continue
            }

            throw
        }
    }

    if ($null -ne $lastError) {
        throw $lastError
    }

    throw "Proxmox API delete failed for VM [$VmId] without returning an error"
}

function Invoke-ProviderDeleteVm {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId,
        [string]$Reason = 'delete'
    )

    Apply-ProviderOptionalSettings -Settings (Read-ProviderExternalConfig) -SourceName $script:ProviderConfigPath
    Write-ProviderStatusLog "DELETE: requested for VM [$VmId] on node [$Node], method=[api], reason=[$Reason]"

    Capture-RecreateMacStateForVm -Node $Node -VmId $VmId -Reason $Reason

    Stop-ProxmoxVmBeforeDelete -Node $Node -VmId $VmId
    Invoke-ProxmoxApiDeleteVm -Node $Node -VmId $VmId

    if (Test-ProxmoxVmExists -VmId $VmId) {
        throw "VM [$VmId] still exists in Proxmox after API delete operation"
    }

    Clear-ProviderStateForDeletedGuest -VmId $VmId
    Write-ProviderStatusLog "DELETE: VM [$VmId] removed from Proxmox and provider state cleaned"
}

function Test-ProxmoxVmExists {

    param([Parameter(Mandatory = $true)][string]$VmId)

    try {
        $null = Get-ProxmoxVmNode -VmId $VmId
        return $true
    }
    catch {
        return $false
    }
}


function Get-ProviderStateEntryValue {
    param([object]$Entry,[Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Entry) { return $null }
    try { if ($Entry -is [System.Collections.IDictionary] -and $Entry.Contains($Name)) { return $Entry[$Name] } } catch { }
    try { $prop = $Entry.PSObject.Properties[$Name]; if ($null -ne $prop) { return $prop.Value } } catch { }
    return $null
}

function Add-ProviderVmIdCandidate {
    param([Parameter(Mandatory = $true)][hashtable]$Set,[object]$Value)
    if ($null -eq $Value) { return }
    $text = ([string]$Value).Trim()
    if (-not [string]::IsNullOrWhiteSpace($text) -and $text -match '^\d+$') { $Set[$text] = $true }
}

function Get-ProviderStatePrimaryVmId {
    param([string]$Key,[object]$Entry,[string[]]$Fields)
    foreach ($field in @($Fields)) {
        $value = Get-ProviderStateEntryValue -Entry $Entry -Name $field
        if ($null -ne $value) { $text = ([string]$value).Trim(); if ($text -match '^\d+$') { return $text } }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Key) -and ([string]$Key).Trim() -match '^\d+$') { return ([string]$Key).Trim() }
    return $null
}

function New-ProxmoxVmLookupSet {
    param([object[]]$ClusterVMs)
    $ids=@{}; $nodes=@{}
    foreach ($vm in @($ClusterVMs)) {
        if ($null -eq $vm -or -not ($vm.PSObject.Properties.Name -contains 'vmid')) { continue }
        $vmId=([string]$vm.vmid).Trim(); if ([string]::IsNullOrWhiteSpace($vmId)) { continue }
        $ids[$vmId]=$true
        if ($vm.PSObject.Properties.Name -contains 'node' -and -not [string]::IsNullOrWhiteSpace([string]$vm.node)) { $nodes[$vmId]=[string]$vm.node }
    }
    return @{ ids=$ids; nodes=$nodes }
}

function Get-RecreateMacState {
    try {
        Ensure-StateFileMigrated -CurrentPath $script:RecreateMacStatePath -FileName $script:RecreateMacStateFileName
        if (-not (Test-Path -LiteralPath $script:RecreateMacStatePath)) { return @{} }
        $raw=Get-Content -LiteralPath $script:RecreateMacStatePath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj=$raw | ConvertFrom-Json -ErrorAction Stop
        $state=@{}
        foreach ($p in $obj.PSObject.Properties) {
            $entry=@{}
            foreach ($ep in $p.Value.PSObject.Properties) {
                if ($ep.Name -eq 'net' -and $null -ne $ep.Value) { $net=@{}; foreach ($np in $ep.Value.PSObject.Properties) { $net[$np.Name]=[string]$np.Value }; $entry[$ep.Name]=$net }
                else { $entry[$ep.Name]=$ep.Value }
            }
            $state[$p.Name]=$entry
        }
        return $state
    } catch { Write-DebugLog "RECREATE-MAC: failed to load state: $($_.Exception.Message)" -Level Error; return @{} }
}

function Save-RecreateMacState {
    param([hashtable]$State)
    try {
        $dir=Split-Path -Path $script:RecreateMacStatePath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $json=$State | ConvertTo-Json -Depth 20 -Compress
        Set-Content -LiteralPath $script:RecreateMacStatePath -Value $json -Encoding UTF8
    } catch { Write-DebugLog "RECREATE-MAC: failed to save state: $($_.Exception.Message)" -Level Error }
}

function Remove-ExpiredRecreateMacStateEntries {
    $state=Get-RecreateMacState; $changed=$false; $removed=@(); $now=[datetime]::UtcNow
    foreach ($key in @($state.Keys)) {
        $entry=$state[$key]; $expired=$false
        try { $expiresUtc=Get-ProviderStateEntryValue -Entry $entry -Name 'expires_utc'; if (-not [string]::IsNullOrWhiteSpace([string]$expiresUtc)) { $expires=([datetime]::Parse([string]$expiresUtc)).ToUniversalTime(); if ($now -gt $expires) { $expired=$true } } } catch { $expired=$true }
        if ($expired) { $state.Remove($key); $changed=$true; $removed += [string]$key }
    }
    if ($changed) { Save-RecreateMacState -State $state; Write-DebugLog "RECREATE-MAC: expired preserved MAC entries removed [$($removed -join ',')]" -Level Debug }
    return $removed
}

function Get-ProxmoxVmNetworkConfigForPreservation {
    param([Parameter(Mandatory = $true)][object]$Config)
    $net=@{}; if ($null -eq $Config) { return $net }
    foreach ($prop in @($Config.PSObject.Properties)) { if ($prop.Name -match '^net\d+$' -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) { $net[$prop.Name]=[string]$prop.Value } }
    return $net
}

function Capture-RecreateMacStateForVm {
    param([Parameter(Mandatory = $true)][string]$Node,[Parameter(Mandatory = $true)][string]$VmId,[string]$Reason='delete')
    if (-not $script:PreserveMacOnRecreate) { return }
    try {
        Remove-ExpiredRecreateMacStateEntries | Out-Null
        $config=Get-ProxmoxVmConfig -Node $Node -VmId $VmId
        $name=$null; if ($null -ne $config -and $config.PSObject.Properties.Name -contains 'name') { $name=[string]$config.name }
        if ([string]::IsNullOrWhiteSpace($name)) { Write-DebugLog "RECREATE-MAC: skipped capture for VM [$VmId]; VM name is empty" -Level Debug; return }
        $net=Get-ProxmoxVmNetworkConfigForPreservation -Config $config
        if ($net.Count -eq 0) { Write-DebugLog "RECREATE-MAC: skipped capture for VM [$VmId] name=[$name]; no netX config found" -Level Debug; return }
        $ttl=[int]$script:PreserveMacStateTtlMinutes; if ($ttl -lt 5) { $ttl=5 }; if ($ttl -gt 1440) { $ttl=1440 }
        $state=Get-RecreateMacState
        $state[$name]=@{ name=[string]$name; old_vm_id=[string]$VmId; reason=[string]$Reason; net=$net; captured_utc=(Get-Date).ToUniversalTime().ToString('o'); expires_utc=(Get-Date).ToUniversalTime().AddMinutes($ttl).ToString('o') }
        Save-RecreateMacState -State $state
        Write-ProviderStatusLog "RECREATE-MAC: captured preserved network config for old VM [$VmId] name=[$name] adapters=[$($net.Keys -join ',')] reason=[$Reason] ttl_minutes=[$ttl]"
    } catch { Write-DebugLog "RECREATE-MAC: failed to capture network config for VM [$VmId]: $($_.Exception.Message)" -Level Warn }
}

function Apply-RecreateMacToCloneIfAvailable {
    param([Parameter(Mandatory = $true)][string]$VmId,[string]$Name='',[hashtable]$Context=$null)
    if (-not $script:PreserveMacOnRecreate) { return $false }
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    try {
        if ($null -ne $Context -and $Context.ContainsKey('recreate_mac_applied')) { try { if ([System.Convert]::ToBoolean($Context.recreate_mac_applied)) { return $false } } catch { } }
        Remove-ExpiredRecreateMacStateEntries | Out-Null
        $state=Get-RecreateMacState
        if (-not $state.ContainsKey($Name)) { return $false }
        $entry=$state[$Name]; $oldVmId=[string](Get-ProviderStateEntryValue -Entry $entry -Name 'old_vm_id')
        if (-not [string]::IsNullOrWhiteSpace($oldVmId) -and $oldVmId -ne [string]$VmId -and (Test-ProxmoxVmExists -VmId $oldVmId)) { Write-DebugLog "RECREATE-MAC: refusing to apply preserved MAC for name=[$Name] to VM [$VmId] because old VM [$oldVmId] still exists" -Level Warn; return $false }
        $netEntry=Get-ProviderStateEntryValue -Entry $entry -Name 'net'; $body=@{}
        if ($netEntry -is [System.Collections.IDictionary]) { foreach ($key in @($netEntry.Keys)) { $netName=[string]$key; $netValue=[string]$netEntry[$key]; if ($netName -match '^net\d+$' -and -not [string]::IsNullOrWhiteSpace($netValue)) { $body[$netName]=$netValue } } }
        elseif ($null -ne $netEntry) { foreach ($prop in @($netEntry.PSObject.Properties)) { if ($prop.Name -match '^net\d+$' -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) { $body[$prop.Name]=[string]$prop.Value } } }
        if ($body.Count -eq 0) { $state.Remove($Name); Save-RecreateMacState -State $state; Write-DebugLog "RECREATE-MAC: preserved entry for name=[$Name] had no usable netX config; entry removed" -Level Warn; return $false }
        $clusterVm=Get-ProxmoxVmNode -VmId $VmId; $node=[string]$clusterVm.node
        [void](Wait-ProxmoxVmLockCleared -Node $node -VmId $VmId -TimeoutSeconds 60)
        $null=Invoke-ProxmoxApi -Method PUT -Path "/api2/json/nodes/$node/qemu/$VmId/config" -Body $body
        if ($null -ne $Context) { $Context.recreate_mac_applied=$true; $Context.recreate_mac_source_vm_id=$oldVmId; $Context.recreate_mac_applied_utc=(Get-Date).ToUniversalTime().ToString('o') }
        $state.Remove($Name); Save-RecreateMacState -State $state
        Write-ProviderStatusLog "RECREATE-MAC: applied preserved network config to new VM [$VmId] name=[$Name] from old VM [$oldVmId] adapters=[$($body.Keys -join ',')]"
        return $true
    } catch { Write-DebugLog "RECREATE-MAC: failed to apply preserved network config to VM [$VmId] name=[$Name]: $($_.Exception.Message)" -Level Warn; return $false }
}

function Invoke-ProviderStateReconciliation {
    param([string]$Reason='manual',[object[]]$ClusterVMs=$null)
    try {
        if ($null -eq $script:ProxmoxSession) { Write-DebugLog "STATE-RECONCILE: skipped; Proxmox session is not connected" -Level Debug; return }
        if ($null -eq $ClusterVMs) { $ClusterVMs=Get-ProxmoxClusterVMs }
        Remove-ExpiredRecreateMacStateEntries | Out-Null
        $lookup=New-ProxmoxVmLookupSet -ClusterVMs $ClusterVMs; $liveVmIds=$lookup.ids; $liveVmNodes=$lookup.nodes
        $removedCloneIds=New-Object System.Collections.Generic.List[string]; $removedTemplateIds=New-Object System.Collections.Generic.List[string]; $removedMaintenanceKeys=New-Object System.Collections.Generic.List[string]; $removedVersionEntries=New-Object System.Collections.Generic.List[string]
        $cloneState=Get-CloneState; $cloneChanged=$false
        foreach ($key in @($cloneState.Keys)) { $entry=$cloneState[$key]; $primaryVmId=Get-ProviderStatePrimaryVmId -Key ([string]$key) -Entry $entry -Fields @('clone_id','id','vmid','newid','version_vm_id'); if ([string]::IsNullOrWhiteSpace($primaryVmId)) { continue }; $creationCompleted=$false; try { $rawCompleted=Get-ProviderStateEntryValue -Entry $entry -Name 'creation_completed'; if ($null -ne $rawCompleted) { $creationCompleted=[System.Convert]::ToBoolean($rawCompleted) } } catch { $creationCompleted=$false }; $phase=[string](Get-ProviderStateEntryValue -Entry $entry -Name 'phase'); $taskId=[string](Get-ProviderStateEntryValue -Entry $entry -Name 'task_id'); if (-not $liveVmIds.ContainsKey($primaryVmId)) { if ($creationCompleted -or $phase -eq 'completed' -or [string]::IsNullOrWhiteSpace($taskId)) { $cloneState.Remove($key); $cloneChanged=$true; [void]$removedCloneIds.Add("$key/$primaryVmId") } else { Write-DebugLog "STATE-RECONCILE: keeping in-progress clone-state entry [$key] for VM [$primaryVmId] because task [$taskId] may still be running" -Level Debug } } }
        if ($cloneChanged) { Save-CloneState -State $cloneState }
        $templateState=Get-TemplateLogicalState; $templateChanged=$false
        foreach ($key in @($templateState.Keys)) { $entry=$templateState[$key]; $vmId=Get-ProviderStatePrimaryVmId -Key ([string]$key) -Entry $entry -Fields @('vm_id','id','template_vm_id'); if ([string]::IsNullOrWhiteSpace($vmId)) { continue }; if (-not $liveVmIds.ContainsKey($vmId)) { $templateState.Remove($key); $templateChanged=$true; [void]$removedTemplateIds.Add("$key/$vmId") } }
        if ($templateChanged) { Save-TemplateLogicalState -State $templateState }
        $maintenanceState=Get-MaintenanceState; $maintenanceChanged=$false
        foreach ($key in @($maintenanceState.Keys)) { $entry=$maintenanceState[$key]; $idsToCheck=@{}; Add-ProviderVmIdCandidate -Set $idsToCheck -Value $key; Add-ProviderVmIdCandidate -Set $idsToCheck -Value (Get-ProviderStateEntryValue -Entry $entry -Name 'template_vm_id'); Add-ProviderVmIdCandidate -Set $idsToCheck -Value (Get-ProviderStateEntryValue -Entry $entry -Name 'version_vm_id'); $missing=@(); foreach ($id in @($idsToCheck.Keys)) { if (-not $liveVmIds.ContainsKey([string]$id)) { $missing += [string]$id } }; if ($missing.Count -gt 0) { $maintenanceState.Remove($key); $maintenanceChanged=$true; [void]$removedMaintenanceKeys.Add("$key missing=[$($missing -join ',')]") } }
        if ($maintenanceChanged) { Save-MaintenanceState -State $maintenanceState }
        $registry=Get-VersionRegistry; $registryChanged=$false
        foreach ($templateKey in @($registry.Keys)) { if ($templateKey -match '^\d+$' -and -not $liveVmIds.ContainsKey([string]$templateKey)) { $registry.Remove($templateKey); $registryChanged=$true; [void]$removedVersionEntries.Add("template=$templateKey missing"); continue }; foreach ($snapshotKey in @($registry[$templateKey].Keys)) { $versionVmId=[string]$registry[$templateKey][$snapshotKey]; if (-not [string]::IsNullOrWhiteSpace($versionVmId) -and $versionVmId -match '^\d+$' -and -not $liveVmIds.ContainsKey($versionVmId)) { $registry[$templateKey].Remove($snapshotKey); $registryChanged=$true; [void]$removedVersionEntries.Add("template=$templateKey snapshot=$snapshotKey vm=$versionVmId missing"); continue }; if ($script:NativeSnapshotVersioning -and -not [string]::IsNullOrWhiteSpace($snapshotKey) -and -not [string]::IsNullOrWhiteSpace($versionVmId) -and $versionVmId -match '^\d+$' -and $liveVmIds.ContainsKey($versionVmId)) { try { $node=if ($liveVmNodes.ContainsKey($versionVmId)) { [string]$liveVmNodes[$versionVmId] } else { [string](Get-ProxmoxVmNode -VmId $versionVmId).node }; if (-not (Test-ProxmoxVmSnapshotExists -Node $node -VmId $versionVmId -SnapshotName $snapshotKey)) { $registry[$templateKey].Remove($snapshotKey); $registryChanged=$true; [void]$removedVersionEntries.Add("template=$templateKey snapshot=$snapshotKey vm=$versionVmId snapshot-missing") } } catch { Write-DebugLog "STATE-RECONCILE: snapshot validation skipped for template [$templateKey] snapshot [$snapshotKey] VM [$versionVmId]: $($_.Exception.Message)" -Level Warn } } }; if ($registry.ContainsKey($templateKey) -and @($registry[$templateKey].Keys).Count -eq 0) { $registry.Remove($templateKey); $registryChanged=$true; [void]$removedVersionEntries.Add("template=$templateKey empty") } }
        if ($registryChanged) { Save-VersionRegistry -Registry $registry }
        $removedTotal=$removedCloneIds.Count+$removedTemplateIds.Count+$removedMaintenanceKeys.Count+$removedVersionEntries.Count
        if ($removedTotal -gt 0) { Write-ProviderStatusLog "STATE-RECONCILE: reason=[$Reason] removed clone_state=[$($removedCloneIds -join ';')] template_state=[$($removedTemplateIds -join ';')] maintenance_state=[$($removedMaintenanceKeys -join ';')] version_registry=[$($removedVersionEntries -join ';')]" } else { Write-DebugLog "STATE-RECONCILE: reason=[$Reason] no stale state found" -Level Debug }
    } catch { Write-DebugLog "STATE-RECONCILE: failed during [$Reason]: $($_.Exception.Message)" -Level Error }
}

function Handle-Initialize {
    return @{
        result = @{
            version = $script:ProviderProtocolVersion
            capabilities = @{
                can_suspend_guests    = $true
                guests_polling_rate   = 5
                tasks_polling_rate    = 30
                tasks_polling_retries = 180
                template_method       = 'versioning'
                can_link_clones = $true
            }
        }
    }
}

function Read-ProviderExternalConfig {
    try {
        if (-not (Test-Path -LiteralPath $script:ProviderConfigPath)) {
            return $null
        }

        $raw = Get-Content -LiteralPath $script:ProviderConfigPath -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $null
        }

        return ($raw | ConvertFrom-Json -Depth 20 -ErrorAction Stop)
    }
    catch {
        Write-DebugLog "CONFIG: failed to read provider config file [$($script:ProviderConfigPath)]: $($_.Exception.Message)" -Level Error
        return $null
    }
}

function Apply-ProviderOptionalSettings {
    param(
        [object]$Settings,
        [string]$SourceName = 'settings'
    )

    if ($null -eq $Settings) {
        return
    }

    try {
        $names = @($Settings.PSObject.Properties.Name)

        if ($names -contains 'native_snapshot_versioning' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.native_snapshot_versioning)) {
            $script:NativeSnapshotVersioning = [System.Convert]::ToBoolean([string]$Settings.native_snapshot_versioning)
        }

        if ($names -contains 'treat_stop_as_delete_for_tracked_clones' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.treat_stop_as_delete_for_tracked_clones)) {
            $script:TreatStopAsDeleteForTrackedClones = [System.Convert]::ToBoolean([string]$Settings.treat_stop_as_delete_for_tracked_clones)
        }

        if ($names -contains 'delete_on_stop_for_tracked_clones' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.delete_on_stop_for_tracked_clones)) {
            $script:TreatStopAsDeleteForTrackedClones = [System.Convert]::ToBoolean([string]$Settings.delete_on_stop_for_tracked_clones)
        }

        if ($names -contains 'auto_start_completed_tracked_clones' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.auto_start_completed_tracked_clones)) {
            $script:AutoStartCompletedTrackedClones = [System.Convert]::ToBoolean([string]$Settings.auto_start_completed_tracked_clones)
        }


        if ($names -contains 'post_clone_reboot' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.post_clone_reboot)) {
            $script:PostCloneRebootEnabled = [System.Convert]::ToBoolean([string]$Settings.post_clone_reboot)
        }

        if ($names -contains 'post_clone_reboot_method' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.post_clone_reboot_method)) {
            $candidateRebootMethod = ([string]$Settings.post_clone_reboot_method).Trim().ToLowerInvariant()
            if ($candidateRebootMethod -in @('reboot','reset')) {
                $script:PostCloneRebootMethod = $candidateRebootMethod
            }
        }

        if ($names -contains 'post_clone_reboot_settle_seconds' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.post_clone_reboot_settle_seconds)) {
            $candidateSettleSeconds = [int]([string]$Settings.post_clone_reboot_settle_seconds)
            if ($candidateSettleSeconds -lt 10) { $candidateSettleSeconds = 10 }
            if ($candidateSettleSeconds -gt 600) { $candidateSettleSeconds = 600 }
            $script:PostCloneRebootSettleSeconds = $candidateSettleSeconds
        }

        if ($names -contains 'preserve_mac_on_recreate' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.preserve_mac_on_recreate)) {
            $script:PreserveMacOnRecreate = [System.Convert]::ToBoolean([string]$Settings.preserve_mac_on_recreate)
        }

        if ($names -contains 'preserve_mac_state_ttl_minutes' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.preserve_mac_state_ttl_minutes)) {
            $candidateMacTtl = [int]([string]$Settings.preserve_mac_state_ttl_minutes)
            if ($candidateMacTtl -lt 5) { $candidateMacTtl = 5 }
            if ($candidateMacTtl -gt 1440) { $candidateMacTtl = 1440 }
            $script:PreserveMacStateTtlMinutes = $candidateMacTtl
        }

        if ($names -contains 'preserve_recreate_mac_ttl_minutes' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.preserve_recreate_mac_ttl_minutes)) {
            $candidateMacTtl = [int]([string]$Settings.preserve_recreate_mac_ttl_minutes)
            if ($candidateMacTtl -lt 5) { $candidateMacTtl = 5 }
            if ($candidateMacTtl -gt 1440) { $candidateMacTtl = 1440 }
            $script:PreserveMacStateTtlMinutes = $candidateMacTtl
        }

        if ($names -contains 'log_level' -and -not [string]::IsNullOrWhiteSpace([string]$Settings.log_level)) {
            $candidateLogLevel = [string]$Settings.log_level
            if ($candidateLogLevel -match '^(Error|Warn|Warning|Info|Information|Debug|Verbose|Trace)$') {
                switch -Regex ($candidateLogLevel) {
                    '^(Warn|Warning)$' { $script:LogLevel = 'Warn'; break }
                    '^(Info|Information)$' { $script:LogLevel = 'Info'; break }
                    '^(Debug|Verbose|Trace)$' { $script:LogLevel = 'Debug'; break }
                    default { $script:LogLevel = 'Error'; break }
                }
            }
        }

        Write-DebugLog "CONFIG: applied optional provider settings from [$SourceName]" -Level Debug
    }
    catch {
        Write-DebugLog "CONFIG: optional setting parse failed from [$SourceName]: $($_.Exception.Message)" -Level Error
    }
}

function Handle-Connect {
    param([object]$Params)

    $settings = $Params.settings
    if ($null -eq $settings) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Missing settings"
    }

    $proxmoxHost = [string]$settings.host
    $username = [string]$settings.username
    $tokenName = [string]$settings.token_name
    $tokenSecret = [string]$settings.token_secret

    # Optional custom settings can be supplied either in RAS settings or in:
    #   <script folder>\Proxmox-RAS-CFP-Config.json
    # RAS settings take precedence where both are supplied.
    Apply-ProviderOptionalSettings -Settings (Read-ProviderExternalConfig) -SourceName $script:ProviderConfigPath
    Apply-ProviderOptionalSettings -Settings $settings -SourceName 'RAS provider settings'

    if ([string]::IsNullOrWhiteSpace($proxmoxHost) -or
        [string]::IsNullOrWhiteSpace($username) -or
        [string]::IsNullOrWhiteSpace($tokenName) -or
        [string]::IsNullOrWhiteSpace($tokenSecret)) {

        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid connection parameters"
    }

    try {
        Initialize-CertificateBypass

        $header = @{ Authorization = "PVEAPIToken=$username!$tokenName=$tokenSecret" }

        $script:ProxmoxSession = @{
            host         = $proxmoxHost
            user         = $username
            token_name   = $tokenName
            token_secret = $tokenSecret
            header       = $header
        }

        $resp = Invoke-ProxmoxApi -Method GET -Path '/api2/json/version'
        $version = [string]$resp.data.version

        Write-DebugLog "Connected successfully to $proxmoxHost as $username, version=$version"

        Invoke-ProviderStateReconciliation -Reason 'connect'

        return @{ result = @{ message = "$($script:ProviderNamePrefix) Connected successfully to Proxmox $proxmoxHost (version: $version)" } }
    }
    catch {
        $script:ProxmoxSession = $null
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to connect to Proxmox: $($_.Exception.Message)"
    }
}

function Handle-Disconnect {
    try {
        $hostName = $null
        if ($null -ne $script:ProxmoxSession) {
            $hostName = $script:ProxmoxSession.host
        }

        $script:ProxmoxSession = $null
        $script:TaskContext = @{}

        # Do not delete $script:CloneStatePath on disconnect. RAS can restart the provider process
        # while long-running Proxmox tasks are still active; persisted task state is required so
        # tasks/get can resume clone/template/version workflows safely.
        Write-DebugLog "Disconnect called; preserving persisted clone/version task state for async workflows."

        return @{ result = @{ message = "Session cleared on Proxmox $hostName" } }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to clear session: $($_.Exception.Message)"
    }
}

function Handle-HostList {
    try {
        $clusterVMs = Get-ProxmoxClusterVMs
        $hosts = @()

        foreach ($vm in $clusterVMs) {
            $vmId = [string]$vm.vmid
            if (-not [string]::IsNullOrWhiteSpace($vmId)) {
                $hosts += $vmId
            }
        }

        return @{ result = @{ guests = @($hosts) } }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to retrieve host list: $($_.Exception.Message)"
    }
}

function Handle-HostGet {
    param([object]$Params)

    if ($null -eq $Params -or $null -eq $Params.id) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid or missing host ID"
    }

    try {
        $ids = @($Params.id)

        if ($ids.Count -eq 1) {
            $hostObj = Get-RasGuestObjectForCloneAwareFlow -VmId ([string]$ids[0])
            return @{ result = $hostObj }
        }

        $resultMap = @{}
        foreach ($id in $ids) {
            $vmId = [string]$id
            $effectiveVmId = Resolve-MaintenanceVmId -VmId $vmId
            try {
                $resultMap[$vmId] = Get-RasGuestObjectForCloneAwareFlow -VmId $effectiveVmId
            }
            catch {
                $resultMap[$vmId] = @{
                    id            = $vmId
                    name          = $null
                    provider      = 'Proxmox'
                    state         = 'powered_off'
                    power_state   = 'unknown'
                    host_os       = 'unknown'
                    ip            = $null
                    ip_addresses  = @()
                    mac_addresses = @()
                    is_template   = $false
                    type          = 'Virtual Machine'
                }
                Write-DebugLog "Host get failed for VM [$vmId]: $($_.Exception.Message)"
            }
        }

        return @{ result = $resultMap }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to retrieve host info: $($_.Exception.Message)"
    }
}

function Handle-HostControl {
    param([object]$Params)
    return Handle-GuestControl -Params $Params
}


function Complete-PendingVersionCreateTasks {
    <#
    Self-heals async version creation if RAS does not poll tasks/get after the Proxmox clone
    task has completed. This is needed because guests/snapshots/create is implemented as a full
    clone rather than a native snapshot. The cloned VM must be converted into a Proxmox template
    and recorded in the version registry before it can safely represent a RAS template version.
    #>
    param(
        [string]$OnlyTaskId = $null
    )

    try {
        if ($script:NativeSnapshotVersioning) { return }
        if ($null -eq $script:ProxmoxSession) { return }

        $state = Get-CloneState
        if ($null -eq $state -or $state.Count -eq 0) { return }

        foreach ($key in @($state.Keys)) {
            $ctx = $state[$key]
            if ($null -eq $ctx) { continue }
            if (-not $ctx.ContainsKey('type') -or [string]$ctx.type -ne 'version_create') { continue }

            $taskId = if ($ctx.ContainsKey('task_id')) { [string]$ctx.task_id } else { $null }
            if (-not [string]::IsNullOrWhiteSpace($OnlyTaskId) -and [string]$OnlyTaskId -ne [string]$taskId) { continue }

            $phase = if ($ctx.ContainsKey('phase')) { [string]$ctx.phase } else { 'clone' }
            if ($phase -eq 'completed') { continue }

            $versionVmId = if ($ctx.ContainsKey('version_vm_id')) { [string]$ctx.version_vm_id } else { [string]$key }
            if ([string]::IsNullOrWhiteSpace($versionVmId) -and $ctx.ContainsKey('clone_id')) { $versionVmId = [string]$ctx.clone_id }

            $node = if ($ctx.ContainsKey('node')) { [string]$ctx.node } else { $null }
            $templateVmId = if ($ctx.ContainsKey('template_id')) { [string]$ctx.template_id } else { $null }
            $snapshotName = if ($ctx.ContainsKey('snapshot_name')) { [string]$ctx.snapshot_name } else { $null }

            if ([string]::IsNullOrWhiteSpace($versionVmId) -or [string]::IsNullOrWhiteSpace($node) -or
                [string]::IsNullOrWhiteSpace($templateVmId) -or [string]::IsNullOrWhiteSpace($snapshotName)) {
                Write-DebugLog "VERSION-CREATE self-heal: skipping incomplete context for key [$key]"
                continue
            }

            if ($phase -eq 'clone') {
                if (-not [string]::IsNullOrWhiteSpace($taskId)) {
                    $cloneStatus = Get-ProxmoxTaskStatus -TaskId $taskId
                    $cloneResult = New-TaskResultState -TaskStatus $cloneStatus
                    if ($cloneResult.state -eq 'running') {
                        Write-DebugLog "VERSION-CREATE self-heal: clone task [$taskId] still running for VM [$versionVmId]"
                        continue
                    }
                    if ($cloneResult.state -eq 'failed') {
                        Write-DebugLog "VERSION-CREATE self-heal: clone task [$taskId] failed: $($cloneResult.error.message)"
                        continue
                    }
                }

                $config = Get-ProxmoxVmConfig -Node $node -VmId $versionVmId
                if (Get-ProxmoxVmIsTemplate -Config $config) {
                    Write-DebugLog "VERSION-CREATE self-heal: VM [$versionVmId] is already a template; completing registry mapping"
                    Set-VersionEntry -TemplateVmId $templateVmId -SnapshotName $snapshotName -VersionVmId $versionVmId
                    $ctx.phase = 'completed'
                    $ctx.completed_utc = (Get-Date).ToUniversalTime().ToString('o')
                    if (-not [string]::IsNullOrWhiteSpace($taskId)) { $script:TaskContext[$taskId] = $ctx }
                    Set-CloneStateEntry -VmId $versionVmId -Entry $ctx
                    continue
                }

                Write-DebugLog "VERSION-CREATE self-heal: clone completed for VM [$versionVmId]; submitting convert-to-template"
                $convertResp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$versionVmId/template" -Body @{}
                $convertTaskId = [string]$convertResp.data
                $ctx.phase = 'convert'
                $ctx.convert_task_id = $convertTaskId
                if (-not [string]::IsNullOrWhiteSpace($taskId)) { $script:TaskContext[$taskId] = $ctx }
                Set-CloneStateEntry -VmId $versionVmId -Entry $ctx
                Write-DebugLog "VERSION-CREATE self-heal: convert task [$convertTaskId] submitted for VM [$versionVmId]"
                continue
            }

            if ($phase -eq 'convert') {
                $convertTaskId = if ($ctx.ContainsKey('convert_task_id')) { [string]$ctx.convert_task_id } else { $null }

                if ([string]::IsNullOrWhiteSpace($convertTaskId)) {
                    $config = Get-ProxmoxVmConfig -Node $node -VmId $versionVmId
                    if (Get-ProxmoxVmIsTemplate -Config $config) {
                        Write-DebugLog "VERSION-CREATE self-heal: VM [$versionVmId] is template but convert task missing; completing registry mapping"
                        Set-VersionEntry -TemplateVmId $templateVmId -SnapshotName $snapshotName -VersionVmId $versionVmId
                        $ctx.phase = 'completed'
                        $ctx.completed_utc = (Get-Date).ToUniversalTime().ToString('o')
                        if (-not [string]::IsNullOrWhiteSpace($taskId)) { $script:TaskContext[$taskId] = $ctx }
                        Set-CloneStateEntry -VmId $versionVmId -Entry $ctx
                    }
                    else {
                        Write-DebugLog "VERSION-CREATE self-heal: convert phase has no task id and VM [$versionVmId] is not a template"
                    }
                    continue
                }

                $convertStatus = Get-ProxmoxTaskStatus -TaskId $convertTaskId
                $convertResult = New-TaskResultState -TaskStatus $convertStatus
                if ($convertResult.state -eq 'running') {
                    Write-DebugLog "VERSION-CREATE self-heal: convert task [$convertTaskId] still running for VM [$versionVmId]"
                    continue
                }
                if ($convertResult.state -eq 'failed') {
                    Write-DebugLog "VERSION-CREATE self-heal: convert task [$convertTaskId] failed: $($convertResult.error.message)"
                    continue
                }

                Set-VersionEntry -TemplateVmId $templateVmId -SnapshotName $snapshotName -VersionVmId $versionVmId
                $ctx.phase = 'completed'
                $ctx.completed_utc = (Get-Date).ToUniversalTime().ToString('o')
                if (-not [string]::IsNullOrWhiteSpace($taskId)) { $script:TaskContext[$taskId] = $ctx }
                Set-CloneStateEntry -VmId $versionVmId -Entry $ctx
                Write-DebugLog "VERSION-CREATE self-heal: completed version [$snapshotName] -> template VM [$versionVmId] for template [$templateVmId]"
            }
        }
    }
    catch {
        Write-DebugLog "VERSION-CREATE self-heal failed: $($_.Exception.Message)"
    }
}

function Handle-GuestList {
    try {
        Complete-PendingVersionCreateTasks
        $clusterVMs = Get-ProxmoxClusterVMs
        Invoke-ProviderStateReconciliation -Reason 'guests/list' -ClusterVMs $clusterVMs
        $guests = @()

        $internalVersionVmIds = @{}
        if (-not $script:NativeSnapshotVersioning) {
            $internalVersionVmIds = Get-InternalVersionVmIds
        }

        foreach ($vm in $clusterVMs) {
            $vmId = [string]$vm.vmid
            if ([string]::IsNullOrWhiteSpace($vmId)) {
                continue
            }

            if (-not $script:NativeSnapshotVersioning -and $internalVersionVmIds.ContainsKey($vmId)) {
                Write-DebugLog "GUEST-LIST: hiding internal version template VM [$vmId]"
                continue
            }

            $guests += $vmId
        }

        return @{ result = @{ guests = @($guests) } }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to retrieve guest list: $($_.Exception.Message)"
    }
}

function Handle-GuestGet {
    param([object]$Params)

    if ($null -eq $Params -or $null -eq $Params.id) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid or missing guest ID"
    }

    try {
        $ids = @($Params.id)

        if ($ids.Count -eq 1) {
            $requestedVmId = [string]$ids[0]
            $effectiveVmId = Resolve-MaintenanceVmId -VmId $requestedVmId
            Write-DebugLog "HANDLE-GUESTGET using clone-aware flow for VM [$requestedVmId], effective VM [$effectiveVmId]"
            $guest = Get-RasGuestObjectForCloneAwareFlow -VmId $effectiveVmId
            return @{ result = $guest }
        }

        $resultMap = @{}
        foreach ($id in $ids) {
            $vmId = [string]$id
            $effectiveVmId = Resolve-MaintenanceVmId -VmId $vmId
            try {
                $resultMap[$vmId] = Get-RasGuestObjectForCloneAwareFlow -VmId $effectiveVmId
            }
            catch {
                $resultMap[$vmId] = @{
                    id            = $vmId
                    name          = $null
                    provider      = 'Proxmox'
                    state         = 'powered_off'
                    power_state   = 'unknown'
                    host_os       = 'unknown'
                    ip            = $null
                    ip_addresses  = @()
                    mac_addresses = @()
                    is_template   = $false
                    type          = 'Virtual Machine'
                }
                Write-DebugLog "Guest get failed for VM [$vmId]: $($_.Exception.Message)"
            }
        }

        return @{ result = $resultMap }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to retrieve guest info: $($_.Exception.Message)"
    }
}


# MAINTENANCE STATE AND NATIVE SNAPSHOT HELPERS
# RAS normally asks the provider to revert a template to a snapshot before maintenance.
# In this provider, a RAS snapshot is actually a separate Proxmox template VM. Therefore
# maintenance operations for the base template ID must be redirected to the selected
# version template VM ID.
function Get-MaintenanceState {
    try {
        Ensure-StateFileMigrated -CurrentPath $script:MaintenanceStatePath -FileName $script:MaintenanceStateFileName
        if (-not (Test-Path -LiteralPath $script:MaintenanceStatePath)) { return @{} }
        $raw = Get-Content -LiteralPath $script:MaintenanceStatePath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        $state = @{}
        foreach ($p in $obj.PSObject.Properties) {
            $entry = @{}
            foreach ($ep in $p.Value.PSObject.Properties) { $entry[$ep.Name] = $ep.Value }
            $state[$p.Name] = $entry
        }
        return $state
    }
    catch {
        Write-DebugLog "MAINTENANCE: failed to load state: $($_.Exception.Message)"
        return @{}
    }
}

function Save-MaintenanceState {
    param([hashtable]$State)
    try {
        $dir = Split-Path -Path $script:MaintenanceStatePath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $json = $State | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $script:MaintenanceStatePath -Value $json -Encoding UTF8
    }
    catch {
        Write-DebugLog "MAINTENANCE: failed to save state: $($_.Exception.Message)"
    }
}

function Set-MaintenanceTargetEntry {
    param(
        [Parameter(Mandatory=$true)][string]$TemplateVmId,
        [Parameter(Mandatory=$true)][string]$SnapshotName,
        [Parameter(Mandatory=$true)][string]$VersionVmId
    )
    $state = Get-MaintenanceState
    $state[$TemplateVmId] = @{
        template_vm_id = [string]$TemplateVmId
        snapshot_name  = [string]$SnapshotName
        version_vm_id  = [string]$VersionVmId
        updated_utc    = (Get-Date).ToUniversalTime().ToString('o')
    }
    Save-MaintenanceState -State $state
    Write-DebugLog "MAINTENANCE: mapped base template [$TemplateVmId] snapshot [$SnapshotName] to version VM [$VersionVmId]"
}

function Get-MaintenanceTargetEntry {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)
    $state = Get-MaintenanceState
    if ($state.ContainsKey([string]$TemplateVmId)) { return $state[[string]$TemplateVmId] }
    return $null
}

function Remove-MaintenanceTargetEntry {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)
    $state = Get-MaintenanceState
    if ($state.ContainsKey([string]$TemplateVmId)) {
        $state.Remove([string]$TemplateVmId)
        Save-MaintenanceState -State $state
        Write-DebugLog "MAINTENANCE: removed mapping for base template [$TemplateVmId]"
    }
}




function Remove-MaintenanceTargetEntryByVersionVmId {
    param([Parameter(Mandatory=$true)][string]$VersionVmId)

    $state = Get-MaintenanceState
    $removed = $false

    foreach ($key in @($state.Keys)) {
        $entry = $state[$key]
        if ($null -ne $entry -and $entry.ContainsKey('version_vm_id') -and [string]$entry.version_vm_id -eq [string]$VersionVmId) {
            $state.Remove($key)
            $removed = $true
            Write-DebugLog "MAINTENANCE: removed mapping for version VM [$VersionVmId] under base template [$key]"
        }
    }

    if ($removed) {
        Save-MaintenanceState -State $state
    }
}

function Clear-ProviderStateForDeletedGuest {
    param([Parameter(Mandatory=$true)][string]$VmId)

    try {
        $idsToClean = New-Object System.Collections.Generic.List[string]
        [void]$idsToClean.Add([string]$VmId)

        # If this is a base template, remove all version mappings and add version VM IDs
        # to the cleanup set.
        $removedVersionIds = Remove-VersionEntriesForTemplate -TemplateVmId $VmId
        foreach ($id in @($removedVersionIds)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$id)) { [void]$idsToClean.Add([string]$id) }
        }

        # Remove base maintenance mapping and any mappings pointing to this VM as a version.
        Remove-MaintenanceTargetEntry -TemplateVmId $VmId
        Remove-MaintenanceTargetEntryByVersionVmId -VersionVmId $VmId

        $owningTemplateId = Get-VersionRegistryTemplateIdByVersionVmId -VersionVmId $VmId
        if (-not [string]::IsNullOrWhiteSpace($owningTemplateId)) {
            Remove-MaintenanceTargetEntry -TemplateVmId $owningTemplateId
        }

        Remove-CloneStateEntriesForIds -VmIds @($idsToClean)

        Write-ProviderStatusLog "STATE-CLEANUP: deleted guest [$VmId], cleaned_ids=[$(($idsToClean | Select-Object -Unique) -join ',')]"
    }
    catch {
        Write-DebugLog "STATE-CLEANUP: failed to clean provider state for deleted guest [$VmId]: $($_.Exception.Message)" -Level Error
    }
}

function Get-SnapshotNameFromParams {
    param(
        [object]$Params,
        [string]$TemplateVmId = ''
    )

    if ($null -eq $Params) { return $null }

    $candidateNames = @(
        'snapshot_name',
        'snapshotName',
        'snapshot',
        'snapshot_id',
        'snapshotId',
        'version_name',
        'versionName',
        'version',
        'template_version',
        'templateVersion',
        'selected_snapshot',
        'selectedSnapshot',
        'selected_version',
        'selectedVersion',
        'name'
    )

    $candidates = New-Object System.Collections.Generic.List[string]

    foreach ($candidate in $candidateNames) {
        if ($Params.PSObject.Properties.Name -contains $candidate) {
            $value = $Params.$candidate
            if ($null -eq $value) { continue }

            if ($value -is [string]) {
                if (-not [string]::IsNullOrWhiteSpace($value)) { [void]$candidates.Add([string]$value) }
                continue
            }

            foreach ($nestedName in @('snapshot_name','snapshotName','name','id','snapshot','version','version_name','versionName')) {
                if ($value.PSObject.Properties.Name -contains $nestedName -and -not [string]::IsNullOrWhiteSpace([string]$value.$nestedName)) {
                    [void]$candidates.Add([string]$value.$nestedName)
                }
            }

            if (-not [string]::IsNullOrWhiteSpace([string]$value)) {
                [void]$candidates.Add([string]$value)
            }
        }
    }

    $candidateArray = @($candidates | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
    if ($candidateArray.Count -eq 0) { return $null }

    # Prefer values that exactly match the version registry key for this base template.
    # This avoids accidentally using generic params.name when RAS also supplies a more specific
    # snapshot/version field.
    if (-not [string]::IsNullOrWhiteSpace($TemplateVmId)) {
        $reg = Get-VersionRegistry
        if ($null -ne $reg -and $reg.ContainsKey([string]$TemplateVmId)) {
            $versions = $reg[[string]$TemplateVmId]

            foreach ($candidateValue in $candidateArray) {
                foreach ($versionName in @($versions.Keys)) {
                    if ([string]::Equals([string]$candidateValue, [string]$versionName, [System.StringComparison]::OrdinalIgnoreCase)) {
                        return [string]$versionName
                    }
                }
            }

            # Some callers may pass the version VMID rather than the RAS snapshot/version name.
            foreach ($candidateValue in $candidateArray) {
                foreach ($versionName in @($versions.Keys)) {
                    if ([string]::Equals([string]$candidateValue, [string]$versions[$versionName], [System.StringComparison]::OrdinalIgnoreCase)) {
                        return [string]$versionName
                    }
                }
            }

            # Some callers may pass a label containing the exact snapshot/version name.
            foreach ($candidateValue in $candidateArray) {
                foreach ($versionName in @($versions.Keys)) {
                    if ([string]$candidateValue -like "*$versionName*") {
                        return [string]$versionName
                    }
                }
            }
        }
    }

    return [string]$candidateArray[0]
}

function Get-VersionEntryCountForTemplate {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)

    $reg = Get-VersionRegistry
    if ($null -eq $reg -or -not $reg.ContainsKey($TemplateVmId)) { return 0 }

    $versions = $reg[$TemplateVmId]
    if ($null -eq $versions) { return 0 }

    return @($versions.Keys).Count
}

function Set-MaintenanceTargetFromSelectedSnapshot {
    param(
        [Parameter(Mandatory=$true)][string]$TemplateVmId,
        [object]$Params,
        [string]$SourceName = 'request'
    )

    $snapshotName = Get-SnapshotNameFromParams -Params $Params -TemplateVmId $TemplateVmId
    try {
        $paramsJson = if ($null -ne $Params) { ($Params | ConvertTo-Json -Depth 10 -Compress) } else { '<null>' }
        Write-ProviderStatusLog "MAINTENANCE-SELECTION: source=[$SourceName] template=[$TemplateVmId] selected_snapshot=[$snapshotName] params=[$paramsJson]"
    } catch { }

    if ([string]::IsNullOrWhiteSpace($snapshotName)) {
        return $null
    }

    $versionVmId = Get-VersionVmId -TemplateVmId $TemplateVmId -SnapshotName $snapshotName
    if ([string]::IsNullOrWhiteSpace($versionVmId)) {
        throw "selected snapshot [$snapshotName] was supplied by [$SourceName] but is not mapped for template [$TemplateVmId]"
    }

    Set-MaintenanceTargetEntry -TemplateVmId $TemplateVmId -SnapshotName $snapshotName -VersionVmId $versionVmId
    Write-DebugLog "MAINTENANCE: selected snapshot [$snapshotName] from [$SourceName] for base template [$TemplateVmId]; targeting version VM [$versionVmId]"
    return [string]$versionVmId
}


function Get-RegisteredVersionEntriesForTemplate {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)

    $entries = @()
    $reg = Get-VersionRegistry

    if ($null -eq $reg -or -not $reg.ContainsKey([string]$TemplateVmId)) {
        return @()
    }

    $versions = $reg[[string]$TemplateVmId]
    foreach ($snapshotName in @($versions.Keys)) {
        $versionVmId = [string]$versions[$snapshotName]
        if (-not [string]::IsNullOrWhiteSpace($versionVmId)) {
            $entries += [PSCustomObject]@{
                snapshot_name = [string]$snapshotName
                version_vm_id = [string]$versionVmId
            }
        }
    }

    return @($entries)
}

function Get-ActiveMaintenanceVersionEntryForTemplate {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)

    $active = @()

    foreach ($entry in @(Get-RegisteredVersionEntriesForTemplate -TemplateVmId $TemplateVmId)) {
        try {
            $clusterVm = Get-ProxmoxVmNode -VmId ([string]$entry.version_vm_id)
            $node = [string]$clusterVm.node
            $cfg = Get-ProxmoxVmConfig -Node $node -VmId ([string]$entry.version_vm_id)
            $isTemplate = Get-ProxmoxVmIsTemplate -Config $cfg

            if (-not $isTemplate) {
                $active += $entry
            }
        }
        catch {
            Write-DebugLog "MAINTENANCE: failed checking registered version VM [$($entry.version_vm_id)] for template [$TemplateVmId]: $($_.Exception.Message)" -Level Error
        }
    }

    if (@($active).Count -gt 1) {
        throw "multiple active non-template version VMs exist for template [$TemplateVmId]: $((@($active | ForEach-Object { "$($_.snapshot_name)=$($_.version_vm_id)" })) -join ', ')"
    }

    if (@($active).Count -eq 1) {
        return $active[0]
    }

    return $null
}

function Test-MultipleVersionsRequireExplicitSelection {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)

    if ($script:NativeSnapshotVersioning) {
        return $false
    }

    $count = Get-VersionEntryCountForTemplate -TemplateVmId $TemplateVmId
    if ($count -gt 1 -and $null -eq (Get-MaintenanceTargetEntry -TemplateVmId $TemplateVmId)) {
        return $true
    }

    return $false
}

function Get-PreferredVersionEntryForTemplate {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)

    $reg = Get-VersionRegistry
    if ($null -eq $reg -or -not $reg.ContainsKey($TemplateVmId)) { return $null }

    $versions = $reg[$TemplateVmId]
    if ($null -eq $versions -or $versions.Count -eq 0) { return $null }

    if (@($versions.Keys).Count -gt 1) {
        Write-DebugLog "MAINTENANCE: multiple versions exist for base template [$TemplateVmId]; refusing automatic version selection without an explicit snapshot name"
        return $null
    }

    $bestName = $null
    $bestNumber = -1

    foreach ($name in @($versions.Keys)) {
        $number = 0
        if ([string]$name -match '(\\d+)$') {
            $number = [int]$Matches[1]
        }

        if ($null -eq $bestName -or $number -gt $bestNumber) {
            $bestName = [string]$name
            $bestNumber = $number
        }
    }

    if ([string]::IsNullOrWhiteSpace($bestName)) { return $null }

    return @{
        snapshot_name = $bestName
        version_vm_id = [string]$versions[$bestName]
    }
}

function Resolve-MaintenanceVmId {
    param([Parameter(Mandatory=$true)][string]$VmId)

    if ($script:NativeSnapshotVersioning) {
        return [string]$VmId
    }

    $entry = Get-MaintenanceTargetEntry -TemplateVmId $VmId
    if ($null -ne $entry -and $entry.ContainsKey('version_vm_id') -and -not [string]::IsNullOrWhiteSpace([string]$entry.version_vm_id)) {
        Write-DebugLog "MAINTENANCE: redirected VM [$VmId] to version VM [$($entry.version_vm_id)]"
        return [string]$entry.version_vm_id
    }

    $preferred = Get-PreferredVersionEntryForTemplate -TemplateVmId $VmId
    if ($null -ne $preferred -and -not [string]::IsNullOrWhiteSpace([string]$preferred.version_vm_id)) {
        Set-MaintenanceTargetEntry -TemplateVmId $VmId -SnapshotName ([string]$preferred.snapshot_name) -VersionVmId ([string]$preferred.version_vm_id)
        Write-DebugLog "MAINTENANCE: no explicit maintenance state for base template [$VmId]; auto-selected version [$($preferred.snapshot_name)] VM [$($preferred.version_vm_id)]"
        return [string]$preferred.version_vm_id
    }

    return [string]$VmId
}

function Handle-GuestControl {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest id"
    }

    if ($null -eq $Params.control -or [string]::IsNullOrWhiteSpace([string]$Params.control)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest control"
    }

    try {
        $vmId = [string]$Params.id
        $requestedControl = [string]$Params.control
        $action = Get-ControlAction -Control $requestedControl

        try {
            $paramsJson = $Params | ConvertTo-Json -Depth 10 -Compress
            Write-ProviderStatusLog "NATIVE-SNAPSHOT-CONTROL: id=[$vmId] control=[$action] params=[$paramsJson]"
        } catch { }

        if ([string]::IsNullOrWhiteSpace($action)) {
            return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Unsupported guest control: $requestedControl"
        }

        $clusterVm = Get-ProxmoxVmNode -VmId $vmId
        $node = [string]$clusterVm.node

        if ($action -eq 'delete') {
            Invoke-ProviderDeleteVm -Node $node -VmId $vmId -Reason 'guest_control_delete'

            # Delete is completed and verified by Invoke-ProviderDeleteVm.
            # Return a successful CFP response immediately. There is no $resp here:
            # unlike power actions, deletion does not call Invoke-ProxmoxApi from
            # Handle-GuestControl, so using $resp would throw under StrictMode.
            return @{
                result = @{
                    id      = $vmId
                    node    = $node
                    action  = 'delete'
                    upid    = $null
                    message = "$($script:ProviderNamePrefix) Guest control [$requestedControl] completed successfully"
                }
            }
        }
        else {
            Apply-ProviderOptionalSettings -Settings (Read-ProviderExternalConfig) -SourceName $script:ProviderConfigPath

            if ($action -eq 'shutdown' -and $script:TreatStopAsDeleteForTrackedClones) {
                $trackedForStop = Get-TrackedCloneContextByVmId -VmId $vmId
                if ($null -ne $trackedForStop) {
                    $guestForStop = ConvertTo-RasGuestObject -VmId $vmId
                    $guestIsTemplateForStop = $false
                    try { $guestIsTemplateForStop = [System.Convert]::ToBoolean($guestForStop.is_template) } catch { $guestIsTemplateForStop = $false }

                    $ctxForStop = $trackedForStop.context
                    $ctxTypeForStop = if ($ctxForStop.ContainsKey('type')) { [string]$ctxForStop.type } else { '' }

                    if ($ctxTypeForStop -eq 'clone' -and -not $guestIsTemplateForStop) {
                        Write-ProviderStatusLog "DELETE: treating guest stop as delete for tracked clone VM [$vmId]"
                        Invoke-ProviderDeleteVm -Node $node -VmId $vmId -Reason 'guest_control_stop_tracked_clone'
                        return @{
                            result = @{
                                id      = $vmId
                                node    = $node
                                action  = 'delete'
                                upid    = $null
                                message = "$($script:ProviderNamePrefix) Guest stop treated as delete for tracked clone [$vmId]"
                            }
                        }
                    }
                    else {
                        Write-DebugLog "DELETE: stop-as-delete skipped for VM [$vmId], tracked_type=[$ctxTypeForStop], is_template=[$guestIsTemplateForStop]" -Level Debug
                    }
                }
            }
            if ($action -eq 'start') {
                Write-ProviderStatusLog "NATIVE-SNAPSHOT-START-GUARD: waiting for Proxmox lock to clear before starting VM [$vmId]"
                if (-not (Wait-ProxmoxVmLockCleared -Node $node -VmId $vmId -TimeoutSeconds 180 -Reason 'guest start')) {
                    throw "VM [$vmId] remained locked before start"
                }
            }

            try {
                $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$vmId/status/$action" -Body @{}
            }
            catch {
                $startMsg = $_.Exception.Message
                if ($action -eq 'start' -and $startMsg -match '(?i)locked.*rollback|rollback.*locked|VM is locked') {
                    Write-ProviderStatusLog "NATIVE-SNAPSHOT-START-GUARD: start for VM [$vmId] hit rollback lock; waiting and retrying once"
                    if (-not (Wait-ProxmoxVmLockCleared -Node $node -VmId $vmId -TimeoutSeconds 180 -Reason 'guest start retry')) {
                        throw "VM [$vmId] remained locked before start retry"
                    }
                    $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$vmId/status/$action" -Body @{}
                }
                else {
                    throw
                }
            }
        }

        $upid = $null
        if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
            $upid = $resp.data
        }

        return @{
            result = @{
                id      = $vmId
                node    = $node
                action  = $action
                upid    = $upid
                message = "$($script:ProviderNamePrefix) Guest control [$requestedControl] completed successfully"
            }
        }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to control guest [$($Params.control)]: $($_.Exception.Message)"
    }
}

function Handle-TaskInfo {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid task id"
    }

    try {
        $taskId = [string]$Params.id

        Complete-PendingVersionCreateTasks -OnlyTaskId $taskId

        # Synthetic task ids are used for no-op provider-side operations. They are not Proxmox UPIDs,
        # so return their cached state before trying to query Proxmox /nodes/.../tasks/.../status.
        if ($script:TaskContext.ContainsKey($taskId)) {
            $preCtx = $script:TaskContext[$taskId]
            if ($null -ne $preCtx -and $preCtx.ContainsKey('type')) {
                $preType = [string]$preCtx.type
                $isCompletedProviderTask = ($preType -in @('version_delete', 'version_revert', 'convert_noop', 'convert_sync', 'snapshot_create_native', 'snapshot_delete_native', 'snapshot_revert_native'))
                if ($preType -eq 'version_create' -and $preCtx.ContainsKey('phase') -and [string]$preCtx.phase -eq 'completed') {
                    $isCompletedProviderTask = $true
                }

                if ($isCompletedProviderTask) {
                    Write-DebugLog "TASK [$taskId]: synthetic provider task returning completed"
                    return @{ result = @{ state = 'completed'; output = @{} } }
                }
            }
        }

        $taskStatus = Get-ProxmoxTaskStatus -TaskId $taskId
        $taskResult = New-TaskResultState -TaskStatus $taskStatus

        if ($taskResult.state -eq 'failed') {
            return @{
                result = @{
                    state = 'failed'
                    error = $taskResult.error
                }
            }
        }

        if ($taskResult.state -eq 'running') {
            return @{ result = @{ state = 'running' } }
        }

        $ctx = $null

        if ($script:TaskContext.ContainsKey($taskId)) {
            $ctx = $script:TaskContext[$taskId]
            Write-DebugLog "TASK CONTEXT FOUND IN MEMORY for task [$taskId]"

            # Handle synthetic version operation tasks (completed synchronously)
            if ($null -ne $ctx -and $ctx.ContainsKey('type') -and
                [string]$ctx.type -in @('version_delete', 'version_revert', 'convert_noop', 'convert_sync', 'snapshot_create_native', 'snapshot_delete_native', 'snapshot_revert_native')) {
                Write-DebugLog "VERSION TASK [$taskId]: type=[$($ctx.type)] returning completed"
                return @{ result = @{ state = 'completed'; output = @{} } }
            }
        }
        else {
            $ctx = Get-CloneStateEntryByTaskId -TaskId $taskId
            if ($null -ne $ctx) {
                $script:TaskContext[$taskId] = $ctx
            }
        }

        if ($null -ne $ctx -and $ctx.ContainsKey('type') -and [string]$ctx.type -eq 'version_create') {
            $phase = if ($ctx.ContainsKey('phase')) { [string]$ctx.phase } else { 'clone' }
            $versionVmId = if ($ctx.ContainsKey('version_vm_id')) { [string]$ctx.version_vm_id } else { [string]$ctx.clone_id }
            $node = [string]$ctx.node
            $templateVmId = [string]$ctx.template_id
            $snapshotName = [string]$ctx.snapshot_name

            if ($phase -eq 'completed') {
                Write-DebugLog "VERSION-CREATE task [$taskId]: already completed for version [$snapshotName] -> VM [$versionVmId]"
                return @{ result = @{ state = 'completed'; output = @{ version_vm_id = $versionVmId } } }
            }

            if ($phase -eq 'clone') {
                Write-DebugLog "VERSION-CREATE task [$taskId]: clone completed for VM [$versionVmId]; starting convert-to-template"
                $convertResp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$versionVmId/template" -Body @{}
                $convertTaskId = [string]$convertResp.data
                $ctx.phase = 'convert'
                $ctx.convert_task_id = $convertTaskId
                $script:TaskContext[$taskId] = $ctx
                Set-CloneStateEntry -VmId $versionVmId -Entry $ctx
                Write-DebugLog "VERSION-CREATE task [$taskId]: convert task [$convertTaskId] submitted for VM [$versionVmId]"
                return @{ result = @{ state = 'running' } }
            }

            if ($phase -eq 'convert') {
                $convertTaskId = [string]$ctx.convert_task_id
                if ([string]::IsNullOrWhiteSpace($convertTaskId)) {
                    throw "Version create task is in convert phase but has no convert_task_id"
                }

                $convertStatus = Get-ProxmoxTaskStatus -TaskId $convertTaskId
                $convertResult = New-TaskResultState -TaskStatus $convertStatus

                if ($convertResult.state -eq 'running') {
                    Write-DebugLog "VERSION-CREATE task [$taskId]: convert task [$convertTaskId] still running for VM [$versionVmId]"
                    return @{ result = @{ state = 'running' } }
                }

                if ($convertResult.state -eq 'failed') {
                    Write-DebugLog "VERSION-CREATE task [$taskId]: convert task [$convertTaskId] failed: $($convertResult.error.message)"
                    return @{ result = @{ state = 'failed'; error = $convertResult.error } }
                }

                Set-VersionEntry -TemplateVmId $templateVmId -SnapshotName $snapshotName -VersionVmId $versionVmId
                $ctx.phase = 'completed'
                $ctx.completed_utc = (Get-Date).ToUniversalTime().ToString('o')
                $script:TaskContext[$taskId] = $ctx
                Set-CloneStateEntry -VmId $versionVmId -Entry $ctx
                Write-DebugLog "VERSION-CREATE task [$taskId]: completed version [$snapshotName] -> template VM [$versionVmId] for template [$templateVmId]"
                return @{ result = @{ state = 'completed'; output = @{ version_vm_id = $versionVmId } } }
            }
        }

        if ($null -ne $ctx -and $ctx.ContainsKey('type') -and [string]$ctx.type -eq 'clone') {
            $cloneId = [string]$ctx.clone_id

            if ([string]::IsNullOrWhiteSpace($cloneId)) {
                Write-DebugLog "Clone task [$taskId] has no clone_id. Completing without output."
                return @{
                    result = @{
                        state  = 'completed'
                        output = @{}
                    }
                }
            }

            $guest = ConvertTo-RasGuestObject -VmId $cloneId

            if ($guest.state -eq 'powered_off' -or $guest.state -eq 'powering_off') {
                $ctxName = if ($ctx.ContainsKey('name')) { [string]$ctx.name } else { [string]$guest.name }
                [void](Apply-RecreateMacToCloneIfAvailable -VmId $cloneId -Name $ctxName -Context $ctx)

                $startInfo = Start-ProxmoxVmIfNeeded -VmId $cloneId

                if (-not $ctx.ContainsKey('start_retry_count')) {
                    $ctx.start_retry_count = 0
                }

                $ctx.start_retry_count = [int]$ctx.start_retry_count + 1
                $ctx.clone_node = $startInfo.node

                if ($startInfo.started) {
                    $ctx.start_issued = $true
                    $ctx.start_pending = $false
                    $ctx.start_task_id = $startInfo.task_id
                    Write-DebugLog "Clone task [$taskId]: start issued successfully for clone VM [$cloneId]."
                }
                elseif ($startInfo.pending) {
                    $ctx.start_pending = $true
                    Write-DebugLog "Clone task [$taskId]: start deferred for clone VM [$cloneId] because lock is still held."
                }

                $script:TaskContext[$taskId] = $ctx
                Set-CloneStateEntry -VmId $cloneId -Entry $ctx
                return @{ result = @{ state = 'running' } }
            }

            if ($guest.state -eq 'powering_on') {
                Write-DebugLog "Clone task [$taskId]: VM [$cloneId] is powering on. Waiting."
                return @{ result = @{ state = 'running' } }
            }

            if ($guest.state -ne 'powered_on') {
                Write-DebugLog "Clone task [$taskId]: VM [$cloneId] state is [$($guest.state)]. Waiting."
                return @{ result = @{ state = 'running' } }
            }

            if ($null -eq $guest.ip_addresses -or @($guest.ip_addresses).Count -eq 0) {
                Write-DebugLog "Clone task [$taskId]: VM [$cloneId] is powered on but has no IP yet. Waiting."
                return @{ result = @{ state = 'running' } }
            }

            $readyAfterReboot = Test-PostCloneRebootReadyForCompletion -VmId $cloneId -Context $ctx -Guest $guest -TaskId $taskId
            $script:TaskContext[$taskId] = $ctx
            Set-CloneStateEntry -VmId $cloneId -Entry $ctx

            if (-not $readyAfterReboot) {
                Write-DebugLog "Clone task [$taskId]: VM [$cloneId] is waiting for configured post-clone reboot before completing."
                return @{ result = @{ state = 'running' } }
            }

            $ctx.creation_completed = $true
            $script:TaskContext[$taskId] = $ctx
            Set-CloneStateEntry -VmId $cloneId -Entry $ctx

            Write-DebugLog "Clone task [$taskId]: VM [$cloneId] is powered on and has IP [$($guest.ip_addresses -join ',')] after post-clone checks. Completing task."

            return @{
                result = @{
                    state  = 'completed'
                    output = @{
                        clone_id = $cloneId
                    }
                }
            }
        }

        return @{
            result = @{
                state  = 'completed'
                output = @{}
            }
        }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to retrieve task info: $($_.Exception.Message)"
    }
}

function Handle-GuestConvert {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest id"
    }

    if ($null -eq $Params.is_template) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Missing is_template flag"
    }

    try {
        $vmId = [string]$Params.id
        $isTemplate = ConvertTo-ProviderBool -Value $Params.is_template

        try {
            $paramsJson = $Params | ConvertTo-Json -Depth 10 -Compress
            Write-ProviderStatusLog "NATIVE-SNAPSHOT-CONVERT: vm=[$vmId] logical_is_template=[$isTemplate] params=[$paramsJson]"
        } catch { }

        if ($script:NativeSnapshotVersioning) {
            Set-LogicalTemplateState -VmId $vmId -IsTemplate $isTemplate

            $syntheticTaskId = "native-convert-noop-$vmId-$([guid]::NewGuid().ToString('N'))"
            $script:TaskContext[$syntheticTaskId] = @{
                type        = 'convert_sync'
                state       = 'completed'
                id          = $vmId
                is_template = $isTemplate
            }

            return @{ result = @{ task_id = $syntheticTaskId } }
        }

        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Non-native conversion path is not active in this build"
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to convert guest [$($Params.id)]: $($_.Exception.Message)"
    }
}

function ConvertTo-ProviderBool {
    param(
        [Parameter(Mandatory=$false)]
        $Value
    )

    if ($null -eq $Value) { return $false }

    if ($Value -is [bool]) { return [bool]$Value }

    $textValue = [string]$Value
    if ([string]::IsNullOrWhiteSpace($textValue)) { return $false }

    switch ($textValue.Trim().ToLowerInvariant()) {
        '1' { return $true }
        'true' { return $true }
        'yes' { return $true }
        'on' { return $true }
        default { return $false }
    }
}


function Test-RasTemplateCanCloneFromSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$VmId,
        [Parameter(Mandatory = $true)][string]$SnapshotName
    )

    $logicalIsTemplate = Get-LogicalTemplateStateForVm -VmId $VmId -Fallback $true
    $rawState = Get-ProxmoxVmRawPowerState -Node $Node -VmId $VmId
    $rasState = Map-ProxmoxStateToRasState -State $rawState

    if (-not $logicalIsTemplate) {
        $message = "Cannot clone from snapshot [$SnapshotName] because source VM [$VmId] is in RAS maintenance mode. Exit/save maintenance so the VM is returned to logical template state before provisioning new hosts."
        Write-DebugLog "NATIVE-SNAPSHOT-CLONE-BLOCKED: $message" -Level Error
        Write-ProviderStatusLog "NATIVE-SNAPSHOT-CLONE-BLOCKED: vm=[$VmId] snapshot=[$SnapshotName] reason=[maintenance_mode] state=[$rasState]"
        return @{
            allowed = $false
            message = $message
        }
    }

    if ($rasState -ne 'powered_off') {
        $message = "Cannot clone from snapshot [$SnapshotName] because source VM [$VmId] is [$rasState]. Proxmox requires the source VM to be powered off when cloning from a VM snapshot. Stop the template VM or exit maintenance before provisioning new hosts."
        Write-DebugLog "NATIVE-SNAPSHOT-CLONE-BLOCKED: $message" -Level Error
        Write-ProviderStatusLog "NATIVE-SNAPSHOT-CLONE-BLOCKED: vm=[$VmId] snapshot=[$SnapshotName] reason=[source_not_powered_off] state=[$rasState]"
        return @{
            allowed = $false
            message = $message
        }
    }

    return @{
        allowed = $true
        message = ''
    }
}

function Handle-GuestClone {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid source guest id"
    }

    if ([string]::IsNullOrWhiteSpace([string]$Params.name)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid clone name"
    }

    try {
        $sourceVmId = [string]$Params.id
        $cloneName = [string]$Params.name
        $snapshotName = $null

        if ($Params.PSObject.Properties.Name -contains 'snapshot' -and -not [string]::IsNullOrWhiteSpace([string]$Params.snapshot)) {
            $snapshotName = [string]$Params.snapshot
        }

        $isLinkClone = $false
        if ($Params.PSObject.Properties.Name -contains 'is_link_clone') {
            $isLinkClone = ConvertTo-ProviderBool -Value $Params.is_link_clone
        }

        $proxmoxFullClone = if ($isLinkClone) { 0 } else { 1 }
        $clusterVm = Get-ProxmoxVmNode -VmId $sourceVmId
        $node = [string]$clusterVm.node
        $newVmId = Get-ProxmoxNextVmId

        $body = @{
            newid = $newVmId
            name  = $cloneName
            full  = $proxmoxFullClone
        }

        if (-not [string]::IsNullOrWhiteSpace($snapshotName)) {
            if (-not (Test-ProxmoxVmSnapshotExists -Node $node -VmId $sourceVmId -SnapshotName $snapshotName)) {
                return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Snapshot [$snapshotName] not found on VM [$sourceVmId]"
            }

            $cloneGuard = Test-RasTemplateCanCloneFromSnapshot -Node $node -VmId $sourceVmId -SnapshotName $snapshotName
            if (-not [System.Convert]::ToBoolean($cloneGuard.allowed)) {
                return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) $($cloneGuard.message)"
            }

            $body.snapname = $snapshotName
            Write-ProviderStatusLog "NATIVE-SNAPSHOT-CLONE: cloning VM [$sourceVmId] from snapshot [$snapshotName] to VM [$newVmId], full=[$proxmoxFullClone]"
        }
        elseif ($isLinkClone) {
            return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Linked clone from a normal Proxmox VM requires a selected snapshot/version"
        }
        else {
            Write-ProviderStatusLog "NATIVE-SNAPSHOT-CLONE: full cloning VM [$sourceVmId] current state to VM [$newVmId]"
        }

        $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$sourceVmId/clone" -Body $body
        $taskId = [string]$resp.data

        if (-not [string]::IsNullOrWhiteSpace($taskId)) {
            $script:TaskContext[$taskId] = @{
                type               = 'clone'
                source_id          = $sourceVmId
                snapshot_name      = $snapshotName
                clone_id           = $newVmId
                name               = $cloneName
                full               = $proxmoxFullClone
                is_link_clone      = $isLinkClone
                clone_node         = $node
                start_issued       = $false
                start_task_id      = $null
                start_pending      = $false
                start_retry_count  = 0
                creation_completed = $false
                post_clone_reboot_issued = $false
                post_clone_reboot_completed = $false
                recreate_mac_applied = $false
            }
        }

        Set-CloneStateEntry -VmId $newVmId -Entry @{
            type               = 'clone'
            task_id            = $taskId
            source_id          = $sourceVmId
            snapshot_name      = $snapshotName
            clone_id           = $newVmId
            name               = $cloneName
            full               = $proxmoxFullClone
            is_link_clone      = $isLinkClone
            clone_node         = $node
            start_issued       = $false
            start_task_id      = $null
            start_pending      = $false
            start_retry_count  = 0
            creation_completed = $false
            post_clone_reboot_issued = $false
            post_clone_reboot_completed = $false
        }

        return @{
            result = @{
                task_id  = $taskId
                clone_id = $newVmId
            }
        }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to clone guest [$($Params.id)]: $($_.Exception.Message)"
    }
}

function Get-VersionRegistry {
    try {
        Ensure-StateFileMigrated -CurrentPath $script:VersionRegistryPath -FileName $script:VersionRegistryFileName
        if (-not (Test-Path -LiteralPath $script:VersionRegistryPath)) {
            return @{}
        }
        $raw = Get-Content -LiteralPath $script:VersionRegistryPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        $result = @{}
        foreach ($p in $obj.PSObject.Properties) {
            $inner = @{}
            foreach ($ep in $p.Value.PSObject.Properties) {
                $inner[$ep.Name] = [string]$ep.Value
            }
            $result[$p.Name] = $inner
        }
        return $result
    }
    catch {
        Write-DebugLog "Failed to load version registry: $($_.Exception.Message)"
        return @{}
    }
}

function Save-VersionRegistry {
    param([hashtable]$Registry)
    try {
        $dir = Split-Path -Path $script:VersionRegistryPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $json = $Registry | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $script:VersionRegistryPath -Value $json -Encoding UTF8
    }
    catch {
        Write-DebugLog "Failed to save version registry: $($_.Exception.Message)"
    }
}

function Get-VersionVmId {
    param([string]$TemplateVmId, [string]$SnapshotName)
    $reg = Get-VersionRegistry
    if ($reg.ContainsKey($TemplateVmId) -and $reg[$TemplateVmId].ContainsKey($SnapshotName)) {
        return $reg[$TemplateVmId][$SnapshotName]
    }
    return $null
}

function Set-VersionEntry {
    param([string]$TemplateVmId, [string]$SnapshotName, [string]$VersionVmId)
    $reg = Get-VersionRegistry
    if (-not $reg.ContainsKey($TemplateVmId)) { $reg[$TemplateVmId] = @{} }
    $reg[$TemplateVmId][$SnapshotName] = $VersionVmId
    Save-VersionRegistry -Registry $reg
    Write-DebugLog "VERSION REGISTRY: template [$TemplateVmId] snapshot [$SnapshotName] => VM [$VersionVmId]"
}

function Remove-VersionEntry {
    param([string]$TemplateVmId, [string]$SnapshotName)
    $reg = Get-VersionRegistry
    $removedVersionVmId = $null

    if ($reg.ContainsKey($TemplateVmId) -and $reg[$TemplateVmId].ContainsKey($SnapshotName)) {
        $removedVersionVmId = [string]$reg[$TemplateVmId][$SnapshotName]
        $reg[$TemplateVmId].Remove($SnapshotName)

        if (@($reg[$TemplateVmId].Keys).Count -eq 0) {
            $reg.Remove($TemplateVmId)
        }

        Save-VersionRegistry -Registry $reg
        Write-DebugLog "VERSION REGISTRY: removed entry template [$TemplateVmId] snapshot [$SnapshotName] version_vm_id=[$removedVersionVmId]"

        if (-not [string]::IsNullOrWhiteSpace($removedVersionVmId)) {
            Remove-MaintenanceTargetEntryByVersionVmId -VersionVmId $removedVersionVmId
        }
    }
}

function Remove-VersionEntriesForTemplate {
    param([Parameter(Mandatory=$true)][string]$TemplateVmId)

    $reg = Get-VersionRegistry
    $removedVersionIds = @()

    if ($reg.ContainsKey([string]$TemplateVmId)) {
        foreach ($snapshotName in @($reg[[string]$TemplateVmId].Keys)) {
            $versionVmId = [string]$reg[[string]$TemplateVmId][$snapshotName]
            if (-not [string]::IsNullOrWhiteSpace($versionVmId)) {
                $removedVersionIds += $versionVmId
            }
        }

        $reg.Remove([string]$TemplateVmId)
        Save-VersionRegistry -Registry $reg
        Write-ProviderStatusLog "STATE-CLEANUP: removed version registry entries for template [$TemplateVmId], version_vm_ids=[$($removedVersionIds -join ',')]"
    }

    return $removedVersionIds
}

function Get-VersionRegistryTemplateIdByVersionVmId {
    param([Parameter(Mandatory=$true)][string]$VersionVmId)

    $reg = Get-VersionRegistry
    foreach ($templateKey in @($reg.Keys)) {
        foreach ($snapshotKey in @($reg[$templateKey].Keys)) {
            if ([string]$reg[$templateKey][$snapshotKey] -eq [string]$VersionVmId) {
                return [string]$templateKey
            }
        }
    }

    return $null
}

function Get-InternalVersionVmIds {
    $ids = @{}

    try {
        $reg = Get-VersionRegistry
        foreach ($templateKey in $reg.Keys) {
            foreach ($snapshotKey in $reg[$templateKey].Keys) {
                $id = [string]$reg[$templateKey][$snapshotKey]
                if (-not [string]::IsNullOrWhiteSpace($id)) {
                    $ids[$id] = $true
                }
            }
        }
    }
    catch {
        Write-DebugLog "INTERNAL VERSION LIST: failed to read version registry: $($_.Exception.Message)"
    }

    try {
        $state = Get-CloneState
        foreach ($key in $state.Keys) {
            $entry = $state[$key]
            if ($null -ne $entry -and $entry.ContainsKey('type') -and [string]$entry.type -eq 'version_create') {
                if ($entry.ContainsKey('version_vm_id')) {
                    $id = [string]$entry.version_vm_id
                    if (-not [string]::IsNullOrWhiteSpace($id)) { $ids[$id] = $true }
                }
                elseif ($entry.ContainsKey('clone_id')) {
                    $id = [string]$entry.clone_id
                    if (-not [string]::IsNullOrWhiteSpace($id)) { $ids[$id] = $true }
                }
            }
        }
    }
    catch {
        Write-DebugLog "INTERNAL VERSION LIST: failed to read pending version state: $($_.Exception.Message)"
    }

    return $ids
}

# ─────────────────────────────────────────────────────────────────────────────
# SNAPSHOT HANDLERS  –  implemented via native Proxmox snapshots
# ─────────────────────────────────────────────────────────────────────────────

function Handle-SnapshotCreate {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest id for snapshot/create"
    }

    $requestedSnapshotName = Get-SnapshotNameFromParams -Params $Params -TemplateVmId ([string]$Params.id)
    if ([string]::IsNullOrWhiteSpace($requestedSnapshotName)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Missing snapshot name"
    }

    try {
        $vmId = [string]$Params.id
        $snapshotName = [string]$requestedSnapshotName
        $clusterVm = Get-ProxmoxVmNode -VmId $vmId
        $node = [string]$clusterVm.node

        if (Test-ProxmoxVmSnapshotExists -Node $node -VmId $vmId -SnapshotName $snapshotName) {
            Set-VersionEntry -TemplateVmId $vmId -SnapshotName $snapshotName -VersionVmId $vmId
            Set-LogicalTemplateState -VmId $vmId -IsTemplate $true

            $existingTaskId = "native-snapshot-create-existing-$vmId-$snapshotName-$([guid]::NewGuid().ToString('N'))"
            $script:TaskContext[$existingTaskId] = @{ type = 'snapshot_create_native'; state = 'completed'; id = $vmId; snapshot_name = $snapshotName }
            Write-ProviderStatusLog "NATIVE-SNAPSHOT: snapshot [$snapshotName] already exists on VM [$vmId]; returning completed task"
            return @{ result = @{ task_id = $existingTaskId } }
        }

        $body = @{
            snapname    = $snapshotName
            description = "Parallels RAS template version $snapshotName"
            vmstate     = 0
        }

        Write-ProviderStatusLog "NATIVE-SNAPSHOT: creating Proxmox snapshot [$snapshotName] on VM [$vmId]"
        $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$vmId/snapshot" -Body $body
        $taskId = $null
        if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
            $taskId = [string]$resp.data
        }

        if ([string]::IsNullOrWhiteSpace($taskId)) {
            $taskId = "native-snapshot-create-sync-$vmId-$snapshotName-$([guid]::NewGuid().ToString('N'))"
        }

        Set-VersionEntry -TemplateVmId $vmId -SnapshotName $snapshotName -VersionVmId $vmId
        Set-LogicalTemplateState -VmId $vmId -IsTemplate $true

        $script:TaskContext[$taskId] = @{
            type          = 'snapshot_create_native'
            state         = 'completed'
            id            = $vmId
            node          = $node
            snapshot_name = $snapshotName
        }

        return @{ result = @{ task_id = $taskId } }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to create native Proxmox snapshot: $($_.Exception.Message)"
    }
}

function Handle-SnapshotExists {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest id for snapshot/exists"
    }

    $requestedSnapshotName = Get-SnapshotNameFromParams -Params $Params -TemplateVmId ([string]$Params.id)
    if ([string]::IsNullOrWhiteSpace($requestedSnapshotName)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Missing snapshot name"
    }

    try {
        $vmId = [string]$Params.id
        $snapshotName = [string]$requestedSnapshotName
        $clusterVm = Get-ProxmoxVmNode -VmId $vmId
        $node = [string]$clusterVm.node

        $found = Test-ProxmoxVmSnapshotExists -Node $node -VmId $vmId -SnapshotName $snapshotName
        Write-DebugLog "NATIVE-SNAPSHOT-EXISTS: VM [$vmId] snapshot [$snapshotName] exists=[$found]"

        if ($found) {
            Set-VersionEntry -TemplateVmId $vmId -SnapshotName $snapshotName -VersionVmId $vmId
        }

        return @{ result = $found }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to check native snapshot existence: $($_.Exception.Message)"
    }
}

function Handle-SnapshotDelete {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest id for snapshot/delete"
    }

    $requestedSnapshotName = Get-SnapshotNameFromParams -Params $Params -TemplateVmId ([string]$Params.id)
    if ([string]::IsNullOrWhiteSpace($requestedSnapshotName)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Missing snapshot name"
    }

    try {
        $vmId = [string]$Params.id
        $snapshotName = [string]$requestedSnapshotName
        $clusterVm = Get-ProxmoxVmNode -VmId $vmId
        $node = [string]$clusterVm.node

        if (-not (Test-ProxmoxVmSnapshotExists -Node $node -VmId $vmId -SnapshotName $snapshotName)) {
            Remove-VersionEntry -TemplateVmId $vmId -SnapshotName $snapshotName
            $missingTaskId = "native-snapshot-delete-missing-$vmId-$snapshotName-$([guid]::NewGuid().ToString('N'))"
            $script:TaskContext[$missingTaskId] = @{ type = 'snapshot_delete_native'; state = 'completed'; id = $vmId; snapshot_name = $snapshotName }
            Write-ProviderStatusLog "NATIVE-SNAPSHOT: delete requested for missing snapshot [$snapshotName] on VM [$vmId]; registry cleaned"
            return @{ result = @{ task_id = $missingTaskId } }
        }

        Write-ProviderStatusLog "NATIVE-SNAPSHOT: deleting Proxmox snapshot [$snapshotName] from VM [$vmId]"
        $resp = Invoke-ProxmoxApi -Method DELETE -Path "/api2/json/nodes/$node/qemu/$vmId/snapshot/$snapshotName"
        $taskId = $null
        if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
            $taskId = [string]$resp.data
        }

        if ([string]::IsNullOrWhiteSpace($taskId)) {
            $taskId = "native-snapshot-delete-sync-$vmId-$snapshotName-$([guid]::NewGuid().ToString('N'))"
        }

        Remove-VersionEntry -TemplateVmId $vmId -SnapshotName $snapshotName
        $script:TaskContext[$taskId] = @{ type = 'snapshot_delete_native'; state = 'completed'; id = $vmId; snapshot_name = $snapshotName }

        return @{ result = @{ task_id = $taskId } }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to delete native Proxmox snapshot: $($_.Exception.Message)"
    }
}

function Handle-SnapshotRevert {
    param([object]$Params)

    if ($null -eq $Params -or [string]::IsNullOrWhiteSpace([string]$Params.id)) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Invalid guest id for snapshot/revert"
    }

    $requestedSnapshotName = Get-SnapshotNameFromParams -Params $Params -TemplateVmId ([string]$Params.id)
    try {
        $paramsJson = if ($null -ne $Params) { ($Params | ConvertTo-Json -Depth 10 -Compress) } else { '<null>' }
        Write-ProviderStatusLog "NATIVE-SNAPSHOT-REVERT: vm=[$([string]$Params.id)] selected_snapshot=[$requestedSnapshotName] params=[$paramsJson]"
    } catch { }

    if ([string]::IsNullOrWhiteSpace($requestedSnapshotName)) {
        $paramNames = if ($null -ne $Params) { ($Params.PSObject.Properties.Name -join ',') } else { '<null>' }
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message "$($script:ProviderNamePrefix) Missing snapshot name in guests/snapshots/revert. Params seen: [$paramNames]"
    }

    try {
        $vmId = [string]$Params.id
        $snapshotName = [string]$requestedSnapshotName
        $clusterVm = Get-ProxmoxVmNode -VmId $vmId
        $node = [string]$clusterVm.node

        if (-not (Test-ProxmoxVmSnapshotExists -Node $node -VmId $vmId -SnapshotName $snapshotName)) {
            return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Snapshot [$snapshotName] does not exist on VM [$vmId]"
        }

        Stop-ProxmoxVmBeforeSnapshotRollback -Node $node -VmId $vmId

        Write-ProviderStatusLog "NATIVE-SNAPSHOT: rolling back VM [$vmId] to snapshot [$snapshotName]"
        $resp = Invoke-ProxmoxApi -Method POST -Path "/api2/json/nodes/$node/qemu/$vmId/snapshot/$snapshotName/rollback" -Body @{ start = 0 }

        $taskId = $null
        if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains 'data') {
            $taskId = [string]$resp.data
        }

        if ([string]::IsNullOrWhiteSpace($taskId)) {
            $taskId = "native-snapshot-revert-sync-$vmId-$snapshotName-$([guid]::NewGuid().ToString('N'))"
        }

        if ($taskId -like 'UPID:*') {
            Write-ProviderStatusLog "NATIVE-SNAPSHOT-REVERT: waiting for rollback task [$taskId] to complete for VM [$vmId] snapshot [$snapshotName]"
            Wait-ProxmoxTaskCompleted -TaskId $taskId -TimeoutSeconds 300 -Description "Rollback VM [$vmId] to snapshot [$snapshotName]"
        }

        if (-not (Wait-ProxmoxVmLockCleared -Node $node -VmId $vmId -TimeoutSeconds 180 -Reason 'snapshot rollback')) {
            throw "VM [$vmId] remained locked after snapshot rollback to [$snapshotName]"
        }
        Write-ProviderStatusLog "NATIVE-SNAPSHOT-REVERT: rollback completed and lock cleared for VM [$vmId] snapshot [$snapshotName]"

        Set-VersionEntry -TemplateVmId $vmId -SnapshotName $snapshotName -VersionVmId $vmId
        Set-LogicalTemplateState -VmId $vmId -IsTemplate $false

        $state = Get-MaintenanceState
        $state[$vmId] = @{
            template_vm_id = $vmId
            version_vm_id  = $vmId
            snapshot_name  = $snapshotName
            native_snapshot = $true
            updated_utc    = (Get-Date).ToUniversalTime().ToString('o')
        }
        Save-MaintenanceState -State $state

        $script:TaskContext[$taskId] = @{
            type          = 'snapshot_revert_native'
            state         = 'completed'
            id            = $vmId
            snapshot_name = $snapshotName
        }

        return @{ result = @{ task_id = $taskId } }
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to revert native Proxmox snapshot: $($_.Exception.Message)"
    }
}

$script:MethodRegistry = @{
    'provider/initialize' = @{ Handler = { param($data) Handle-Initialize }; RequiredFields = @() }
    'provider/connect'    = @{ Handler = { param($data) Handle-Connect -Params $data.params }; RequiredFields = @('params.settings') }
    'provider/disconnect' = @{ Handler = { param($data) Handle-Disconnect }; RequiredFields = @() }

    'hosts/list'          = @{ Handler = { param($data) Handle-HostList }; RequiredFields = @() }
    'hosts/get'           = @{ Handler = { param($data) Handle-HostGet -Params $data.params }; RequiredFields = @('params.id') }
    'hosts/control'       = @{ Handler = { param($data) Handle-HostControl -Params $data.params }; RequiredFields = @('params.id', 'params.control') }

    'guests/list'         = @{ Handler = { param($data) Handle-GuestList }; RequiredFields = @() }
    'guests/get'          = @{ Handler = { param($data) Handle-GuestGet -Params $data.params }; RequiredFields = @('params.id') }
    'guests/control'      = @{ Handler = { param($data) Handle-GuestControl -Params $data.params }; RequiredFields = @('params.id', 'params.control') }

    'guests/convert'                = @{ Handler = { param($data) Handle-GuestConvert -Params $data.params }; RequiredFields = @('params.id', 'params.is_template') }
    'guests/clone'                  = @{ Handler = { param($data) Handle-GuestClone -Params $data.params }; RequiredFields = @('params.id', 'params.name') }
    'guests/snapshots/create'       = @{ Handler = { param($data) Handle-SnapshotCreate -Params $data.params }; RequiredFields = @('params.id', 'params.name') }
    'guests/snapshots/exists'       = @{ Handler = { param($data) Handle-SnapshotExists -Params $data.params }; RequiredFields = @('params.id', 'params.name') }
    'guests/snapshots/delete'       = @{ Handler = { param($data) Handle-SnapshotDelete -Params $data.params }; RequiredFields = @('params.id') }
    'guests/snapshots/revert'       = @{ Handler = { param($data) Handle-SnapshotRevert -Params $data.params }; RequiredFields = @('params.id') }
    'tasks/get'                     = @{ Handler = { param($data) Handle-TaskInfo -Params $data.params }; RequiredFields = @('params.id') }
}

function Process-Method {
    param([string]$InputLine)

    Write-DebugLog "IN (PID=$PID): $InputLine"

    $methodData = ConvertFrom-JsonSafe -InputLine $InputLine
    if ($null -eq $methodData) {
        return New-ErrorResponse -Code $script:ErrorCodes.ParseError -Message "$($script:ProviderNamePrefix) Invalid JSON format"
    }

    $methodName = $null
    if ($methodData.PSObject.Properties.Name -contains 'method') {
        $methodName = [string]$methodData.method
    }

    if ([string]::IsNullOrWhiteSpace($methodName)) {
        return New-ErrorResponse -Code $script:ErrorCodes.MethodNotFound -Message "$($script:ProviderNamePrefix) Missing method name"
    }

    $lookupName = $methodName.Trim().ToLowerInvariant()
    if ($null -eq $script:MethodRegistry) {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Method registry has not been initialised"
    }

    if (-not $script:MethodRegistry.ContainsKey($lookupName)) {
        return New-ErrorResponse -Code $script:ErrorCodes.MethodNotFound -Message "$($script:ProviderNamePrefix) Unknown method: $methodName"
    }

    $methodEntry = $script:MethodRegistry[$lookupName]
    $validationError = Test-RequiredFields -Data $methodData -RequiredFields $methodEntry.RequiredFields
    if ($null -ne $validationError) {
        return New-ErrorResponse -Code $script:ErrorCodes.InvalidParams -Message $validationError
    }

    try {
        return & $methodEntry.Handler $methodData
    }
    catch {
        return New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Method execution failed: $($_.Exception.Message)"
    }
}

Write-DebugLog "Provider process started. PID=$PID"

Write-ProviderStartupStatus

while ($true) {
    try {
        $inputLine = [Console]::In.ReadLine()

        if ($null -eq $inputLine) {
            Write-DebugLog 'Input stream closed. Exiting.'
            break
        }

        Write-DebugLog "IN (PID=$PID): $InputLine"

        $response = Process-Method -InputLine ($inputLine.Trim())
        Send-Response -ResponseObject $response
    }
    catch {
        $response = New-ErrorResponse -Code $script:ErrorCodes.InternalError -Message "$($script:ProviderNamePrefix) Failed to process input: $($_.Exception.Message)"
        Send-Response -ResponseObject $response
    }
}