# Helpers for tests on the VM's desktop. Dot-source it in a script that runs there
# (dev/windows-vm.sh desktop -- powershell -File ...):
#
#   . C:\haychat-vm\tools.ps1
#   Get-DisplayMode; Get-DisplayModes          the current mode, and every mode there is
#   Set-DisplayMode 1280 720 [-Save]           change the resolution; without -Save until sign-out
#   Get-DisplayScale; Set-DisplayScale 125     the display scale in percent, changed at once
#   Get-Windows                                visible windows: handle, process, title, rectangle
#   Show-Window HANDLE                         bring a window to the front
#   Move-Pointer X Y; Send-Click [-Right]      the pointer, in physical pixels
#   Send-KeyDown VK; Send-KeyUp VK; Send-Text  keys by virtual key code (0xA2 is Left Ctrl), text
#   Save-Screen FILE.png                       the desktop with its pointer, as GDI sees it
#
# As Administrator (dev/windows-vm.sh ssh '. C:\haychat-vm\tools.ps1; ...'):
#
#   Get-SoundDevice                            speakers and microphones, and whether they are on
#   Set-SoundDevice NAME Disable|Enable|Default  what the Sound control panel does to the devices
#                                              whose name is like NAME: Disable cuts running
#                                              streams, as pulling out a headset does
Add-Type -AssemblyName System.Drawing, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class HayChatDesktop {
	[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
	public struct DevMode {
		[MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string deviceName;
		public short specVersion, driverVersion, size, driverExtra;
		public int fields, positionX, positionY, orientation, fixedOutput;
		public short color, duplex, yResolution, ttOption, collate;
		[MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string formName;
		public short logPixels;
		public int bitsPerPel, width, height, flags, frequency;
		public int icmMethod, icmIntent, mediaType, ditherType, reserved1, reserved2;
		public int panningWidth, panningHeight;
	}
	[StructLayout(LayoutKind.Sequential)]
	public struct Rect { public int left, top, right, bottom; }
	[StructLayout(LayoutKind.Sequential)]
	struct KeyInput { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
	[StructLayout(LayoutKind.Sequential)]
	struct MouseInput { public int dx, dy; public uint data, flags, time; public IntPtr extra; }
	[StructLayout(LayoutKind.Explicit, Size = 40)]
	struct Input {
		[FieldOffset(0)] public uint type;
		[FieldOffset(8)] public KeyInput key;
		[FieldOffset(8)] public MouseInput mouse;
	}

	[DllImport("user32.dll", CharSet = CharSet.Unicode)]
	static extern bool EnumDisplaySettingsW(string device, int index, ref DevMode mode);
	[DllImport("user32.dll", CharSet = CharSet.Unicode)]
	static extern int ChangeDisplaySettingsW(ref DevMode mode, uint flags);
	[DllImport("user32.dll", SetLastError = true)]
	static extern uint SendInput(uint count, Input[] inputs, int size);
	[DllImport("user32.dll")] static extern uint MapVirtualKeyW(uint code, uint type);
	[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
	[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
	[DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
	[DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
	[DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
	[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
	[DllImport("user32.dll")]
	public static extern bool PostMessageW(IntPtr w, uint message, IntPtr wp, IntPtr lp);
	delegate bool WindowCallback(IntPtr window, IntPtr data);
	[DllImport("user32.dll")] static extern bool EnumWindows(WindowCallback callback, IntPtr data);
	[DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
	[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
	[DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
	[DllImport("user32.dll", CharSet = CharSet.Unicode)]
	static extern int GetWindowTextW(IntPtr window, StringBuilder text, int max);

	static DevMode New() {
		var mode = new DevMode();
		mode.size = (short)Marshal.SizeOf(typeof(DevMode));
		return mode;
	}
	public static DevMode Current() {
		var mode = New();
		EnumDisplaySettingsW(null, -1, ref mode);
		return mode;
	}
	public static List<DevMode> Modes() {
		var modes = new List<DevMode>();
		var mode = New();
		for (int i = 0; EnumDisplaySettingsW(null, i, ref mode); i++) modes.Add(mode);
		return modes;
	}
	public static int Change(int width, int height, bool save) {
		var mode = Current();
		mode.width = width;
		mode.height = height;
		mode.fields = 0x80000 | 0x100000; // DM_PELSWIDTH, DM_PELSHEIGHT
		return ChangeDisplaySettingsW(ref mode, save ? 1u : 0u); // CDS_UPDATEREGISTRY
	}
	static void Send(Input input) {
		if (SendInput(1, new[] { input }, Marshal.SizeOf(typeof(Input))) != 1)
			throw new System.ComponentModel.Win32Exception();
	}
	// Keys whose scan code without the extended flag is another key's: Page Up to Down arrow,
	// Insert and Delete (the numeric keypad), Num Lock and the divide key, and the Windows,
	// right Ctrl and right Alt keys.
	static bool Extended(ushort vk) {
		return (vk >= 0x21 && vk <= 0x28) || vk == 0x2D || vk == 0x2E || vk == 0x5B || vk == 0x5C ||
			vk == 0x6F || vk == 0x90 || vk == 0xA3 || vk == 0xA5;
	}
	public static void Key(ushort vk, bool up) {
		var input = new Input { type = 1 };
		input.key.vk = vk;
		input.key.scan = (ushort)MapVirtualKeyW(vk, 0);
		input.key.flags = (up ? 2u : 0u) | (Extended(vk) ? 1u : 0u);
		Send(input);
	}
	public static void Unicode(char c) {
		foreach (var up in new[] { 0u, 2u }) {
			var input = new Input { type = 1 };
			input.key.scan = c;
			input.key.flags = 4 | up;
			Send(input);
		}
	}
	[DllImport("user32.dll", SetLastError = true)]
	public static extern bool SystemParametersInfoW(uint action, int step, ref int value, uint flags);
	[DllImport("user32.dll", SetLastError = true)]
	public static extern bool SystemParametersInfoW(uint action, int step, IntPtr value, uint flags);
	[DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(long point, uint flags);
	[DllImport("shcore.dll")]
	static extern int GetDpiForMonitor(IntPtr monitor, int type, out uint x, out uint y);
	public static uint MonitorDpi() {
		uint x, y;
		GetDpiForMonitor(MonitorFromPoint(0, 1), 0, out x, out y);
		return x;
	}
	// Windows shows no pointer before a mouse has moved, and SetCursorPos alone does not count.
	public static void MoveTo(int x, int y) {
		SetCursorPos(x - 1, y);
		var input = new Input { type = 0 };
		input.mouse.flags = 1;
		input.mouse.dx = 1;
		Send(input);
		SetCursorPos(x, y);
	}
	public static void Mouse(uint flags) {
		var input = new Input { type = 0 };
		input.mouse.flags = flags;
		Send(input);
	}
	public static void Front(IntPtr window) {
		if (IsIconic(window)) ShowWindow(window, 9);
		// A key press makes this process the one that may set the foreground window.
		Key(0x12, false);
		Key(0x12, true);
		SetForegroundWindow(window);
	}
	public static List<object[]> Windows() {
		var found = new List<object[]>();
		EnumWindows((window, data) => {
			if (!IsWindowVisible(window)) return true;
			var title = new StringBuilder(256);
			GetWindowTextW(window, title, 256);
			if (title.Length == 0) return true;
			uint pid;
			Rect r;
			GetWindowThreadProcessId(window, out pid);
			GetWindowRect(window, out r);
			found.Add(new object[] { window, pid, title.ToString(), r.left, r.top,
				r.right - r.left, r.bottom - r.top, IsIconic(window) });
			return true;
		}, IntPtr.Zero);
		return found;
	}
}
'@
# Per-monitor aware, version 2: every coordinate here is a physical pixel.
[HayChatDesktop]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null

function Get-DisplayMode {
	$mode = [HayChatDesktop]::Current()
	"$($mode.width)x$($mode.height) $($mode.bitsPerPel) bit $($mode.frequency) Hz"
}
function Get-DisplayModes {
	[HayChatDesktop]::Modes() | ForEach-Object { "$($_.width)x$($_.height)" } | Select-Object -Unique
}
function Set-DisplayMode([int]$Width, [int]$Height, [switch]$Save) {
	$result = [HayChatDesktop]::Change($Width, $Height, $Save)
	if ($result -ne 0) { throw "ChangeDisplaySettings ${Width}x$Height returned $result" }
}
# The scale Settings -> Display offers. Windows has no documented call for it: Settings itself
# uses these two SystemParametersInfo actions, which count steps from the recommended scale.
$displayScales = 100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500
function Get-DisplayScale { [int]([HayChatDesktop]::MonitorDpi() * 100 / 96) }
function Set-DisplayScale([int]$Percent) {
	$index = $displayScales.IndexOf($Percent)
	if ($index -lt 0) { throw "the scale is one of $displayScales" }
	$lowest = 0
	if (-not [HayChatDesktop]::SystemParametersInfoW(0x9E, 0, [ref]$lowest, 0) -or
		-not [HayChatDesktop]::SystemParametersInfoW(0x9F, $lowest + $index, [IntPtr]::Zero, 1)) {
		throw 'SystemParametersInfo refused the display scale'
	}
	Start-Sleep 1
	if ((Get-DisplayScale) -ne $Percent) { throw "the scale is $(Get-DisplayScale) %" }
}
function Get-Windows {
	$front = [HayChatDesktop]::GetForegroundWindow()
	foreach ($w in [HayChatDesktop]::Windows()) {
		[pscustomobject]@{
			Handle = $w[0]; Front = $w[0] -eq $front; ProcessId = $w[1]
			Process = (Get-Process -Id $w[1] -ErrorAction SilentlyContinue).ProcessName
			Title = $w[2]; X = $w[3]; Y = $w[4]; Width = $w[5]; Height = $w[6]; Minimized = $w[7]
		}
	}
}
function Show-Window([IntPtr]$Handle) { [HayChatDesktop]::Front($Handle) }
function Move-Pointer([int]$X, [int]$Y) { [HayChatDesktop]::MoveTo($X, $Y) }
function Send-Click([switch]$Right) {
	[HayChatDesktop]::Mouse($(if ($Right) { 8 } else { 2 }))
	Start-Sleep -Milliseconds 40
	[HayChatDesktop]::Mouse($(if ($Right) { 16 } else { 4 }))
}
function Send-KeyDown([int]$Key) { [HayChatDesktop]::Key($Key, $false) }
function Send-KeyUp([int]$Key) { [HayChatDesktop]::Key($Key, $true) }
function Send-Text([string]$Text) {
	foreach ($c in $Text.ToCharArray()) { [HayChatDesktop]::Unicode($c); Start-Sleep -Milliseconds 5 }
}
function Save-Screen([string]$Path) {
	$bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
	$bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
	$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
	$graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
	$at = [System.Windows.Forms.Cursor]::Position
	[System.Windows.Forms.Cursors]::Default.Draw($graphics,
		(New-Object System.Drawing.Rectangle $at, (New-Object System.Drawing.Size 32, 32)))
	$graphics.Dispose()
	$bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
	$bitmap.Dispose()
}

# The Sound control panel's own interface; Disable-PnpDevice does not stop a running stream.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[ComImport, Guid("f8679f50-850a-41cf-9c72-430f290290c8")]
[InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPolicyConfig {
	// Only the last two are called; the others keep their places in the table.
	void GetMixFormat(); void GetDeviceFormat(); void ResetDeviceFormat(); void SetDeviceFormat();
	void GetProcessingPeriod(); void SetProcessingPeriod(); void GetShareMode(); void SetShareMode();
	void GetPropertyValue(); void SetPropertyValue();
	[PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
	[PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string id, int on);
}
[ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] public class PolicyConfigClient {}
public static class HayChatSound {
	public static int Visible(string id, bool on) {
		return ((IPolicyConfig)new PolicyConfigClient()).SetEndpointVisibility(id, on ? 1 : 0);
	}
	public static int Default(string id) {
		var policy = (IPolicyConfig)new PolicyConfigClient();
		int result = 0;
		for (int role = 0; role < 3; role++) result |= policy.SetDefaultEndpoint(id, role);
		return result;
	}
}
'@
function Get-SoundDevice([string]$Name = '*') {
	foreach ($device in Get-PnpDevice -Class AudioEndpoint | Where-Object FriendlyName -like $Name) {
		$id = $device.InstanceId.Substring('SWD\MMDEVAPI\'.Length).ToLower()
		$key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\*\' +
			$id.Substring($id.LastIndexOf('{'))
		# DEVICE_STATE_ACTIVE is 1; the panel's "disabled" is a flag on top of it.
		$on = (Get-ItemProperty $key).DeviceState -eq 1
		[pscustomobject]@{ Name = $device.FriendlyName; On = $on; ID = $id }
	}
}
function Set-SoundDevice([string]$Name, [ValidateSet('Disable', 'Enable', 'Default')]$To) {
	$devices = @(Get-SoundDevice $Name)
	if ($devices.Count -eq 0) { throw "no sound device is like $Name" }
	foreach ($device in $devices) {
		$result = if ($To -eq 'Default') { [HayChatSound]::Default($device.ID) }
			else { [HayChatSound]::Visible($device.ID, $To -eq 'Enable') }
		if ($result -ne 0) { throw "$To $($device.Name): 0x$('{0:X8}' -f $result)" }
	}
}
