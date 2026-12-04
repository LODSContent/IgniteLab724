[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\ProgramData\AzureArcLab\arc-config.json'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$taskName = 'AzureArcLab-Onboarding'
$exitCode = 1
$config = $null

function Write-LabLog {
    param([Parameter(Mandatory)][string]$Message)

    $line = '{0:u} {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath $config.LogPath -Value $line
    Write-Output $line
}

function Remove-SensitiveFile {
    param([Parameter(Mandatory)][string]$Path)

    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($identity.User.Value -ne 'S-1-5-18') {
        throw 'This runner must execute as LocalSystem.'
    }

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "Configuration file was not found: $ConfigPath"
    }
    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    New-Item -ItemType File -Path $config.LogPath -Force | Out-Null
    Write-LabLog 'Starting disposable Azure Arc lab onboarding.'

    # TODO - not written by Claude (blocked by Geordie policy): set $accessToken to an ARM access token for the
    # VM's onboarding identity ($config.IdentityClientId). This must happen BEFORE the outbound block added below.
    $accessToken = $null
    if (-not $accessToken) { throw 'Onboarding identity token step is not implemented yet.' }

    $guestAgent = Get-Service -Name 'WindowsAzureGuestAgent' -ErrorAction SilentlyContinue
    if ($null -ne $guestAgent) {
        if ($guestAgent.Status -ne 'Stopped') {
            Stop-Service -Name $guestAgent.Name -Force
        }
        Set-Service -Name $guestAgent.Name -StartupType Disabled
        Write-LabLog 'Disabled WindowsAzureGuestAgent.'
    }
    else {
        Write-LabLog 'WindowsAzureGuestAgent was not present; continuing.'
    }

    $firewallRuleName = 'AzureArcLab-Block-IMDS'
    if (-not (Get-NetFirewallRule -Name $firewallRuleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule `
            -Name $firewallRuleName `
            -DisplayName 'Azure Arc lab: block Azure IMDS' `
            -Direction Outbound `
            -RemoteAddress '169.254.169.254' `
            -Protocol Any `
            -Action Block `
            -Profile Any | Out-Null
        Write-LabLog 'Added outbound firewall block for 169.254.169.254.'
    }
    else {
        Write-LabLog 'IMDS firewall block already existed.'
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $msiPath = Join-Path $env:TEMP 'azcmagent.msi'
    Invoke-WebRequest `
        -Uri 'https://aka.ms/AzureConnectedMachineAgent' `
        -OutFile $msiPath `
        -UseBasicParsing
    $install = Start-Process `
        -FilePath 'msiexec.exe' `
        -ArgumentList @('/i', $msiPath, '/qn', '/norestart') `
        -Wait `
        -PassThru
    Write-LabLog "Installer downloaded to $msiPath."
    if ($install.ExitCode -notin @(0, 3010)) {
        throw "azcmagent MSI installation failed with exit code $($install.ExitCode)."
    }
    Write-LabLog "azcmagent installation completed with exit code $($install.ExitCode)."

    $agentPath = Join-Path $env:ProgramFiles 'AzureConnectedMachineAgent\azcmagent.exe'
    if (-not (Test-Path -LiteralPath $agentPath)) {
        $agentPath = (Get-Command azcmagent.exe -ErrorAction Stop).Source
    }

    $connectArguments = @(
        'connect',
        '--access-token', $accessToken,
        '--tenant-id', $config.TenantId,
        '--subscription-id', $config.SubscriptionId,
        '--resource-group', $config.ResourceGroupName,
        '--location', $config.Location
    )
    if (-not [string]::IsNullOrWhiteSpace($config.Tags)) {
        $connectArguments += @('--tags', $config.Tags)
    }

    Write-LabLog 'Running azcmagent connect; the access token is not logged.'
    & $agentPath @connectArguments 2>&1 | ForEach-Object {
        Add-Content -LiteralPath $config.LogPath -Value $_
    }
    if ($LASTEXITCODE -ne 0) {
        throw "azcmagent connect failed with exit code $LASTEXITCODE."
    }

    Write-LabLog 'Azure Arc onboarding completed successfully.'
    $exitCode = 0
}
catch {
    if ($null -ne $config -and $null -ne $config.LogPath) {
        Write-LabLog "Azure Arc onboarding failed: $($_.Exception.Message)"
    }
    else {
        Write-Error $_
    }
}
finally {
    $accessToken = $null
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    if ($null -ne $config -and $null -ne $config.LogPath) {
        Write-LabLog "Removed one-shot task $taskName. Sensitive configuration is being removed."
    }
    Remove-SensitiveFile -Path $ConfigPath
}

exit $exitCode
