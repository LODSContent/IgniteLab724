[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$RunnerFileName,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ArcTenantId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ArcSubscriptionId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ArcResourceGroupName,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ArcLocation,

    # Client ID of the user-assigned managed identity attached to this VM. Not a secret.
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ArcIdentityClientId,

    [string]$ArcTags = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$taskName = 'AzureArcLab-Onboarding'
$stateDirectory = 'C:\ProgramData\AzureArcLab'
$runnerPath = Join-Path $stateDirectory 'Run-WindowsArcLabOnboarding.ps1'
$configPath = Join-Path $stateDirectory 'arc-config.json'
$sourceRunner = Join-Path $PSScriptRoot $RunnerFileName

function Protect-LocalFile {
    param([Parameter(Mandatory)][string]$Path)

    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner([System.Security.Principal.NTAccount]'NT AUTHORITY\SYSTEM')
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        'NT AUTHORITY\SYSTEM',
        'FullControl',
        'Allow'
    )
    $acl.AddAccessRule($rule)
    Set-Acl -Path $Path -AclObject $acl
}

if (-not (Test-Path -LiteralPath $sourceRunner -PathType Leaf)) {
    throw "Runner script was not downloaded beside the bootstrap: $sourceRunner"
}

New-Item -ItemType Directory -Path $stateDirectory -Force | Out-Null
Copy-Item -LiteralPath $sourceRunner -Destination $runnerPath -Force

$config = [ordered]@{
    TenantId                 = $ArcTenantId
    SubscriptionId           = $ArcSubscriptionId
    ResourceGroupName        = $ArcResourceGroupName
    Location                 = $ArcLocation
    IdentityClientId         = $ArcIdentityClientId
    Tags                     = $ArcTags
    TaskName                 = $taskName
    LogPath                  = (Join-Path $stateDirectory 'onboarding.log')
}
$configJson = $config | ConvertTo-Json -Compress
[IO.File]::WriteAllText($configPath, $configJson, (New-Object Text.UTF8Encoding($false)))

Protect-LocalFile -Path $runnerPath
Protect-LocalFile -Path $configPath

Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

$taskAction = New-ScheduledTaskAction `
    -Execute 'PowerShell.exe' `
    -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runnerPath`" -ConfigPath `"$configPath`""
$taskTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2)
$taskSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)
$taskPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask `
    -TaskName $taskName `
    -Action $taskAction `
    -Trigger $taskTrigger `
    -Settings $taskSettings `
    -Principal $taskPrincipal `
    -Force | Out-Null

# Do not disable the Azure guest agent here. The Custom Script Extension must finish first.
Write-Output "Scheduled $taskName for $(Get-Date).AddMinutes(2)."
