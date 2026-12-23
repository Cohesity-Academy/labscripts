#Requires -Version 5.1
<#
.SYNOPSIS
    Single-script setup for the Cohesity PT Challenge jump host (Windows PowerShell 5.1,
    run via Azure RunPowerShellScript on cohesity-jump).

.DESCRIPTION
    Pure Cohesity REST API: no Cohesity.PowerShell module and no cohesity-api.ps1.
    Every step is verified before the next one starts and is retried on failure.
    The script stops with exit code 1 when a step still fails after its retries.

      1. Add the lab user to the local Administrators group
      2. Wait for the cluster to finish starting services
      3. Install the Cohesity Windows agent on the jump host
      4. Register the jump host as a physical source and wait for it to authenticate
      5. Create the file-based protection group Prod-Physical-Protect-1

    Log: C:\output.txt (override with -OutputFile). Secrets are masked.

.EXAMPLE
    .\PTChallenge_Jump.ps1
#>
[CmdletBinding()]
param(
    # ---- Cluster ----
    [string]$ClusterVip      = 'cohesity-a.cohesitylabs.az',
    [string]$ClusterUsername = 'admin',
    [string]$ClusterPassword = 'cohesity123',
    [string]$ClusterDomain   = 'LOCAL',

    # ---- Jump host ----
    [string]$JumpServer = 'cohesity-jump.cohesitylabs.az',
    [string]$LocalAdmin = 'cohesitylabs\ren',

    # ---- Protection group ----
    [string]$JobName           = 'Prod-Physical-Protect-1',
    [string]$IncludePath       = 'c:\users\coh-student.COHESITYLABS\Documents',
    [string]$PolicyName        = 'Bronze',
    [string]$StorageDomainName = 'sd-idd-ic',
    [string]$TimeZone          = 'America/New_York',

    [string]$OutputFile = 'C:\output.txt'
)

$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------
# Plumbing: TLS, self-signed certificates, logging, step runner
# --------------------------------------------------------------------------
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# The lab cluster uses a self-signed certificate; PS 5.1 has no -SkipCertificateCheck.
if (-not ('TrustAllCertsPolicy' -as [type])) {
    Add-Type -TypeDefinition @"
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class TrustAllCertsPolicy : ICertificatePolicy {
    public bool CheckValidationResult(ServicePoint sp, X509Certificate cert, WebRequest req, int problem) { return true; }
}
"@
}
[Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy

$script:Secrets = @($ClusterPassword) | Where-Object { $_ }

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    foreach ($s in $script:Secrets) { $Message = $Message.Replace($s, '********') }
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Output $line
    $line | Out-File -FilePath $OutputFile -Append -Encoding utf8
}

function Invoke-Step {
    <#  Each attempt: check $Verify first (skip if already done), run $Action, then poll
        $Verify until it returns $true or $TimeoutSec expires. If the action throws or the
        check never passes, wait $RetryDelaySec and try again, up to $MaxAttempts times.
        NOTE: the scriptblocks run inside this function, so loop variables in the caller must
        not be named Name, Action, Verify, TimeoutSec, IntervalSec, MaxAttempts or RetryDelaySec.
        Throws when every attempt has failed.                                           #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][scriptblock]$Verify,
        [int]$TimeoutSec    = 120,
        [int]$IntervalSec   = 5,
        [int]$MaxAttempts   = 3,
        [int]$RetryDelaySec = 15
    )
    Write-Log "STEP: $Name"
    $lastErr = $null

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        if ($attempt -gt 1) {
            Write-Log "  retrying in $RetryDelaySec seconds (attempt $attempt of $MaxAttempts)" 'WARN'
            Start-Sleep -Seconds $RetryDelaySec
        }

        $already = $false
        try { $already = [bool](& $Verify) } catch { }
        if ($already) {
            if ($attempt -eq 1) { Write-Log '  already complete - skipping' } else { Write-Log '  verified' }
            return
        }

        try {
            # Errors from some cmdlets (e.g. the DNS ones) are non-terminating; capture and log them too.
            $out = & $Action 2>&1
            foreach ($item in @($out)) {
                if ($item -is [System.Management.Automation.ErrorRecord]) { Write-Log "  action error: $($item.Exception.Message)" 'WARN' }
                elseif ($null -ne $item) { $item }
            }
        }
        catch {
            $lastErr = $_.Exception.Message
            Write-Log "  action failed: $lastErr" 'WARN'
            continue
        }

        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        do {
            try   { if ([bool](& $Verify)) { Write-Log '  verified'; return } }
            catch { $lastErr = $_.Exception.Message }
            Start-Sleep -Seconds $IntervalSec
        } while ((Get-Date) -lt $deadline)
        Write-Log "  not verified within $TimeoutSec seconds" 'WARN'
    }

    $detail = if ($lastErr) { " Last error: $lastErr" } else { '' }
    throw "Step '$Name' failed after $MaxAttempts attempt(s).$detail"
}

# --------------------------------------------------------------------------
# Cohesity REST helpers
# --------------------------------------------------------------------------
$script:Token = $null

function Get-CohesityToken {
    if ($script:Token -and ((Get-Date) - $script:Token.Time).TotalMinutes -lt 10) { return $script:Token.Value }
    $body = @{ username = $ClusterUsername; password = $ClusterPassword; domain = $ClusterDomain } | ConvertTo-Json
    $r = Invoke-RestMethod -Method Post -Uri "https://$ClusterVip/irisservices/api/v1/public/accessTokens" `
        -ContentType 'application/json' -Body $body -TimeoutSec 30
    if (-not $r.accessToken) { throw 'No access token returned' }
    $script:Token = @{ Value = $r.accessToken; Time = Get-Date }
    return $r.accessToken
}

function Invoke-CohesityApi {
    <#  URL rules:
          -V2                 -> https://<vip>/v2/<Path>
          Path starting '/'   -> https://<vip>/irisservices/api/v1<Path>   (e.g. /nexus/cluster/status)
          anything else       -> https://<vip>/irisservices/api/v1/public/<Path>   #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('Get', 'Post')][string]$Method = 'Get',
        $Body,
        [switch]$V2
    )
    $headers = @{ Authorization = "Bearer $(Get-CohesityToken)" }
    if ($V2)                       { $uri = "https://$ClusterVip/v2/$Path" }
    elseif ($Path.StartsWith('/')) { $uri = "https://$ClusterVip/irisservices/api/v1$Path" }
    else                           { $uri = "https://$ClusterVip/irisservices/api/v1/public/$Path" }

    try {
        if ($null -ne $Body) {
            return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers `
                -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 20) -TimeoutSec 120
        }
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -TimeoutSec 120
    }
    catch {
        # PS 5.1 puts the server's response body in ErrorDetails.Message
        $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { '' }
        throw "Cohesity API $Method $Path failed: $($_.Exception.Message) $detail"
    }
}

function Expand-ApiList {
    # PS 5.1's Invoke-RestMethod can return a JSON array as ONE object (so $_.name becomes
    # a list of names). Flatten it into individual items.
    param($Response)
    $items = New-Object System.Collections.ArrayList
    foreach ($outer in @($Response)) {
        foreach ($inner in $outer) { if ($null -ne $inner) { [void]$items.Add($inner) } }
    }
    return ,$items.ToArray()
}

function Get-ByName {
    param($Items, [string]$Name)
    $Items | Where-Object { $_.name -ieq $Name } | Select-Object -First 1
}

function Get-StorageDomain { Get-ByName (Expand-ApiList (Invoke-CohesityApi -Path 'viewBoxes')) $StorageDomainName }

function Get-SourceNode {
    # The registered physical source for $JumpServer (flattened search of the source tree).
    $roots = Expand-ApiList (Invoke-CohesityApi -Path 'protectionSources?environments=kPhysical')
    $out = New-Object System.Collections.ArrayList
    $walk = $null
    $walk = {
        param($node)
        [void]$out.Add($node)
        foreach ($child in @($node.nodes)) { if ($child) { & $walk $child } }
    }
    foreach ($root in $roots) { & $walk $root }
    $out | Where-Object { $_.protectionSource.name -ieq $JumpServer } | Select-Object -First 1
}

function Get-JobGroup {
    Get-ByName @((Invoke-CohesityApi -V2 -Path 'data-protect/protection-groups').protectionGroups) $JobName
}

function Test-LocalAdmin {
    $members = @(net localgroup Administrators 2>$null | ForEach-Object { $_.Trim() })
    $members -contains $LocalAdmin
}

function Save-ClusterFile {
    param([string]$Path, [string]$OutFile)
    $dir = Split-Path $OutFile -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Invoke-WebRequest -UseBasicParsing -Uri "https://$ClusterVip/irisservices/api/v1/public/$Path" `
        -Headers @{ Authorization = "Bearer $(Get-CohesityToken)" } -OutFile $OutFile -TimeoutSec 900
}

# --------------------------------------------------------------------------
# MAIN
# --------------------------------------------------------------------------
function Invoke-LabDeployment {
    try {
        Write-Log 'Starting Cohesity PT Challenge jump host deployment'

        # ---- 1. Local administrator ----------------------------------------------
        Invoke-Step -Name "Add $LocalAdmin to the local Administrators group" -Verify {
            Test-LocalAdmin
        } -Action {
            Add-LocalGroupMember -Group 'Administrators' -Member $LocalAdmin
        } -TimeoutSec 30 -IntervalSec 3

        # ---- 2. Wait for the cluster ----------------------------------------------
        Invoke-Step -Name "Wait for Cohesity cluster services to sync on $ClusterVip" -Verify {
            (Invoke-CohesityApi -Path '/nexus/cluster/status').isServiceStateSynced -eq $true
        } -Action { } -TimeoutSec 3600 -IntervalSec 10 -MaxAttempts 1

        # ---- 3. Windows agent -------------------------------------------------------
        Invoke-Step -Name "Install Cohesity agent on $JumpServer" -Verify {
            $svc = Invoke-Command -ComputerName $JumpServer -ScriptBlock {
                Get-Service -Name 'CohesityAgent' -ErrorAction SilentlyContinue
            }
            [bool]($svc -and $svc.Status -eq 'Running')
        } -Action {
            $version   = ((Invoke-CohesityApi -Path 'cluster').clusterSoftwareVersion).Split('_')[0]
            $agentFile = "Cohesity_Agent_${version}_Win_x64_Installer.exe"
            $local     = Join-Path 'C:\Packages' $agentFile
            Save-ClusterFile -Path 'physicalAgents/download?hostType=kWindows' -OutFile $local
            Copy-Item $local "\\$JumpServer\c$\Windows\Temp" -Force
            $null = Invoke-Command -ComputerName $JumpServer -ArgumentList (Join-Path 'C:\Windows\Temp' $agentFile) -ScriptBlock {
                param($remoteFilePath)
                $svc = Get-Service -Name 'CohesityAgent' -ErrorAction SilentlyContinue
                if (-not $svc) {
                    ([WMICLASS]"\\localhost\ROOT\CIMV2:win32_process").Create("$remoteFilePath /type=allcbt /verysilent /supressmsgboxes /norestart")
                    if (-not (Get-NetFirewallRule -DisplayName 'Cohesity Agent' -ErrorAction SilentlyContinue)) {
                        New-NetFirewallRule -DisplayName 'Cohesity Agent' -Profile 'Domain' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 50051
                    }
                }
                elseif ($svc.Status -ne 'Running') { Start-Service -Name 'CohesityAgent' }
            }
        } -TimeoutSec 600 -IntervalSec 10

        # ---- 4. Register the physical source -------------------------------------------
        Invoke-Step -Name "Register physical source $JumpServer" -Verify {
            [bool](Get-SourceNode)
        } -Action {
            $body = @{ environment = 'kPhysical'; endpoint = $JumpServer; hostType = 'kWindows'; physicalType = 'kHost' }
            Invoke-CohesityApi -Path 'protectionSources/register' -Method Post -Body $body | Out-Null
        } -TimeoutSec 120

        Invoke-Step -Name "Wait for $JumpServer to finish authenticating" -Verify {
            $node = Get-SourceNode
            [bool]($node -and $node.registrationInfo.authenticationStatus -eq 'kFinished' -and -not $node.registrationInfo.refreshErrorMessage)
        } -Action { } -TimeoutSec 300 -IntervalSec 10 -MaxAttempts 1

        # ---- 5. File-based protection group -----------------------------------------------
        Invoke-Step -Name "Create protection group $JobName" -Verify {
            [bool](Get-JobGroup)
        } -Action {
            $policy = @((Invoke-CohesityApi -V2 -Path 'data-protect/policies').policies) | Where-Object { $_.name -eq $PolicyName } | Select-Object -First 1
            $sd     = Get-StorageDomain
            $node   = Get-SourceNode
            if (-not $policy) { throw "Policy '$PolicyName' not found" }
            if (-not $sd)     { throw "Storage domain '$StorageDomainName' not found" }
            if (-not $node)   { throw "Physical source '$JumpServer' is not registered" }

            $group = @{
                id              = $null
                name            = $JobName
                policyId        = $policy.id
                priority        = 'kMedium'
                storageDomainId = $sd.id
                description     = ''
                startTime       = @{ hour = 20; minute = 0; timeZone = $TimeZone }
                alertPolicy     = @{ backupRunStatus = @('kFailure'); alertTargets = @() }
                sla             = @(
                    @{ backupRunType = 'kIncremental'; slaMinutes = 60 },
                    @{ backupRunType = 'kFull';        slaMinutes = 120 }
                )
                qosPolicy        = 'kBackupHDD'
                abortInBlackouts = $false
                isActive         = $true
                isPaused         = $false
                environment      = 'kPhysical'
                permissions      = @()
                missingEntities  = $null
                physicalParams   = @{
                    protectionType           = 'kFile'
                    fileProtectionTypeParams = @{
                        objects = @(
                            @{
                                id                                   = $node.protectionSource.id
                                name                                 = $node.protectionSource.name
                                filePaths                            = @(@{ includedPath = $IncludePath; skipNestedVolumes = $false; excludedPaths = @() })
                                usesPathLevelSkipNestedVolumeSetting = $true
                                nestedVolumeTypesToSkip              = $null
                                followNasSymlinkTarget               = $false
                            }
                        )
                        indexingPolicy = @{
                            enableIndexing = $true
                            includePaths   = @('/')
                            excludePaths   = @('/$Recycle.Bin', '/Windows', '/Program Files', '/Program Files (x86)', '/ProgramData',
                                               '/System Volume Information', '/Users/*/AppData', '/Recovery', '/var', '/usr', '/sys',
                                               '/proc', '/lib', '/grub', '/grub2', '/opt/splunk', '/splunk')
                        }
                        performSourceSideDeduplication = $false
                        dedupExclusionSourceIds        = $null
                        globalExcludePaths             = $null
                    }
                }
            }
            Invoke-CohesityApi -V2 -Path 'data-protect/protection-groups' -Method Post -Body $group | Out-Null
        } -TimeoutSec 60

        Write-Log 'ALL STEPS COMPLETED AND VERIFIED'
        exit 0
    }
    catch {
        Write-Log "FAILED: $($_.Exception.Message)" 'ERROR'
        exit 1
    }
}

Invoke-LabDeployment
