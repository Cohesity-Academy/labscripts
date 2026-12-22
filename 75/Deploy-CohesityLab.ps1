#Requires -Version 5.1
<#
.SYNOPSIS
    Single-script setup for the Cohesity DSA660 lab (Windows PowerShell 5.1,
    run via Azure RunPowerShellScript).

.DESCRIPTION
    Each step is verified before the next one starts. The script stops with
    exit code 1 on the first step that cannot be verified.

      1. Create the SQL_Admin AD user
      2. Wait for Cohesity clusters A and B to finish starting services
      3. Look up the storage domains on both clusters
      4. Register A on B and B on A for replication
      5. Create the Azure Cool Blob external target on cluster A
      6. Build the digital jump bag folder (script embedded at the bottom)

    All cluster work uses the Cohesity REST API directly. No helper files are
    written and no PowerShell modules are installed.

    Log: C:\output.txt (override with -OutputFile). Secrets are masked.

.EXAMPLE
    .\Deploy-CohesityLab.ps1 `
        -CoolStorageName      "@lab.CloudResourceTemplate(1_CoolHotBlob).Outputs[CoolStorageName]" `
        -CoolStorageKey       "@lab.CloudResourceTemplate(1_CoolHotBlob).Outputs[CoolStorageKey]" `
        -FunctionAppName      "@lab.CloudResourceTemplate(_cloudfunction).Outputs[functionAppName]" `
        -FunctionAppMasterKey "@lab.CloudResourceTemplate(_cloudfunction).Outputs[functionAppMasterKey]"
#>
[CmdletBinding()]
param(
    # ---- Lab template outputs (the @lab.CloudResourceTemplate(...) tokens) ----
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CoolStorageName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CoolStorageKey,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FunctionAppName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FunctionAppMasterKey,

    # ---- Passwords / credentials ----
    [string]$ClusterUsername  = 'admin',
    [string]$ClusterPassword  = 'cohesity123',
    [string]$ClusterDomain    = 'LOCAL',
    [string]$SqlAdminPassword = 'cohesity123',

    # ---- Cluster addressing ----
    [string]$ClusterAVip    = 'cohesity-a.cohesitylabs.az',
    [string]$ClusterBVip    = 'cohesity-b.cohesitylabs.az',
    [string]$ClusterAReplIp = '192.168.1.100',   # IP B uses to reach A
    [string]$ClusterBReplIp = '192.168.1.101',   # IP A uses to reach B

    # ---- Cohesity objects ----
    [string]$StorageDomainName        = 'sd-idd-ic',
    [string]$DefaultStorageDomainName = 'DefaultStorageDomain',
    [string]$TargetName               = 'Az-Cool-Blob-Archive',
    [string]$BucketName               = 'cohesitystorage',
    [string]$TierType                 = 'AzureCoolBlob',

    [string]$SqlAdminSam = 'SQL_Admin',
    [string]$OutputFile  = 'C:\output.txt'
)

$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------
# Plumbing: TLS, self-signed certificates, logging, step runner
# --------------------------------------------------------------------------
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# The lab clusters use self-signed certificates; PS 5.1 has no -SkipCertificateCheck.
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

$script:Secrets = @($ClusterPassword, $SqlAdminPassword, $CoolStorageKey, $FunctionAppMasterKey) |
    Where-Object { $_ }

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    foreach ($s in $script:Secrets) { $Message = $Message.Replace($s, '********') }
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Output $line
    $line | Out-File -FilePath $OutputFile -Append -Encoding utf8
}

function Invoke-Step {
    <#  Runs $Action, then polls $Verify until it returns $true or the timeout expires.
        If $Verify is already true beforehand the step is skipped (safe to re-run).
        Throws if the step cannot be verified.                                      #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][scriptblock]$Verify,
        [int]$TimeoutSec  = 120,
        [int]$IntervalSec = 5
    )
    Write-Log "STEP: $Name"

    $already = $false
    try { $already = [bool](& $Verify) } catch { }
    if ($already) { Write-Log '  already complete - skipping'; return }

    & $Action

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastErr  = $null
    do {
        try   { if ([bool](& $Verify)) { Write-Log '  verified'; return } }
        catch { $lastErr = $_.Exception.Message }
        Start-Sleep -Seconds $IntervalSec
    } while ((Get-Date) -lt $deadline)

    $detail = if ($lastErr) { " Last verify error: $lastErr" } else { '' }
    throw "Step '$Name' could not be verified within $TimeoutSec seconds.$detail"
}

# --------------------------------------------------------------------------
# Cohesity REST helpers
# --------------------------------------------------------------------------
$script:TokenCache = @{}

function Get-CohesityToken {
    param([Parameter(Mandatory)][string]$Vip)
    $cached = $script:TokenCache[$Vip]
    if ($cached -and ((Get-Date) - $cached.Time).TotalMinutes -lt 10) { return $cached.Token }

    $body = @{ username = $ClusterUsername; password = $ClusterPassword; domain = $ClusterDomain } |
        ConvertTo-Json
    $r = Invoke-RestMethod -Method Post -Uri "https://$Vip/irisservices/api/v1/public/accessTokens" `
        -ContentType 'application/json' -Body $body -TimeoutSec 30
    if (-not $r.accessToken) { throw "No access token returned from $Vip" }
    $script:TokenCache[$Vip] = @{ Token = $r.accessToken; Time = Get-Date }
    return $r.accessToken
}

function Invoke-CohesityApi {
    <#  URL rules:
          -V2                 -> https://<vip>/v2/<Path>
          Path starting '/'   -> https://<vip>/irisservices/api/v1<Path>   (e.g. /nexus/cluster/status)
          anything else       -> https://<vip>/irisservices/api/v1/public/<Path>   #>
    param(
        [Parameter(Mandatory)][string]$Vip,
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('Get', 'Post')][string]$Method = 'Get',
        $Body,
        [switch]$V2
    )
    $headers = @{ Authorization = "Bearer $(Get-CohesityToken -Vip $Vip)" }
    if ($V2)                       { $uri = "https://$Vip/v2/$Path" }
    elseif ($Path.StartsWith('/')) { $uri = "https://$Vip/irisservices/api/v1$Path" }
    else                           { $uri = "https://$Vip/irisservices/api/v1/public/$Path" }

    try {
        if ($null -ne $Body) {
            return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers `
                -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 10) -TimeoutSec 120
        }
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -TimeoutSec 120
    }
    catch {
        # PS 5.1 puts the server's response body in ErrorDetails.Message
        $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { '' }
        throw "Cohesity API $Method $Path on $Vip failed: $($_.Exception.Message) $detail"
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

function Get-StorageDomain {
    param([string]$Vip, [string]$Name)
    $all = Expand-ApiList (Invoke-CohesityApi -Vip $Vip -Path 'viewBoxes')
    $all | Where-Object { $_.name -eq $Name } | Select-Object -First 1
}

function Get-RemoteClusterByIp {
    param([string]$Vip, [string]$RemoteIp)
    $all = Expand-ApiList (Invoke-CohesityApi -Vip $Vip -Path 'remoteClusters')
    $all | Where-Object { @($_.remoteIps) -contains $RemoteIp } | Select-Object -First 1
}

function Get-ExternalTargetNames {
    param([string]$Vip)
    $r = Invoke-CohesityApi -Vip $Vip -Path 'data-protect/external-targets' -V2
    $list = if ($r.PSObject.Properties['externalTargets']) { $r.externalTargets } else { $r }
    (Expand-ApiList $list) | ForEach-Object { $_.name }
}

function Register-RemoteCluster {
    param(
        [string]$LocalVip,         # cluster we log in to and register FROM
        [string]$RemoteIp,         # cluster being registered
        [object[]]$LocalDomains,   # storage domains on the local cluster
        [object[]]$RemoteDomains   # matching storage domains on the remote cluster
    )
    $pairs = @()
    for ($i = 0; $i -lt $LocalDomains.Count; $i++) {
        $pairs += @{
            localViewBoxId    = $LocalDomains[$i].id
            localViewBoxName  = $LocalDomains[$i].name
            remoteViewBoxId   = $RemoteDomains[$i].id
            remoteViewBoxName = $RemoteDomains[$i].name
        }
    }
    $body = @{
        remoteIps           = @($RemoteIp)
        userName            = $ClusterUsername
        password            = $ClusterPassword
        purposeReplication  = $true
        purposeRemoteAccess = $true
        compressionEnabled  = $false
        viewBoxPairInfo     = $pairs
    }
    Invoke-CohesityApi -Vip $LocalVip -Path 'remoteClusters' -Method Post -Body $body | Out-Null
}

# --------------------------------------------------------------------------
# MAIN (a function so the embedded script at the bottom is defined before it runs)
# --------------------------------------------------------------------------
function Invoke-LabDeployment {
    try {
        Write-Log 'Starting Cohesity lab deployment'

        # ---- 1. AD user ------------------------------------------------------
        Invoke-Step -Name "Create AD user $SqlAdminSam" -Verify {
            Import-Module ActiveDirectory -ErrorAction Stop
            $u = Get-ADUser -Filter "SamAccountName -eq '$SqlAdminSam'" -ErrorAction Stop
            [bool]($u -and $u.Enabled)
        } -Action {
            Import-Module ActiveDirectory -ErrorAction Stop
            $secure = ConvertTo-SecureString $SqlAdminPassword -AsPlainText -Force
            New-ADUser -Name 'SQL Admin' -GivenName 'SQL' -Surname 'Admin' `
                -SamAccountName $SqlAdminSam -AccountPassword $secure -Enabled $true `
                -PasswordNeverExpires $true
        } -TimeoutSec 60

        # ---- 2. Wait for clusters ---------------------------------------------
        foreach ($vip in $ClusterAVip, $ClusterBVip) {
            Invoke-Step -Name "Wait for Cohesity cluster services to sync on $vip" -Verify {
                (Invoke-CohesityApi -Vip $vip -Path '/nexus/cluster/status').isServiceStateSynced -eq $true
            } -Action { } -TimeoutSec 3600 -IntervalSec 10
        }

        # ---- 3. Storage domains -----------------------------------------------
        Write-Log 'STEP: Look up storage domains on both clusters'
        $sdA        = Get-StorageDomain -Vip $ClusterAVip -Name $StorageDomainName
        $sdADefault = Get-StorageDomain -Vip $ClusterAVip -Name $DefaultStorageDomainName
        $sdB        = Get-StorageDomain -Vip $ClusterBVip -Name $StorageDomainName
        $sdBDefault = Get-StorageDomain -Vip $ClusterBVip -Name $DefaultStorageDomainName
        foreach ($d in @(
                @('A', $StorageDomainName, $sdA), @('A', $DefaultStorageDomainName, $sdADefault),
                @('B', $StorageDomainName, $sdB), @('B', $DefaultStorageDomainName, $sdBDefault))) {
            $sd = $d[2]
            if (-not $sd)                                   { throw "Storage domain '$($d[1])' not found on cluster $($d[0])" }
            if (@($sd).Count -ne 1 -or $sd.id -is [array])  { throw "Storage domain lookup for '$($d[1])' on cluster $($d[0]) returned an unexpected result" }
        }
        Write-Log "  verified - A: $($sdA.name)=$($sdA.id), $($sdADefault.name)=$($sdADefault.id); B: $($sdB.name)=$($sdB.id), $($sdBDefault.name)=$($sdBDefault.id)"

        # ---- 4. Replication ---------------------------------------------------
        Invoke-Step -Name "Register cluster A ($ClusterAReplIp) on cluster B" -Verify {
            $rc = Get-RemoteClusterByIp -Vip $ClusterBVip -RemoteIp $ClusterAReplIp
            [bool]($rc -and @($rc.viewBoxPairInfo).Count -ge 2)
        } -Action {
            Register-RemoteCluster -LocalVip $ClusterBVip -RemoteIp $ClusterAReplIp `
                -LocalDomains @($sdB, $sdBDefault) -RemoteDomains @($sdA, $sdADefault)
        } -TimeoutSec 180

        Invoke-Step -Name "Register cluster B ($ClusterBReplIp) on cluster A" -Verify {
            $rc = Get-RemoteClusterByIp -Vip $ClusterAVip -RemoteIp $ClusterBReplIp
            [bool]($rc -and @($rc.viewBoxPairInfo).Count -ge 2)
        } -Action {
            Register-RemoteCluster -LocalVip $ClusterAVip -RemoteIp $ClusterBReplIp `
                -LocalDomains @($sdA, $sdADefault) -RemoteDomains @($sdB, $sdBDefault)
        } -TimeoutSec 180

        # ---- 5. Azure Cool Blob external target on cluster A ------------------
        Invoke-Step -Name "Create external target $TargetName" -Verify {
            (Get-ExternalTargetNames -Vip $ClusterAVip) -contains $TargetName
        } -Action {
            $target = @{
                name             = $TargetName
                purposeType      = 'Archival'
                compression      = 'Low'
                enableObjectLock = $false
                archivalParams   = @{
                    storageType = 'Azure'
                    encryption  = @{
                        encryptionLevel          = 'Strong'
                        kmsServerId              = 0
                        enableAdditionalSecurity = $false
                    }
                    azureParams = @{
                        storageClass       = $TierType
                        containerName      = $BucketName
                        storageAccountName = $CoolStorageName
                        storageAccessKey   = $CoolStorageKey
                        coolBlobParams     = @{
                            category                 = 'AzureStandard'
                            functionAppName          = $FunctionAppName
                            functionAppDeploymentKey = $FunctionAppMasterKey
                        }
                        isForeverIncrementalArchivalEnabled = $true
                        isIncrementalArchivalEnabled        = $false
                        sourceSideDeduplication             = $true
                    }
                }
            }
            Invoke-CohesityApi -Vip $ClusterAVip -Path 'data-protect/external-targets' -Method Post -Body $target -V2 | Out-Null
        } -TimeoutSec 300 -IntervalSec 10

        # ---- 6. Jump bag folder -----------------------------------------------
        # Creates C:\Digital-JumpBag: 12 random-data files of known size (MB) plus text files.
        $jumpbagRoot  = 'C:\Digital-JumpBag'
        $jumpbagFiles = [ordered]@{
            '01_Golden_Images_and_ISOs\Windows_Server_2025_Golden.iso' = 450
            '01_Golden_Images_and_ISOs\VMware_ESXi_Golden.iso'         = 600
            '01_Golden_Images_and_ISOs\Linux_Recovery_Image.iso'       = 350
            '02_Application_Installers\ERP_Server_Installer.zip'        = 125
            '02_Application_Installers\CRM_Platform_Installer.zip'      = 210
            '03_Security_Tools\Malware_Scanner_Toolkit.zip'             = 275
            '03_Security_Tools\IOC_Collection_Scripts.zip'              = 40
            '03_Security_Tools\Vulnerability_Scanner.iso'               = 800
            '05_Dial_Tone_Apps\Emergency_Email_Server.ova'              = 750
            '05_Dial_Tone_Apps\Backup_DNS_Appliance.ova'                = 400
            '05_Dial_Tone_Apps\Temporary_IAM_Service.zip'               = 140
            '05_Dial_Tone_Apps\Secure_Messaging_Server.zip'             = 190
        }
        Invoke-Step -Name 'Build digital jump bag folder' -Verify {
            $ok = Test-Path (Join-Path $jumpbagRoot 'README.txt')
            foreach ($rel in $jumpbagFiles.Keys) {
                $p = Join-Path $jumpbagRoot $rel
                if (-not (Test-Path $p) -or (Get-Item $p).Length -ne ([int64]$jumpbagFiles[$rel] * 1MB)) { $ok = $false }
            }
            $ok
        } -Action {
            & ([scriptblock]::Create($script:JumpBagScript)) *>&1 | ForEach-Object { Write-Log "  jumpbag: $_" }
        } -TimeoutSec 60 -IntervalSec 5

        Write-Log 'ALL STEPS COMPLETED AND VERIFIED'
        exit 0
    }
    catch {
        Write-Log "FAILED: $($_.Exception.Message)" 'ERROR'
        exit 1
    }
}

# ==========================================================================
# EMBEDDED: setup-jumpbag-folder.ps1 (Cohesity-Academy/labscripts, DSA660) - verbatim.
# Run from memory in step 6; nothing is written to disk.
# ==========================================================================
$script:JumpBagScript = @'
# ============================================================
# Digital Jump Bag Builder
# Creates a folder structure of FAKE placeholder assets for a
# Minimum Viable Response Capability (MVRC) jump bag.
# All ISOs/ZIPs/OVAs are randomly-generated dummy data, not real
# software. Hashes in the validation CSV are placeholders only.
# ============================================================

$targetDrive = "c:"
$root = "$targetDrive\Digital-JumpBag"

# ------------------------------------------------------------
# Preflight: confirm the S: volume actually exists/is mapped
# ------------------------------------------------------------
if (-not (Test-Path "$targetDrive\")) {
 throw "Drive $targetDrive is not available. Make sure the S: volume is mounted/mapped before running this script. Aborting."
}

$folders = @(
 "01_Golden_Images_and_ISOs",
 "02_Application_Installers",
 "03_Security_Tools",
 "04_Documentation_and_Playbooks",
 "05_Dial_Tone_Apps"
)

# ------------------------------------------------------------
# Preflight: estimate total size and check free disk space
# ------------------------------------------------------------
$plannedFilesMB = @(450, 600, 350, 125, 210, 275, 40, 800, 750, 400, 140, 190)
$totalMB = ($plannedFilesMB | Measure-Object -Sum).Sum
$totalGB = [math]::Round($totalMB / 1024, 2)

$drive = Get-PSDrive -Name $targetDrive.TrimEnd(":")
$freeMB = [math]::Round($drive.Free / 1MB, 0)

Write-Host "This script will write approximately $totalMB MB (~$totalGB GB) of fake data to $targetDrive"
Write-Host "Free space on drive $targetDrive`: $freeMB MB"

if ($freeMB -lt ($totalMB * 1.1)) {
 throw "Not enough free disk space. Need at least $([math]::Ceiling($totalMB * 1.1)) MB, but only $freeMB MB is available. Aborting."
}

foreach ($folder in $folders) {
 New-Item -ItemType Directory -Path "$root\$folder" -Force | Out-Null
}

####################################################
# Helper Function
####################################################

function New-FakeFile {
 param (
 [Parameter(Mandatory = $true)]
 [string]$Path,

 [Parameter(Mandatory = $true)]
 [ValidateRange(1, [int]::MaxValue)]
 [int64]$SizeMB
 )

 # Single Random instance reused across the whole write, so we
 # don't risk clock-seeded collisions producing identical bytes
 # across chunks (a real risk when instantiating Random in a loop).
 $rng = [System.Random]::new()
 $bytes = New-Object byte[] (1024 * 1024)
 $stream = $null

 try {
 $stream = [System.IO.File]::Create($Path)
 for ($i = 0; $i -lt $SizeMB; $i++) {
 $rng.NextBytes($bytes)
 $stream.Write($bytes, 0, $bytes.Length)
 }
 }
 finally {
 if ($stream) { $stream.Close() }
 }
}

####################################################
# Golden Images
####################################################

New-FakeFile "$root\01_Golden_Images_and_ISOs\Windows_Server_2025_Golden.iso" 450
New-FakeFile "$root\01_Golden_Images_and_ISOs\VMware_ESXi_Golden.iso" 600
New-FakeFile "$root\01_Golden_Images_and_ISOs\Linux_Recovery_Image.iso" 350

# NOTE: Hash values below are PLACEHOLDERS for demo purposes only.
# They are not real SHA256 hashes of the generated files.
@"
Image Name,Version,Validation Date,SHA256
Windows Server 2025,25.1,2026-08-15,A73B...
VMware ESXi,8.0U2,2026-08-15,D92F...
Ubuntu Recovery,24.04,2026-08-15,E11A...
"@ | Out-File "$root\01_Golden_Images_and_ISOs\Image_Validation_Hashes.csv" -Encoding utf8

####################################################
# Application Installers
####################################################

New-FakeFile "$root\02_Application_Installers\ERP_Server_Installer.zip" 125
New-FakeFile "$root\02_Application_Installers\CRM_Platform_Installer.zip" 210

@"
{
 "Domain":"corp.contoso.local",
 "IdentityProvider":"Active Directory",
 "OU":"ServiceAccounts"
}
"@ | Out-File "$root\02_Application_Installers\Identity_Service_Config.json" -Encoding utf8

@"
<dns-config>
 <primary>10.20.0.10</primary>
 <secondary>10.20.0.11</secondary>
</dns-config>
"@ | Out-File "$root\02_Application_Installers\DNS_Server_Config.xml" -Encoding utf8

####################################################
# Security Tools
####################################################

New-FakeFile "$root\03_Security_Tools\Malware_Scanner_Toolkit.zip" 275
New-FakeFile "$root\03_Security_Tools\IOC_Collection_Scripts.zip" 40
New-FakeFile "$root\03_Security_Tools\Vulnerability_Scanner.iso" 800

@"
Toolkit Inventory
=================

EDR Validation Utility
YARA Scanner
Memory Analysis Toolkit
Offline Antivirus Engine
Patch Validation Scripts
"@ | Out-File "$root\03_Security_Tools\Security_Toolkit_Readme.txt" -Encoding utf8

####################################################
# Documentation & Playbooks
####################################################

@"
INCIDENT RESPONSE PLAYBOOK

1. Activate Cyber Response Team
2. Validate Scope
3. Establish Clean Room
4. Build MVRC
5. Restore Critical Services
6. Begin Forensics Investigation
"@ | Out-File "$root\04_Documentation_and_Playbooks\Incident_Response_Playbook.txt" -Encoding utf8

@"
Network Diagram Summary

Primary DC
192.168.10.0/24

Recovery Network
10.55.0.0/24

Firewall Gateways
FW-01
FW-02
"@ | Out-File "$root\04_Documentation_and_Playbooks\Network_Diagram.txt" -Encoding utf8

# Saved as .txt (not .doc) since the content is plain text, not a
# real Word binary/OOXML file. Ask if you'd like an actual .docx.
@"
AD Recovery Guide

Step 1: Build isolated domain controllers.
Step 2: Validate backup media.
Step 3: Restore critical identities.
"@ | Out-File "$root\04_Documentation_and_Playbooks\AD_Recovery_Guide.txt" -Encoding utf8

@"
Name,Role,Phone
Sarah Nguyen,CISO,555-1000
Michael Torres,Infrastructure Director,555-1001
Chris Miller,Security Lead,555-1002
"@ | Out-File "$root\04_Documentation_and_Playbooks\Emergency_Contacts.csv" -Encoding utf8

####################################################
# Dial Tone Apps
####################################################

New-FakeFile "$root\05_Dial_Tone_Apps\Emergency_Email_Server.ova" 750
New-FakeFile "$root\05_Dial_Tone_Apps\Backup_DNS_Appliance.ova" 400
New-FakeFile "$root\05_Dial_Tone_Apps\Temporary_IAM_Service.zip" 140
New-FakeFile "$root\05_Dial_Tone_Apps\Secure_Messaging_Server.zip" 190

####################################################
# Summary File
####################################################

@"
DIGITAL JUMP BAG

Purpose:
Provide validated resources needed to establish
a Minimum Viable Response Capability (MVRC)
during a cyber incident.

Contents:
- Golden Images
- Application Installers
- Security Tooling
- Documentation
- Dial Tone Services

NOTE: This bag was generated with placeholder/fake data
for demonstration or testing purposes.
"@ | Out-File "$root\README.txt" -Encoding utf8

Write-Host "Digital Jump Bag created successfully at $root ($totalGB GB of fake data)."
'@

Invoke-LabDeployment
