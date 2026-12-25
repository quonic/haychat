# First-logon setup of the Windows test VM (dev/windows-vm.sh, docs/windows-vm.md). The answer
# file runs it once, as Administrator, from the answer ISO. It
#
# - turns on OpenSSH Server with the host's key for Administrator, who controls the VM;
# - makes a standard user "tester", signed in automatically: tests run in that desktop session,
#   with the rights a person has, not as an administrator;
# - turns off updates, telemetry and every upload of files, activates the Server's evaluation
#   licence once, and then blocks the VM's way to the internet and to the host's other networks;
# - restarts, so that the VM comes up the way every later start does.
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Start-Transcript -Path C:\haychat-setup.log -Append

function Set-Policy([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord') {
	if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
	New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
}
function Invoke-Optional([string]$What, [scriptblock]$Do) {
	try { & $Do } catch { Write-Warning "$What failed: $_" }
}

# Windows 10 and 11 are not activated: they work without, and nobody gave a key.
$server = (Get-CimInstance Win32_OperatingSystem).ProductType -ne 1

# ── The SSH server's files ────────────────────────────────────────
# The Server has them. Windows 10 and 11 get them from Windows Update, so this comes before the way
# there is closed; the system itself stays as it is.
Set-Policy 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' NoAutoUpdate 1
for ($try = 1; $true; $try++) {
	try {
		$capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' |
			Select-Object -First 1
		if ($capability.State -ne 'Installed') {
			Add-WindowsCapability -Online -Name $capability.Name | Out-Null
		}
		break
	} catch {
		# The network may not be up yet.
		if ($try -eq 10) { throw }
		Write-Warning "OpenSSH Server, try ${try}: $_"
		Start-Sleep 20
	}
}

# ── Nothing leaves the VM ─────────────────────────────────────────
# Before anything is copied in: no updates, telemetry at its lowest setting, and Defender keeps
# scanning but asks no cloud service and sends no samples of the programs under test.
$windows = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows'
Set-Policy "$windows\WindowsUpdate" DoNotConnectToWindowsUpdateInternetLocations 1
Set-Policy "$windows\WindowsUpdate" DisableWindowsUpdateAccess 1
Set-Policy "$windows\DataCollection" AllowTelemetry 0
Set-Policy "$windows\DataCollection" DoNotShowFeedbackNotifications 1
Set-Policy "$windows\CloudContent" DisableWindowsConsumerFeatures 1
# On Windows 10 and 11 SmartScreen stays as people have it. The firewall below keeps it from asking.
if ($server) { Set-Policy "$windows\System" EnableSmartScreen 0 }
Set-Policy "$windows\Windows Error Reporting" Disabled 1
Set-Policy 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Spynet' SpynetReporting 0
Set-Policy 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Spynet' SubmitSamplesConsent 2
Invoke-Optional 'Defender cloud settings' {
	Set-MpPreference -MAPSReporting Disabled -SubmitSamplesConsent NeverSend
}
foreach ($service in 'wuauserv', 'UsoSvc', 'DiagTrack', 'dmwappushservice') {
	Invoke-Optional "disabling $service" {
		if (Get-Service $service -ErrorAction SilentlyContinue) {
			Stop-Service $service -Force -ErrorAction SilentlyContinue
			Set-Service $service -StartupType Disabled
		}
	}
}

# ── SSH ───────────────────────────────────────────────────────────
# Administrators' keys come from this file, which sshd ignores unless only Administrators and
# SYSTEM can write it. A native command's failure is no error to PowerShell, so check it.
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
New-Item -ItemType Directory -Force -Path (Split-Path $keys) | Out-Null
Copy-Item -Path (Join-Path $here 'haychat-ssh.pub') -Destination $keys -Force
icacls.exe $keys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls on $keys failed ($LASTEXITCODE)" }
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
# Keys only: the passwords are for the console.
$sshdConfig = 'C:\ProgramData\ssh\sshd_config'
$config = @('PasswordAuthentication no') + (Get-Content $sshdConfig)
Set-Content -Path $sshdConfig -Value $config -Encoding ascii
Restart-Service sshd
Set-Policy 'HKLM:\SOFTWARE\OpenSSH' DefaultShell `
	'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' String
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
	New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
		-Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
}
Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Enabled True -Profile Any
# dev/windows-vm.sh link: the host's end speaks first (host firewalls usually refuse the VM).
New-NetFirewallRule -Name 'haychat-vm-link' -DisplayName 'haychat VM: UDP link from the host' `
	-Direction Inbound -Protocol UDP -Action Allow -LocalPort 40123 `
	-RemoteAddress LocalSubnet | Out-Null

# ── The desktop user ──────────────────────────────────────────────
$password = (Get-Content -Path (Join-Path $here 'haychat-tester-password.txt') -Raw).Trim()
$secure = ConvertTo-SecureString $password -AsPlainText -Force
if (Get-LocalUser -Name tester -ErrorAction SilentlyContinue) { # from the answer file
	Set-LocalUser -Name tester -Password $secure -PasswordNeverExpires $true
} else {
	New-LocalUser -Name tester -Password $secure -PasswordNeverExpires -AccountNeverExpires `
		-Description 'haychat test desktop' | Out-Null
}
Add-LocalGroupMember -Group Users -Member tester -ErrorAction SilentlyContinue
Set-LocalUser -Name Administrator -PasswordNeverExpires $true

# Automatic sign-in for good. Winlogon keeps this password in plain text, readable inside the
# VM: it is generated for this VM and used nowhere else.
$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Set-Policy $winlogon AutoAdminLogon '1' String
Set-Policy $winlogon DefaultUserName 'tester' String
Set-Policy $winlogon DefaultDomainName $env:COMPUTERNAME String
Set-Policy $winlogon DefaultPassword $password String
Remove-ItemProperty -Path $winlogon -Name AutoLogonCount -ErrorAction SilentlyContinue
$system = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
Set-Policy $system DisableCAD 1
Set-Policy $system EnableFirstLogonAnimation 0
Set-Policy "$windows\OOBE" DisablePrivacyExperience 1
Set-Policy "$windows\Personalization" NoLockScreen 1
New-Item -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff' -Force |
	Out-Null
foreach ($timeout in 'monitor-timeout-ac', 'standby-timeout-ac', 'hibernate-timeout-ac') {
	powercfg.exe /change $timeout 0
}
# On Windows 10 and 11 shutting down would else keep a part of the system for the next start, and a
# snapshot is to hold a whole one.
if (-not $server) { powercfg.exe /hibernate off }
Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue |
	Disable-ScheduledTask | Out-Null
Invoke-Optional 'removing the Azure Arc tray icon' {
	Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
		-Name AzureArcSetup -ErrorAction Stop
}

# ── Sound ─────────────────────────────────────────────────────────
# Windows Server leaves the audio service off. The sound cards are emulated by QEMU and end in
# nothing or in a WAV file, never in the host's devices.
foreach ($service in 'AudioEndpointBuilder', 'Audiosrv') {
	Set-Service -Name $service -StartupType Automatic
	Start-Service -Name $service
}

# Windows Server denies every program the microphone; the user's own switch is in first-desktop.ps1.
Set-ItemProperty -Name Value -Value Allow -Path ('HKLM:\SOFTWARE\Microsoft\Windows\' +
	'CurrentVersion\CapabilityAccessManager\ConsentStore\microphone')

# ── The working directories ───────────────────────────────────────
foreach ($dir in 'C:\haychat-vm', 'C:\haychat-vm\jobs', 'C:\haychat-test') {
	New-Item -ItemType Directory -Force -Path $dir | Out-Null
	icacls.exe $dir /grant 'tester:(OI)(CI)M' | Out-Null
	if ($LASTEXITCODE -ne 0) { throw "icacls on $dir failed ($LASTEXITCODE)" }
}

# ── Network ───────────────────────────────────────────────────────
Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private
# The evaluation switches itself off every hour once ten days pass without an activation, so
# activate it now, once; afterwards the VM needs no network beyond the host.
if ($server) {
	Invoke-Optional 'activating the evaluation licence' {
		cscript.exe //Nologo C:\Windows\System32\slmgr.vbs /ato
		cscript.exe //Nologo C:\Windows\System32\slmgr.vbs /xpr
	}
}
# Everything except loopback, the libvirt network (192.168.122.0/24) and multicast. update.ps1
# turns this rule off while it runs.
New-NetFirewallRule -Name 'haychat-vm-no-internet' -DisplayName 'haychat VM: no internet' `
	-Direction Outbound -Action Block -RemoteAddress @(
		'1.0.0.0-126.255.255.255', '128.0.0.0-192.168.121.255',
		'192.168.123.0-223.255.255.255', '2000::/3') | Out-Null

Set-Content -Path C:\haychat-setup.done -Value (Get-Date -Format o)
Stop-Transcript
Restart-Computer -Force
