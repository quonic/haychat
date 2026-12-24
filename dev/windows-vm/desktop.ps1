# The VM's end of `dev/windows-vm.sh desktop`: runs C:\haychat-vm\jobs\JOB\run.cmd, which the
# host wrote, in the desktop session of the user "tester" through a one-shot scheduled task,
# and copies its output, byte for byte as it comes, and its exit status back.
param(
	[Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]+$')][string]$Job,
	[int]$Timeout = 600,
	[switch]$Detach,
	[switch]$Collect
)
$ErrorActionPreference = 'Stop'
$dir = "C:\haychat-vm\jobs\$Job"
$task = "haychat-$Job"

if (-not $Collect) {
	# The tasks of finished jobs that nobody collected.
	Get-ScheduledTask -TaskPath '\' -TaskName 'haychat-*' -ErrorAction SilentlyContinue |
		Where-Object { Test-Path "C:\haychat-vm\jobs\$($_.TaskName.Substring(8))\exit.txt" } |
		Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
	# conhost --headless: no console window covers the desktop. Priority 4 is the normal
	# process priority; a task's default (7) is below it and would slow what is measured.
	$action = New-ScheduledTaskAction -Execute 'C:\Windows\System32\conhost.exe' `
		-Argument "--headless C:\Windows\System32\cmd.exe /d /c $dir\run.cmd"
	$principal = New-ScheduledTaskPrincipal -UserId tester -LogonType Interactive `
		-RunLevel Limited
	$settings = New-ScheduledTaskSettingsSet -Priority 4 -ExecutionTimeLimit ([TimeSpan]::Zero)
	Register-ScheduledTask -TaskName $task -Action $action -Principal $principal `
		-Settings $settings -Force | Out-Null
	Start-ScheduledTask -TaskName $task
	if ($Detach) { exit 0 }
}

# Copies what a file gained since the last call, so the output can be followed while it runs.
$copied = @{}
function Copy-New([string]$Path, [System.IO.Stream]$To) {
	if (-not (Test-Path $Path)) { return }
	$from = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
	try {
		$from.Position = [long]$copied[$Path]
		$from.CopyTo($To)
		$To.Flush()
		$copied[$Path] = $from.Position
	} finally { $from.Dispose() }
}

# Stopping the task ends only what the task started itself, not the program under it.
function Stop-Job {
	$all = Get-CimInstance Win32_Process
	$tree = @($all | Where-Object CommandLine -like "*$dir\run.cmd*")
	for ($i = 0; $i -lt $tree.Count; $i++) {
		$parent = $tree[$i]
		$tree += @($all | Where-Object {
			$_.ParentProcessId -eq $parent.ProcessId -and $_.CreationDate -ge $parent.CreationDate -and
			$_.ProcessId -notin $tree.ProcessId
		})
	}
	Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
	$tree | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

$stdout = [Console]::OpenStandardOutput()
$stderr = [Console]::OpenStandardError()
if (-not (Test-Path "$dir\run.cmd")) {
	[Console]::Error.WriteLine("desktop: there is no job $Job")
	exit 1
}
$deadline = (Get-Date).AddSeconds($Timeout)
$timedOut = $false
do {
	$done = Test-Path "$dir\exit.txt"
	if (-not $done) {
		if ((Get-Date) -gt $deadline) {
			$timedOut = $true
			Stop-Job
		} else {
			Start-Sleep -Milliseconds 100
		}
	}
	Copy-New "$dir\stdout.txt" $stdout
	Copy-New "$dir\stderr.txt" $stderr
} until ($done -or $timedOut)
Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
if ($timedOut) {
	[Console]::Error.WriteLine("desktop: $Job did not finish within $Timeout s and was stopped")
	exit 124
}
exit [int](Get-Content "$dir\exit.txt" -Raw).Trim()
