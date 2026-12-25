#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

# windows-vm.sh — Windows virtual machines for trying the Windows client by hand: Windows Server
# 2025, Windows 10, Windows 11. Manual, never in CI. docs/windows-vm.md is the guide.
#
# Usage:
#   dev/windows-vm.sh create --iso ISO [--windows server|10|11]
#                                install Windows unattended, then take the snapshot "clean".
#                                "server" (the default) is the evaluation of Windows Server 2025;
#                                10 and 11 are the Pro edition, not activated, and need a VM name
#                                of their own (HAYCHAT_VM_NAME)
#   dev/windows-vm.sh update     go back to "clean", install everything that Windows Update has
#                                (Windows 10 and 11), then take the snapshot "updated"
#   dev/windows-vm.sh start      start the VM and wait until its desktop is signed in
#   dev/windows-vm.sh stop       shut it down
#   dev/windows-vm.sh status     its state, address, snapshot and disk use
#   dev/windows-vm.sh ssh [COMMAND]
#                                PowerShell as Administrator, outside the desktop session
#   dev/windows-vm.sh copy FILE... DIR
#                                copy files or directories into the VM (DIR like C:/haychat-test)
#   dev/windows-vm.sh fetch PATH... DIR
#                                copy files from the VM into a directory here
#   dev/windows-vm.sh desktop [OPTIONS] -- PROGRAM [ARGS...]
#                                run a program as the user "tester" on the VM's desktop, print
#                                its output and return its exit status
#         --cwd DIR              its working directory (default C:\haychat-test)
#         --env NAME=VALUE       an environment variable, repeatable
#         --stdin FILE           a file here that becomes its standard input
#         --timeout SECONDS      stop waiting, exit 124 (default 600)
#         --detach               start it, print the job's name and return
#   dev/windows-vm.sh collect JOB [SECONDS]
#                                wait for a detached job and print its output
#   dev/windows-vm.sh screenshot FILE.png
#   dev/windows-vm.sh link SERVER_PORT [VM_PORT]
#                                until interrupted, let programs in the VM reach a UDP server on
#                                this host's 127.0.0.1:SERVER_PORT as 127.0.0.1:VM_PORT
#   dev/windows-vm.sh wav FILE   copy what the VM played on "wav" speakers since its sound card
#                                was last opened (WAV, 48 kHz stereo)
#   dev/windows-vm.sh revert [SNAPSHOT]
#                                go back to the snapshot "clean", or to another one
#   dev/windows-vm.sh destroy    delete the VM, its volumes and its secrets
#
# It works only on a domain carrying its own mark (libvirt metadata), and only on volumes whose
# names start with the VM's name. The Windows ISO is copied into the storage pool for the
# installation, so that libvirt never relabels or changes the original.
#
# Environment: HAYCHAT_VM_NAME (default haychat-win; must start with haychat-win),
# HAYCHAT_VM_MEMORY_MB (10240), HAYCHAT_VM_VCPUS (8), HAYCHAT_VM_DISK_GB (60, for Windows 10 and 11
# 80), HAYCHAT_VM_STATE (the SSH key and generated passwords; default ~/.local/share/haychat-vm,
# and for a VM with another name than haychat-win the directory of that name in it).

VM=${HAYCHAT_VM_NAME:-haychat-win}
MEMORY_MB=${HAYCHAT_VM_MEMORY_MB:-10240}
VCPUS=${HAYCHAT_VM_VCPUS:-8}
DISK_GB=${HAYCHAT_VM_DISK_GB:-}
POOL=default
MARK_URI=https://git.spyingwind.com/quonic/haychat/windows-vm
SNAPSHOT=clean
UPDATED_SNAPSHOT=updated
export LIBVIRT_DEFAULT_URI=qemu:///system

script_dir=$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd)
files_dir="$script_dir/windows-vm"
state=${XDG_DATA_HOME:-$HOME/.local/share}/haychat-vm
[[ "$VM" == haychat-win ]] || state=$state/$VM
state=${HAYCHAT_VM_STATE:-$state}
key="$state/id_ed25519"
# QEMU writes the WAV file itself, as its own user and confined by SELinux.
wav_dir=/var/tmp/$VM-audio

DISK_VOLUME=$VM.qcow2
INSTALL_VOLUME=$VM-install.iso
ANSWER_VOLUME=$VM-answer.iso

die() {
	echo "windows-vm.sh: $*" >&2
	exit 1
}

log_step() {
	echo "==> $*" >&2
}

usage() {
	awk 'NR > 4 && /^#/ { sub(/^# ?/, ""); print; next } NR > 5 { exit }' "$0"
}

# ── The domain and its mark ───────────────────────────────────────

vm_exists() {
	virsh dominfo "$VM" >/dev/null 2>&1
}

vm_mark() {
	virsh metadata "$VM" "$MARK_URI" --config 2>/dev/null || true
}

# Every command that touches a domain calls this first.
require_own_vm() {
	vm_exists || die "there is no VM $VM; make it with: dev/windows-vm.sh create --iso ISO"
	[[ "$(vm_mark)" == *made-by=?dev/windows-vm.sh?* ]] \
		|| die "the domain $VM was not made by this script; leaving it alone"
}

# Before anything that deletes what is on the disk. The script never makes a display, so with one
# somebody works in this VM by hand.
require_no_display() {
	local xml
	xml=$(virsh dumpxml --inactive "$VM") \
		|| die "cannot find out whether somebody added a display to $VM; leaving it alone"
	[[ "$xml" != *'<graphics'* ]] \
		|| die "somebody added a display to $VM and may have files in it, which $1 would" \
			"delete (docs/windows-vm.md, A Display That Somebody Added)"
}

vm_state() {
	virsh domstate "$VM"
}

wait_for_state() {
	local wanted=$1 deadline=$((SECONDS + $2))
	until [[ "$(vm_state)" == "$wanted" ]]; do
		((SECONDS < deadline)) || die "$VM is not \"$wanted\" after $2 s"
		sleep 2
	done
}

# The VM's address, or nothing (virsh fails while the VM is off).
vm_ip() {
	# Read to its end: a reader that stops early would end virsh with SIGPIPE.
	virsh domifaddr "$VM" --source lease 2>/dev/null \
		| awk '/ipv4/ && !found { sub(/\/.*/, "", $4); print $4; found = 1 }' || true
}

require_ip() {
	local ip
	ip=$(vm_ip)
	[[ -n "$ip" ]] || die "$VM has no address (is it running?)"
	echo "$ip"
}

ssh_options=(
	-i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10
	-o "UserKnownHostsFile=$state/known_hosts" -o StrictHostKeyChecking=accept-new
	-o LogLevel=ERROR
	# A VM that restarts would else leave the connection hanging.
	-o ServerAliveInterval=30 -o ServerAliveCountMax=4
)

vm_ssh() {
	local ip
	ip=$(require_ip)
	# shellcheck disable=SC2029  # the command is meant for the VM
	ssh "${ssh_options[@]}" "Administrator@$ip" "$@"
}

# A script on the VM, with its exit status. The shell there is PowerShell, which would make every
# other status than 0 a 1.
vm_script() {
	vm_ssh "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $*; exit \$LASTEXITCODE"
}

wait_for() {
	local what=$1 seconds=$2 deadline
	shift 2
	deadline=$((SECONDS + seconds))
	# In a subshell, or what a trap says in the middle of it (undo_update) would go there too.
	until ("$@") >/dev/null 2>&1; do
		((SECONDS < deadline)) || die "$what: nothing after $seconds s"
		sleep 3
	done
}

desktop_is_ready() {
	[[ -n "$(vm_ip)" ]] || return 1
	vm_ssh 'if ((Test-Path C:\haychat-setup.done) -and
		(Get-Process explorer -IncludeUserName -ErrorAction SilentlyContinue |
			Where-Object UserName -like "*\tester")) { exit 0 } else { exit 1 }' </dev/null
}

# ── Sound goes to a file ──────────────────────────────────────────

# /var/tmp is everybody's: the name may be taken by somebody else's directory or a link.
wav_dir_is_ours() {
	[[ -d "$wav_dir" && ! -L "$wav_dir" && -O "$wav_dir" ]]
}

# The directory QEMU writes the WAV file into: ours, writable for the group qemu, and labelled
# like a VM's own files. Made anew when /var/tmp was cleaned.
prepare_wav_dir() {
	if [[ -e "$wav_dir" || -L "$wav_dir" ]]; then
		wav_dir_is_ours || die "$wav_dir exists and is not our directory"
	else
		mkdir -m 0770 -- "$wav_dir"
	fi
	chgrp qemu -- "$wav_dir" 2>/dev/null \
		|| die "cannot give $wav_dir to the group qemu (are you in it?)"
	chmod 2770 -- "$wav_dir"
	if command -v selinuxenabled >/dev/null && selinuxenabled; then
		chcon -t svirt_image_t -l s0 -- "$wav_dir"
	fi
}

# The QEMU command line libvirt will really use, before the VM starts: only the "none" and
# "wav" sound drivers, or nothing runs.
check_sound_is_contained() {
	local line drivers driver
	line=$(virsh domxml-to-native qemu-argv --domain "$VM")
	# grep fails when it finds nothing, which is for the next line to report.
	drivers=$(grep -o '"driver":"[a-z]*"[^}]*' <<<"$(grep -o -- "-audiodev '[^']*'" <<<"$line")" \
		| sed 's/"driver":"\([a-z]*\)".*/\1/' | sort -u || true)
	[[ -n "$drivers" ]] || die "no audio backend on the QEMU command line; not starting $VM"
	for driver in $drivers; do
		[[ "$driver" == none || "$driver" == wav ]] \
			|| die "the QEMU audio backend \"$driver\" could reach the host; not starting $VM"
	done
	if grep -qE -- '-(spice|vnc) ' <<<"$line"; then
		die "$VM has a viewer connection, which can carry sound; not starting it" \
			"(docs/windows-vm.md, A Display That Somebody Added)"
	fi
}

start_domain() {
	prepare_wav_dir
	check_sound_is_contained
	virsh start "$VM" >/dev/null
}

# ── Volumes ───────────────────────────────────────────────────────

volume_exists() {
	virsh vol-info --pool "$POOL" "$1" >/dev/null 2>&1
}

delete_volume() {
	[[ "$1" == "$VM"* ]] || die "refusing to delete the volume $1"
	if volume_exists "$1"; then
		virsh vol-delete --pool "$POOL" "$1" >/dev/null
	fi
}

upload_volume() {
	local file=$1 volume=$2
	delete_volume "$volume"
	virsh vol-create-as "$POOL" "$volume" "$(stat -Lc %s "$file")" --format raw >/dev/null
	virsh vol-upload --pool "$POOL" "$volume" "$file"
}

# Everything outside the state directory that holds a password in plain text.
remove_answer_files() {
	if [[ -n "${answer_dir:-}" ]]; then
		rm -rf -- "$answer_dir"
	fi
	delete_volume "$ANSWER_VOLUME" || true
}

# When create fails before it defined the domain, nothing else would find these volumes again.
clean_up_create() {
	remove_answer_files
	if ! vm_exists; then
		delete_volume "$INSTALL_VOLUME" || true
		delete_volume "$DISK_VOLUME" || true
	fi
}

# ── Commands ──────────────────────────────────────────────────────

# What differs between the systems: the image on the ISO, by its name, the parts of the templates,
# the partition that Windows is on, and the smallest disk that it takes (Windows 11: 64 GB).
choose_system() {
	case "$1" in
		server)
			# Standard evaluation, Desktop Experience
			image_name="Windows Server 2025 SERVERSTANDARD"
			parts="server bios" windows_partition=1 disk_default=60
			;;
		10) image_name="Windows 10 Pro" parts="client bios" windows_partition=1 disk_default=80 ;;
		11) image_name="Windows 11 Pro" parts="client uefi" windows_partition=3 disk_default=80 ;;
		*) die "create: --windows is server, 10 or 11, not $1" ;;
	esac
	DISK_GB=${DISK_GB:-$disk_default}
}

new_password() {
	# Letters and digits only, since it goes into XML and the registry as it is; the fixed ends
	# satisfy Windows' complexity rule.
	local random
	random=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
	(umask 077 && printf 'Hc%s9x' "${random:0:24}" >"$1")
}

# A template without the lines between "<!-- only: PART -->" and "<!-- end -->" whose PART is not
# in $parts.
select_parts() {
	awk -v parts=" $parts " '
		/<!-- only: [a-z]+ -->/ {
			match($0, /only: [a-z]+/)
			skip = !index(parts, " " substr($0, RSTART + 6, RLENGTH - 6) " ")
			next
		}
		/<!-- end -->/ { skip = 0; next }
		!skip' "$1"
}

fill_template() {
	local text name
	text=$(select_parts "$1")
	shift
	while [[ $# -gt 0 ]]; do
		name=$1
		text=${text//"@$name@"/$2}
		shift 2
	done
	printf '%s\n' "$text"
}

install_vm_files() {
	vm_ssh 'New-Item -ItemType Directory -Force C:\haychat-vm | Out-Null' </dev/null
	vm_copy "$files_dir/desktop.ps1" "$files_dir/link.ps1" "$files_dir/tools.ps1" \
		"$files_dir/first-desktop.ps1" "$files_dir/update.ps1" C:/haychat-vm/
}

# Under UEFI the DVD starts only after a key ("Press any key to boot from CD or DVD"), within five
# seconds that begin nobody knows when. Windows itself needs far longer than this to listen to keys.
press_key_for_dvd() {
	local i
	for ((i = 0; i < 25; i++)); do
		virsh send-key "$VM" KEY_SPACE >/dev/null || true
		sleep 1
	done
}

cmd_create() {
	local iso='' system=server tool
	local image_name parts windows_partition disk_default
	while [[ $# -ge 2 ]]; do
		case "$1" in
			--iso) iso=$2 ;;
			--windows) system=$2 ;;
			*) break ;;
		esac
		shift 2
	done
	[[ $# -eq 0 && -n "$iso" ]] \
		|| die "usage: dev/windows-vm.sh create --iso ISO [--windows server|10|11]"
	choose_system "$system"
	[[ -f "$iso" ]] || die "no such ISO: $iso"
	for tool in virsh xorriso ssh scp ssh-keygen python3; do
		command -v "$tool" >/dev/null || die "$tool is not installed"
	done
	! vm_exists || die "$VM exists already; remove it with: dev/windows-vm.sh destroy"
	! volume_exists "$DISK_VOLUME" || die "the volume $DISK_VOLUME exists already"

	(umask 077 && mkdir -p -- "$state")
	chmod 0700 -- "$state"
	[[ -f "$key" ]] || ssh-keygen -q -t ed25519 -N '' -C "$VM" -f "$key"
	[[ -f "$state/admin-password" ]] || new_password "$state/admin-password"
	[[ -f "$state/tester-password" ]] || new_password "$state/tester-password"
	rm -f -- "$state/known_hosts"

	# Windows' Setup stops at a computer name of more than 15 characters.
	local computer_name=${VM:0:15}
	while [[ "$computer_name" == *- ]]; do
		computer_name=${computer_name%-}
	done

	answer_dir=$(mktemp -d -t haychat-vm.XXXXXX)
	trap clean_up_create EXIT
	(
		umask 077
		mkdir "$answer_dir/files"
		# Filled in by the shell, so the password is in no process's arguments.
		fill_template "$files_dir/autounattend.xml.in" IMAGE_NAME "$image_name" \
			COMPUTER_NAME "$computer_name" ADMIN_PASSWORD "$(<"$state/admin-password")" \
			TESTER_PASSWORD "$(<"$state/tester-password")" \
			WINDOWS_PARTITION "$windows_partition" >"$answer_dir/files/autounattend.xml"
		cp "$files_dir/setup.ps1" "$answer_dir/files/haychat-setup.ps1"
		cp "$key.pub" "$answer_dir/files/haychat-ssh.pub"
		cp "$state/tester-password" "$answer_dir/files/haychat-tester-password.txt"
		xorriso -as mkisofs -quiet -J -r -V HAYCHAT_ANSWER -o "$answer_dir/answer.iso" \
			"$answer_dir/files"
	)

	log_step "Copying the Windows ISO into the $POOL pool"
	upload_volume "$iso" "$INSTALL_VOLUME"
	upload_volume "$answer_dir/answer.iso" "$ANSWER_VOLUME"
	rm -rf -- "$answer_dir"
	virsh vol-create-as "$POOL" "$DISK_VOLUME" "${DISK_GB}G" --format qcow2 >/dev/null

	log_step "Defining $VM: $VCPUS vCPUs, $MEMORY_MB MB, a $DISK_GB GB disk"
	fill_template "$files_dir/domain.xml.in" NAME "$VM" MARK_URI "$MARK_URI" WINDOWS "$system" \
		MEMORY_MB "$MEMORY_MB" VCPUS "$VCPUS" POOL "$POOL" DISK_VOLUME "$DISK_VOLUME" \
		INSTALL_VOLUME "$INSTALL_VOLUME" ANSWER_VOLUME "$ANSWER_VOLUME" \
		WAV_FILE "$wav_dir/played.wav" | virsh define /dev/stdin >/dev/null
	start_domain
	[[ "$parts" != *uefi* ]] || press_key_for_dvd

	log_step "Installing $image_name unattended (10 minutes or more; look with:" \
		"screenshot FILE.png)"
	wait_for "the installation" 7200 desktop_is_ready
	log_step "Windows is installed; its desktop is signed in"

	local target
	for target in sdb sdc; do
		virsh change-media "$VM" "$target" --eject --live --config --force >/dev/null
	done
	remove_answer_files
	trap - EXIT
	delete_volume "$INSTALL_VOLUME"

	install_vm_files
	cmd_desktop --cwd 'C:\haychat-vm' --timeout 60 -- \
		powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\haychat-vm\first-desktop.ps1'
	cmd_stop
	take_snapshot "$SNAPSHOT" "clean installation"
	log_step "Start the VM with: dev/windows-vm.sh start"
}

take_snapshot() {
	virsh snapshot-create-as "$VM" "$1" "$2, $(date -u +%Y-%m-%d)" >/dev/null
	log_step "Snapshot \"$1\" taken"
}

has_snapshot() {
	virsh snapshot-info "$VM" "$1" >/dev/null 2>&1
}

boot_time() {
	vm_ssh '(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.Ticks' </dev/null
}

is_ready_after_restart() {
	desktop_is_ready && [[ "$(boot_time)" =~ ^[0-9]+ && "${BASH_REMATCH[0]}" != "$1" ]]
}

update_round_is_done() {
	vm_ssh 'if (Test-Path C:\haychat-vm\update-result.txt) { exit 0 } else { exit 1 }' </dev/null
}

# An update that did not come to its end leaves a VM that may reach the internet, also after the
# next start. So it is turned off, before anything else can fail, and goes back to "clean". What
# reads the output, such as tee, may have ended with the same Ctrl+C: then nobody hears of it.
undo_update() {
	local status=$?
	trap '' INT TERM HUP PIPE
	virsh destroy "$VM" >/dev/null 2>&1 || true
	log_step "The update did not come to its end; going back to \"$SNAPSHOT\"" || true
	(cmd_revert) || log_step "$VM MAY REACH THE INTERNET when it starts. Before that, run:" \
		"dev/windows-vm.sh revert" || true
	exit "$status"
}

# Round after round, with a restart after each, until Windows Update has nothing more. "clean"
# first: while the VM can reach the internet, nothing that is under test is in it.
cmd_update() {
	local round=1 result installed failed failed_before=0 before
	! has_snapshot "$UPDATED_SNAPSHOT" \
		|| die "$VM has the snapshot \"$UPDATED_SNAPSHOT\" already"
	# Asked before "clean" comes back, so that a forgotten HAYCHAT_VM_NAME costs nothing.
	[[ "$(vm_mark)" == *' windows='?1[01]?* ]] \
		|| die "$VM is not marked as Windows 10 or 11, which update is for. Is HAYCHAT_VM_NAME" \
			"set? The mark of an older VM does not say it: docs/windows-vm.md, Windows 10 and 11"
	cmd_revert
	trap undo_update EXIT
	trap 'exit 129' HUP
	trap 'exit 130' INT
	trap 'exit 141' PIPE
	trap 'exit 143' TERM
	cmd_start
	vm_script 'C:\haychat-vm\update.ps1 open' </dev/null
	while true; do
		log_step "Windows Update, round $round"
		vm_script 'C:\haychat-vm\update.ps1 start' </dev/null
		wait_for "Windows Update" 10800 update_round_is_done
		vm_ssh 'Get-Content C:\haychat-vm\update-log.txt' </dev/null
		result=$(vm_ssh 'Get-Content C:\haychat-vm\update-result.txt' </dev/null | tr -d '\r')
		[[ "$result" =~ ^([0-9]+)\ installed,\ ([0-9]+)\ failed$ ]] \
			|| die "Windows Update failed: $result"
		installed=${BASH_REMATCH[1]} failed=${BASH_REMATCH[2]}
		((installed + failed > 0)) || break
		# What failed is offered again, and may work after the restart.
		((failed == 0 || failed_before == 0)) \
			|| die "updates failed in two rounds, one after the other (FAILED above)"
		failed_before=$failed
		((round++ < 12)) || die "Windows Update still finds something after 12 rounds"
		before=$(boot_time | tr -d '\r')
		vm_ssh 'Restart-Computer -Force' </dev/null || true
		wait_for "the restart after the updates" 7200 is_ready_after_restart "$before"
	done
	vm_script 'C:\haychat-vm\update.ps1 close' </dev/null
	cmd_stop
	take_snapshot "$UPDATED_SNAPSHOT" "all updates"
	trap - EXIT HUP INT PIPE TERM
}

cmd_start() {
	if [[ "$(vm_state)" != running ]]; then
		start_domain
	fi
	wait_for "the VM's desktop" 600 desktop_is_ready
	install_vm_files
	log_step "$VM is up at $(vm_ip)"
}

cmd_stop() {
	if [[ "$(vm_state)" == "shut off" ]]; then
		return 0
	fi
	log_step "Shutting $VM down"
	# From inside: an ACPI request is ignored while nobody or a dialog holds the desktop.
	vm_ssh 'Stop-Computer -Force' </dev/null >/dev/null 2>&1 || virsh shutdown "$VM" >/dev/null
	wait_for_state "shut off" 300
}

cmd_status() {
	echo "state:    $(vm_state)"
	echo "address:  $(vm_ip)"
	echo "snapshot: $(virsh snapshot-list "$VM" --name | tr '\n' ' ')"
	virsh vol-info --pool "$POOL" "$DISK_VOLUME" | sed -n 's/^\(Capacity\|Allocation\)/disk \1/p'
}

vm_copy() {
	local ip
	ip=$(require_ip)
	scp -q -r "${ssh_options[@]}" -- "${@:1:$#-1}" "Administrator@[$ip]:${!#}"
}

cmd_copy() {
	[[ $# -ge 2 ]] || die "usage: dev/windows-vm.sh copy FILE... DIR"
	vm_copy "$@"
}

cmd_fetch() {
	[[ $# -ge 2 ]] || die "usage: dev/windows-vm.sh fetch PATH... DIR"
	local ip dest=${!#} path sources=()
	ip=$(require_ip)
	for path in "${@:1:$#-1}"; do
		sources+=("Administrator@[$ip]:$path")
	done
	scp -q -r "${ssh_options[@]}" -- "${sources[@]}" "$dest"
}

# One word of a line in a .cmd file.
cmd_quote() {
	[[ "$1" != *'"'* && "$1" != *$'\n'* ]] \
		|| die "desktop: an argument may not hold a double quote or a line break: $1"
	printf '"%s"' "${1//%/%%}"
}

# One argument of a program: to it, a backslash before the closing quote would be part of a
# quote in the argument, so those at the end are doubled.
argument_quote() {
	local rest=$1
	while [[ "$rest" == *\\ ]]; do
		rest=${rest%\\}
	done
	cmd_quote "$1${1:${#rest}}"
}

cmd_desktop() {
	local cwd='C:\haychat-test' stdin='' timeout=600 detach='' line job local_dir arg vm_dir
	local environment=()
	while [[ $# -gt 0 ]]; do
		case "$1" in
			--cwd) cwd=$2; shift 2 ;;
			--env) environment+=("$2"); shift 2 ;;
			--stdin) stdin=$2; shift 2 ;;
			--timeout) timeout=$2; shift 2 ;;
			--detach) detach=-Detach; shift ;;
			--) shift; break ;;
			*) die "desktop: unknown option $1 (the program goes after --)" ;;
		esac
	done
	[[ $# -gt 0 ]] || die "usage: dev/windows-vm.sh desktop [OPTIONS] -- PROGRAM [ARGS...]"
	[[ "$timeout" =~ ^[0-9]+$ ]] || die "desktop: bad timeout $timeout"

	job=$(date +%H%M%S)-$$-$RANDOM
	vm_dir="C:\\haychat-vm\\jobs\\$job"
	local_dir=$(mktemp -d -t haychat-vm-job.XXXXXX)
	# shellcheck disable=SC2064  # the name is known now; also when an argument is refused below
	trap "rm -rf -- '$local_dir'" EXIT
	mkdir "$local_dir/$job"
	line=
	for arg in "$@"; do
		line+="$(argument_quote "$arg") "
	done
	if [[ -n "$stdin" ]]; then
		cp -- "$stdin" "$local_dir/$job/stdin.txt"
		line+="<\"$vm_dir\\stdin.txt\" "
	fi
	line+=">\"$vm_dir\\stdout.txt\" 2>\"$vm_dir\\stderr.txt\""
	{
		echo '@echo off'
		echo 'chcp 65001 >nul'
		for arg in "${environment[@]}"; do
			echo "set $(cmd_quote "$arg")"
		done
		echo "cd /d $(cmd_quote "$cwd")"
		echo "$line"
		# In two steps, so that nobody reads the file before its content is there.
		printf '%s\n' ">\"$vm_dir\\exit.tmp\" echo %errorlevel%" \
			"move /y \"$vm_dir\\exit.tmp\" \"$vm_dir\\exit.txt\" >nul"
	} | sed 's/$/\r/' >"$local_dir/$job/run.cmd"
	vm_copy "$local_dir/$job" C:/haychat-vm/jobs/
	rm -rf -- "$local_dir"
	trap - EXIT
	vm_script "C:\\haychat-vm\\desktop.ps1 -Job $job -Timeout $timeout $detach" </dev/null \
		|| return $?
	if [[ -n "$detach" ]]; then
		echo "$job"
	fi
}

cmd_collect() {
	[[ $# -ge 1 && "$1" =~ ^[A-Za-z0-9._-]+$ && "${2:-600}" =~ ^[0-9]+$ ]] \
		|| die "usage: dev/windows-vm.sh collect JOB [SECONDS]"
	vm_script "C:\\haychat-vm\\desktop.ps1 -Collect -Job $1 -Timeout ${2:-600}" </dev/null
}

cmd_screenshot() {
	[[ $# -eq 1 ]] || die "usage: dev/windows-vm.sh screenshot FILE.png"
	local raw
	raw=$(mktemp -t haychat-vm-screen.XXXXXX)
	virsh screenshot "$VM" "$raw" >/dev/null
	if command -v magick >/dev/null; then
		magick "$raw" "$1"
	elif command -v ffmpeg >/dev/null; then
		ffmpeg -loglevel error -y -i "$raw" "$1"
	else
		rm -f -- "$raw"
		die "screenshot needs ImageMagick or ffmpeg"
	fi
	rm -f -- "$raw"
}

cmd_link() {
	local server_port=${1:-} vm_port=${2:-${1:-}} ip ready
	[[ "$server_port" =~ ^[0-9]+$ && "$vm_port" =~ ^[0-9]+$ ]] \
		|| die "usage: dev/windows-vm.sh link SERVER_PORT [VM_PORT]"
	ip=$(require_ip)
	# With a terminal (-tt), the VM's end stops when this script does.
	coproc vm_end { ssh -tt "${ssh_options[@]}" "Administrator@$ip" \
		"powershell.exe -NoProfile -ExecutionPolicy Bypass" \
		"-File C:\\haychat-vm\\link.ps1 -Port $vm_port" 2>&1; }
	# shellcheck disable=SC2064,SC2154  # coproc sets vm_end_PID, and it is known now
	trap "kill $vm_end_PID 2>/dev/null || true" EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	while IFS= read -r -t 60 ready <&"${vm_end[0]}"; do
		if [[ "$ready" == *"link ready"* ]]; then
			log_step "127.0.0.1:$vm_port in the VM is 127.0.0.1:$server_port here (Ctrl+C ends it)"
			# In the background, so that ending this script ends both.
			python3 "$files_dir/link.py" "$ip" "127.0.0.1:$server_port" &
			# shellcheck disable=SC2064
			trap "kill $! $vm_end_PID 2>/dev/null || true" EXIT
			wait $!
			return
		fi
	done
	die "the VM's end of the link did not start${ready:+: $ready}"
}

cmd_wav() {
	[[ $# -eq 1 ]] || die "usage: dev/windows-vm.sh wav FILE"
	[[ -s "$wav_dir/played.wav" ]] || die "nothing was played on the WAV speakers"
	cp -- "$wav_dir/played.wav" "$1"
	# QEMU fills in the header's two lengths only when it closes the file.
	python3 - "$1" <<-'PYTHON'
		import os, struct, sys
		size = os.path.getsize(sys.argv[1])
		with open(sys.argv[1], "r+b") as wav:
		    for offset, length in ((4, size - 8), (40, size - 44)):
		        wav.seek(offset)
		        wav.write(struct.pack("<I", length))
	PYTHON
}

cmd_revert() {
	local snapshot=${1:-$SNAPSHOT}
	has_snapshot "$snapshot" || die "$VM has no snapshot $snapshot"
	require_no_display "going back"
	# With "die", because undo_update asks how this went, and "set -e" does not count then.
	if [[ "$(vm_state)" != "shut off" ]]; then
		virsh destroy "$VM" >/dev/null || die "cannot turn $VM off"
	fi
	virsh snapshot-revert "$VM" "$snapshot" || die "cannot go back to \"$snapshot\""
	log_step "$VM is back at \"$snapshot\""
}

cmd_destroy() {
	local answer snapshot volume
	require_no_display "destroy"
	read -r -p "Delete $VM, its disk, snapshot, SSH key and passwords? [y/N] " answer
	[[ "$answer" == [yY] ]] || exit 1
	if [[ "$(vm_state)" != "shut off" ]]; then
		virsh destroy "$VM" >/dev/null
	fi
	while IFS= read -r snapshot; do
		[[ -z "$snapshot" ]] || virsh snapshot-delete "$VM" "$snapshot" >/dev/null
	done < <(virsh snapshot-list "$VM" --name)
	virsh undefine "$VM" --nvram --tpm >/dev/null
	for volume in "$DISK_VOLUME" "$INSTALL_VOLUME" "$ANSWER_VOLUME"; do
		delete_volume "$volume"
	done
	if wav_dir_is_ours; then
		rm -rf -- "$wav_dir"
	elif [[ -e "$wav_dir" || -L "$wav_dir" ]]; then
		log_step "Leaving $wav_dir alone: it is not our directory"
	fi
	rm -f -- "$key" "$key.pub" "$state/admin-password" "$state/tester-password" \
		"$state/known_hosts"
	rmdir -- "$state" 2>/dev/null || true
	log_step "$VM is gone"
}

main() {
	local command=${1:-help}
	[[ $# -gt 0 ]] && shift
	[[ "$VM" =~ ^haychat-win[a-z0-9-]*$ ]] || die "the VM's name must start with haychat-win"
	local setting
	for setting in HAYCHAT_VM_MEMORY_MB="$MEMORY_MB" HAYCHAT_VM_VCPUS="$VCPUS" \
		HAYCHAT_VM_DISK_GB="${DISK_GB:-0}"; do
		[[ "${setting#*=}" =~ ^[0-9]+$ ]] || die "not a whole number: $setting"
	done

	case "$command" in
		help | -h | --help) usage ;;
		create) cmd_create "$@" ;;
		start | stop | status | update | copy | fetch | desktop | collect | screenshot | link | \
			wav | revert | destroy)
			require_own_vm
			"cmd_$command" "$@"
			;;
		ssh)
			require_own_vm
			vm_ssh "$@"
			;;
		*) die "unknown command: $command (see dev/windows-vm.sh help)" ;;
	esac
}

main "$@"
