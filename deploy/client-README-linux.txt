HayChat client @VERSION@ for Linux (x86-64)
===========================================

HayChat is an early test build of a self-hosted chat app. The tester guide explains what
works and what to try:
https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/tester-guide.md

1. Install the libraries the client uses
----------------------------------------

The client needs SDL3, SDL3_ttf, ENet and libopus from your distribution:

  Fedora 44:                      sudo dnf install SDL3 SDL3_ttf enet opus
  Ubuntu 25.04+ / Debian 13+:     sudo apt install libsdl3-0 libsdl3-ttf0 libenet7 libopus0
  Arch Linux:                     sudo pacman -S sdl3 sdl3_ttf enet opus

libopus (libopus.so.0) is the voice codec. The client loads it only when voice is used, so
text chat works without it; voice then reports that libopus was not found.

Optional: RNNoise (librnnoise.so.0, version 0.2) removes background noise from your
microphone (Settings -> Voice -> Noise suppression). Without it voice works, and the setting
says that noise suppression is unavailable.

  Fedora 44:                      sudo dnf install rnnoise
  Debian testing / unstable:      sudo apt install librnnoise0
  Arch Linux:                     sudo pacman -S rnnoise

Debian 13 and Ubuntu do not package RNNoise 0.2 yet; voice works there without it.

Optional: webrtc-audio-processing 2.x (libwebrtc-audio-processing-2.so.1) cancels the echo of
the voices HayChat plays, so others do not hear themselves through your speakers (Settings ->
Voice -> Echo cancellation), and while it runs also does the noise suppression. The client
reaches it through libhaychat-webrtc-apm.so, which is in this folder: keep it next to
haychat-client.
Without the library voice works, and the setting says that echo cancellation is unavailable;
with headphones you do not need it.

  Fedora 44:                      sudo dnf install webrtc-audio-processing
  Arch Linux:                     sudo pacman -S webrtc-audio-processing

Most desktops with PipeWire already have it. Debian 13 and Ubuntu package only version 1.3
(libwebrtc-audio-processing-1-3), which the client cannot use; use headphones there, or
PipeWire's echo canceller (see docs/voice-linux-audio.md in the source), not both.

Optional: libvpx (libvpx.so.9) and libyuv (libyuv.so.0) are the video codec and picture
conversion for camera video and screen sharing in voice rooms. The client reaches them
through libhaychat-video.so, which is in this folder: keep it next to haychat-client.
Without them chat and voice work, and video says that it is unavailable.

Optional: PipeWire (libpipewire-0.3.so.0) carries a shared screen on Wayland, where the
desktop's screen sharing portal (xdg-desktop-portal with your desktop's backend) asks which
monitor or window to share. The client reaches it through libhaychat-screencast.so, which is
in this folder: keep it next to haychat-client. Every Wayland desktop has both. On X11 the
client captures a monitor itself with libX11 and libXext.

  Fedora 44:                      sudo dnf install libvpx libyuv
  Ubuntu 25.04+ / Debian 13+:     sudo apt install libvpx9 libyuv0
  Arch Linux:                     sudo pacman -S libvpx libyuv

Optional: libwebp (libwebp.so.7) shows WebP pictures in the chat. haychat-picture-decoder, which
is in this folder, reads each picture in a process of its own that can reach neither your files nor
the network: keep it next to haychat-client. Without it pictures are ordinary files to save.

  Fedora 44:                      sudo dnf install libwebp
  Ubuntu 25.04+ / Debian 13+:     sudo apt install libwebp7
  Arch Linux:                     sudo pacman -S libwebp

Text in Chinese, Arabic, Thai and other scripts is drawn with your system's fonts, found through
fontconfig (libfontconfig.so.1), which every desktop has. If it shows as boxes, install fonts:

  Fedora 44:                      sudo dnf install google-noto-sans-cjk-vf-fonts
  Ubuntu 25.04+ / Debian 13+:     sudo apt install fonts-noto-cjk fonts-noto-core
  Arch Linux:                     sudo pacman -S noto-fonts-cjk noto-fonts

Push-to-talk in other windows loads libX11 (on X11) or libdbus-1 (on Wayland, for the
desktop's GlobalShortcuts portal) when you first use it in voice; every desktop has them.

Older distributions (Ubuntu 24.04, Debian 12) do not package SDL3; build the client from
source instead (see the tester guide). The client also needs glibc 2.34 or newer.

2. Run it
---------

  ./haychat-client

To keep a log for a bug report, run it like this instead and attach haychat.log:

  ./haychat-client 2>&1 | tee haychat.log

On the first start, enter a display name and the server host and port the server's
maintainer gave you, then press Connect.

HayChat opens haychat:// invite links: when it starts, it adds haychat.desktop to
~/.local/share/applications for your user only and makes it the handler for those links
(also after you move the folder). It needs xdg-utils (xdg-mime). To keep another HayChat
as the handler, set "register_url_handler": false in config.json; to register by hand, run:

  ./haychat-client --register-url-handler

Your settings and your identity key are stored in ~/.config/haychat/config.json (or
$XDG_CONFIG_HOME/haychat/config.json). The identity key is what lets the server recognise
you: keep that file private, and do not copy it to another person.

Licences and credits
--------------------

HayChat is licensed under the GNU AGPL v3 (LICENSE.txt). Its source code is at
https://git.spyingwind.com/quonic/haychat (this build is tag @VERSION@).

THIRD_PARTY_NOTICES.txt lists the third-party code and fonts in this download, their
licences, and their copyright lines; the licence texts are in licenses/. They cover the
Odin core library, the ENet library, the WebRTC header code in libhaychat-webrtc-apm.so, the
libvpx and libyuv header code in libhaychat-video.so, the PipeWire header code in
libhaychat-screencast.so, and the embedded Inter and Twemoji fonts. SDL3, SDL3_ttf, ENet,
libopus, RNNoise, webrtc-audio-processing, libvpx, libyuv, PipeWire and libwebp themselves come
from your distribution, with its licences. haychat-picture-decoder is HayChat's own program and
contains nothing but the Odin core library.

Emoji: Twemoji by Twitter, Inc. and contributors — CC-BY 4.0 — https://twemoji.twitter.com
Suggested passphrases: Word list by the Electronic Frontier Foundation — CC-BY 4.0 —
https://www.eff.org/dice
