# Once, as the user "tester" on the desktop, before dev/windows-vm.sh takes the snapshot "clean":
# a usable size (the display starts at 1280x800) at 100 %, and the microphone allowed.
$ErrorActionPreference = 'Stop'
. C:\haychat-vm\tools.ps1
if ((Get-DisplayMode) -notlike '1920x1080 *') { # under UEFI it is, and cannot be changed
	Set-DisplayMode 1920 1080 -Save
	Start-Sleep 2
}
if ((Get-DisplayScale) -ne 100) { Set-DisplayScale 100 }
$microphone = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\' +
	'ConsentStore\microphone'
if (-not (Test-Path $microphone)) { New-Item -Path $microphone -Force | Out-Null }
Set-ItemProperty -Path $microphone -Name Value -Value Allow
"$(Get-DisplayMode), $(Get-DisplayScale) %"
