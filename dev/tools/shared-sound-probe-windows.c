/*
 * What Windows' process loopback gives a program that shares the computer's sound without its own
 * (#226, docs/plan/2027-01-02-shared-sound.md): a trial, no part of HayChat. It plays tones, so run
 * it only in a VM with a virtual sound card (docs/windows-vm.md). Build on Linux; SDK is the path
 * that deploy/windows-sdk-root.sh prints:
 *   clang-cl --target=x86_64-pc-windows-msvc /winsysroot SDK /c /O2 /MT \
 *      /D_CRT_SECURE_NO_WARNINGS shared-sound-probe-windows.c /Foprobe.obj
 *   lld-link /machine:x64 /winsysroot:SDK /out:probe.exe probe.obj ole32.lib mmdevapi.lib uuid.lib
 *
 *   probe play HZ SECONDS AMPLITUDE [DEVICE] [VOLUME]
 *   probe capture exclude|include PID|self SECONDS HZ...     PID 0: the whole endpoint
 *   probe call OWN_HZ SECONDS OWN_VOLUME SESSION HZ...       plays and captures all but itself;
 *                                                            SESSION as useOwnSession
 * Windows remembers a volume per program name: give each player an .exe name of its own.
 * Write its output with cmd's >: PowerShell's Start-Process -RedirectStandardOutput holds the pipe
 * full, and a probe that waits there loses packets.
 */
#define COBJMACROS
#define INITGUID
#define NTDDI_VERSION 0x0A00000C
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <mmdeviceapi.h>
#include <functiondiscoverykeys_devpkey.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <audioclientactivationparams.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The headers only declare these for C.
const GUID CLSID_MMDeviceEnumerator = {
    0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}};
const GUID IID_IMMDeviceEnumerator = {
    0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}};
const GUID IID_IAudioClient = {
    0x1CB9AD4C, 0xDBFA, 0x4c32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}};
const GUID IID_IAudioClient2 = {
    0x726778CD, 0xF60A, 0x4eda, {0x82, 0xDE, 0xE4, 0x76, 0x10, 0xCD, 0x78, 0xAA}};
const GUID IID_IAudioRenderClient = {
    0xF294ACFC, 0x3146, 0x4483, {0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2}};
const GUID IID_ISimpleAudioVolume = {
    0x87CE5498, 0x68D6, 0x44E5, {0x92, 0x15, 0x6D, 0xA4, 0x7E, 0xF8, 0x83, 0xD8}};
const GUID IID_IAudioCaptureClient = {
    0xC8ADBD64, 0xE71E, 0x48a0, {0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}};
const GUID IID_IActivateAudioInterfaceCompletionHandler = {
    0x41D949AB, 0x9862, 0x444A, {0x80, 0xF6, 0xC2, 0x61, 0x33, 0x4D, 0xA5, 0xEB}};

#define RATE 48000
#define PI 3.14159265358979323846

static WAVEFORMATEX stereoFloat(void) {
	WAVEFORMATEX f = {WAVE_FORMAT_IEEE_FLOAT, 2, RATE, RATE * 8, 8, 32, 0};
	return f;
}

static double qpcMS(void) {
	LARGE_INTEGER c, f;
	QueryPerformanceCounter(&c);
	QueryPerformanceFrequency(&f);
	return (double)c.QuadPart * 1000.0 / (double)f.QuadPart;
}

// ── Playing a tone ──
typedef struct {
	double hz, seconds, amp, gain;
	int device;
	int raw;
	volatile LONG stop;
} Tone;

static IMMDevice *renderDevice(int index) {
	IMMDeviceEnumerator *e = NULL;
	IMMDevice *d = NULL;
	CoCreateInstance(
	    &CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &IID_IMMDeviceEnumerator, (void **)&e);
	if (!e) {
		return NULL;
	}
	if (index < 0) {
		IMMDeviceEnumerator_GetDefaultAudioEndpoint(e, eRender, eConsole, &d);
	} else {
		IMMDeviceCollection *all = NULL;
		IMMDeviceEnumerator_EnumAudioEndpoints(e, eRender, DEVICE_STATE_ACTIVE, &all);
		if (all) {
			IMMDeviceCollection_Item(all, index, &d);
			IMMDeviceCollection_Release(all);
		}
	}
	IMMDeviceEnumerator_Release(e);
	return d;
}

static DWORD WINAPI playTone(void *data) {
	Tone *t = data;
	CoInitializeEx(NULL, COINIT_MULTITHREADED);
	IMMDevice *d = renderDevice(t->device);
	IAudioClient *c = NULL;
	IAudioRenderClient *r = NULL;
	WAVEFORMATEX f = stereoFloat();
	HRESULT hr =
	    d ? IMMDevice_Activate(d, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&c) : E_FAIL;
	if (SUCCEEDED(hr) && t->raw) {
		IAudioClient2 *c2 = NULL;
		if (SUCCEEDED(IAudioClient_QueryInterface(c, &IID_IAudioClient2, (void **)&c2))) {
			AudioClientProperties p = {
			    sizeof p, FALSE, AudioCategory_Other, AUDCLNT_STREAMOPTIONS_RAW};
			printf("raw: 0x%08lx\n", IAudioClient2_SetClientProperties(c2, &p));
			IAudioClient2_Release(c2);
		}
	}
	if (SUCCEEDED(hr)) {
		hr = IAudioClient_Initialize(c, AUDCLNT_SHAREMODE_SHARED,
		    AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, 1000000,
		    0, &f, NULL);
	}
	if (SUCCEEDED(hr)) {
		hr = IAudioClient_GetService(c, &IID_IAudioRenderClient, (void **)&r);
	}
	if (FAILED(hr)) {
		printf("play %g Hz: 0x%08lx\n", t->hz, hr);
		return 1;
	}
	{
		ISimpleAudioVolume *v = NULL;
		IAudioClient_GetService(c, &IID_ISimpleAudioVolume, (void **)&v);
		if (v) {
			ISimpleAudioVolume_SetMasterVolume(v, (float)t->gain, NULL);
			ISimpleAudioVolume_Release(v);
		}
	}
	UINT32 size, pad, pos = 0, total = (UINT32)(t->seconds * RATE);
	IAudioClient_GetBufferSize(c, &size);
	BOOL started = FALSE;
	while (pos < total && !t->stop) {
		IAudioClient_GetCurrentPadding(c, &pad);
		UINT32 n = size - pad;
		if (n > total - pos) {
			n = total - pos;
		}
		BYTE *b;
		if (n && SUCCEEDED(IAudioRenderClient_GetBuffer(r, n, &b))) {
			float *s = (float *)b;
			for (UINT32 i = 0; i < n; i++, pos++) {
				s[2 * i] = s[2 * i + 1] = (float)(t->amp * sin(2 * PI * t->hz * pos / RATE));
			}
			IAudioRenderClient_ReleaseBuffer(r, n, 0);
		}
		if (!started) {
			IAudioClient_Start(c);
			started = TRUE;
		}
		Sleep(10);
	}
	Sleep(150);
	IAudioClient_Stop(c);
	return 0;
}

// ── Process loopback ──
typedef struct {
	IActivateAudioInterfaceCompletionHandlerVtbl *vtbl;
	HANDLE done;
	HRESULT hr;
	IAudioClient *client;
} Handler;
static HRESULT STDMETHODCALLTYPE hQI(
    IActivateAudioInterfaceCompletionHandler *me, REFIID id, void **out) {
	if (IsEqualIID(id, &IID_IUnknown) || IsEqualIID(id, &IID_IAgileObject) ||
	    IsEqualIID(id, &IID_IActivateAudioInterfaceCompletionHandler)) {
		*out = me;
		return S_OK;
	}
	*out = NULL;
	return E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE hRef(IActivateAudioInterfaceCompletionHandler *me) {
	(void)me;
	return 1;
}
static HRESULT STDMETHODCALLTYPE hDone(
    IActivateAudioInterfaceCompletionHandler *me, IActivateAudioInterfaceAsyncOperation *op) {
	Handler *h = (Handler *)me;
	IUnknown *u = NULL;
	HRESULT hr = IActivateAudioInterfaceAsyncOperation_GetActivateResult(op, &h->hr, &u);
	if (FAILED(hr)) {
		h->hr = hr;
	}
	if (SUCCEEDED(h->hr) && u) {
		h->hr = IUnknown_QueryInterface(u, &IID_IAudioClient, (void **)&h->client);
	}
	SetEvent(h->done);
	return S_OK;
}
static IActivateAudioInterfaceCompletionHandlerVtbl handlerVtbl = {hQI, hRef, hRef, hDone};

static HRESULT openLoopback(DWORD pid, BOOL exclude, IAudioClient **client) {
	AUDIOCLIENT_ACTIVATION_PARAMS p = {0};
	p.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
	p.ProcessLoopbackParams.TargetProcessId = pid;
	p.ProcessLoopbackParams.ProcessLoopbackMode =
	    exclude ? PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE
		        : PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE;
	PROPVARIANT v = {0};
	v.vt = VT_BLOB;
	v.blob.cbSize = sizeof p;
	v.blob.pBlobData = (BYTE *)&p;
	Handler h = {&handlerVtbl, CreateEventW(NULL, TRUE, FALSE, NULL), E_FAIL, NULL};
	IActivateAudioInterfaceAsyncOperation *op = NULL;
	HRESULT hr = ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
	    &IID_IAudioClient, &v, (IActivateAudioInterfaceCompletionHandler *)&h, &op);
	if (FAILED(hr)) {
		printf("ActivateAudioInterfaceAsync: 0x%08lx\n", hr);
		return hr;
	}
	if (WaitForSingleObject(h.done, 5000) != WAIT_OBJECT_0) {
		return HRESULT_FROM_WIN32(ERROR_TIMEOUT);
	}
	*client = h.client;
	return h.hr;
}

static double levelDB(const float *s, int n, double hz) { // one channel of interleaved stereo
	double re = 0, im = 0;
	for (int i = 0; i < n; i++) {
		double w = 0.5 - 0.5 * cos(2 * PI * i / n), a = 2 * PI * hz * i / RATE;
		re += s[2 * i] * w * cos(a);
		im -= s[2 * i] * w * sin(a);
	}
	double amp = 4 * sqrt(re * re + im * im) / n;
	return amp > 1e-6 ? 20 * log10(amp) : -120;
}

static GUID ownSession = {
    0x6f1c7a52, 0x0d2b, 0x4c5e, {0x9a, 0x31, 0x22, 0x60, 0x48, 0x41, 0x59, 0x01}};
static int useOwnSession; // 0 the program's session, 1 one of its own, 2 and 3 the same with the
                          // capture's volume set to 1

static int capture(DWORD pid, BOOL exclude, double seconds, const double *hz, int hzCount) {
	IAudioClient *c = NULL;
	IAudioCaptureClient *cc = NULL;
	HRESULT hr;
	if (pid) {
		hr = openLoopback(pid, exclude, &c);
	} else { // pid 0: the whole endpoint, as before Windows 10 2004
		IMMDevice *d = renderDevice(-1);
		hr = d ? IMMDevice_Activate(d, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&c) : E_FAIL;
	}
	printf("activate (%s tree of %lu): 0x%08lx\n", exclude ? "exclude" : "include", pid, hr);
	if (FAILED(hr) || !c) {
		return 1;
	}
	WAVEFORMATEX f = stereoFloat(), *mix = NULL;
	printf("GetMixFormat: 0x%08lx\n", IAudioClient_GetMixFormat(c, &mix));
	hr = IAudioClient_Initialize(c, AUDCLNT_SHAREMODE_SHARED,
	    AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK |
	        (pid ? 0
			     : AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY),
	    200000, 0, &f, useOwnSession == 1 || useOwnSession == 2 ? &ownSession : NULL);
	printf("Initialize 48 kHz stereo float: 0x%08lx\n", hr);
	if (FAILED(hr)) {
		return 1;
	}
	HANDLE ready = CreateEventW(NULL, FALSE, FALSE, NULL);
	IAudioClient_SetEventHandle(c, ready);
	hr = IAudioClient_GetService(c, &IID_IAudioCaptureClient, (void **)&cc);
	ISimpleAudioVolume *volume = NULL;
	HRESULT volumeResult = IAudioClient_GetService(c, &IID_ISimpleAudioVolume, (void **)&volume);
	if (volume) {
		float before = -1, after = -1;
		ISimpleAudioVolume_GetMasterVolume(volume, &before);
		if (useOwnSession >= 2) {
			ISimpleAudioVolume_SetMasterVolume(volume, 1, NULL);
		}
		ISimpleAudioVolume_GetMasterVolume(volume, &after);
		printf("the capture's own volume: %g, then %g\n", before, after);
	} else {
		printf("the capture has no volume: 0x%08lx\n", volumeResult);
	}
	UINT32 bufferSize = 0;
	IAudioClient_GetBufferSize(c, &bufferSize);
	printf("GetService: 0x%08lx, buffer %u frames\n", hr, bufferSize);
	if (FAILED(hr)) {
		return 1;
	}
	float *window = calloc(RATE * 2, sizeof *window);
	double start = qpcMS(), windowStart = start, maxGap = 0, lastPacket = start, maxAge = 0;
	double expected = 0, qpcGap = 0;
	int filled = 0, packets = 0, silent = 0, second = 0, breaks = 0, sizeMin = 1 << 30, sizeMax = 0,
	    all = 0;
	hr = IAudioClient_Start(c);
	printf("Start: 0x%08lx\n", hr);
	while (qpcMS() - start < seconds * 1000) {
		WaitForSingleObject(ready, 100);
		UINT32 n;
		while (SUCCEEDED(IAudioCaptureClient_GetNextPacketSize(cc, &n)) && n) {
			BYTE *b;
			DWORD flags;
			UINT64 devicePos, qpc;
			if (FAILED(IAudioCaptureClient_GetBuffer(cc, &b, &n, &flags, &devicePos, &qpc))) {
				break;
			}
			double now = qpcMS(), age = now - qpc / 10000.0;
			if (all && now - lastPacket > maxGap) {
				maxGap = now - lastPacket;
			}
			lastPacket = now;
			if (expected && fabs(qpc / 10000.0 - expected) > fabs(qpcGap)) {
				qpcGap = qpc / 10000.0 - expected;
			}
			expected = qpc / 10000.0 + n * 1000.0 / RATE;
			packets++;
			all += n;
			if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
				silent++;
			}
			if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) {
				breaks++;
			}
			if ((int)n < sizeMin) {
				sizeMin = n;
			}
			if ((int)n > sizeMax) {
				sizeMax = n;
			}
			if (age > maxAge) {
				maxAge = age;
			}
			int take = (int)n < RATE - filled ? (int)n : RATE - filled;
			if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT)) {
				memcpy(window + 2 * filled, b, take * 8);
			} else {
				memset(window + 2 * filled, 0, take * 8);
			}
			filled += take;
			IAudioCaptureClient_ReleaseBuffer(cc, n);
		}
		if (qpcMS() - windowStart >= 1000) {
			printf("second %2d: %5d frames, %3d packets (%d silent, %d breaks, time stamps jump "
			       "%+.1f ms)",
			    ++second, filled, packets, silent, breaks, qpcGap);
			for (int i = 0; i < hzCount; i++) {
				printf("  %g Hz %.1f dB", hz[i],
				    filled > RATE / 4 ? levelDB(window, filled, hz[i]) : -999.0);
			}
			printf("\n");
			fflush(stdout);
			filled = packets = silent = breaks = 0;
			qpcGap = 0;
			windowStart += 1000;
		}
	}
	IAudioClient_Stop(c);
	printf("packet size %d to %d frames, longest wait %.1f ms, newest sample's age: max %.1f ms; "
	       "%d frames in %g s\n",
	    sizeMin, sizeMax, maxGap, maxAge, all, seconds);
	return 0;
}

int main(int argc, char **argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	CoInitializeEx(NULL, COINIT_MULTITHREADED);
	double hz[8];
	int count = 0;
	if (argc >= 5 && !strcmp(argv[1], "play")) {
		Tone t = {atof(argv[2]), atof(argv[3]), atof(argv[4]), argc > 6 ? atof(argv[6]) : 1,
		    argc > 5 ? atoi(argv[5]) : -1, 0, 0};
		return (int)playTone(&t);
	}
	if (argc >= 5 && !strcmp(argv[1], "capture")) {
		for (int i = 5; i < argc && count < 8; i++) {
			hz[count++] = atof(argv[i]);
		}
		return capture(strcmp(argv[3], "self") ? (DWORD)atoi(argv[3]) : GetCurrentProcessId(),
		    !strcmp(argv[2], "exclude"), atof(argv[4]), hz, count);
	}
	if (argc >= 6 && !strcmp(argv[1], "call")) {
		Tone t = {atof(argv[2]), atof(argv[3]), 0.25, atof(argv[4]), -1, 1, 0};
		useOwnSession = atoi(argv[5]);
		for (int i = 6; i < argc && count < 8; i++) {
			hz[count++] = atof(argv[i]);
		}
		CreateThread(NULL, 0, playTone, &t, 0, NULL);
		return capture(GetCurrentProcessId(), TRUE, atof(argv[3]), hz, count);
	}
	fprintf(stderr, "usage: see the source\n");
	return 2;
}
