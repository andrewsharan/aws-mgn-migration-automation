param(
    [Parameter(Mandatory = $true)]
    [string]$AwsRegion,

    [Parameter(Mandatory = $false)]
    [string]$StagingTestIp = ""
)

$ErrorActionPreference = "Continue"

$MgnHost      = "mgn.$AwsRegion.amazonaws.com"
$S3Host       = "aws-application-migration-service-$AwsRegion.s3.$AwsRegion.amazonaws.com"
$InstallerUrl = "https://$S3Host/latest/windows/AwsReplicationWindowsInstaller.exe"

$Failures = New-Object System.Collections.Generic.List[string]
$Warnings = New-Object System.Collections.Generic.List[string]

function Add-Pass($Message)        { Write-Output "[PASS] $Message" }
function Add-Warn($Message, $Code) { Write-Output "[WARN] $Message"; $Warnings.Add($Code) }
function Add-Fail($Message, $Code) { Write-Output "[FAIL] $Message"; $Failures.Add($Code) }

function Test-TcpPort {
    param(
        [string]$TargetHost,
        [int]$Port,
        [int]$TimeoutMs = 5000
    )

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($TargetHost, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $client.EndConnect($iar)
        return $true
    }
    catch {
        return $false
    }
    finally {
        $client.Close()
    }
}

Write-Output "=== AWS MGN Windows Pre-Flight: $env:COMPUTERNAME ==="

# 1. Existing agent check
$existingSvc = Get-Service -Name "AwsReplicationAgent" -ErrorAction SilentlyContinue
if ($null -ne $existingSvc) {
    Add-Warn "AwsReplicationAgent already installed (Status: $($existingSvc.Status))" "agent_already_installed"
}
else {
    Add-Pass "AwsReplicationAgent not yet installed"
}

# 2. Privilege check
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Add-Pass "Running with Administrator/SYSTEM privileges"
}
else {
    Add-Fail "Requires Administrator or SYSTEM privileges" "not_admin"
}

# 3. PowerShell version (>= 5.1)
$psVer = $PSVersionTable.PSVersion
if ($psVer.Major -gt 5 -or ($psVer.Major -eq 5 -and $psVer.Minor -ge 1)) {
    Add-Pass "PowerShell version: $psVer (>= 5.1)"
}
else {
    Add-Fail "PowerShell version too old: $psVer (< 5.1)" "old_powershell"
}

# 4. .NET Framework >= 4.5 (Release DWORD >= 378389)
$ndpKey = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full" -ErrorAction SilentlyContinue
if ($null -ne $ndpKey -and $ndpKey.Release -ge 378389) {
    Add-Pass ".NET Framework 4.5+ detected (Release: $($ndpKey.Release))"
}
else {
    Add-Fail ".NET Framework 4.5 or later is required" "missing_dotnet45"
}

# 5. Free disk space on C: (>= 2048 MB)
try {
    $disk   = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop
    $freeMb = [math]::Floor($disk.FreeSpace / 1MB)
    if ($freeMb -ge 2048) {
        Add-Pass "C:\ free space: $freeMb MB (>= 2048 MB)"
    }
    else {
        Add-Fail "C:\ free space too low: $freeMb MB (< 2048 MB)" "low_disk_c"
    }
}
catch {
    Add-Fail "Unable to query C:\ disk space" "disk_query_failed"
}

# 6. Free physical RAM (>= 300 MB)
try {
    $os        = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $freeRamMb = [math]::Floor($os.FreePhysicalMemory / 1024)
    if ($freeRamMb -ge 300) {
        Add-Pass "Free physical RAM: $freeRamMb MB (>= 300 MB)"
    }
    else {
        Add-Fail "Free physical RAM too low: $freeRamMb MB (< 300 MB)" "low_ram"
    }
}
catch {
    Add-Fail "Unable to query free physical RAM" "ram_query_failed"
}

# 7. Network: TCP 443 + TLS 1.2 HTTPS check
if (Test-TcpPort -TargetHost $MgnHost -Port 443) {
    Add-Pass "TCP 443 reachable -> $MgnHost"
}
else {
    Add-Fail "TCP 443 BLOCKED -> $MgnHost" "blocked_443_mgn"
}

if (Test-TcpPort -TargetHost $S3Host -Port 443) {
    Add-Pass "TCP 443 reachable -> $S3Host"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $resp = Invoke-WebRequest -Uri $InstallerUrl -Method Head -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
        if ($resp.StatusCode -eq 200) {
            Add-Pass "TLS 1.2 HTTPS HEAD check succeeded for S3 installer"
        }
        else {
            Add-Fail "Unexpected HTTPS status ($($resp.StatusCode)) for $InstallerUrl" "https_download_failed"
        }
    }
    catch {
        Add-Fail "TLS 1.2 HTTPS request failed: $($_.Exception.Message)" "tls12_or_https_failed"
    }
}
else {
    Add-Fail "TCP 443 BLOCKED -> $S3Host" "blocked_443_s3"
}

# 8. Network: TCP 1500 to Staging / Replication Server IP
if (-not [string]::IsNullOrWhiteSpace($StagingTestIp)) {
    if (Test-TcpPort -TargetHost $StagingTestIp -Port 1500) {
        Add-Pass "TCP 1500 reachable -> $StagingTestIp"
    }
    else {
        Add-Fail "TCP 1500 BLOCKED -> $StagingTestIp" "blocked_1500"
    }
}
else {
    Add-Warn "TCP 1500 skipped (pass --staging-ip to validate replication path)" "tcp_1500_skipped"
}

# Deterministic footer parsed by migrate_vm.sh
if ($Failures.Count -eq 0) {
    $warnStr = if ($Warnings.Count -gt 0) { $Warnings -join ";" } else { "none" }
    Write-Output "PREFLIGHT_RESULT=PASS"
    Write-Output "PREFLIGHT_SUMMARY=ok|warnings:$warnStr"
    exit 0
}
else {
    $failStr = $Failures -join ";"
    Write-Output "PREFLIGHT_RESULT=FAIL"
    Write-Output "PREFLIGHT_SUMMARY=$failStr"
    exit 1
}
