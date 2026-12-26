<#
.SYNOPSIS
Builds the HayChat Windows client from source with the Odin release the project pins.

.DESCRIPTION
Downloads the Odin release pinned in dev\toolchain.env into odin\ (checked against its pinned
SHA-256), checks for the Visual Studio C++ build tools and Windows SDK that Odin links with
(and offers to install them with winget), builds the client and its picture decoder into
build\windows\, and copies the DLLs it needs next to it: SDL3.dll, SDL3_ttf.dll and
libopus-0.dll from Odin's vendor collection, and rnnoise.dll, haychat-webrtc-apm.dll and
haychat-video.dll from the HayChat release pinned in dev\toolchain.env. This picture decoder has
no libwebp, so the client shows no WebP pictures; the release and ./build.sh on Linux have it.

The server runs on Linux only; build it with ./build.sh on Linux. See docs\building.md.

Run it from PowerShell in the repository:
    powershell -ExecutionPolicy Bypass -File .\build.ps1 [client|deps|odin|clean] [-DebugBuild]

.PARAMETER Command
client (the default) builds the client. deps checks the build tools. odin installs the pinned
Odin into odin\ only. clean removes build\windows\.

.PARAMETER DebugBuild
Builds with -debug instead of -o:speed.

.PARAMETER InstallBuildTools
Installs the Visual Studio Build Tools with winget, if they are missing, without asking.
#>
[CmdletBinding()]
param(
	[Parameter(Position = 0)]
	[ValidateSet('client', 'deps', 'odin', 'clean')]
	[string]$Command = 'client',
	[switch]$DebugBuild,
	[switch]$InstallBuildTools
)

$ErrorActionPreference = 'Stop'
# Invoke-WebRequest's progress bar makes downloads many times slower in Windows PowerShell 5.1.
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol =
	[Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$RepoDir = $PSScriptRoot
$OdinRoot = Join-Path $RepoDir 'odin'
$OdinExe = Join-Path $OdinRoot 'odin.exe'
$OutDir = Join-Path $RepoDir 'build\windows'
$CacheDir = Join-Path $RepoDir '.cache\haychat-dlls'

$BuildToolsWingetID = 'Microsoft.VisualStudio.2022.BuildTools'
$BuildToolsOverride = '--passive --wait --add Microsoft.VisualStudio.Workload.VCTools ' +
	'--includeRecommended'

function Write-Step([string]$Message) {
	Write-Host "==> $Message"
}

function Stop-Build([string]$Message) {
	Write-Host "build.ps1: $Message" -ForegroundColor Red
	exit 1
}

# --- Pins ---

# Reads dev\toolchain.env (KEY=VALUE lines, the format dev/bootstrap-odin.sh reads).
function Read-Pins {
	$file = Join-Path $RepoDir 'dev\toolchain.env'
	$pins = @{}
	foreach ($line in [IO.File]::ReadAllLines($file)) {
		$line = $line.Trim()
		if ($line -eq '' -or $line.StartsWith('#')) {
			continue
		}
		if ($line -notmatch '^([A-Z0-9_]+)=(\S+)$') {
			Stop-Build "bad line in ${file}: $line"
		}
		$pins[$Matches[1]] = $Matches[2]
	}
	foreach ($key in 'ODIN_RELEASE', 'ODIN_COMMIT', 'ODIN_WINDOWS_AMD64_ASSET',
		'ODIN_WINDOWS_AMD64_SHA256',
		'HAYCHAT_DLL_RELEASE', 'HAYCHAT_DLL_ZIP_SHA256', 'HAYCHAT_DLL_BASE_URL') {
		if (-not $pins.ContainsKey($key)) {
			Stop-Build "$file has no $key"
		}
	}
	return $pins
}

# Downloads URL to PATH and checks its SHA-256.
function Get-CheckedFile([string]$URL, [string]$Path, [string]$SHA256) {
	$part = "$Path.part"
	Invoke-WebRequest -Uri $URL -OutFile $part -UseBasicParsing
	$actual = (Get-FileHash -Algorithm SHA256 -Path $part).Hash
	if ($actual -ne $SHA256) {
		Remove-Item -Force $part
		Stop-Build "$URL does not match its pinned SHA-256 in dev\toolchain.env (got $actual)"
	}
	Move-Item -Force $part $Path
}

# Unpacks a zip with Windows' tar.exe when there is one (much faster), else Expand-Archive.
function Expand-Zip([string]$Zip, [string]$Destination) {
	New-Item -ItemType Directory -Force -Path $Destination | Out-Null
	$tar = Get-Command tar.exe -ErrorAction SilentlyContinue
	if ($tar) {
		& $tar.Source -xf $Zip -C $Destination
		if ($LASTEXITCODE -eq 0) {
			return
		}
	}
	Expand-Archive -Path $Zip -DestinationPath $Destination -Force
}

# --- Odin ---

function Read-OdinStamp([string]$Stamp) {
	$values = @{ release = ''; platforms = '' }
	if (Test-Path $Stamp) {
		foreach ($line in [IO.File]::ReadAllLines($Stamp)) {
			if ($line -match '^(release|platforms)=(.*)$') {
				$values[$Matches[1]] = $Matches[2].Trim()
			}
		}
	}
	return $values
}

function Write-OdinStamp([string]$Stamp, [string]$Release, [string[]]$Platforms) {
	# LF line ends: dev/bootstrap-odin.sh reads the same file when odin\ is shared with Linux.
	$text = "release=$Release`nplatforms=$(($Platforms | Where-Object { $_ }) -join ' ')`n"
	[IO.File]::WriteAllText($Stamp, $text)
}

# Installs the Windows archive of the pinned Odin release into odin\, like
# dev/bootstrap-odin.sh --windows does on Linux. The root can hold the Linux archive too: the
# first archive installed provides every file, later ones add only the files it lacks.
function Install-Odin($Pins) {
	$release = $Pins['ODIN_RELEASE']
	$stamp = Join-Path $OdinRoot '.haychat-odin'
	New-Item -ItemType Directory -Force -Path $OdinRoot | Out-Null
	$installed = Read-OdinStamp $stamp
	$platforms = @($installed['platforms'] -split '\s+' | Where-Object { $_ })

	if (-not (Test-Path $stamp)) {
		if (Get-ChildItem -Force $OdinRoot) {
			Stop-Build "$OdinRoot is not empty and was not installed by this script"
		}
		Write-OdinStamp $stamp $release @()
	} elseif ($installed['release'] -ne $release) {
		Write-Step "Replacing Odin $($installed['release']) in odin\ with $release"
		Get-ChildItem -Force $OdinRoot | Remove-Item -Recurse -Force
		$platforms = @()
		Write-OdinStamp $stamp $release @()
	}

	if ($platforms -notcontains 'windows') {
		$asset = $Pins['ODIN_WINDOWS_AMD64_ASSET']
		$url = "https://github.com/odin-lang/Odin/releases/download/$release/$asset"
		# On the repository's volume, so the folders move into odin\ without copying.
		$work = Join-Path $RepoDir ('.cache\odin-download-' + [Guid]::NewGuid())
		New-Item -ItemType Directory -Force -Path $work | Out-Null
		try {
			Write-Step "Downloading $asset"
			$zip = Join-Path $work $asset
			Get-CheckedFile $url $zip $Pins['ODIN_WINDOWS_AMD64_SHA256']
			$extract = Join-Path $work 'extract'
			Expand-Zip $zip $extract
			$top = @(Get-ChildItem -Force $extract)
			if ($top.Count -ne 1 -or -not $top[0].PSIsContainer) {
				Stop-Build "$asset does not hold a single top-level folder"
			}
			$source = $top[0].FullName
			$existing = @(Get-ChildItem -Force $OdinRoot | Where-Object {
				$_.Name -ne '.haychat-odin'
			})
			if ($existing.Count -eq 0) {
				# A fresh root: move the archive's folders over whole.
				Get-ChildItem -Force $source | Move-Item -Destination $OdinRoot
			} else {
				# The Linux archive is there already: add only the files it lacks.
				Write-Step "Adding the Windows files to odin\"
				$prefix = $source.TrimEnd('\').Length + 1
				foreach ($file in Get-ChildItem -Recurse -Force -File $source) {
					$target = Join-Path $OdinRoot $file.FullName.Substring($prefix)
					if (-not (Test-Path -LiteralPath $target)) {
						$parent = Split-Path -Parent $target
						New-Item -ItemType Directory -Force -Path $parent | Out-Null
						Move-Item -LiteralPath $file.FullName -Destination $target
					}
				}
			}
		} finally {
			Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
		}
		$platforms += 'windows'
		Write-OdinStamp $stamp $release $platforms
	}

	if (-not (Test-Path $OdinExe)) {
		Stop-Build "$OdinExe is missing"
	}
	$version = (& $OdinExe version) -join ' '
	$short = $Pins['ODIN_COMMIT'].Substring(0, 7)
	if ($version -notlike "*:$short*") {
		Stop-Build "$OdinExe reports '$version', not commit $short (dev\toolchain.env)"
	}
	Write-Host $version
	# odin.exe finds its collections through ODIN_ROOT when it is set; one from your
	# environment must not point it at another Odin.
	$env:ODIN_ROOT = $OdinRoot
}

# --- Build tools ---

# The Visual Studio installation with the x64 C++ tools, or $null.
function Find-VisualStudio {
	$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
	if (-not (Test-Path $vswhere)) {
		return $null
	}
	$path = & $vswhere -latest -products * -property installationPath `
		-requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64
	if ($path) {
		return ($path | Select-Object -First 1)
	}
	return $null
}

# The newest Windows 10/11 SDK version with the x64 import libraries, or $null.
function Find-WindowsSDK {
	$lib = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Lib'
	if (-not (Test-Path $lib)) {
		return $null
	}
	$versions = Get-ChildItem -Directory $lib | Where-Object {
		Test-Path (Join-Path $_.FullName 'um\x64\kernel32.lib')
	} | Sort-Object { [Version]$_.Name } -Descending
	if ($versions) {
		return @($versions)[0].Name
	}
	return $null
}

function Test-BuildTools {
	$vs = Find-VisualStudio
	$sdk = Find-WindowsSDK
	if ($vs) {
		Write-Host "  ok       Visual Studio C++ build tools  $vs"
	} else {
		Write-Host '  MISSING  Visual Studio C++ build tools (MSVC x64)'
	}
	if ($sdk) {
		Write-Host "  ok       Windows SDK                    $sdk"
	} else {
		Write-Host '  MISSING  Windows SDK'
	}
	return [bool]($vs -and $sdk)
}

# Checks the build tools and, when they are missing, offers to install them with winget.
function Confirm-BuildTools {
	Write-Host 'Build tools:'
	if (Test-BuildTools) {
		return
	}
	$command = "winget install --id $BuildToolsWingetID --exact --source winget " +
		"--override `"$BuildToolsOverride`""
	Write-Host @"

Odin links Windows programs with Microsoft's C++ build tools and the Windows SDK. Install the
Visual Studio Build Tools with the "Desktop development with C++" workload (several GB):

    $command

Installing them accepts Microsoft's licence terms for the Visual Studio Build Tools.
"@
	$winget = Get-Command winget.exe -ErrorAction SilentlyContinue
	if (-not $winget) {
		Stop-Build ('winget is not available: install the Build Tools from ' +
			'https://visualstudio.microsoft.com/downloads/ and run this script again')
	}
	if (-not $InstallBuildTools) {
		$answer = Read-Host 'Install them now with winget? [y/N]'
		if ($answer -notmatch '^(y|yes)$') {
			Stop-Build 'the build tools are missing; the client was not built'
		}
	}
	& $winget.Source install --id $BuildToolsWingetID --exact --source winget `
		--accept-package-agreements --accept-source-agreements --override $BuildToolsOverride
	if ($LASTEXITCODE -ne 0) {
		Stop-Build "winget failed with exit code $LASTEXITCODE"
	}
	if (-not (Test-BuildTools)) {
		Stop-Build ('the build tools are still missing; open the Visual Studio Installer and ' +
			'add "Desktop development with C++"')
	}
}

# --- Build ---

# Copies rnnoise.dll, haychat-webrtc-apm.dll and haychat-video.dll from the pinned HayChat
# release's Windows zip (cached in .cache\haychat-dlls\) into build\windows\.
function Copy-ReleaseDLLs($Pins) {
	$tag = $Pins['HAYCHAT_DLL_RELEASE']
	$name = "haychat-client-$tag-windows-x86_64.zip"
	$zip = Join-Path $CacheDir $name
	New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null
	$cached = (Test-Path $zip) -and
		((Get-FileHash -Algorithm SHA256 -Path $zip).Hash -eq $Pins['HAYCHAT_DLL_ZIP_SHA256'])
	if (-not $cached) {
		Write-Step "Downloading the Windows DLLs from HayChat $tag"
		Get-CheckedFile "$($Pins['HAYCHAT_DLL_BASE_URL'])/$tag/$name" $zip `
			$Pins['HAYCHAT_DLL_ZIP_SHA256']
	}
	Add-Type -AssemblyName System.IO.Compression.FileSystem
	$archive = [IO.Compression.ZipFile]::OpenRead($zip)
	try {
		foreach ($dll in 'rnnoise.dll', 'haychat-webrtc-apm.dll', 'haychat-video.dll') {
			$entry = $archive.Entries | Where-Object { $_.Name -eq $dll } | Select-Object -First 1
			$target = Join-Path $OutDir $dll
			if ($entry) {
				[IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
			} else {
				Remove-Item -Force $target -ErrorAction SilentlyContinue
				Write-Warning ("HayChat $tag has no $dll; the client runs without it (move " +
					'HAYCHAT_DLL_RELEASE in dev\toolchain.env to a release that has it)')
			}
		}
	} finally {
		$archive.Dispose()
	}
}

# The libraries a 64-bit program names, as "Import kernel32.dll" for one that Windows loads at the
# start and "DelayImport ..." for one that waits for its first use. Read from the file, because
# Microsoft's tool for it is not on PATH.
function Get-ImportedLibraries([string]$Path) {
	$bytes = [IO.File]::ReadAllBytes($Path)
	$header = [BitConverter]::ToInt32($bytes, 0x3c)
	$sectionCount = [BitConverter]::ToUInt16($bytes, $header + 6)
	$firstSection = $header + 24 + [BitConverter]::ToUInt16($bytes, $header + 20)
	# Where in the file something is that the program finds at this address.
	$positionOf = {
		param([int64]$Address)
		for ($index = 0; $index -lt $sectionCount; $index++) {
			$section = $firstSection + 40 * $index
			$start = [BitConverter]::ToUInt32($bytes, $section + 12)
			$length = [BitConverter]::ToUInt32($bytes, $section + 16)
			if ($Address -ge $start -and $Address -lt $start + $length) {
				return [int]($Address - $start + [BitConverter]::ToUInt32($bytes, $section + 20))
			}
		}
		throw "$Path names a library at an address it does not have"
	}
	foreach ($list in @{ Kind = 'Import'; Directory = 1; EntryBytes = 20; NameAt = 12 },
		@{ Kind = 'DelayImport'; Directory = 13; EntryBytes = 32; NameAt = 4 }) {
		$address = [BitConverter]::ToUInt32($bytes, $header + 136 + 8 * $list.Directory)
		if ($address -eq 0) {
			continue
		}
		$entry = & $positionOf $address
		while (($name = [BitConverter]::ToUInt32($bytes, $entry + $list.NameAt)) -ne 0) {
			$first = & $positionOf $name
			$end = [Array]::IndexOf($bytes, [byte]0, $first)
			"$($list.Kind) " +
				[Text.Encoding]::ASCII.GetString($bytes, $first, $end - $first).ToLowerInvariant()
			$entry += $list.EntryBytes
		}
	}
}

# The client's lock-down lets the decoder load nothing else, and only at the start: see
# deploy/build-windows-picture-decoder.sh, which checks the same.
function Assert-DecoderImports([string]$Path) {
	$expected = 'DelayImport bcrypt.dll, Import kernel32.dll, Import ntdll.dll'
	$found = (Get-ImportedLibraries $Path | Sort-Object) -join ', '
	if ($found -ne $expected) {
		Remove-Item -Force $Path
		Stop-Build "the picture decoder may name only: $expected. It has: $found"
	}
}

function Build-Client($Pins) {
	Write-Step 'Building the Windows client'
	New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
	$flags = @('-o:speed')
	if ($DebugBuild) {
		$flags = @('-debug')
	}
	Push-Location $RepoDir
	try {
		& $OdinExe build client @flags "-out:$OutDir\haychat-client.exe"
		if ($LASTEXITCODE -ne 0) {
			Stop-Build "odin build failed with exit code $LASTEXITCODE"
		}
		# The program the client starts for each picture (#142). The linker's flags are explained
		# in deploy/build-windows-picture-decoder.sh.
		Write-Step 'Building the picture decoder'
		$linkFlags = '/SUBSYSTEM:WINDOWS /ENTRY:wmainCRTStartup /DELAYLOAD:bcrypt.dll delayimp.lib'
		& $OdinExe build picture-decoder @flags "-out:$OutDir\haychat-picture-decoder.exe" `
			"-extra-linker-flags:$linkFlags"
		if ($LASTEXITCODE -ne 0) {
			Stop-Build "odin build failed with exit code $LASTEXITCODE"
		}
		Assert-DecoderImports "$OutDir\haychat-picture-decoder.exe"
		# What a haychat:// link starts, without a console (#311).
		& $OdinExe build link-opener @flags -subsystem:windows `
			"-out:$OutDir\haychat-link-opener.exe"
		if ($LASTEXITCODE -ne 0) {
			Stop-Build "odin build of the link opener failed with exit code $LASTEXITCODE"
		}
	} finally {
		Pop-Location
	}
	# SDL3, SDL3_ttf, and the libopus the client loads for voice, from Odin's vendor collection.
	foreach ($dll in 'vendor\sdl3\SDL3.dll', 'vendor\sdl3\ttf\SDL3_ttf.dll',
		'vendor\sdl3\mixer\libopus-0.dll') {
		Copy-Item -Force (Join-Path $OdinRoot $dll) $OutDir
	}
	Copy-ReleaseDLLs $Pins
	Write-Step 'Done:'
	Get-ChildItem $OutDir -File | ForEach-Object { Write-Host "build\windows\$($_.Name)" }
}

# --- Main ---

$pins = Read-Pins
switch ($Command) {
	'clean' {
		Remove-Item -Recurse -Force $OutDir -ErrorAction SilentlyContinue
		Write-Step 'Removed build\windows'
	}
	'odin' {
		Install-Odin $pins
	}
	'deps' {
		Write-Host 'Build tools:'
		if (-not (Test-BuildTools)) {
			Write-Host ("Install them with: winget install --id $BuildToolsWingetID --exact " +
				"--override `"$BuildToolsOverride`"")
			exit 1
		}
	}
	'client' {
		Confirm-BuildTools
		Install-Odin $pins
		Build-Client $pins
	}
}
