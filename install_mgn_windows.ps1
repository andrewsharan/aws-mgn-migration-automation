param(
    [Parameter(Mandatory = $true)]
    [string]$AwsRegion,

    [Parameter(Mandatory = $true)]
    [string]$AwsAccessKeyId,

    [Parameter(Mandatory = $true)]
    [string]$AwsSecretAccessKey,

    [Parameter(Mandatory = $false)]
    [string]$AwsSessionToken = ""
)

$ErrorActionPreference = "Stop"

# Enforce TLS 1.2 for Windows Server 2012 R2 / 2016 compatibility
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Idempotency check
$existingService = Get-Service -Name "AwsReplicationAgent" -ErrorAction SilentlyContinue
if ($null -ne $existingService) {
    Write-Output "[INFO] AwsReplicationAgent service already exists (Status: $($existingService.Status)). Skipping."
    exit 0
}

$InstallerUrl  = "https://aws-application-migration-service-$AwsRegion.s3.$AwsRegion.amazonaws.com/latest/windows/AwsReplicationWindowsInstaller.exe"
$InstallerPath = Join-Path $env:TEMP "AwsReplicationWindowsInstaller.exe"

try {
    Write-Output "[INFO] Downloading AWS MGN Windows installer for region $AwsRegion..."
    Invoke-WebRequest -Uri $InstallerUrl -OutFile $InstallerPath -UseBasicParsing

    # --no-prompt registers all local disks and automatically initiates block-level replication
    $ArgsList = @(
        "--region", $AwsRegion,
        "--aws-access-key-id", $AwsAccessKeyId,
        "--aws-secret-access-key", $AwsSecretAccessKey,
        "--no-prompt"
    )

    if (-not [string]::IsNullOrWhiteSpace($AwsSessionToken)) {
        $ArgsList += @("--aws-session-token", $AwsSessionToken)
    }

    Write-Output "[INFO] Installing AWS MGN agent and initiating replication on $env:COMPUTERNAME..."
    $proc = Start-Process -FilePath $InstallerPath -ArgumentList $ArgsList -Wait -PassThru -NoNewWindow

    if ($proc.ExitCode -ne 0) {
        Write-Error "[ERROR] AWS MGN installer exited with code $($proc.ExitCode)."
        exit $proc.ExitCode
    }

    Write-Output "[SUCCESS] AWS MGN Replication Agent installed and replication initiated on $env:COMPUTERNAME."
}
finally {
    if (Test-Path $InstallerPath) {
        Remove-Item -Path $InstallerPath -Force -ErrorAction SilentlyContinue
    }
}
