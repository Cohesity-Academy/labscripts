#requires -Version 5.1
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

# Apply the two settings from ssmsfix.ps1 synchronously to the student.

$mount=$sid
$loaded=$false
if (!(Test-Path "Registry::HKEY_USERS\$sid")) {
    $profile=(Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid").ProfileImagePath
    $dat=Join-Path ([Environment]::ExpandEnvironmentVariables($profile)) 'NTUSER.DAT'
    if (!(Test-Path -LiteralPath $dat)) { throw "No existing profile for $StudentProfile" }
    $mount="LabStart_$PID"
    & reg.exe load "HKU\$mount" $dat
    if ($LASTEXITCODE) { throw 'Cannot load student registry hive.' }
    $loaded=$true
}
try {
    $trust="HKU\$mount\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing"
    & reg.exe add $trust /v State /t REG_DWORD /d 146944 /f
    if ($LASTEXITCODE) { throw 'Cannot set student WinTrust State.' }
    $key="HKU\$mount\Software\Policies\Microsoft\Windows\Explorer"
    foreach ($pair in @(@('StartLayoutFile','REG_SZ',$layout),@('LockedStartLayout','REG_DWORD','1'))) {
        & reg.exe add $key /v $pair[0] /t $pair[1] /d $pair[2] /f
        if ($LASTEXITCODE) { throw "Failed to set $($pair[0])" }
    }
} finally {
    if ($loaded) {
        & reg.exe unload "HKU\$mount"
        if ($LASTEXITCODE) { throw 'Student registry hive failed to unload.' }
    }
}

$old = Get-ScheduledTask -TaskPath '\' | Where-Object { $_.TaskName -eq 'Fix SSMS' }
if ($old) {
    if (@($old.Actions).Count -ne 1 -or $old.Actions[0].Arguments -notlike "*$StudentProfile\documents\scripts\ssmsfix.ps1*") {
        throw 'Unexpected Fix SSMS task. Review it before rebooting.'
    }
    Unregister-ScheduledTask -TaskName 'Fix SSMS' -TaskPath '\' -Confirm:$false
}
Write-Output "SSMS settings applied to $StudentProfile. Layout saved at $layout. Ready for external reboot."
exit 0
