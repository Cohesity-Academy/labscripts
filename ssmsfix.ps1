$RegistryPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing'
$Name         = 'State'
$Value        = '146944'
# Create the key if it does not exist
If (-NOT (Test-Path $RegistryPath)) {
  New-Item -Path $RegistryPath -Force | Out-Null
}  
# Now set the value
New-ItemProperty -Path $RegistryPath -Name $Name -Value $Value -PropertyType DWORD -Force 
#fix ssms icon 
$ErrorActionPreference = "Stop"
$Layout = "C:\Temp\StartLayout-SSMS22.xml"
$RegistryPath = "HKCU:\Software\Policies\Microsoft\Windows\Explorer"
[xml]$XML = Get-Content $Layout -Raw
New-Item -Path $RegistryPath -Force | Out-Null
New-ItemProperty -Path $RegistryPath -Name "StartLayoutFile" -Value $Layout -PropertyType String -Force | Out-Null
New-ItemProperty -Path $RegistryPath -Name "LockedStartLayout" -Value 1 -PropertyType DWord -Force | Out-Null
Write-Host "Start menu layout configured." -ForegroundColor Green
