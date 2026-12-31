#!/usr/bin/env bash
set -euo pipefail

# Installs the Fedora packages HayChat builds and tests against. Runs as root inside a
# Fedora 44 container: dev/Containerfile uses it to build the dev image, which Forgejo CI runs
# in too, and deploy/Containerfile to build the server image.
#
# Usage: install-packages.sh [--gui]
#   --gui   also install the runtime pieces the client needs to open a window on a Wayland
#           or X11 display passed in from the host (`./dev.sh client`)

build_packages=(
	git-core
	clang
	llvm
	lld
	pkgconf-pkg-config
	libpq-devel
	# psql: dev/live-proof.sh loads the room fixture into its throwaway database.
	postgresql
	enet-devel
	SDL3-devel
	SDL3_ttf-devel
	# libopus.so.0, loaded at runtime by client/opus for voice; the voice tests need it.
	# Not opus-devel: the client never links libopus.
	opus
	# librnnoise.so.0, loaded at runtime by client/rnnoise for noise suppression (#170); the
	# noise suppression tests need it. Not rnnoise-devel: the client never links it.
	rnnoise
	# Echo cancellation (#171): deploy/build-linux-webrtc-apm.sh builds HayChat's C wrapper
	# (libhaychat-webrtc-apm.so, loaded at runtime by client/webrtcapm) against
	# webrtc-audio-processing 2.x, so the echo cancellation tests and the release need its
	# headers and runtime library and a C++ compiler's standard library headers.
	webrtc-audio-processing
	webrtc-audio-processing-devel
	libstdc++-devel
	# deploy/build-windows-webrtc-apm.sh cross-builds webrtc-audio-processing and abseil for
	# the Windows client with their own Meson build.
	meson
	ninja-build
	# Video (#206): deploy/build-linux-video.sh builds HayChat's C wrapper
	# (libhaychat-video.so, loaded at runtime by client/vpx) against the system's libvpx (VP9)
	# and libyuv, so the video tests and the release need their headers and runtime libraries.
	libvpx
	libvpx-devel
	libyuv
	libyuv-devel
	# deploy/build-windows-video.sh cross-builds libvpx (with its x86 assembly, hence nasm) and
	# libyuv for the Windows client with the MinGW-w64 UCRT toolchain.
	ucrt64-gcc
	ucrt64-gcc-c++
	ucrt64-winpthreads-static
	nasm
	perl-interpreter
	make
	# Screen sharing on Linux (#210): deploy/build-linux-screencast.sh builds HayChat's
	# PipeWire wrapper (libhaychat-screencast.so, loaded at runtime by client/screencast)
	# against libpipewire-0.3, and the X11 capture tests read the Xvfb root window through
	# MIT-SHM (libXext) with the cursor from XFixes (libXfixes), and change its mode with RandR
	# (libXrandr), all loaded at runtime.
	pipewire-devel
	libXext
	libXfixes
	libXrandr
	libX11-devel
	# Pictures (#142): the picture decoder loads libwebp.so.7 at runtime; its tests need it.
	# Not libwebp-devel: nothing links it.
	libwebp
	# The system's fonts (#309): client/systemfont loads libfontconfig.so.1 at runtime; its tests
	# need it, and make their own fonts.
	fontconfig
	# The Unicode Character Database (#333): dev/tools/bidi-tables.py makes a table of client/bidi
	# from it, and that package's tests read its test files of the bidirectional algorithm.
	unicode-ucd
	# AddressSanitizer for the picture decoder's fuzzing (dev/picture-fuzz.sh).
	compiler-rt
	# Global push-to-talk tests (client/hotkey): a private D-Bus daemon for the mock
	# GlobalShortcuts portal (libdbus-1.so.3 is loaded at runtime), and an Xvfb display with
	# XTest for the X11 key-state poller.
	dbus-libs
	dbus-daemon
	xorg-x11-server-Xvfb
	libXtst
	openssl-devel
	which
	findutils
	procps-ng
	tar
	# dev/bootstrap-odin.sh downloads the pinned Odin release and unpacks its Windows zip.
	curl
	unzip
)

gui_packages=(
	mesa-dri-drivers
	libdecor
	dbus-libs
)

packages=("${build_packages[@]}")
for arg in "$@"; do
	case "$arg" in
		--gui) packages+=("${gui_packages[@]}") ;;
		*)
			echo "Unknown option: $arg" >&2
			exit 1
			;;
	esac
done

dnf install -y --setopt=install_weak_deps=False "${packages[@]}"
dnf clean all
