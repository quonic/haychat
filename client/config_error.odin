package client

import "../common"
import "core:bytes"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// Why a profile's config.json was not loaded (#298). The file holds the account: its identity key,
// its encryption keys and the servers with their pinned keys. A client that started on a part of it
// would make new keys for the rest, and its next save would put them over the old ones. So
// loadConfig takes the file whole or not at all, and a client that gets an error neither starts nor
// writes anything in the profile.
//
// What an error says goes to the screen, the log and scripts, and the file is full of secrets. So
// it names a place by its line and column (HayChat writes the file as one line) and by the name of
// the entry, and only names HayChat itself uses (CONFIG_NAME_TYPES): in a damaged file anything can
// stand where a name should, a key too.

ConfigErrorKind :: enum u8 {
	None,
	NoDirectory, // the profile's directory is not there and cannot be made
	NotSaved, // the profile has new keys, and they cannot be written to the disk
	Newer, // a newer HayChat has written the file (CONFIG_VERSION)
	ReadFailed, // the file is there, or may be, but cannot be read (cause)
	// another program has path open: this file, account.dat, a key store or haychat.lock
	// (start_files.odin)
	FileInUse,
	FileUnread, // one of these files, but not this one, cannot be read for another reason (cause)
	Empty,
	UTF16, // as some editors save "Unicode"
	ZeroByte, // no text has one: a part of the file was lost
	Syntax, // not JSON
	Repeated, // name is there twice in one object
	Value, // name's value has the wrong type, or is a number that does not fit
	KeyMissing, // a key without the one it goes with: name is there, other is not
	KeyInvalid, // name is not a key
	KeyMismatch, // name does not belong to other, or, when that is "", to the file's other keys
	Deleted, // the user had everything deleted here, and it is done now (delete_profile.odin)
	NotDeleted, // the same, but path cannot be deleted (cause)
	// The same, but the config at path is another account's, or damaged, so that nobody knows.
	NotTheDeleted,
	// The same, but the file at path has to be read first and cannot be: another program has it
	// open (DeletionInUse), or for another reason (cause). The next start goes on.
	DeletionInUse,
	DeletionUnread,
}

// The section of docs/client-configuration.md about these errors.
CONFIG_ERROR_DOCS_SECTION :: "A config that cannot be read"

ConfigError :: struct {
	kind:  ConfigErrorKind,
	path:  string, // of the file, or of the directory; owned
	place: json.Pos, // line 0 when there is none to name
	name:  string, // static; "" when there is none to name
	other: string, // static
	cause: os.Error,
	// Of a deletion: what else is still there and why, a line for each (ProfileDeletion_leftText).
	// Owned.
	left:  string,
}

ConfigError_deinit :: proc(err: ^ConfigError) {
	delete(err.path)
	delete(err.left)
	err^ = {}
}

// The mark says that there is a deletion to finish. When it is the file that cannot be read, nobody
// knows that.
@(private = "file")
deletionDuty :: proc(err: ConfigError) -> string {
	return strings.has_suffix(err.path, PROFILE_DELETE_MARK_NAME) ? "may have to" : "has to"
}

// One sentence for a person, a log line or a script.
ConfigError_text :: proc(err: ConfigError, allocator := context.temp_allocator) -> string {
	if err.kind == .None {
		return ""
	}
	#partial switch err.kind {
	case .NoDirectory:
		return fmt.aprintf(
			"HayChat did not start: it cannot make its settings folder %s",
			err.path,
			allocator = allocator,
		)
	case .NotSaved:
		return fmt.aprintf(
			"HayChat did not start: it made new keys but cannot save them in its settings file %s",
			err.path,
			allocator = allocator,
		)
	case .Newer:
		return fmt.aprintf(
			"HayChat did not start: this profile was used by a newer HayChat, and this version " +
			"cannot safely use its settings file %s. The file was left as it is",
			err.path,
			allocator = allocator,
		)
	case .FileInUse:
		return fmt.aprintf(
			"HayChat did not start: another program has the file %s open, and HayChat cannot do " +
			"without it. Nothing was changed",
			err.path,
			allocator = allocator,
		)
	case .FileUnread:
		return fmt.aprintf(
			"HayChat did not start: it cannot use the file %s (%s), and cannot do without it. " +
			"Nothing was changed",
			err.path,
			startFileCauseText(err.cause),
			allocator = allocator,
		)
	case .Deleted:
		return strings.clone(
			"HayChat has finished deleting everything that it had on this computer",
			allocator,
		)
	case .NotDeleted:
		return fmt.aprintf(
			"HayChat did not start: it is deleting everything that it has on this computer, and " +
			"cannot delete %s (%s)",
			pathInOneLine(err.path),
			profileDeleteErrorText(err.cause),
			allocator = allocator,
		)
	case .NotTheDeleted:
		return fmt.aprintf(
			"HayChat did not start: it was deleting everything of one account here, but the " +
			"settings file %s is not known to be that account's. Nothing more was deleted",
			err.path,
			allocator = allocator,
		)
	case .DeletionInUse:
		return fmt.aprintf(
			"HayChat did not start: it %s finish deleting everything that it has on this " +
			"computer, but another program has the file %s open. Nothing more was deleted",
			deletionDuty(err),
			pathInOneLine(err.path),
			allocator = allocator,
		)
	case .DeletionUnread:
		if err.cause == .Permission_Denied {
			return fmt.aprintf(
				"HayChat did not start: it %s finish deleting everything that it has on " +
				"this computer, but is not allowed to read the file %s. Nothing more was deleted",
				deletionDuty(err),
				pathInOneLine(err.path),
				allocator = allocator,
			)
		}
		return fmt.aprintf(
			"HayChat did not start: it %s finish deleting everything that it has on this " +
			"computer, but cannot read the file %s (%s). Nothing more was deleted",
			deletionDuty(err),
			pathInOneLine(err.path),
			os.error_string(err.cause),
			allocator = allocator,
		)
	}
	what: string
	switch err.kind {
	case .None, .NoDirectory, .NotSaved, .Newer, .FileInUse, .FileUnread:
	case .Deleted, .NotDeleted, .NotTheDeleted, .DeletionInUse, .DeletionUnread:
	case .ReadFailed:
		what = startFileCauseText(err.cause)
	case .Empty:
		what = "it is empty"
	case .UTF16:
		what = "it is saved as UTF-16, not as UTF-8"
	case .ZeroByte:
		what = "there is a zero byte, so the file is damaged"
	case .Syntax:
		what = "this is not valid JSON"
		if len(err.name) > 0 {
			what = fmt.tprintf("at or after %q this is not valid JSON", err.name)
		}
	case .Repeated:
		what = fmt.tprintf("%q is there twice", err.name)
	case .Value:
		what = "a value has the wrong type or is a number that does not fit"
		if len(err.name) > 0 {
			what = fmt.tprintf(
				"the value of %q has the wrong type or is a number that does not fit",
				err.name,
			)
		}
	case .KeyMissing:
		what = fmt.tprintf("%q is there, but %q is not", err.name, err.other)
	case .KeyInvalid:
		what = fmt.tprintf("%q is not a valid key", err.name)
	case .KeyMismatch:
		if len(err.other) > 0 {
			what = fmt.tprintf("%q does not belong to %q", err.name, err.other)
		} else {
			what = fmt.tprintf("%q does not belong to the keys in the file", err.name)
		}
	}
	place := ""
	if err.place.line > 0 {
		place = fmt.tprintf(
			"%sline %d, column %d: ",
			// A parser notices a missing comma or quote only later, often on the next line.
			err.kind == .Syntax ? "near " : "",
			err.place.line,
			err.place.column,
		)
	}
	return fmt.aprintf(
		"HayChat did not start: it cannot read all of its settings file %s (%s%s). " +
		"The file was left as it is",
		err.path,
		place,
		what,
		allocator = allocator,
	)
}

// What to do about it, for the window's message box after ConfigError_text.
ConfigError_advice :: proc(err: ConfigError) -> string {
	#partial switch err.kind {
	case .NoDirectory:
		return "Check that the folder above it is there and that you may write to it."
	case .NotSaved:
		return "Check that you may write to its folder and that the disk is not full. An account " +
			"made with keys that are not saved would be lost when you close HayChat."
	case .Newer:
		return "Start the newer HayChat, or update this one. Do not delete the file: it holds " +
			"your account's keys."
	case .FileInUse:
		return "Wait a moment, close the other program if you know which one it is, and start " +
			"HayChat again. Often it is a virus scanner, a backup or a program that copies files " +
			"to another computer. Do not delete the file."
	case .FileUnread:
		return "Check that the disk is there and that you may read and change the file, then " +
			"start HayChat again. Do not delete the file. If it is lost for good, move it away: " +
			"HayChat then starts without what was in it."
	case .Deleted:
		return "You asked for that before HayChat was closed. When you start it again, it is new " +
			"here and has no account."
	case .NotDeleted:
		return "Close every other program that may have it open, or delete it yourself. Then " +
			"start HayChat again."
	case .NotTheDeleted:
		return "To keep the account in the settings file, delete the file \"" +
			PROFILE_DELETE_MARK_NAME +
			"\" beside it. To delete everything, delete the settings file, which has that " +
			"account's key. Then start HayChat again."
	case .DeletionInUse:
		return "HayChat goes on with it at the next start. So wait a moment, close the other " +
			"program if you know which one it is, and start HayChat again."
	case .DeletionUnread:
		return "HayChat goes on with it as soon as it can read the file. Check that the disk is " +
			"there and that you may read the file, then start HayChat again."
	case .ReadFailed:
		return "Check that the disk is there and that you may read the file, then start again."
	case .UTF16:
		return "Open the file in the editor you saved it with and save it as UTF-8."
	case .KeyMismatch:
		if err.name == "encryption_key_signature" {
			return "If you changed a key in the file yourself, delete the entry " +
				"\"encryption_key_signature\" and start HayChat again: it then signs the keys " +
				"that are there. If not, put a copy of the file back."
		}
		if err.name == "device_lists" {
			return "If you put another account's key into the file yourself, delete the entries " +
				"\"device_lists\", \"own_devices\", \"told_device_names\", " +
				"\"lost_devices\" and \"device_private_key\" as well. If not, put a copy of the file back."
		}
	}
	return "It holds your account's keys, so HayChat does not make a new one in its place. " +
		"Correct the file or put a copy of it back. If you have a key backup, you can move the " +
		"file away, start HayChat and restore the backup."
}

// SDL's own message box, on X11, makes each line as wide as its text is.
CONFIG_ERROR_DIALOG_COLUMNS :: 80

// All of the window's message box, with lines of at most CONFIG_ERROR_DIALOG_COLUMNS bytes unless a
// word (a path) is longer. In the temporary allocator.
ConfigError_dialogText :: proc(err: ConfigError) -> string {
	builder := strings.builder_make(context.temp_allocator)
	writeDialogLines(&builder, fmt.tprintf("%s.", ConfigError_text(err)))
	if len(err.left) > 0 {
		strings.write_string(&builder, "\n\n")
		isDone := err.kind == .Deleted
		heading := isDone ? "HayChat left these where they are:" : "These are still there too:"
		strings.write_string(&builder, heading)
		for line in strings.split_lines(err.left, context.temp_allocator) {
			strings.write_string(&builder, "\n- ") // as a line may need two
			writeDialogLines(&builder, line, column = 2)
		}
	}
	strings.write_string(&builder, "\n\n")
	writeDialogLines(&builder, ConfigError_advice(err))
	if !ConfigError_isDeletion(err) {
		strings.write_string(&builder, "\n\n")
		more :: "More about this is in docs/client-configuration.md, %q."
		writeDialogLines(&builder, fmt.tprintf(more, CONFIG_ERROR_DOCS_SECTION))
	}
	return strings.to_string(builder)
}

@(private = "file")
writeDialogLines :: proc(builder: ^strings.Builder, paragraph: string, column := 0) {
	column := column
	for word, index in strings.split(paragraph, " ", context.temp_allocator) {
		if index > 0 {
			wraps := column + 1 + len(word) > CONFIG_ERROR_DIALOG_COLUMNS
			strings.write_byte(builder, wraps ? '\n' : ' ')
			column = wraps ? 0 : column + 1
		}
		strings.write_string(builder, word)
		column += len(word)
	}
}

// Whether the profile is being deleted and there is nothing wrong with the file.
ConfigError_isDeletion :: proc(err: ConfigError) -> bool {
	#partial switch err.kind {
	case .Deleted, .NotDeleted, .NotTheDeleted, .DeletionInUse, .DeletionUnread:
		return true
	}
	return false
}

// The harness's startup_failed failure.
ConfigError_failure :: proc(err: ConfigError) -> string {
	#partial switch err.kind {
	case .NoDirectory, .NotSaved:
		return "ConfigNotSaved"
	case .FileInUse:
		return "FileInUse"
	case .FileUnread:
		return "FileUnreadable"
	case .Newer:
		return "ConfigNewer"
	case .Deleted:
		return "ProfileDeleted"
	case .NotDeleted, .NotTheDeleted, .DeletionInUse, .DeletionUnread:
		return "ProfileNotDeleted"
	}
	return "ConfigUnreadable"
}

// Reads the config file at path. found is false when there is none. On an error config is empty
// and nothing on the disk has changed. isStart: waits for one that cannot be read now
// (start_files.odin).
readConfigFile :: proc(
	path: string,
	isStart := false,
) -> (
	config: Config,
	found: bool,
	err: ConfigError,
) {
	data: []u8
	readErr: os.Error
	if isStart {
		state: StartFileState
		data, state, readErr = startFileRead(path)
		#partial switch state {
		case .InUse:
			return {}, true, startFileError(path, state, readErr)
		case .Missing:
			return {}, false, {}
		}
	} else {
		data, readErr = os.read_entire_file_from_path(path, context.allocator)
	}
	if readErr != nil {
		if readErr == os.General_Error.Not_Exist {
			// A link to a file that is not there now, on a disk that is not mounted say, is a
			// config all the same: a save would replace the link.
			_, linkErr := os.lstat(path, context.temp_allocator)
			if linkErr != nil {
				return {}, false, {}
			}
		}
		return {}, true, {kind = .ReadFailed, path = strings.clone(path), cause = readErr}
	}
	defer common.wipeAndDeleteBytes(&data)

	err = configParse(data, &config)
	if err.kind == .None {
		switch {
		case config.config_version > CONFIG_VERSION:
			err.kind = .Newer // in a form configIsNewer does not read
		case config.config_version < 0:
			err.kind, err.name = .Value, "config_version"
		case:
			// First: which key signed the rest is seen by whether this computer has its own.
			if name := Config_loadDeviceKeys(&config); len(name) > 0 {
				err.kind, err.name = .KeyInvalid, name
			} else {
				err.kind, err.name, err.other = configCheckKeys(config)
			}
			if err.kind == .None {
				err.kind, err.name, err.other = configCheckDevices(&config)
			}
		}
		if len(err.name) > 0 {
			err.place = configNamePlace(data, err.name)
		}
	}
	if err.kind != .None {
		err.path = strings.clone(path)
		Config_deinit(&config)
		return config, true, err
	}
	Config_keepUnknown(&config, data)
	return config, true, err
}

// Fills config from the file's bytes. After an error (its path is left to the caller) config holds
// what came before it.
@(private = "file")
configParse :: proc(data: []u8, config: ^Config) -> ConfigError {
	// A power cut can leave a file of the right length full of zeros on some file systems.
	if len(strings.trim(string(data), " \t\r\n\x00")) == 0 {
		return {kind = .Empty}
	}
	if bytes.has_prefix(data, {0xff, 0xfe}) || bytes.has_prefix(data, {0xfe, 0xff}) {
		return {kind = .UTF16}
	}
	// The JSON reader takes one inside a string as it is, and a name with one is an unknown name:
	// the entry would be ignored and made anew.
	if at := bytes.index_byte(data, 0); at >= 0 {
		before := data[:at]
		return {
			kind = .ZeroByte,
			place = {
				offset = at,
				line = 1 + bytes.count(before, {'\n'}),
				column = at - bytes.last_index_byte(before, '\n'),
			},
		}
	}
	// Before anything in it can be called wrong.
	if configIsNewer(data) {
		return {kind = .Newer}
	}
	// A number that does not fit would otherwise wrap around and be saved as another one.
	parseErr := json.unmarshal(data, config, flags = {.Disallow_Integer_Wrap})
	#partial switch problem in parseErr {
	case nil:
		// null fills any type, and would be a profile without an identity key.
		tokenizer := json.make_tokenizer(string(data))
		if first, _ := json.get_token(&tokenizer); first.kind != .Open_Brace {
			return {kind = .Value, place = first.pos}
		}
		return {}
	case json.Unsupported_Type_Error:
		defer delete(problem.field)
		return {
			kind = .Value,
			place = problem.token.pos,
			name = configKnownName(problem.field),
		}
	case json.Unmarshal_Data_Error:
		if problem == .Multiple_Use_Field {
			place, name := configRepeatedName(data)
			return {kind = .Repeated, place = place, name = name}
		}
	}
	place, name := configSyntaxErrorPlace(data)
	return {kind = .Syntax, place = place, name = name}
}

// Whether the keys that are in the file are keys and belong together. A profile without an identity
// key or without encryption keys is in order: it gets new ones (ensureIdentityKeys,
// ensureEncryptionKey). So is a version 1 encryption key, which has no ML-KEM seed (from before
// protocol 39), and one without a signature, which the client then makes (docs/
// client-configuration.md names that as the way to use a key under another identity). Everything
// else that does not fit is damage or a slip of the hand, and no reason to give the account a new
// key.
@(private = "file")
configCheckKeys :: proc(config: Config) -> (kind: ConfigErrorKind, name, other: string) {
	identity: common.IdentityPublicKeyBytes
	hasIdentity := len(config.private_key) > 0
	if !hasIdentity && config.account_key_locked {
		// The account key is in account.dat, and this computer goes by a key of its own.
		if len(config.public_key) == 0 {
			return .KeyMissing, "account_key_locked", "public_key"
		}
		if !config.device.isSet {
			return .KeyMissing, "account_key_locked", "device_private_key"
		}
		publicOK: bool
		if identity, publicOK = common.identityPublicKeyFromHex(config.public_key); !publicOK {
			return .KeyInvalid, "public_key", ""
		}
	} else if hasIdentity != (len(config.public_key) > 0) {
		if hasIdentity {
			return .KeyMissing, "private_key", "public_key"
		}
		return .KeyMissing, "public_key", "private_key"
	}
	if hasIdentity {
		privateKey, privateOK := common.identityPrivateKeyFromHex(config.private_key)
		defer crypto.zero_explicit(&privateKey, size_of(privateKey))
		if privateOK {
			identity, privateOK = common.identityPublicKeyFromPrivateKey(privateKey)
		}
		if !privateOK {
			return .KeyInvalid, "private_key", ""
		}
		publicKey, publicOK := common.identityPublicKeyFromHex(config.public_key)
		if !publicOK {
			return .KeyInvalid, "public_key", ""
		}
		if identity != publicKey {
			return .KeyMismatch, "public_key", "private_key"
		}
	}

	if len(config.encryption_private_key) == 0 {
		switch {
		case len(config.encryption_public_key) > 0:
			return .KeyMissing, "encryption_public_key", "encryption_private_key"
		case len(config.encryption_kem_seed) > 0:
			return .KeyMissing, "encryption_kem_seed", "encryption_private_key"
		case len(config.encryption_key_signature) > 0:
			return .KeyMissing, "encryption_key_signature", "encryption_private_key"
		}
		return .None, "", ""
	}
	if len(config.encryption_public_key) == 0 {
		return .KeyMissing, "encryption_private_key", "encryption_public_key"
	}
	encryptionPrivate: common.EncryptionPrivateKeyBytes
	defer crypto.zero_explicit(&encryptionPrivate, size_of(encryptionPrivate))
	if !common.decodeHexIntoBuffer(config.encryption_private_key, encryptionPrivate[:]) {
		return .KeyInvalid, "encryption_private_key", ""
	}
	encryptionPublic: common.EncryptionPublicKeyBytes
	if !common.decodeHexIntoBuffer(config.encryption_public_key, encryptionPublic[:]) {
		return .KeyInvalid, "encryption_public_key", ""
	}
	encryptionPair := common.encryptionKeyPairFromPrivateKey(encryptionPrivate)
	defer common.EncryptionKeyPair_wipe(&encryptionPair)
	if encryptionPair.publicKey != encryptionPublic {
		return .KeyMismatch, "encryption_public_key", "encryption_private_key"
	}
	// The signature covers the identity key, the encryption keys and the time. With a new identity
	// key it is made again.
	hasSignature :=
		(hasIdentity || config.account_key_locked) && len(config.encryption_key_signature) > 0
	if len(config.encryption_kem_seed) == 0 {
		// Only a version 1 signature goes without a seed. Next to a version 2 one the seed is lost.
		bundle := common.EncryptionKeyBundle {
			identityPublicKey   = identity,
			encryptionPublicKey = encryptionPublic,
			createdAt           = config.encryption_key_created_at,
		}
		if hasSignature &&
		   (!common.decodeHexIntoBuffer(config.encryption_key_signature, bundle.signature[:]) ||
				   !common.verifyEncryptionKeyBundleV1(bundle)) {
			return .KeyMismatch, "encryption_key_signature", ""
		}
		return .None, "", ""
	}
	seed: common.KEMSeedBytes
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !common.decodeHexIntoBuffer(config.encryption_kem_seed, seed[:]) {
		return .KeyInvalid, "encryption_kem_seed", ""
	}
	// Any 64 bytes are a seed, so only the signature tells a damaged one.
	if hasSignature {
		pair, _, signed := Config_encryptionKey(config)
		common.EncryptionKeyPair_wipe(&pair)
		if !signed {
			return .KeyMismatch, "encryption_key_signature", ""
		}
	}
	return .None, "", ""
}

// The same for the account's devices (config_devices.odin). A computer that started without its own
// key (Config_loadDeviceKeys) would be another device, and without a list it would forget which
// ones were removed.
@(private = "file")
configCheckDevices :: proc(config: ^Config) -> (kind: ConfigErrorKind, name, other: string) {
	known, ok := Config_deviceLists(config^)
	common.KnownDeviceLists_deinit(&known)
	if !ok && len(config.device_lists) > 0 {
		return .KeyMismatch, "device_lists", "public_key"
	}
	return .None, "", ""
}

// ── Places in the file ───────────────────────────────────────────

// Whose fields are the names config.json can have.
@(private = "file")
CONFIG_NAME_TYPES := [?]typeid{Config, Server, ServerUserVoice}

// text as HayChat's own copy of an entry's name (static), or "" when it is none.
@(private = "file")
configKnownName :: proc(text: string) -> string {
	for type in CONFIG_NAME_TYPES {
		if name := configFieldName(type, text); len(name) > 0 {
			return name
		}
	}
	return ""
}

// Goes through a file's names in order, also of one that is not JSON to its end.
@(private = "file")
ConfigNameScan :: struct {
	tokenizer: json.Tokenizer,
	previous:  json.Token,
	opened:    int, // objects so far
	// The objects the place is in, by the order they were opened; the outermost is 1. In the
	// temporary allocator.
	objects:   [dynamic]int,
}

@(private = "file")
configNameScan :: proc(data: []u8) -> ConfigNameScan {
	return {
		tokenizer = json.make_tokenizer(string(data)),
		objects = make([dynamic]int, context.temp_allocator),
	}
}

// The next name (configKnownName) and its place. ok is false at the end, or where the text is no
// longer made of JSON's words.
@(private = "file")
ConfigNameScan_next :: proc(
	scan: ^ConfigNameScan,
) -> (
	token: json.Token,
	name: string,
	ok: bool,
) {
	for {
		current, _ := json.get_token(&scan.tokenizer)
		previous := scan.previous
		scan.previous = current
		#partial switch current.kind {
		case .EOF, .Invalid:
			return {}, "", false
		case .Open_Brace:
			scan.opened += 1
			append(&scan.objects, scan.opened)
		case .Close_Brace:
			if len(scan.objects) > 0 {
				pop(&scan.objects)
			}
		case .Colon:
			// Only names stand before a colon.
			return previous, configKnownName(strings.trim(previous.text, "\"'")), true
		}
	}
}

// Where the outermost object's entry with name is.
@(private = "file")
configNamePlace :: proc(data: []u8, name: string) -> json.Pos {
	scan := configNameScan(data)
	for {
		token, found := ConfigNameScan_next(&scan) or_break
		if len(scan.objects) == 1 && found == name {
			return token.pos
		}
	}
	return {}
}

// The first name that one object has twice.
@(private = "file")
configRepeatedName :: proc(data: []u8) -> (place: json.Pos, name: string) {
	Entry :: struct {
		name:   string,
		object: int,
	}
	seen := make(map[Entry]bool, context.temp_allocator)
	scan := configNameScan(data)
	for {
		token, found := ConfigNameScan_next(&scan) or_break
		if len(found) == 0 || len(scan.objects) == 0 {
			continue
		}
		entry := Entry{found, scan.objects[len(scan.objects) - 1]}
		if entry in seen {
			return token.pos, found
		}
		seen[entry] = true
	}
	return {}, ""
}

// Where text that is not JSON stops being it, and the last name before that.
@(private = "file")
configSyntaxErrorPlace :: proc(data: []u8) -> (place: json.Pos, name: string) {
	parser := json.make_parser_from_bytes(
		data,
		json.DEFAULT_SPECIFICATION,
		true,
		mem.nil_allocator(),
	)
	at := parser.curr_token
	if json.validate_value(&parser) {
		at = parser.curr_token // something after the end
	} else {
		// The parser has stepped over a word it did not expect, but not over one that is no
		// value. What came before tells the two apart.
		at = parser.prev_token
		#partial switch at.kind {
		case .Colon, .Comma, .Open_Bracket:
			at = parser.curr_token
		case .Invalid:
			if at.line == 0 {
				at = parser.curr_token // the first word of the file
			}
		}
	}
	scan := configNameScan(data)
	for {
		token, found := ConfigNameScan_next(&scan) or_break
		if token.offset >= at.offset {
			break
		}
		name = found
	}
	return at.pos, name
}
