#Requires -Version 5.1
<#
.SYNOPSIS
    Single-script setup for the Cohesity PT Challenge lab (Windows PowerShell 5.1,
    run via Azure RunPowerShellScript on ad-server-1).

.DESCRIPTION
    Pure Cohesity REST API: no Cohesity.PowerShell module and no cohesity-api.ps1.
    Every step is verified before the next one starts and is retried on failure.
    The script stops with exit code 1 when a step still fails after its retries.

      1.  DNS A records for the ESXi hosts and vCenters
      2.  Wait for the cluster to finish starting services
      3.  Install the Cohesity Linux agent on the NFS server (Posh-SSH)
      4.  Install or upgrade the Cohesity Windows agent on the AD server (major.minor checked against the cluster version)
      5.  Create the datasecurity and security users, set Bronze policy retries to 0
          (as datasecurity), create the Domain Admins group
      6.  Register vCenter, the Windows server, the SMB share and the NFS share
      7.  Upgrade any upgradable agents
      8.  Create the VMware, Windows volume, NFS and SMB protection jobs
      9.  Start the jobs and wait for NFS-NAS to succeed
      10. Remove the nfs-server-1 PTR and A DNS records (the challenge)

    Log: C:\output.txt (override with -OutputFile). Secrets are masked.

.EXAMPLE
    .\PTChallenge_AD.ps1
#>
[CmdletBinding()]
param(
    # ---- Cluster ----
    [string]$ClusterVip      = 'cohesity-a.cohesitylabs.az',
    [string]$ClusterUsername = 'admin',
    [string]$ClusterPassword = 'cohesity123',
    [string]$ClusterDomain   = 'LOCAL',

    # ---- Users created on the cluster ----
    [string]$DataSecurityPassword = 'cohesity123',

    # ---- vCenter ----
    [string]$VcenterHost     = 'vcsa.cohesitylabs.az',
    [string]$VcenterUser     = 'administrator@vsphere.local',
    [string]$VcenterPassword = 'Cohesity123!',

    # ---- Protected servers ----
    [string]$WindowsServer = 'ad-server-1.cohesitylabs.az',
    [string]$LinuxServer   = 'nfs-server-1.cohesitylabs.az',
    [string]$LinuxUser     = 'coh-student',
    [string]$LinuxPassword = 'cohesity123',
    [string]$SmbUser       = 'Cohesitylabs\ren',
    [string]$SmbPassword   = 'cohesity123',

    # ---- Cohesity objects ----
    [string]$StorageDomainName = 'sd-idd-ic',
    [string]$PolicyName        = 'Bronze',
    [string]$TimeZone          = 'America/Los_Angeles',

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

$script:Secrets = @($ClusterPassword, $DataSecurityPassword, $VcenterPassword, $LinuxPassword, $SmbPassword) |
    Where-Object { $_ } | Sort-Object -Unique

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
        Throws when every attempt has failed (or only warns with -Optional).            #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][scriptblock]$Verify,
        [int]$TimeoutSec    = 120,
        [int]$IntervalSec   = 5,
        [int]$MaxAttempts   = 3,
        [int]$RetryDelaySec = 15,
        [switch]$Optional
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
            catch {
                if ($_.Exception.Message -ne $lastErr) { Write-Log "  check error: $($_.Exception.Message)" 'WARN' }
                $lastErr = $_.Exception.Message
            }
            Start-Sleep -Seconds $IntervalSec
        } while ((Get-Date) -lt $deadline)
        Write-Log "  not verified within $TimeoutSec seconds" 'WARN'
    }

    $detail = if ($lastErr) { " Last error: $lastErr" } else { '' }
    if ($Optional) { Write-Log "  step '$Name' not confirmed after $MaxAttempts attempt(s); continuing.$detail" 'WARN'; return }
    throw "Step '$Name' failed after $MaxAttempts attempt(s).$detail"
}

# --------------------------------------------------------------------------
# Cohesity REST helpers
# --------------------------------------------------------------------------
$script:TokenCache = @{}

function Get-CohesityToken {
    param(
        [string]$User   = $ClusterUsername,
        [string]$Pass   = $ClusterPassword,
        [string]$Domain = $ClusterDomain
    )
    $key = "$Domain|$User"
    $cached = $script:TokenCache[$key]
    if ($cached -and ((Get-Date) - $cached.Time).TotalMinutes -lt 10) { return $cached.Token }

    $body = @{ username = $User; password = $Pass; domain = $Domain } | ConvertTo-Json
    $r = Invoke-RestMethod -Method Post -Uri "https://$ClusterVip/irisservices/api/v1/public/accessTokens" `
        -ContentType 'application/json' -Body $body -TimeoutSec 30
    if (-not $r.accessToken) { throw "No access token returned for $User" }
    $script:TokenCache[$key] = @{ Token = $r.accessToken; Time = Get-Date }
    return $r.accessToken
}

function Invoke-CohesityApi {
    <#  URL rules:
          -V2                 -> https://<vip>/v2/<Path>
          Path starting '/'   -> https://<vip>/irisservices/api/v1<Path>   (e.g. /nexus/cluster/status)
          anything else       -> https://<vip>/irisservices/api/v1/public/<Path>
        -User/-Pass authenticate as a different local user (default: the cluster admin). #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('Get', 'Post', 'Put')][string]$Method = 'Get',
        $Body,
        [switch]$V2,
        [string]$User,
        [string]$Pass
    )
    $token = if ($User) { Get-CohesityToken -User $User -Pass $Pass } else { Get-CohesityToken }
    $headers = @{ Authorization = "Bearer $token" }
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
        $sent = ''
        if ($null -ne $Body -and $Path -notmatch 'accessTokens|remoteClusters|users|register|external-targets') {
            $json = $Body | ConvertTo-Json -Depth 20 -Compress
            if ($json.Length -gt 1500) { $json = $json.Substring(0, 1500) + '...' }
            $sent = " | request body: $json"
        }
        throw "Cohesity API $Method $Path failed: $($_.Exception.Message) $detail$sent"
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

function Save-ClusterFile {
    param([string]$Path, [string]$OutFile)
    $dir = Split-Path $OutFile -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $headers = @{ Authorization = "Bearer $(Get-CohesityToken)" }
    Invoke-WebRequest -UseBasicParsing -Uri "https://$ClusterVip/irisservices/api/v1/public/$Path" `
        -Headers $headers -OutFile $OutFile -TimeoutSec 900
}

function Get-ClusterVersion {
    ((Invoke-CohesityApi -Path 'cluster').clusterSoftwareVersion).Split('_')[0]
}

# ---- lookups ----
function Get-ByName {
    param($Items, [string]$Name)
    $Items | Where-Object { $_.name -ieq $Name } | Select-Object -First 1
}

function Get-StorageDomain { Get-ByName (Expand-ApiList (Invoke-CohesityApi -Path 'viewBoxes')) $StorageDomainName }
function Get-PolicyV1      { Get-ByName (Expand-ApiList (Invoke-CohesityApi -Path 'protectionPolicies')) $PolicyName }

function Get-SourceNodes {
    # Flattened list of every node (root and children) of a protection source tree.
    param([string]$Environment)
    $roots = Expand-ApiList (Invoke-CohesityApi -Path "protectionSources?environments=$Environment")
    $out = New-Object System.Collections.ArrayList
    $walk = $null
    $walk = {
        param($node)
        [void]$out.Add($node)
        foreach ($child in @($node.nodes)) { if ($child) { & $walk $child } }
    }
    foreach ($root in $roots) { & $walk $root }
    return ,$out.ToArray()
}

function Get-SourceByName {
    param([string]$Environment, [string]$Name)
    Get-SourceNodes $Environment | Where-Object { $_.protectionSource.name -ieq $Name } | Select-Object -First 1
}

function Get-VcenterVms {
    # VMs under the registered vCenter, read from its source tree (the same data the UI shows).
    param([string]$NamePattern = '.')
    $vc = Get-SourceByName 'kVMware' $VcenterHost
    if (-not $vc) { return }
    $out = New-Object System.Collections.ArrayList
    $walk = $null
    $walk = {
        param($n)
        # PS 5.1 can hand back a group of nodes as one wrapped item; unwrap before use.
        foreach ($item in @($n)) {
            if ($null -eq $item) { continue }
            if ($item -is [System.Array]) { & $walk $item; continue }
            if ($null -ne $item.protectionSource) { [void]$out.Add($item) }
            foreach ($c in @($item.nodes)) { if ($null -ne $c) { & $walk $c } }
        }
    }
    & $walk $vc
    $out | Where-Object {
        $type = $_.protectionSource.vmWareProtectionSource.type
        ((-not $type) -or $type -eq 'kVirtualMachine') -and $_.protectionSource.name -match $NamePattern
    }
}

function Get-JobId {
    param([string]$Name)
    $job = Get-ByName (Expand-ApiList (Invoke-CohesityApi -Path 'protectionJobs')) $Name
    if ($job) { return $job.id }
    # protection groups created through the v2 API: id looks like cluster:incarnation:jobId
    $group = Get-ByName @((Invoke-CohesityApi -V2 -Path 'data-protect/protection-groups').protectionGroups) $Name
    if ($group) { return ([string]$group.id).Split(':')[-1] }
    return $null
}

function Get-JobRuns {
    param([string]$Name)
    $id = Get-JobId $Name
    if (-not $id) { return @() }
    Expand-ApiList (Invoke-CohesityApi -Path "protectionRuns?jobId=$id&numRuns=1")
}

# ---- DNS (Windows DNS Server cmdlets, not Cohesity) ----
function Test-DnsA {
    param([string]$Zone, [string]$Name, [string]$Ip)
    $r = Get-DnsServerResourceRecord -ZoneName $Zone -Name $Name -RRType A -ErrorAction SilentlyContinue
    [bool]($r -and (@($r.RecordData.IPv4Address.IPAddressToString) -contains $Ip))
}

# ---- users / groups ----
function Get-ByNameField {
    param($Items, [string]$Field, [string]$Value)
    $Items | Where-Object { $_.$Field -ieq $Value } | Select-Object -First 1
}

function Test-ClusterUser {
    param([string]$Name)
    [bool](Get-ByNameField (Expand-ApiList (Invoke-CohesityApi -Path 'users')) 'username' $Name)
}

function Add-ClusterUser {
    param([string]$Name, [string]$Password, [string[]]$Roles)
    $body = @{
        domain          = 'LOCAL'
        username        = $Name
        password        = $Password
        passwordConfirm = $Password
        roles           = $Roles
        restricted      = $false
    }
    Invoke-CohesityApi -Path 'users' -Method Post -Body $body | Out-Null
}

# ---- sources ----
function Register-NasSource {
    param([string]$MountPath, [ValidateSet(1, 2)][int]$Protocol, [string]$User, [string]$Pass)  # 1 = NFS, 2 = SMB
    $info = @{ endpoint = $MountPath; type = 11 }
    $body = @{
        entity     = @{ type = 11; genericNasEntity = @{ protocol = $Protocol; type = 1; path = $MountPath } }
        entityInfo = $info
    }
    if ($Protocol -eq 2) {
        $domain, $name = if ($User.Contains('\')) { $User.Split('\', 2) } else { '', $User }
        $info.credentials = @{ nasMountCredentials = @{ protocol = 2; username = $name; password = $Pass; domainName = $domain } }
        $body.registeredEntityParams = @{ genericNasParams = @{ skipValidation = $false } }
    }
    Invoke-CohesityApi -Path '/backupsources' -Method Post -Body $body | Out-Null
}

function Get-AllAgents {
    foreach ($node in (Get-SourceNodes 'kPhysical')) {
        foreach ($agent in @($node.protectionSource.physicalProtectionSource.agents)) { if ($agent) { $agent } }
    }
}

# ---- Windows agent version ----
function ConvertTo-AgentVersion {
    # Only the first two numbers matter (major.minor):
    #   cluster "7.5_release-2026..."  -> 7.5
    #   cluster "6.8.1_u3_release-..." -> 6.8
    #   Windows agent "6.800.100.0"    -> 6.8   (the agent reports the minor number x 100)
    param([string]$Text)
    if ($Text -match '^\s*(\d+)(?:\.(\d+))?') {
        $major = [int]$Matches[1]
        $minor = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
        if ($minor -ge 100 -and $minor % 100 -eq 0) { $minor = $minor / 100 }
        return [version]::new($major, $minor)
    }
    return $null
}

function Get-InstalledWindowsAgentVersion {
    Invoke-Command -ComputerName $WindowsServer -ScriptBlock {
        $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        $app = Get-ItemProperty $keys -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like '*Cohesity*Agent*' } | Select-Object -First 1
        if ($app -and $app.DisplayVersion) { return [string]$app.DisplayVersion }
        $svc = Get-CimInstance Win32_Service -Filter "Name='CohesityAgent'" -ErrorAction SilentlyContinue
        if ($svc -and $svc.PathName -match '^"?([^"]+?\.exe)') { return [string](Get-Item $Matches[1]).VersionInfo.ProductVersion }
        return $null
    }
}

function Get-WindowsAgentStatus {
    $svc     = Invoke-Command -ComputerName $WindowsServer -ScriptBlock { Get-Service -Name 'CohesityAgent' -ErrorAction SilentlyContinue }
    $running = [bool]($svc -and $svc.Status -eq 'Running')

    $clusterText   = [string](Invoke-CohesityApi -Path 'cluster').clusterSoftwareVersion
    $installedText = [string](Get-InstalledWindowsAgentVersion)
    $want = ConvertTo-AgentVersion ($clusterText.Split('_')[0])
    $have = ConvertTo-AgentVersion $installedText

    # current = service running and the agent's major.minor is not older than the cluster's
    $current = $running
    if ($running -and $want -and $have) { $current = ($have -ge $want) }

    [pscustomobject]@{
        Running = $running; Installed = $installedText; InstalledParsed = $have
        Cluster = $clusterText; ClusterParsed = $want; Current = $current
    }
}

function Test-WindowsAgentCurrent { (Get-WindowsAgentStatus).Current }

# ---- jobs ----
function New-NasJob {
    param([string]$Name, [string]$MountPath, [switch]$EnableIndexing)
    $policy = Get-PolicyV1
    $sd     = Get-StorageDomain
    $roots  = Expand-ApiList (Invoke-CohesityApi -Path 'protectionSources?environments=kGenericNas')
    $source = Get-SourceByName 'kGenericNas' $MountPath
    if (-not $policy) { throw "Policy '$PolicyName' not found" }
    if (-not $sd)     { throw "Storage domain '$StorageDomainName' not found" }
    if (-not $source) { throw "NAS source '$MountPath' is not registered" }

    $job = @{
        name                             = $Name
        description                      = ''
        environment                      = 'kGenericNas'
        policyId                         = $policy.id
        viewBoxId                        = $sd.id
        parentSourceId                   = $roots[0].protectionSource.id
        sourceIds                        = @($source.protectionSource.id)
        startTime                        = @{ hour = 20; minute = 0 }
        timezone                         = $TimeZone
        incrementalProtectionSlaTimeMins = 60
        fullProtectionSlaTimeMins        = 120
        priority                         = 'kMedium'
        alertingPolicy                   = @('kFailure')
        indexingPolicy                   = @{ disableIndexing = (-not $EnableIndexing); allowPrefixes = @('/') }
        abortInBlackoutPeriod            = $false
        qosType                          = 'kBackupHDD'
        environmentParameters            = @{
            nasParameters = @{
                continueOnError = $true
                filePathFilters = @{ protectFilters = @('/'); excludeFilters = @('/.snapshot') }
            }
        }
        isDirectArchiveEnabled           = $false
    }
    Invoke-CohesityApi -Path 'protectionJobs' -Method Post -Body $job | Out-Null
}

function New-VmwareJob {
    param([string]$Name, [string]$VmNamePattern)
    $policy  = Get-PolicyV1
    $sd      = Get-StorageDomain
    $vcenter = Get-SourceByName 'kVMware' $VcenterHost
    if (-not $policy)  { throw "Policy '$PolicyName' not found" }
    if (-not $sd)      { throw "Storage domain '$StorageDomainName' not found" }
    if (-not $vcenter) { throw "vCenter '$VcenterHost' is not registered" }
    $vcId = $vcenter.protectionSource.id
    $ids  = @(Get-VcenterVms $VmNamePattern | ForEach-Object { @($_.protectionSource.id) | ForEach-Object { [long]$_ } } | Sort-Object -Unique)
    if ($ids.Count -eq 0) { throw "No VMs matching '$VmNamePattern' found" }
    if (@($policy).Count -ne 1) { throw "Expected one policy named '$PolicyName', found $(@($policy).Count)" }
    if (@($sd).Count -ne 1)     { throw "Expected one storage domain named '$StorageDomainName', found $(@($sd).Count)" }
    Write-Log "  job '$Name': policy $($policy.id), storage domain $($sd.id), vCenter source $vcId, VM ids $($ids -join ',')"

    $job = @{
        name           = $Name
        description    = 'Backup vmware vms'
        environment    = 'kVMware'
        policyId       = $policy.id
        viewBoxId      = $sd.id
        parentSourceId = $vcId
        sourceIds      = $ids
        startTime      = @{ hour = 20; minute = 0 }
        timezone       = $TimeZone
        indexingPolicy = @{ disableIndexing = $false; allowPrefixes = @('/') }
    }
    Invoke-CohesityApi -Path 'protectionJobs' -Method Post -Body $job | Out-Null
}

function New-WindowsVolumeGroup {
    param([string]$Name, [string]$Server)
    $policy = @((Invoke-CohesityApi -V2 -Path 'data-protect/policies').policies) | Where-Object { $_.name -eq $PolicyName } | Select-Object -First 1
    $sd     = Get-StorageDomain
    $source = Get-SourceByName 'kPhysical' $Server
    if (-not $policy) { throw "Policy '$PolicyName' not found" }
    if (-not $sd)     { throw "Storage domain '$StorageDomainName' not found" }
    if (-not $source) { throw "Physical source '$Server' is not registered" }

    $group = @{
        policyId        = $policy.id
        startTime       = @{ hour = 20; minute = 0; timeZone = $TimeZone }
        priority        = 'kMedium'
        sla             = @(@{ backupRunType = 'kFull'; slaMinutes = 1440 }, @{ backupRunType = 'kIncremental'; slaMinutes = 1440 })
        qosPolicy       = 'kBackupHDD'
        abortInBlackouts = $false
        storageDomainId = $sd.id
        name            = $Name
        environment     = 'kPhysical'
        isPaused        = $false
        description     = ''
        alertPolicy     = @{ backupRunStatus = @('kFailure'); alertTargets = @() }
        physicalParams  = @{
            protectionType             = 'kVolume'
            volumeProtectionTypeParams = @{
                objects          = @(@{ id = $source.protectionSource.id })
                indexingPolicy   = @{
                    enableIndexing = $true
                    includePaths   = @('/')
                    excludePaths   = @('/$Recycle.Bin', '/Windows', '/Program Files', '/Program Files (x86)', '/ProgramData',
                                       '/System Volume Information', '/Users/*/AppData', '/Recovery', '/var', '/usr', '/sys',
                                       '/proc', '/lib', '/grub', '/grub2', '/opt', '/splunk')
                }
                excludedVssWriters               = @()
                quiesce                          = $false
                continueOnQuiesceFailure         = $false
                performSourceSideDeduplication   = $false
                incrementalBackupAfterRestart    = $true
            }
        }
    }
    Invoke-CohesityApi -V2 -Path 'data-protect/protection-groups' -Method Post -Body $group | Out-Null
}

# ---- Linux agent over SSH (Posh-SSH) ----
function Test-LinuxAgent {
    Import-Module Posh-SSH -ErrorAction Stop
    $cred = New-Object System.Management.Automation.PSCredential($LinuxUser, (ConvertTo-SecureString $LinuxPassword -AsPlainText -Force))
    $ssh  = New-SSHSession -AcceptKey -ComputerName $LinuxServer -Credential $cred -ErrorAction Stop
    try {
        $r = Invoke-SSHCommand -SessionId $ssh.SessionId -Command 'dpkg -s cohesity-agent >/dev/null 2>&1; echo $?'
        return ((($r.Output -join '').Trim()) -eq '0')
    }
    finally { Remove-SSHSession -SessionId $ssh.SessionId | Out-Null }
}

function Install-LinuxAgent {
    Import-Module Posh-SSH -ErrorAction Stop
    $cred      = New-Object System.Management.Automation.PSCredential($LinuxUser, (ConvertTo-SecureString $LinuxPassword -AsPlainText -Force))
    $agentFile = "cohesity-agent_$(Get-ClusterVersion).DEB"
    $local     = Join-Path 'C:\Packages' $agentFile
    $remoteDir = "/home/$LinuxUser"

    Save-ClusterFile -Path 'physicalAgents/download?hostType=kLinux&pkgType=kDEB' -OutFile $local

    $sftp = New-SFTPSession -AcceptKey -ComputerName $LinuxServer -Credential $cred -ErrorAction Stop
    try { Set-SFTPItem -SessionId $sftp.SessionId -Path $local -Destination $remoteDir -Force }
    finally { Remove-SFTPSession -SessionId $sftp.SessionId | Out-Null }

    $ssh = New-SSHSession -AcceptKey -ComputerName $LinuxServer -Credential $cred -ErrorAction Stop
    try {
        $stream = (Get-SSHSession -SessionId $ssh.SessionId).Session.CreateShellStream('xterm', 80, 24, 800, 600, 1024)
        $install = @"
sudo pkill -9 dpkg
sudo rm /var/lib/dpkg/lock
sudo dpkg --configure -a
sleep 3
while ! dpkg -s cohesity-agent >/dev/null 2>&1; do
  echo "Attempting install..."
  sudo dpkg --force-confnew -i $remoteDir/$agentFile
  sleep 10
done
echo "Cohesity Agent is installed successfully."
exit
"@
        $stream.Write("$install`n")

        # keep the session open until the package is installed (closing it would stop the install)
        $deadline = (Get-Date).AddSeconds(300)
        do {
            Start-Sleep -Seconds 10
            $r = Invoke-SSHCommand -SessionId $ssh.SessionId -Command 'dpkg -s cohesity-agent >/dev/null 2>&1; echo $?'
            if ((($r.Output -join '').Trim()) -eq '0') { break }
        } while ((Get-Date) -lt $deadline)
    }
    finally { Remove-SSHSession -SessionId $ssh.SessionId | Out-Null }
}

# --------------------------------------------------------------------------
# MAIN
# --------------------------------------------------------------------------
function Invoke-LabDeployment {
    try {
        Write-Log 'Starting Cohesity PT Challenge deployment'

        $smbPath = "\\$WindowsServer\Home_dir"
        $nfsPath = "${LinuxServer}:/home/mnt/Home_dir"

        # ---- 1. DNS records ---------------------------------------------------
        $zone = 'cohesitylabs.az'
        $dnsRecords = [ordered]@{
            'ESXi-Host1'  = '10.0.122.61'; 'ESXi-Host2'  = '10.0.122.62'; 'VCSA'        = '10.0.122.60'
            'ESXi-Host3'  = '10.0.121.61'; 'ESXi-Host4'  = '10.0.121.62'; 'VCSA-Remote' = '10.0.121.60'
        }
        foreach ($recordName in $dnsRecords.Keys) {
            $ip = $dnsRecords[$recordName]
            Invoke-Step -Name "DNS A record $recordName.$zone -> $ip" -Verify {
                Test-DnsA -Zone $zone -Name $recordName -Ip $ip
            } -Action {
                Add-DnsServerResourceRecordA -Name $recordName -ZoneName $zone -IPv4Address $ip -ErrorAction Stop
            } -TimeoutSec 30 -IntervalSec 3
        }

        # ---- 2. Wait for the cluster -------------------------------------------
        Invoke-Step -Name "Wait for Cohesity cluster services to sync on $ClusterVip" -Verify {
            (Invoke-CohesityApi -Path '/nexus/cluster/status').isServiceStateSynced -eq $true
        } -Action { } -TimeoutSec 3600 -IntervalSec 10 -MaxAttempts 1

        # ---- 3. Linux agent -----------------------------------------------------
        Invoke-Step -Name 'Install NuGet package provider' -Verify {
            [bool](Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)
        } -Action { Install-PackageProvider -Name NuGet -Force | Out-Null } -TimeoutSec 120

        Invoke-Step -Name 'Install module Posh-SSH' -Verify {
            [bool](Get-Module -ListAvailable -Name Posh-SSH)
        } -Action { Install-Module -Name Posh-SSH -Scope AllUsers -Force } -TimeoutSec 300

        Invoke-Step -Name "Install Cohesity agent on $LinuxServer" -Verify {
            Test-LinuxAgent
        } -Action { Install-LinuxAgent } -TimeoutSec 120 -IntervalSec 10

        # ---- 4. Windows agent ---------------------------------------------------
        try {
            $st = Get-WindowsAgentStatus
            Write-Log ("Windows agent on ${WindowsServer}: installed '$($st.Installed)' (= $($st.InstalledParsed)), " +
                       "cluster software '$($st.Cluster)' (= $($st.ClusterParsed)), " +
                       "service running: $($st.Running), up to date: $($st.Current)")
        }
        catch { Write-Log "Windows agent status could not be read: $($_.Exception.Message)" 'WARN' }

        Invoke-Step -Name "Install or upgrade Cohesity agent on $WindowsServer" -Verify {
            Test-WindowsAgentCurrent
        } -Action {
            $agentFile = "Cohesity_Agent_$(Get-ClusterVersion)_Win_x64_Installer.exe"
            $local     = Join-Path 'C:\Packages' $agentFile
            Save-ClusterFile -Path 'physicalAgents/download?hostType=kWindows' -OutFile $local
            Copy-Item $local "\\$WindowsServer\c$\Windows\Temp" -Force
            $null = Invoke-Command -ComputerName $WindowsServer -ArgumentList (Join-Path 'C:\Windows\Temp' $agentFile) -ScriptBlock {
                param($remoteFilePath)
                ([WMICLASS]"\\localhost\ROOT\CIMV2:win32_process").Create("$remoteFilePath /type=allcbt /verysilent /supressmsgboxes /norestart")
                if (-not (Get-NetFirewallRule -DisplayName 'Cohesity Agent' -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName 'Cohesity Agent' -Profile 'Domain' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 50051
                }
            }
        } -TimeoutSec 600 -IntervalSec 10

        # ---- 5. Users, policy, group ---------------------------------------------
        Invoke-Step -Name 'Create cluster user datasecurity' -Verify {
            Test-ClusterUser 'datasecurity'
        } -Action {
            Add-ClusterUser -Name 'datasecurity' -Password $DataSecurityPassword -Roles @('COHESITY_DATA_SECURITY')
        } -TimeoutSec 30 -IntervalSec 3

        Invoke-Step -Name "Set $PolicyName policy retries to 0 (as datasecurity)" -Verify {
            $p = Get-ByName (Expand-ApiList (Invoke-CohesityApi -Path 'protectionPolicies' -User 'datasecurity' -Pass $DataSecurityPassword)) $PolicyName
            [bool]($p -and $p.retries -eq 0)
        } -Action {
            $p = Get-ByName (Expand-ApiList (Invoke-CohesityApi -Path 'protectionPolicies' -User 'datasecurity' -Pass $DataSecurityPassword)) $PolicyName
            if (-not $p) { throw "Policy '$PolicyName' not found" }
            $p | Add-Member -NotePropertyName retries -NotePropertyValue 0 -Force
            Invoke-CohesityApi -Path "protectionPolicies/$($p.id)" -Method Put -Body $p -User 'datasecurity' -Pass $DataSecurityPassword | Out-Null
        } -TimeoutSec 30 -IntervalSec 3

        Invoke-Step -Name 'Create cluster user security' -Verify {
            Test-ClusterUser 'security'
        } -Action {
            Add-ClusterUser -Name 'security' -Password $DataSecurityPassword -Roles @('COHESITY_DATA_SECURITY')
        } -TimeoutSec 30 -IntervalSec 3

        Invoke-Step -Name 'Create AD group Domain Admins (COHESITY_ADMIN)' -Verify {
            [bool](Get-ByNameField (Expand-ApiList (Invoke-CohesityApi -Path 'groups')) 'name' 'Domain Admins')
        } -Action {
            $body = @{ name = 'Domain Admins'; domain = 'cohesitylabs.az'; roles = @('COHESITY_ADMIN'); restricted = $true; description = $null; users = $null }
            Invoke-CohesityApi -Path 'groups' -Method Post -Body $body | Out-Null
        } -TimeoutSec 30 -IntervalSec 3

        # ---- 6. Register sources --------------------------------------------------
        Invoke-Step -Name "Register vCenter $VcenterHost" -Verify {
            [bool](Get-SourceByName 'kVMware' $VcenterHost)
        } -Action {
            $body = @{ environment = 'kVMware'; endpoint = $VcenterHost; vmwareType = 'kVCenter'; username = $VcenterUser; password = $VcenterPassword }
            Invoke-CohesityApi -Path 'protectionSources/register' -Method Post -Body $body | Out-Null
        } -TimeoutSec 180

        Invoke-Step -Name "Register physical source $WindowsServer" -Verify {
            [bool](Get-SourceByName 'kPhysical' $WindowsServer)
        } -Action {
            $body = @{ environment = 'kPhysical'; endpoint = $WindowsServer; hostType = 'kWindows'; physicalType = 'kHost' }
            Invoke-CohesityApi -Path 'protectionSources/register' -Method Post -Body $body | Out-Null
        } -TimeoutSec 120

        Invoke-Step -Name "Register SMB source $smbPath" -Verify {
            [bool](Get-SourceByName 'kGenericNas' $smbPath)
        } -Action {
            Register-NasSource -MountPath $smbPath -Protocol 2 -User $SmbUser -Pass $SmbPassword
        } -TimeoutSec 120

        Invoke-Step -Name "Register NFS source $nfsPath" -Verify {
            [bool](Get-SourceByName 'kGenericNas' $nfsPath)
        } -Action {
            Register-NasSource -MountPath $nfsPath -Protocol 1
        } -TimeoutSec 120

        # ---- 7. Agent upgrades ------------------------------------------------------
        Invoke-Step -Name 'Upgrade upgradable physical agents' -Optional -Verify {
            -not [bool](Get-AllAgents | Where-Object { $_.upgradability -eq 'kUpgradable' })
        } -Action {
            $ids = @(Get-AllAgents | Where-Object { $_.upgradability -eq 'kUpgradable' } | ForEach-Object { $_.id })
            Invoke-CohesityApi -Path 'physicalAgents/upgrade' -Method Post -Body @{ agentIds = $ids } | Out-Null
        } -TimeoutSec 300 -IntervalSec 10 -MaxAttempts 2

        # ---- 8. Protection jobs -------------------------------------------------------
        Invoke-Step -Name 'Wait for web_server and app_server VMs to be discovered' -Verify {
            [bool](@(Get-VcenterVms 'web_server').Count -ge 1 -and @(Get-VcenterVms 'app_server').Count -ge 1)
        } -Action {
            $all = @(Get-VcenterVms '.')
            Write-Log ("  vCenter $VcenterHost currently shows $($all.Count) VM(s): " + ((@($all | Select-Object -First 12 | ForEach-Object { $_.protectionSource.name })) -join ', '))
        } -TimeoutSec 900 -IntervalSec 15 -MaxAttempts 1

        Invoke-Step -Name 'Create job Prod-Virtual-Protect-1' -Verify {
            [bool](Get-JobId 'Prod-Virtual-Protect-1')
        } -Action { New-VmwareJob -Name 'Prod-Virtual-Protect-1' -VmNamePattern 'web_server' } -TimeoutSec 60

        Invoke-Step -Name 'Create job Prod-Virtual-Protect-2' -Verify {
            [bool](Get-JobId 'Prod-Virtual-Protect-2')
        } -Action { New-VmwareJob -Name 'Prod-Virtual-Protect-2' -VmNamePattern 'app_server' } -TimeoutSec 60

        Invoke-Step -Name 'Create job SMB-NAS' -Verify {
            [bool](Get-JobId 'SMB-NAS')
        } -Action { New-NasJob -Name 'SMB-NAS' -MountPath $smbPath -EnableIndexing } -TimeoutSec 60

        Invoke-Step -Name 'Create job NFS-NAS' -Verify {
            [bool](Get-JobId 'NFS-NAS')
        } -Action { New-NasJob -Name 'NFS-NAS' -MountPath $nfsPath } -TimeoutSec 60

        Invoke-Step -Name 'Create job Prod-Physical-Protect-2' -Verify {
            [bool](Get-JobId 'Prod-Physical-Protect-2')
        } -Action { New-WindowsVolumeGroup -Name 'Prod-Physical-Protect-2' -Server $WindowsServer } -TimeoutSec 60

        # ---- 9. Start jobs -------------------------------------------------------------
        foreach ($jobName in 'Prod-Virtual-Protect-1', 'Prod-Physical-Protect-2', 'NFS-NAS', 'SMB-NAS') {
            Invoke-Step -Name "Start job $jobName" -Verify {
                @(Get-JobRuns $jobName).Count -ge 1
            } -Action {
                $id = Get-JobId $jobName
                if (-not $id) { throw "Job '$jobName' not found" }
                Invoke-CohesityApi -Path "protectionJobs/run/$id" -Method Post -Body @{ runType = 'kRegular' } | Out-Null
            } -TimeoutSec 120 -IntervalSec 5
        }

        Invoke-Step -Name 'Wait for NFS-NAS to finish successfully' -Verify {
            $run = @(Get-JobRuns 'NFS-NAS') | Select-Object -First 1
            $run.backupRun.status -eq 'kSuccess'
        } -Action {
            # first attempt: the job is already running, nothing to do. Retry: start it again if it failed.
            $run = @(Get-JobRuns 'NFS-NAS') | Select-Object -First 1
            if ($run.backupRun.status -in @('kFailure', 'kCanceled')) {
                Invoke-CohesityApi -Path "protectionJobs/run/$(Get-JobId 'NFS-NAS')" -Method Post -Body @{ runType = 'kRegular' } | Out-Null
            }
        } -TimeoutSec 1800 -IntervalSec 20 -MaxAttempts 2

        # ---- 10. DNS challenge ----------------------------------------------------------
        Invoke-Step -Name 'Remove PTR record 90 in 1.168.192.in-addr.arpa' -Verify {
            -not [bool](Get-DnsServerResourceRecord -ZoneName '1.168.192.in-addr.arpa' -Name '90' -RRType PTR -ErrorAction SilentlyContinue)
        } -Action {
            Remove-DnsServerResourceRecord -ZoneName '1.168.192.in-addr.arpa' -Name '90' -RRType PTR -Force -ErrorAction Stop
        } -TimeoutSec 30 -IntervalSec 3

        Invoke-Step -Name "Remove A record nfs-server-1.$zone" -Verify {
            -not [bool](Get-DnsServerResourceRecord -ZoneName $zone -Name 'nfs-server-1' -RRType A -ErrorAction SilentlyContinue)
        } -Action {
            Remove-DnsServerResourceRecord -ZoneName $zone -Name 'nfs-server-1' -RRType A -Force -ErrorAction Stop
        } -TimeoutSec 30 -IntervalSec 3

        Write-Log 'ALL STEPS COMPLETED AND VERIFIED'
        exit 0
    }
    catch {
        Write-Log "FAILED: $($_.Exception.Message)" 'ERROR'
        exit 1
    }
}

Invoke-LabDeployment
