#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param([string]$StudentProfile='C:\Users\Coh-Student.COHESITYLABS')
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12

$path = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"
Set-ItemProperty -Path $path -Name UserAuthentication -Type DWord -Value 0
$nic = get-netadapter
Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ServerAddresses ("192.168.1.10")

# Resolve the existing local profile even before domain connectivity is available.
$profiles = @(Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -eq $StudentProfile })
if ($profiles.Count -ne 1) { throw "Expected one existing profile at $StudentProfile" }
$sid = $profiles[0].SID
if (!$sid -or $sid -match '-500$') { throw 'Missing student SID or local Administrator profile selected.' }

$base='https://raw.githubusercontent.com/Cohesity-Academy/labscripts/refs/heads/main'
$layout='C:\Temp\StartLayout-SSMS22.xml'
New-Item -Path C:\Temp -ItemType Directory -Force | Out-Null
$temp=Join-Path $env:TEMP ([guid]::NewGuid().ToString()+'.xml')
try {
    Invoke-WebRequest "$base/StartLayout-SSMS22.xml" -UseBasicParsing -OutFile $temp -TimeoutSec 60
    $doc=New-Object System.Xml.XmlDocument
    $doc.XmlResolver=$null
    $doc.Load($temp)
    $link='%ALLUSERSPROFILE%\Microsoft\Windows\Start Menu\Programs\Microsoft SQL Server Tools 22\SQL Server Management Studio 22.lnk'
    $matches22=@($doc.SelectNodes("//*[local-name()='DesktopApplicationTile']") | Where-Object { $_.DesktopApplicationLinkPath -eq $link })
    if ($doc.DocumentElement.LocalName -ne 'LayoutModificationTemplate' -or $matches22.Count -ne 1) { throw 'Unexpected Start XML or missing SSMS 22 tile.' }
    Move-Item -LiteralPath $temp -Destination $layout -Force

    # Allow the student to read the layout moved from SYSTEM's temp folder.
    & icacls.exe 'C:\Temp' /grant "*${sid}:(RX)" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot grant Coh-Student access to C:\Temp.' }
    & icacls.exe $layout /grant "*${sid}:(R)" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot grant Coh-Student read access to the Start layout.' }
} finally {
    Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
}

# The registry provider can keep handles open. Close each key explicitly before unloading.
function Set-VerifiedStudentValue {
    param([string]$Subkey, [string]$Name, [object]$Value,
          [Microsoft.Win32.RegistryValueKind]$Kind)
    $key = [Microsoft.Win32.Registry]::Users.CreateSubKey($Subkey)
    if ($null -eq $key) { throw "Cannot open HKU\$Subkey" }
    try {
        $key.SetValue($Name, $Value, $Kind)
        $key.Flush()
        if ($key.GetValueKind($Name) -ne $Kind -or $key.GetValue($Name) -ne $Value) {
            throw "Verification failed for HKU\$Subkey\$Name"
        }
        Write-Output "Verified $Name = $Value"
    } finally {
        $key.Dispose()
    }
}

# Use the domain profile's SID even though Azure Run Command runs as SYSTEM.
Write-Output "Student profile $StudentProfile ($sid)"
$mount = $null
$owned = $false
$dat = Join-Path $StudentProfile 'NTUSER.DAT'
$tempMount = 'LabStudent_' + [guid]::NewGuid().ToString('N')
try {
    # Retry if the profile changes state during logon or logoff.
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $existing = [Microsoft.Win32.Registry]::Users.OpenSubKey($sid)
        if ($null -ne $existing) {
            $existing.Dispose()
            $mount = $sid
            Write-Output 'Using the existing student hive.'
            break
        }
        if (!(Test-Path -LiteralPath $dat -PathType Leaf)) { throw "Missing $dat" }
        & reg.exe load "HKU\$tempMount" $dat | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $owned = $true
            $mount = $tempMount
            Write-Output 'Loaded the logged-off student profile.'
            break
        }
        Start-Sleep -Seconds 2
    }
    if (!$mount) { throw "Unable to load $dat. Check profile locks and Run Command privileges." }

    $policy = "$mount\Software\Policies\Microsoft\Windows\Explorer"
    $trust = "$mount\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing"
    Set-VerifiedStudentValue -Subkey $policy -Name StartLayoutFile -Value $layout -Kind String
    Set-VerifiedStudentValue -Subkey $policy -Name LockedStartLayout -Value 1 -Kind DWord
    Set-VerifiedStudentValue -Subkey $trust -Name State -Value 146944 -Kind DWord
} finally {
    if ($owned) {
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            & reg.exe unload "HKU\$tempMount" | Out-Null
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Seconds 2
        }
        if ($LASTEXITCODE -ne 0) { throw "Could not unload HKU\$tempMount. Check before sign-in." }
        Write-Output 'Unloaded the temporary student hive.'
    }
}

$old = Get-ScheduledTask -TaskPath '\' | Where-Object { $_.TaskName -eq 'Fix SSMS' }
if ($old) {
    if (@($old.Actions).Count -ne 1 -or $old.Actions[0].Arguments -notlike "*$StudentProfile\documents\scripts\ssmsfix.ps1*") {
        throw 'Unexpected Fix SSMS task. Review it before rebooting.'
    }
    Unregister-ScheduledTask -TaskName 'Fix SSMS' -TaskPath '\' -Confirm:$false
}

# Keep the software upgrade at logon. Store SYSTEM's script outside the student profile.
$tools = Join-Path $env:ProgramFiles 'CohesityAcademy\LabScripts'
New-Item -ItemType Directory -Path $tools -Force | Out-Null
$destination = Join-Path $tools 'theupgrader.ps1'
Invoke-WebRequest "$base/theupgrader.ps1" -OutFile $destination -UseBasicParsing -TimeoutSec 90
if (!(Get-Item $destination).Length) { throw 'Empty upgrade script.' }
$action = New-ScheduledTaskAction -Execute 'PowerShell.exe' -Argument ('-NoProfile -File "{0}"' -f $destination)

$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
$trigger = New-ScheduledTaskTrigger -AtLogon
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount
Register-ScheduledTask -TaskName 'Upgrade Software' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

Write-Output "READY FOR REBOOT - verified SSMS settings for $StudentProfile and registered Upgrade Software."
exit 0
