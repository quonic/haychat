#!/usr/bin/env bash
# Makes the colour profiles screen.icc, monitor.icc and camera.icc (#302) with ArgyllCMS, the tool
# behind DisplayCAL, as somebody who calibrates a screen or measures a camera does. The readings are
# simulated, so no device is needed, and the files are HayChat's own. Run it in a container that has
# ArgyllCMS (Fedora: dnf install argyllcms argyllcms-data):
#
#     make-profiles.sh OUTPUT_DIRECTORY
#
# display-p3.icc is "DisplayP3-v2-micro.icc" of https://github.com/saucecontrol/Compact-ICC-Profiles
# (CC0). Its description lies partly under the tags behind it. Then run make.py, which makes
# srgb.icc, what has to be left of each profile, and the pictures.
set -euo pipefail

cd "$1"
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
srgb=/usr/share/color/argyll/ref/sRGB.icm
screen=(-A "SECRET Monitors Inc." -M "SECRET 27U, serial 0123456789"
	-D "SECRET screen on the desk at home" -C "SECRET, all rights reserved")

# A screen: its calibration, 32 colours read through it, and a profile of each kind. monitor.icc
# holds the calibration's curves (vcgt) and the readings with their date (targ) as well.
synthcal -s0.98,0.97,0.95 -p1.05,1.0,0.94 -E "SECRET calibration" "$work_dir/screen"
targen -v0 -d3 -G -e2 -s8 -g8 -f24 "$work_dir/screen"
cp "$work_dir/screen.ti1" "$work_dir/monitor.ti1"
fakeread -R7 "$srgb" "$work_dir/screen"
fakeread -k "$work_dir/screen.cal" -r0.5 -R7 "$srgb" "$work_dir/monitor"
colprof -ag -nc "${screen[@]}" -O "$PWD/screen.icc" "$work_dir/screen"
colprof -as -qm "${screen[@]}" -O "$PWD/monitor.icc" "$work_dir/monitor"

# A camera: the same readings the other way round, and a profile with tables.
sed -e 's/DEVICE_CLASS "DISPLAY"/DEVICE_CLASS "INPUT"/' -e 's/"RGB_XYZ"/"XYZ_RGB"/' \
	"$work_dir/screen.ti3" >"$work_dir/camera.ti3"
colprof -al -ql -A "SECRET Cameras" -M "SECRET Model 9, serial 42" -D "SECRET camera" \
	-C "SECRET" -O "$PWD/camera.icc" "$work_dir/camera"
