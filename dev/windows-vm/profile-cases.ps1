# What the client does with profiles on a real Windows: the deletion of everything in one (#86), and
# starts while a file cannot be read, because another program has it open or because that is not
# allowed (#449). dev/windows-client-check.sh runs it as "tester", with the client's folder as the
# working directory.
#
# profile-cases.ps1 [-Only NAME[,NAME...]] [-Prepare]
#   -Only      these cases alone; * stands for any text
#   -Prepare   as Administrator: the links and the share that "tester" may not make, and no case.
#              After a run as "tester" with -Only none, which makes the files for it
param([string]$Only = '', [switch]$Prepare, [string]$Root = 'C:\haychat-test\cases', [string]$Client = '.\haychat-client.exe')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
$R = '0123456789abcdef0123456789abcdef'; $SV = $R + $R
$V = '\\?\'
$Real = 'C:\haychat-test\real'
$bad = 0

function Put($path, $text = 'secret') {
	[IO.Directory]::CreateDirectory($V + $path.Substring(0, $path.LastIndexOf('\'))) | Out-Null
	[IO.File]::WriteAllText($V + $path, $text)
}
# HayChat's files in DIR, with the mark. A file beside DIR must survive.
function Fill($dir) {
	foreach ($f in 'storage.key', 'config.json', 'account.dat', 'haychat.lock', "haychat-$R.tmp", "keys\$SV.json",
		'keys\own-messages.dat', "cache\$SV\d2.hcmsgs", "cache\$SV\r1.hcmsgs", "cache.old-$R\$SV\d2.hcmsgs") { Put "$dir\$f" }
	Put "$dir\config.json" $Config
	Put "$dir\delete-everything" $Mark
}
function Tree($dir, $in = '') {
	if (-not [IO.Directory]::Exists($V + $dir)) { return }
	foreach ($e in [IO.Directory]::GetFileSystemEntries($V + $dir)) {
		$name = $e.Substring($e.LastIndexOf('\') + 1); $a = [IO.File]::GetAttributes($e)
		$link = ($a -band [IO.FileAttributes]::ReparsePoint) -ne 0; $isDir = ($a -band [IO.FileAttributes]::Directory) -ne 0
		"$in$name" + $(if ($link) { ' ->' } elseif ($isDir) { '\' })
		if ($isDir -and -not $link) { Tree "$dir\$name" "$in$name\" }
	}
}
function Launch($cfg) {
	$p = New-Object Diagnostics.ProcessStartInfo
	$p.FileName = (Resolve-Path $Client).Path
	$p.Arguments = "--headless --offline --name bob --config-dir `"$cfg`""
	$p.WorkingDirectory = (Get-Location).Path
	$p.UseShellExecute = $false; $p.RedirectStandardInput = $true; $p.RedirectStandardOutput = $true; $p.RedirectStandardError = $true
	$p.StandardOutputEncoding = $p.StandardErrorEncoding = [Text.Encoding]::UTF8
	$q = [Diagnostics.Process]::Start($p); $q.StandardInput.Close(); $q
}
function Run($cfg, $what = 'start') {
	$clock = [Diagnostics.Stopwatch]::StartNew(); $q = Launch $cfg
	$err = $q.StandardError.ReadToEndAsync(); $out = $q.StandardOutput.ReadToEnd()
	if (-not $q.WaitForExit(40000)) { $q.Kill(); 'TIMEOUT' }
	"  $what`: exit $($q.ExitCode) after $($clock.ElapsedMilliseconds) ms"
	foreach ($l in ($out + $err.Result) -split "`r?`n") { if ($l) { "    | $l" } }
}
function Expect($what, $got, $want) {
	$g = @($got | Sort-Object) -join ', '; $w = @($want | Sort-Object) -join ', '
	if ($g -ceq $w) { "  ok   $what [$g]" } else { $script:bad++; "  FAIL $what`n       got  [$g]`n       want [$w]" }
}
function Read($path) { if ([IO.File]::Exists($V + $path)) { [IO.File]::ReadAllText($V + $path) } else { '(gone)' } }
function Hold($path, $share, $seconds) {
	$cmd = "`$f=[IO.File]::Open('$path','Open','Read','$share'); [IO.File]::WriteAllText('$path.held',''); Start-Sleep -Milliseconds $([int]($seconds * 1000)); `$f.Close()"
	$p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-Command', "`"$cmd`"" -PassThru -WindowStyle Hidden
	while (-not [IO.File]::Exists("$path.held")) { Start-Sleep -Milliseconds 20 }
	[IO.File]::Delete("$path.held"); $p
}
# Runs BODY with a config root of its own and a file beside the profile.
function Case($name, $body, $sub = '') {
	if ($Only -and -not (($Only -split ',') | Where-Object { $name -like $_ })) { return }
	"== $name"
	$dir = "$Root\$name$sub"
	Put "$dir\beside.txt" 'mine'; Put "$dir\outside\keep.txt" 'mine'
	try { & $body $dir "$dir\haychat" } catch { $script:bad++; "  FAIL threw: $_ at $($_.InvocationInfo.ScriptLineNumber)" }
	Expect 'beside.txt' (Read "$dir\beside.txt") 'mine'; Expect 'outside\keep.txt' (Read "$dir\outside\keep.txt") 'mine'
}


if ($Prepare) {
	$c = "$Root\symlinks"; $d = "$c\haychat"
	Put "$d\storage.key"; Put "$d\cache\$SV\d2.hcmsgs"; Put "$c\outside\ro.dat"; Put "$c\outside\dir\d2.hcmsgs"
	[IO.Directory]::CreateDirectory("$d\keys") | Out-Null
	Copy-Item "$Real\config.json" "$c\outside\settings.json"; Copy-Item "$Real\mark" "$d\delete-everything"
	attrib +R "$c\outside\ro.dat"
	cmd /c mklink "$d\config.json" "$c\outside\settings.json"
	cmd /c mklink "$d\keys\own-messages.dat" "$c\outside\ro.dat"
	cmd /c mklink "$d\account.dat" "$c\outside\nowhere.dat"
	cmd /c mklink /D "$d\cache.old-$R" "$c\outside\dir"
	icacls $Root /grant 'tester:(OI)(CI)F' /T /L /Q
	if (-not (Get-SmbShare -Name haychat-cases -ErrorAction SilentlyContinue)) {
		New-SmbShare -Name haychat-cases -Path $Root -FullAccess tester, Administrator }
	exit 0
}

function Hex($bytes) { -join ($bytes | ForEach-Object { $_.ToString('x2') }) }
function Fingerprint($bytes) { Hex ([Security.Cryptography.SHA256]::Create().ComputeHash([byte[]]$bytes)) }

# Two accounts that the client made, and the mark of the first one's deletion, as the client writes it
# (client/delete_profile.odin). With a mark that it does not know the cases fail.
if (-not [IO.File]::Exists("$Real\mark")) {
	foreach ($name in 'config', 'other') {
		Run "$Real\$name" "a new account, $name"; Copy-Item "$Real\$name\haychat\config.json" "$Real\$name.json" }
	$key = ([IO.File]::ReadAllText("$Real\config.json") | ConvertFrom-Json).public_key
	$bytes = for ($n = 0; $n -lt $key.Length; $n += 2) { [Convert]::ToByte($key.Substring($n, 2), 16) }
	Put "$Real\mark" ('HayChat was asked to delete everything that it has in this folder. It goes on with that ' +
		"when it is started.`nAccount: $(Fingerprint $bytes)`n")
}
$Mark = [IO.File]::ReadAllText("$Real\mark")
$Config = [IO.File]::ReadAllText("$Real\config.json")
$Other = [IO.File]::ReadAllText("$Real\other.json")

Case 'plain' { param($c, $d) Fill $d; Run $c; Expect 'left' (Tree $c) 'beside.txt', 'outside\', 'outside\keep.txt'; Run $c 'a new profile' ; Expect 'config' ([IO.File]::Exists("$d\config.json")) $true }

Case 'junction-inside' { param($c, $d)
	Fill $d
	Put "$c\outside\cache\$SV\d2.hcmsgs"; Put "$c\outside\keys\own-messages.dat"; Put "$c\outside\sv\r1.hcmsgs"
	[IO.Directory]::Delete("$d\keys", $true); cmd /c mklink /J "$d\keys" "$c\outside\keys" | Out-Null
	cmd /c mklink /J "$d\cache.import-$R" "$c\outside\cache" | Out-Null
	[IO.Directory]::Delete("$d\cache\$SV", $true); cmd /c mklink /J "$d\cache\$SV" "$c\outside\sv" | Out-Null
	cmd /c mklink /J "$d\theirs" "$c\outside" | Out-Null
	cmd /c mklink /J "$d\cache.old-$R\$('f' * 64)" "$c\nowhere" | Out-Null
	Run $c
	Expect 'left' (Tree $d) 'theirs ->'
	Expect 'outside' (Tree "$c\outside") 'cache\', "cache\$SV\", "cache\$SV\d2.hcmsgs", 'keep.txt', 'keys\', 'keys\own-messages.dat', 'sv\', 'sv\r1.hcmsgs' }

Case 'junction-profile' { param($c, $d)
	Fill "$c\outside"; Put "$c\outside\holiday.jpg" 'mine'
	cmd /c mklink /J $d "$c\outside" | Out-Null
	Run $c
	Expect 'left' (Tree $c) 'beside.txt', 'haychat ->', 'outside\', 'outside\holiday.jpg', 'outside\keep.txt' }

# Made with -Prepare.
Case 'symlinks' { param($c, $d)
	Expect 'before' (@(Tree $d | Where-Object { $_ -like '*->' }).Count) 4
	Expect 'before, outside' (Tree "$c\outside") 'keep.txt', 'dir\', 'dir\d2.hcmsgs', 'settings.json', 'ro.dat'
	Run $c
	Expect 'left' (Tree $c) 'beside.txt', 'outside\', 'outside\keep.txt', 'outside\dir\', 'outside\dir\d2.hcmsgs', 'outside\settings.json', 'outside\ro.dat'
	Expect 'its text' (Read "$c\outside\settings.json") $Config
	Expect 'read-only still' (([IO.File]::GetAttributes("$c\outside\ro.dat") -band 1) -ne 0) $true }

Case 'read-only' { param($c, $d)
	Fill $d; Put "$d\theirs.txt" 'mine'
	attrib +R "$d\storage.key"; attrib +R +H +S "$d\cache\$SV\d2.hcmsgs"; attrib +R "$d\delete-everything"; attrib +R "$d\theirs.txt"
	attrib +R "$d\cache" /D; attrib +R +S "$d\keys" /D
	Run $c
	Expect 'left' (Tree $d) 'theirs.txt'
	Expect 'theirs read-only still' (([IO.File]::GetAttributes("$d\theirs.txt") -band 1) -ne 0) $true }

Case 'held-open' { param($c, $d)
	Fill $d; $p = Hold "$d\storage.key" 'None' 60
	Run $c 'held'
	Expect 'left' (Tree $d) 'storage.key', 'delete-everything', 'haychat.lock'
	Run $c 'held, again'
	$p.Kill(); $p.WaitForExit()
	Run $c 'free'
	Expect 'gone' ([IO.Directory]::Exists($d)) $false }
Case 'held-inside' { param($c, $d)
	Fill $d; $p = Hold "$d\cache\$SV\d2.hcmsgs" 'Read' 60
	Run $c 'held'
	Expect 'left' (Tree $d) 'cache\', "cache\$SV\", "cache\$SV\d2.hcmsgs", 'delete-everything', 'haychat.lock'
	$p.Kill(); $p.WaitForExit(); Run $c 'free'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
Case 'held-a-moment' { param($c, $d)
	Fill $d; $p = Hold "$d\config.json" 'None' 1.5; Run $c; Expect 'gone' ([IO.Directory]::Exists($d)) $false; $p.WaitForExit() }
Case 'held-share-delete' { param($c, $d)
	Fill $d; $p = Hold "$d\cache\$SV\d2.hcmsgs" 'ReadWrite, Delete' 60; Run $c; Expect 'gone' ([IO.Directory]::Exists($d)) $false; $p.Kill() }
Case 'held-folder' { param($c, $d)
	Fill $d
	$p = Start-Process cmd.exe -ArgumentList '/c', 'ping -n 60 127.0.0.1 >nul' -WorkingDirectory "$d\cache" -PassThru -WindowStyle Hidden
	Start-Sleep -Milliseconds 500; Run $c 'a program is in cache'; '  tree: ' + ((Tree $d) -join ', ')
	Expect 'files left' (@(Tree $d | Where-Object { $_ -notlike '*\' }).Count) 0
	taskkill /T /F /PID $p.Id | Out-Null }

Case 'long' { param($c, $d)
	"  the profile's path has $($d.Length) characters"; Fill $d; Put "$d\theirs.txt" 'mine'
	cmd /c mklink /J "$d\keys.old-$R" "$Root\long\outside" | Out-Null
	Run $c; Expect 'left' (Tree $d) 'theirs.txt' } ('\' + ('a' * 100) + '\' + ('b' * 100) + '\' + ('c' * 80))

Case 'dot-and-space' { param($c, $d)
	Fill $d
	$mine = 'storage.key.', 'config.json ', 'notes.', "keys\own-messages.dat.", "cache\$SV\d2.hcmsgs ", 'cache.\r1.hcmsgs', 'delete-everything.'
	foreach ($f in $mine) { Put "$d\$f" 'mine' }
	Run $c
	Expect 'left' (Tree $d) (@($mine) + 'keys\', 'cache\', "cache\$SV\", 'cache.\') }

Case ('name J' + [char]0xF6 + 'rg M' + [char]0xFC + 'ller ' + [char]0x65E5 + [char]0x672C + ' ' + [char]::ConvertFromUtf32(0x1F600)) { param($c, $d)
	Fill $d; Put "$d\f$([char]0xFC)r mich.txt" 'mine'; Put "$c\outside\k\own-messages.dat"
	cmd /c mklink /J "$d\keys.old-$R" "$c\outside\k" | Out-Null
	Run $c; Expect 'left' (Tree $d) "f$([char]0xFC)r mich.txt"; Expect 'outside' (Read "$c\outside\k\own-messages.dat") 'secret' }

# Windows does not care about the case of a name, so HayChat works with these files.
Case 'other-case' { param($c, $d)
	Put "$d\CONFIG.JSON" $Config; Put "$d\Storage.Key"; Put "$d\Keys\$($SV.ToUpper()).json"; Put "$d\delete-everything" $Mark
	Run $c; Expect 'gone' ([IO.Directory]::Exists($d)) $false }

Case 'killed' { param($c, $d)
	foreach ($round in 1..4) {
		Fill $d; foreach ($n in 1..3000) { [IO.File]::WriteAllText("$d\cache\$SV\r$($n + 10).hcmsgs", 'x') }
		$q = Launch $c; while ([IO.File]::Exists("$d\storage.key") -and -not $q.HasExited) { }
		Start-Sleep -Milliseconds ($round * 60); $was = $q.HasExited; if (-not $was) { $q.Kill() }; $q.WaitForExit()
		$tree = @(Tree $d)
		"  round $round`: ended by itself $was, $($tree.Count) entries left"
		if (-not $was) {
			Expect 'the mark' ($tree -ccontains 'delete-everything') $true
			Expect 'no keys' (@($tree | Where-Object { $_ -match 'storage|config|account|own-m' }).Count) 0
		}
		Run $c 'second start'; Expect 'gone' ([IO.Directory]::Exists($d)) $false
	} }

# Somebody's file in keys\ takes no time from a file that is held for a moment.
Case 'theirs-and-held' { param($c, $d)
	Fill $d; Put "$d\keys\mine.hckeys" 'mine'; Put "$d\cache\$SV\mine.txt" 'mine'
	$p = Hold "$d\cache.old-$R\$SV\d2.hcmsgs" 'None' 2.3
	Run $c 'held for 2.3 s'; $p.WaitForExit()
	Expect 'left' (Tree $d) 'keys\', 'keys\mine.hckeys', 'cache\', "cache\$SV\", "cache\$SV\mine.txt" }
Case 'theirs-in-keys' { param($c, $d) Fill $d; Put "$d\keys\mine.hckeys" 'mine'; Run $c; Expect 'left' (Tree $d) 'keys\', 'keys\mine.hckeys' }

# A profile whose config.json has another case is one that HayChat uses.
Case 'other-case-is-used' { param($c, $d)
	Run $c 'new'; $key = ([IO.File]::ReadAllText("$d\config.json") | ConvertFrom-Json).public_key
	Rename-Item "$d\config.json" 'x'; Rename-Item "$d\x" 'CONFIG.JSON'
	Run $c 'CONFIG.JSON'; '  tree: ' + ((Tree $d) -join ', ')
	Expect 'same account' ([IO.File]::ReadAllText("$d\config.json") | ConvertFrom-Json).public_key $key }

Case 'subst' { param($c, $d) Fill $d; Put "$d\theirs.txt" 'mine'; subst Q: $c; Run 'Q:\'.TrimEnd('\'); subst Q: /D; Expect 'left' (Tree $d) 'theirs.txt' }
Case 'share' { param($c, $d) Fill $d; Put "$d\theirs.txt" 'mine'; cmd /c mklink /J "$d\keys.old-$R" "$c\outside" | Out-Null
	Run ('\\localhost\haychat-cases\' + $c.Substring($Root.Length + 1)); Expect 'left' (Tree $d) 'theirs.txt' }

# The mark names the account.
function Refused($what, $c, $d) {
	$before = Tree $d
	$out = @(Run $c $what); $out
	Expect 'refused' ([bool]($out -match 'ProfileNotDeleted')) $true
	Expect 'nothing deleted' (Tree $d) (@($before) + 'haychat.lock' | Select-Object -Unique)
}
Case 'other-account' { param($c, $d)
	Fill $d; Put "$d\config.json" $Other; Refused 'the config of another account' $c $d
	Expect 'its config' (Read "$d\config.json") $Other
	[IO.File]::Delete("$d\config.json"); Run $c 'its config deleted, as the advice says'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
Case 'other-account-kept' { param($c, $d)
	Fill $d; Put "$d\config.json" $Other; [IO.File]::Delete("$d\storage.key"); [IO.File]::Delete("$d\delete-everything")
	[IO.File]::Delete("$d\account.dat"); [IO.File]::Delete("$d\keys\$SV.json")
	Run $c 'the mark deleted, as the advice says'
	Expect 'same account' ((Read "$d\config.json") | ConvertFrom-Json).public_key ($Other | ConvertFrom-Json).public_key }
Case 'mark-cut' { param($c, $d)
	$text = $Mark.IndexOf('Account:')
	foreach ($n in $text, ($text + 5), ($text + 9), ($text + 40), ($Mark.Length - 2)) { Fill $d; Put "$d\delete-everything" $Mark.Substring(0, $n); Refused "cut to $n of $($Mark.Length) bytes" $c $d }
	Fill $d; Put "$d\delete-everything" $Mark.Substring(0, $Mark.Length - 1); Run $c 'without its line break'; Expect 'gone' ([IO.Directory]::Exists($d)) $false
	Fill $d; [IO.File]::Delete("$d\config.json"); Put "$d\delete-everything" $Mark.Substring(0, $text + 40); Run $c 'cut, and no config.json'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
Case 'config-unreadable' { param($c, $d)
	foreach ($bad in '', 'secret', $Config.Substring(0, 300)) { Fill $d; Put "$d\config.json" $bad; Refused "a config.json of $($bad.Length) bytes" $c $d }
	Fill $d; $p = Hold "$d\config.json" 'None' 60; Refused 'config.json held open' $c $d; $p.Kill(); $p.WaitForExit()
	Run $c 'free'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
# The mark, or config.json, cannot be read.
foreach ($has in $true, $false) {
	Case "mark-held-moment-$has" { param($c, $d)
		Fill $d; if (-not $has) { [IO.File]::Delete("$d\config.json"); [IO.File]::Delete("$d\storage.key") }
		$p = Hold "$d\delete-everything" 'None' 1.5; Run $c "config.json there: $has"; $p.WaitForExit(); Expect 'gone' ([IO.Directory]::Exists($d)) $false }
	Case "mark-held-long-$has" { param($c, $d)
		Fill $d; if (-not $has) { [IO.File]::Delete("$d\config.json"); [IO.File]::Delete("$d\storage.key") }
		$p = Hold "$d\delete-everything" 'None' 60; Refused "config.json there: $has" $c $d; $p.Kill(); $p.WaitForExit()
		Run $c 'free'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
}
foreach ($f in 'config.json', 'delete-everything') { foreach ($right in 'R', 'RD') {
	Case "denied-$right-$f" { param($c, $d)
		Fill $d; icacls "$d\$f" /deny "tester:($right)" | Out-Null
		Refused "$f, $right denied" $c $d
		icacls "$d\$f" /remove:d tester | Out-Null; Run $c 'allowed again'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
} }
Case 'denied-R-mark-no-config' { param($c, $d)
	Fill $d; [IO.File]::Delete("$d\config.json"); icacls "$d\delete-everything" /deny 'tester:(R)' | Out-Null
	Refused 'the mark, R denied, no config.json' $c $d; Expect 'no new account' ([IO.File]::Exists("$d\config.json")) $false
	icacls "$d\delete-everything" /remove:d tester | Out-Null; Run $c 'allowed again'; Expect 'gone' ([IO.Directory]::Exists($d)) $false }
Case 'ordinary' { param($c, $d)
	Expect 'no profile' ([IO.Directory]::Exists($d)) $false
	Run $c 'an empty folder'; $key = ((Read "$d\config.json") | ConvertFrom-Json).public_key
	Expect 'has an account' ([bool]$key) $true
	Run $c 'again'; Expect 'same account' ((Read "$d\config.json") | ConvertFrom-Json).public_key $key }

# An ordinary start while another program has one of the profile's files open. Gives a profile with
# an account, a server that it was on, and a file with every name that a start looks at.
function Used($c, $d) {
	Put "$d\config.json" $Config
	$key = New-Object byte[] 32; $key[0] = 1
	$script:Print = Fingerprint $key
	$json = $Config | ConvertFrom-Json
	$server = [pscustomobject]@{ id = 1; name = 'Home'; short_name = 'Ho'; host = '127.0.0.1'; port = 1
		pinned_server_public_key = (Hex $key); pinned_server_fingerprint = $Print }
	$json | Add-Member -Force NoteProperty servers @($server)
	Put "$d\config.json" ($json | ConvertTo-Json -Depth 20)
	Put "$d\keys\$Print.json"; Put "$d\account.dat"; Put "$d\storage.key"; Put "$d\keys\own-messages.dat"
}
# A running client alone says that its input has ended.
function Started($out) { [bool]($out -match ': exit 0 ') -and [bool]($out -match 'stdin closed; exiting') -and -not ($out -match 'startup_failed|TIMEOUT') }
function Texts($d) { $t = @{}; foreach ($n in Tree $d) { if ($n -notlike '*\') { $t[$n] = Read "$d\$n" } }; $t }
# Locks all bytes of a file that it shares with everybody: it opens, and reading it fails.
function LockBytes($path) {
	$cmd = "`$f=[IO.File]::Open('$path','Open','ReadWrite','ReadWrite, Delete'); `$f.Lock(0, `$f.Length); [IO.File]::WriteAllText('$path.held',''); Start-Sleep 60"
	$p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-Command', "`"$cmd`"" -PassThru -WindowStyle Hidden
	while (-not [IO.File]::Exists("$path.held")) { Start-Sleep -Milliseconds 20 }
	[IO.File]::Delete("$path.held"); $p
}
# No start while FILE cannot be read: take does that, and giveBack ends it. Then there is one.
function NoStart($c, $d, $path, $failure, $take, $giveBack) {
	$tree = Tree $d; $text = Texts $d
	$held = & $take $path
	$clock = [Diagnostics.Stopwatch]::StartNew(); $out = @(Run $c 'without the file'); $took = $clock.ElapsedMilliseconds; $out
	& $giveBack $path $held
	Expect 'it says so' ([bool]($out -match "`"failure`":`"$failure`"") -and [bool]($out -match [regex]::Escape($path.Substring($path.LastIndexOf('\') + 1))) -and [bool]($out -match ': exit 1 ')) $true
	Expect 'it waited, once' ($took -gt 2900 -and $took -lt 7000) $true
	Expect 'no other file' (Tree $d) $tree
	Expect 'every file as it was' (@($tree | Where-Object { $_ -notlike '*\' -and (Read "$d\$_") -cne $text[$_] })) @()
	$out = @(Run $c 'with it'); $out; Expect 'it starts' (Started $out) $true
}
$Free = { param($path, $p) $p.Kill(); $p.WaitForExit() }
$Deny = { param($path) icacls $path /deny 'tester:(R)' | Out-Null }
$Allow = { param($path) icacls $path /remove:d tester | Out-Null }
foreach ($f in 'config.json', 'account.dat', 'key store') {
	Case "start-held-$f" { param($c, $d)
		Used $c $d; $path = if ($f -eq 'key store') { "$d\keys\$Print.json" } else { "$d\$f" }
		$out = @(Run $c 'free, first'); $out; Expect 'it starts' (Started $out) $true
		NoStart $c $d $path 'FileInUse' { param($path) Hold $path 'None' 60 } $Free
		$p = Hold $path 'None' 1.5; $out = @(Run $c 'held for a moment'); $out; $p.WaitForExit()
		Expect 'it starts' (Started $out) $true
		Expect 'the same account' ((Read "$d\config.json") | ConvertFrom-Json).public_key ($Config | ConvertFrom-Json).public_key }
	Case "start-denied-$f" { param($c, $d)
		Used $c $d; $path = if ($f -eq 'key store') { "$d\keys\$Print.json" } else { "$d\$f" }
		Run $c 'free, first'
		NoStart $c $d $path $(if ($f -eq 'config.json') { 'ConfigUnreadable' } else { 'FileUnreadable' }) $Deny $Allow }
}
Case 'start-locked-bytes' { param($c, $d)
	Used $c $d; Run $c 'free, first'
	NoStart $c $d "$d\keys\$Print.json" 'FileInUse' { param($path) LockBytes $path } $Free }
# The lock file, which no start may do without: two clients would write over each other's key store.
Case 'start-held-lock' { param($c, $d)
	Used $c $d; $lock = "$d\haychat.lock"; Put $lock ''
	$tree = Tree $d; $text = Texts $d
	$p = Hold $lock 'None' 60; $clock = [Diagnostics.Stopwatch]::StartNew(); $out = @(Run $c 'held'); $took = $clock.ElapsedMilliseconds; $out
	Expect 'it says so' ([bool]($out -match '"failure":"FileInUse"') -and [bool]($out -match 'haychat\.lock')) $true
	Expect 'it waited, once' ($took -gt 2900 -and $took -lt 7000) $true
	Put "$c\script.ui" "quit`n"
	$out = @(cmd /c "$Client --ui-script `"$c\script.ui`" --config-dir `"$c`" 2>nul"); $code = $LASTEXITCODE; $out | ForEach-Object { "    | $_" }
	Expect 'the window too' ($code -eq 1 -and [bool]($out -match '"ok":false,"cmd":"start"') -and [bool]($out -match 'haychat\.lock')) $true
	$p.Kill(); $p.WaitForExit()
	Expect 'no other file' (Tree $d) $tree
	Expect 'every file as it was' (@($tree | Where-Object { $_ -notlike '*\' -and (Read "$d\$_") -cne $text[$_] })) @()
	$p = Hold $lock 'None' 1.5; $out = @(Run $c 'held for a moment'); $out; $p.WaitForExit()
	Expect 'it starts' (Started $out) $true
	Expect 'with the lock' ([bool]($out -match 'Could not lock')) $false
	# Nor one that HayChat may not write.
	icacls $lock /deny 'tester:(W)' | Out-Null; $out = @(Run $c 'not allowed'); $out; icacls $lock /remove:d tester | Out-Null
	Expect 'it says so' ([bool]($out -match '"failure":"FileUnreadable"') -and [bool]($out -match 'haychat\.lock')) $true
	# A client that runs holds the lock in a way of its own.
	$i = New-Object Diagnostics.ProcessStartInfo; $i.FileName = (Resolve-Path $Client).Path; $i.WorkingDirectory = (Get-Location).Path
	$i.Arguments = "--headless --offline --name bob --config-dir `"$c`""; $i.UseShellExecute = $false
	$i.RedirectStandardInput = $true; $i.RedirectStandardOutput = $true
	$first = [Diagnostics.Process]::Start($i); Start-Sleep -Milliseconds 1000
	$clock = [Diagnostics.Stopwatch]::StartNew(); $out = @(Run $c 'beside another one'); $took = $clock.ElapsedMilliseconds; $out
	Expect 'already running' ([bool]($out -match 'ProfileLocked') -and [bool]($out -match 'exit 3 ')) $true
	Expect 'at once' ($took -lt 1500) $true
	Expect 'the first one still runs' $first.HasExited $false
	$first.StandardInput.Close(); $null = $first.StandardOutput.ReadToEnd(); $first.WaitForExit() }
"`n$bad failed"
exit [int]($bad -gt 0)
