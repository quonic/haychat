# Everything that Windows Update has for this VM (dev/windows-vm.sh update), as Administrator:
#
#   update.ps1 open    let the VM reach the internet and turn Windows Update on
#   update.ps1 start   one round in the background: search, download, install. update-result.txt
#                      then has "N installed, N failed", both 0 when there is nothing more, or why
#                      the round failed, and update-log.txt each update with its result
#   update.ps1 close   turn both off again, as setup.ps1 left them
#
# Previews and drivers, which Windows itself installs only when somebody asks, stay out.
param([Parameter(Mandatory)][ValidateSet('open', 'start', 'close', 'round')][string]$Do)
$ErrorActionPreference = 'Stop'
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$closed = 'DoNotConnectToWindowsUpdateInternetLocations', 'DisableWindowsUpdateAccess'
$services = 'wuauserv', 'UsoSvc'
$rule = 'haychat-vm-no-internet'
$task = 'haychat-update'
$log = 'C:\haychat-vm\update-log.txt'
$result = 'C:\haychat-vm\update-result.txt'

function Write-Result([string]$Text) {
	# In two steps, so that nobody reads the file before its content is there.
	Set-Content -Path "$result.tmp" -Value $Text
	Move-Item -Path "$result.tmp" -Destination $result -Force
}

switch ($Do) {
	'open' {
		foreach ($name in $closed) {
			Remove-ItemProperty -Path $policy -Name $name -ErrorAction SilentlyContinue
		}
		foreach ($service in $services) { Set-Service $service -StartupType Manual }
		Disable-NetFirewallRule -Name $rule
	}
	'close' {
		Enable-NetFirewallRule -Name $rule
		foreach ($name in $closed) {
			New-ItemProperty -Path $policy -Name $name -Value 1 -PropertyType DWord -Force |
				Out-Null
		}
		foreach ($service in $services) {
			Stop-Service $service -Force -ErrorAction SilentlyContinue
			Set-Service $service -StartupType Disabled
		}
		$version = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
		"The build is now $($version.CurrentBuildNumber).$($version.UBR)"
	}
	'start' {
		Remove-Item $result, $log -ErrorAction SilentlyContinue
		# As SYSTEM: Windows Update installs nothing for somebody who came over the network.
		$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (
			'-NoProfile -ExecutionPolicy Bypass -File C:\haychat-vm\update.ps1 round')
		$principal = New-ScheduledTaskPrincipal -UserId SYSTEM -RunLevel Highest
		$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero)
		Register-ScheduledTask -TaskName $task -Action $action -Principal $principal `
			-Settings $settings -Force | Out-Null
		Start-ScheduledTask -TaskName $task
	}
	'round' {
		try {
			$session = New-Object -ComObject Microsoft.Update.Session
			for ($try = 1; $true; $try++) {
				try {
					$found = $session.CreateUpdateSearcher().Search(
						"IsInstalled=0 and IsHidden=0 and Type='Software'").Updates
					break
				} catch {
					# The network and the service may not be ready yet.
					if ($try -eq 5) { throw }
					Start-Sleep 30
				}
			}
			$wanted = New-Object -ComObject Microsoft.Update.UpdateColl
			foreach ($update in $found) {
				if ($update.BrowseOnly) {
					Add-Content $log "left out, a preview: $($update.Title)"
					continue
				}
				if (-not $update.EulaAccepted) { $update.AcceptEula() }
				$wanted.Add($update) | Out-Null
			}
			$installed = 0
			$failed = 0
			if ($wanted.Count -gt 0) {
				$downloader = $session.CreateUpdateDownloader()
				$downloader.Updates = $wanted
				$downloader.Download() | Out-Null
				$installer = $session.CreateUpdateInstaller()
				$installer.Updates = $wanted
				$results = $installer.Install()
				for ($i = 0; $i -lt $wanted.Count; $i++) {
					$one = $results.GetUpdateResult($i)
					# 2 is success, 3 success with errors
					$fine = $one.ResultCode -in 2, 3
					if ($fine) { $installed++ } else { $failed++ }
					Add-Content $log ('{0} (0x{1:X8}): {2}' -f $(
						if ($fine) { 'installed' } else { 'FAILED' }),
						$one.HResult, $wanted.Item($i).Title)
				}
			} else {
				Add-Content $log 'nothing more to install'
			}
			Write-Result "$installed installed, $failed failed"
		} catch {
			Write-Result "$_"
		}
	}
}
