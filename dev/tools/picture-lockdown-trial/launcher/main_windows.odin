package trial_launcher

// The launcher of the Windows trial (../README.md): stands for the client.

import "../../../../picture-decoder/attempts/targeting"
import "../blocks"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/windows"

RESULT_NAME :: "haychat-trial-result.txt"

// The lock-down the document recommends, whose layers are taken out one by one.
RECOMMENDED :: LockDown {
	"token+start",
	COMMON_LAYERS + {.RestrictedToken, .ContainedStart},
}

USAGE :: `usage: haychat-lockdown-trial.exe [PART...] [FOLDER...]
       haychat-lockdown-trial.exe decode PICTURE...

The parts: product, attempts, layers, cost, folders. Without one, all of them run. A FOLDER is
another place to start the decoder from, such as D:\ or a network share; the trial makes a folder
of its own there and removes it.
`

@(private = "file")
Part :: enum u8 {
	Product,
	Attempts,
	Layers,
	Cost,
	Folders,
}

@(private = "file")
result: strings.Builder

// What comes after these is somebody's own: the number of an account (the second one is that of a
// work or school account), and what is in a person's folder or registry.
@(private = "file", rodata)
PRIVATE_BEGINNINGS := [?]string {
	"\\REGISTRY\\USER\\",
	"\\Users\\",
	"S-1-5-21-",
	"S-1-12-1-",
}

// The line up to the first of them. All that follows goes, for a name may have anything in it.
@(private = "file")
withoutPrivateNames :: proc(line: string) -> string {
	for at in 0 ..< len(line) {
		for beginning in PRIVATE_BEGINNINGS {
			end := at + len(beginning)
			if end <= len(line) && strings.equal_fold(line[at:end], beginning) {
				return strings.concatenate({line[:end], "(left out)"}, context.temp_allocator)
			}
		}
	}
	return line
}

// To the console and to the result file, which goes to other people.
say :: proc(format: string, arguments: ..any) {
	line := withoutPrivateNames(fmt.tprintf(format, ..arguments))
	fmt.println(line)
	strings.write_string(&result, line)
	strings.write_string(&result, "\r\n")
}

// What is to be seen on a computer where HayChat can show pictures, for the short list at the end.
@(private = "file")
Finding :: struct {
	text:     string,
	asWanted: bool,
}
@(private = "file")
findings: [dynamic]Finding

expect :: proc(asWanted: bool, text: string) {
	append(&findings, Finding{strings.clone(text), asWanted})
}

// A list with only "yes" in it says nothing about a part that did not run.
@(private = "file")
expectParts :: proc(asked, ran: bit_set[Part]) {
	names :: proc(parts: bit_set[Part]) -> string {
		names := make([dynamic]string, context.temp_allocator)
		for part in parts {
			append(&names, strings.to_lower(fmt.tprint(part), context.temp_allocator))
		}
		return strings.join(names[:], ", ", context.temp_allocator)
	}
	text := fmt.tprintf(
		"%s ran: %s",
		asked == ~{} ? "all parts of the trial" : "the parts that were asked for",
		names(ran),
	)
	if ran != asked {
		text = fmt.tprintf("%s; NOT %s", text, names(asked - ran))
	}
	expect(ran == asked, text)
}

@(private = "file")
showFindings :: proc() {
	say("\n== In short\n")
	for finding in findings {
		say("%s  %s", finding.asWanted ? "yes" : "NO ", finding.text)
	}
}

main :: proc() {
	windows.SetConsoleOutputCP(.UTF8)
	code := run()
	// Started with a double click, the window would be gone with the last line.
	processes: [2]u32
	if GetConsoleProcessList(raw_data(processes[:]), 2) == 1 {
		fmt.println("\nPress Enter to close this window.")
		byte: [1]u8
		_, _ = os.read(os.stdin, byte[:])
	}
	os.exit(code)
}

@(private = "file")
run :: proc() -> int {
	parts: bit_set[Part]
	places := make([dynamic]Place)
	pictures: []string
	arguments: for argument, index in os.args[1:] {
		switch argument {
		case "product":
			parts += {.Product}
		case "attempts":
			parts += {.Attempts}
		case "layers":
			parts += {.Layers}
		case "cost":
			parts += {.Cost}
		case "folders":
			parts += {.Folders}
		case "decode":
			pictures = os.args[index + 2:]
			break arguments
		case:
			if !os.is_directory(argument) {
				fmt.eprint(USAGE)
				return 2
			}
			append(
				&places,
				Place {
					name = fmt.aprintf(
						"folder %d (%s)",
						len(places) + 1,
						kindOfDrive(argument),
					),
					folder = strings.trim_right(argument, "\\/"),
				},
			)
		}
	}
	if parts == {} {
		parts = ~{}
	}

	ownFolder := filepath.dir(os.args[0])
	programPath, _ := filepath.abs(
		strings.concatenate({ownFolder, "\\", blocks.DECODER_NAME}),
		context.allocator,
	)
	if !os.is_file(programPath) {
		fmt.eprintln(blocks.DECODER_NAME, "is not beside this program")
		return 1
	}
	program := windows.utf8_to_wstring(programPath, context.allocator)
	if len(pictures) > 0 {
		for path in pictures {
			showPicture(program, path)
		}
		return 0
	}

	folder := strings.concatenate(
		{
			os.get_env("TEMP", context.allocator),
			"\\",
			randomName("haychat-lockdown-trial-"),
		},
	)
	if os.make_directory(folder) != nil {
		fmt.eprintln("no folder can be made in %TEMP%")
		return 1
	}
	defer os.remove(folder)
	targets: targeting.Targets
	defer targeting.Targets_close(&targets)
	if !targeting.Targets_open(&targets, folder) {
		fmt.eprintln("the trial's own file, key, pipe, memory or port cannot be made")
		return 1
	}

	describeComputer(ownFolder)
	countSharedMemory()
	ran: bit_set[Part]
	if .Product in parts && showProduct(ownFolder, folder) {
		ran += {.Product}
	}
	showDecoding(program)
	if .Attempts in parts {
		showAttempts(program, &targets)
		ran += {.Attempts}
	}
	if .Layers in parts {
		showLayers(program, &targets)
		ran += {.Layers}
	}
	if .Cost in parts {
		showCost(programPath, folder)
		ran += {.Cost}
	}
	if .Folders in parts {
		inject_at(
			&places,
			0,
			Place{name = "the trial's folder", folder = ownFolder},
			Place{name = "the temporary folder", folder = folder},
			Place {
				name = "the temporary folder, marked as downloaded",
				folder = folder,
				downloaded = true,
			},
		)
		showFolders(programPath, places[:], &targets)
		ran += {.Folders}
	}
	expectParts(parts, ran)

	showFindings()

	resultPath := strings.concatenate({ownFolder, "\\", RESULT_NAME})
	if os.write_entire_file(resultPath, strings.to_string(result)) != nil {
		fmt.eprintln("\nthe result cannot be written to", RESULT_NAME)
		return 1
	}
	fmt.println("\nAll of this is also in", RESULT_NAME, "beside the program.")
	return 0
}

@(private = "file")
kindOfDrive :: proc(folder: string) -> string {
	if strings.has_prefix(folder, "\\\\") {
		return "network share"
	}
	root := windows.utf8_to_wstring(strings.concatenate({folder[:min(2, len(folder))], "\\"}))
	fileSystem: [32]u16
	GetVolumeInformationW(
		root,
		nil,
		0,
		nil,
		nil,
		nil,
		raw_data(fileSystem[:]),
		len(fileSystem),
	)
	name, _ := windows.wstring_to_utf8(windows.wstring(raw_data(fileSystem[:])), -1)
	kind: string
	switch GetDriveTypeW(root) {
	case 2:
		kind = "removable"
	case 3:
		kind = "fixed drive"
	case 4:
		kind = "network drive"
	case:
		kind = "other drive"
	}
	return strings.concatenate({kind, ", ", name})
}

@(private = "file")
describeComputer :: proc(ownFolder: string) {
	version := windows.OSVERSIONINFOEXW {
		dwOSVersionInfoSize = size_of(windows.OSVERSIONINFOEXW),
	}
	windows.RtlGetVersion(&version)
	path :: "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion"
	product: [128]u16
	productBytes := u32(size_of(product))
	revision: u32
	revisionBytes := u32(size_of(revision))
	RRF_RT_REG_SZ, RRF_RT_REG_DWORD :: 0x2, 0x10
	windows.RegGetValueW(
		windows.HKEY_LOCAL_MACHINE,
		windows.L(path),
		windows.L("ProductName"),
		RRF_RT_REG_SZ,
		nil,
		raw_data(product[:]),
		&productBytes,
	)
	windows.RegGetValueW(
		windows.HKEY_LOCAL_MACHINE,
		windows.L(path),
		windows.L("UBR"),
		RRF_RT_REG_DWORD,
		nil,
		&revision,
		&revisionBytes,
	)
	productName, _ := windows.wstring_to_utf8(windows.wstring(raw_data(product[:])), -1)
	token: windows.HANDLE
	windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_QUERY, &token)
	defer windows.CloseHandle(token)
	elevated := (^u32)(tokenInformation(token, .TokenElevation))^ != 0
	information: windows.SYSTEM_INFO
	windows.GetSystemInfo(&information)
	say("HayChat: trial of the picture decoder's lock-down on Windows (#142, I0)")
	say(
		"%s, version %d.%d.%d.%d, %d processors, %s, started from: %s",
		productName, // Windows 11 calls itself 10 here; from build 22000 on it is 11
		version.dwMajorVersion,
		version.dwMinorVersion,
		version.dwBuildNumber,
		revision,
		information.dwNumberOfProcessors,
		elevated ? "as administrator" : "as a normal user",
		kindOfDrive(ownFolder),
	)
}
