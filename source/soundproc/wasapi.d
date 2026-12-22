/// Windows WASAPI audio device enumeration, capture, and memory-backed playback.
module soundproc.wasapi;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.thread : Thread;
import soundproc.analysis : RollingLevelRing;
import soundproc.dsp : linearResample;
import soundproc.types;
import std.algorithm : clamp, min;
import std.math : fabs, sqrt;

/// Enumerate active capture (microphone) endpoints.
AudioDeviceInfo[] enumerateInputDevices() @trusted
{
    return enumerateByFlow(true);
}

/// Enumerate active render (speaker/headphone) endpoints.
AudioDeviceInfo[] enumerateOutputDevices() @trusted
{
    return enumerateByFlow(false);
}

private AudioDeviceInfo[] enumerateByFlow(bool wantInput) @trusted
{
    version (Windows)
    {
        import core.sys.windows.com : CLSCTX_ALL, CoCreateInstance, CoInitializeEx, CoUninitialize,
            COINIT_MULTITHREADED, RPC_E_CHANGED_MODE;
        import core.sys.windows.windows : DWORD, LPWSTR, STGM_READ, SUCCEEDED;

        AudioDeviceInfo[] list;
        const hrInit = CoInitializeEx(null, COINIT_MULTITHREADED);
        const bool needUninit = SUCCEEDED(hrInit);
        if (!needUninit && hrInit != RPC_E_CHANGED_MODE)
            return list;
        scope (exit)
        {
            if (needUninit)
                CoUninitialize();
        }

        IMMDeviceEnumerator enumerator;
        const clsid = CLSID_MMDeviceEnumerator_GUID;
        const iid = IID_IMMDeviceEnumerator_GUID;
        if (!SUCCEEDED(CoCreateInstance(&clsid, null, CLSCTX_ALL, &iid, cast(void**) &enumerator))
            || enumerator is null)
            return list;
        scope (exit)
            enumerator.Release();

        const EDataFlow flow = wantInput ? EDataFlow.eCapture : EDataFlow.eRender;
        string defId;
        IMMDevice defDev;
        if (SUCCEEDED(enumerator.GetDefaultAudioEndpoint(flow, ERole.eConsole, &defDev)) && defDev !is null)
        {
            scope (exit)
                defDev.Release();
            LPWSTR dwid = null;
            if (SUCCEEDED(defDev.GetId(&dwid)) && dwid !is null)
            {
                defId = wptrToString(dwid);
                CoTaskMemFree(dwid);
            }
        }

        IMMDeviceCollection coll;
        if (!SUCCEEDED(enumerator.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &coll)) || coll is null)
            return list;
        scope (exit)
            coll.Release();

        uint count = 0;
        if (!SUCCEEDED(coll.GetCount(&count)))
            return list;

        foreach (i; 0 .. count)
        {
            IMMDevice dev;
            if (!SUCCEEDED(coll.Item(i, &dev)) || dev is null)
                continue;
            scope (exit)
                dev.Release();

            AudioDeviceInfo info;
            info.isInput = wantInput;
            LPWSTR wid = null;
            if (SUCCEEDED(dev.GetId(&wid)) && wid !is null)
            {
                info.id = wptrToString(wid);
                CoTaskMemFree(wid);
            }
            info.isDefault = (info.id.length && info.id == defId);

            IPropertyStore props;
            if (SUCCEEDED(dev.OpenPropertyStore(STGM_READ, &props)) && props !is null)
            {
                scope (exit)
                    props.Release();
                PROPVARIANT pv;
                const key = PKEY_Device_FriendlyName;
                if (SUCCEEDED(props.GetValue(&key, &pv)))
                {
                    if (pv.vt == VT_LPWSTR && pv.pwszVal !is null)
                        info.name = wptrToString(pv.pwszVal);
                    PropVariantClear(&pv);
                }
            }
            if (!info.name.length)
                info.name = wantInput ? "Microphone" : "Speakers";

            IAudioClient client;
            const acIid = IID_IAudioClient_GUID;
            if (SUCCEEDED(dev.Activate(&acIid, CLSCTX_ALL, null, cast(void**) &client)) && client !is null)
            {
                scope (exit)
                    client.Release();
                WAVEFORMATEX* pwfx = null;
                if (SUCCEEDED(client.GetMixFormat(&pwfx)) && pwfx !is null)
                {
                    info.sampleRate = pwfx.nSamplesPerSec;
                    info.channels = pwfx.nChannels;
                    CoTaskMemFree(pwfx);
                }
            }
            list ~= info;
        }
        return list;
    }
    else
    {
        return [
            AudioDeviceInfo("mock-0", wantInput ? "Mock Microphone" : "Mock Speakers", wantInput, true, 48_000, wantInput ? 1 : 2)
        ];
    }
}

version (Windows)
{
    public import core.sys.windows.com : IUnknown;
    public import core.sys.windows.objidl : PROPVARIANT;
    public import core.sys.windows.windows;
    public import core.sys.windows.wtypes : VARTYPE;

    enum VARTYPE VT_LPWSTR = 31;
    enum uint DEVICE_STATE_ACTIVE = 0x00000001;
    enum uint AUDCLNT_SHAREMODE_SHARED = 0;
    enum uint AUDCLNT_BUFFERFLAGS_SILENT = 0x2;
    enum ushort WAVE_FORMAT_PCM = 1;
    enum ushort WAVE_FORMAT_IEEE_FLOAT = 3;
    enum ushort WAVE_FORMAT_EXTENSIBLE = 0xFFFE;

    extern (Windows) void CoTaskMemFree(void* pv) nothrow @nogc;
    extern (Windows) HRESULT PropVariantClear(PROPVARIANT* pvar) nothrow @nogc;

    enum EDataFlow : uint { eRender = 0, eCapture = 1, eAll = 2 }
    enum ERole : uint { eConsole = 0, eMultimedia = 1, eCommunications = 2 }

    align(1)
    struct WAVEFORMATEX
    {
        ushort wFormatTag;
        ushort nChannels;
        uint nSamplesPerSec;
        uint nAvgBytesPerSec;
        ushort nBlockAlign;
        ushort wBitsPerSample;
        ushort cbSize;
    }

    align(1)
    struct WAVEFORMATEXTENSIBLE
    {
        WAVEFORMATEX Format;
        ushort wValidBitsPerSample;
        uint dwChannelMask;
        GUID SubFormat;
    }

    struct PROPERTYKEY { GUID fmtid; uint pid; }

    enum GUID KSDATAFORMAT_SUBTYPE_IEEE_FLOAT_GUID = GUID(0x00000003, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]);
    enum GUID CLSID_MMDeviceEnumerator_GUID = GUID(0xBCDE0395, 0xE52F, 0x467C, [0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E]);
    enum GUID IID_IMMDeviceEnumerator_GUID = GUID(0xA95664D2, 0x9614, 0x4F35, [0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6]);
    enum GUID IID_IAudioClient_GUID = GUID(0x1CB9AD4C, 0xDBFA, 0x4C32, [0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2]);
    enum GUID IID_IAudioCaptureClient_GUID = GUID(0xC8ADBD64, 0xE71E, 0x48A0, [0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17]);
    enum GUID IID_IAudioRenderClient_GUID = GUID(0xF294ACFC, 0x3146, 0x4483, [0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2]);
    enum PROPERTYKEY PKEY_Device_FriendlyName = PROPERTYKEY(GUID(0xa45c254e, 0xdf1c, 0x4efd, [0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0]), 14);

    extern (Windows) nothrow
    {
        interface IPropertyStore : IUnknown
        {
            HRESULT GetCount(uint* cProps);
            HRESULT GetAt(uint iProp, PROPERTYKEY* pkey);
            HRESULT GetValue(const(PROPERTYKEY)* key, PROPVARIANT* pv);
            HRESULT SetValue(const(PROPERTYKEY)* key, const(PROPVARIANT)* propvar);
            HRESULT Commit();
        }

        interface IMMDevice : IUnknown
        {
            HRESULT Activate(const(GUID)* iid, DWORD dwClsCtx, PROPVARIANT* pActivationParams, void** ppInterface);
            HRESULT OpenPropertyStore(DWORD stgmAccess, IPropertyStore* ppProperties);
            HRESULT GetId(LPWSTR* ppstrId);
            HRESULT GetState(DWORD* pdwState);
        }

        interface IMMDeviceCollection : IUnknown
        {
            HRESULT GetCount(uint* pcDevices);
            HRESULT Item(uint nDevice, IMMDevice* ppDevice);
        }

        interface IMMDeviceEnumerator : IUnknown
        {
            HRESULT EnumAudioEndpoints(EDataFlow dataFlow, DWORD dwStateMask, IMMDeviceCollection* ppDevices);
            HRESULT GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, IMMDevice* ppEndpoint);
            HRESULT GetDevice(LPCWSTR pwstrId, IMMDevice* ppDevice);
            HRESULT RegisterEndpointNotificationCallback(void* pClient);
            HRESULT UnregisterEndpointNotificationCallback(void* pClient);
        }

        interface IAudioClient : IUnknown
        {
            HRESULT Initialize(uint ShareMode, DWORD StreamFlags, long hnsBufferDuration, long hnsPeriodicity, const(WAVEFORMATEX)* pFormat, const(GUID)* AudioSessionGuid);
            HRESULT GetBufferSize(uint* pNumBufferFrames);
            HRESULT GetStreamLatency(long* phnsLatency);
            HRESULT GetCurrentPadding(uint* pNumPaddingFrames);
            HRESULT IsFormatSupported(uint ShareMode, const(WAVEFORMATEX)* pFormat, WAVEFORMATEX** ppClosestMatch);
            HRESULT GetMixFormat(WAVEFORMATEX** ppDeviceFormat);
            HRESULT GetDevicePeriod(long* phnsDefaultDevicePeriod, long* phnsMinimumDevicePeriod);
            HRESULT Start();
            HRESULT Stop();
            HRESULT Reset();
            HRESULT SetEventHandle(HANDLE eventHandle);
            HRESULT GetService(const(GUID)* riid, void** ppv);
        }

        interface IAudioCaptureClient : IUnknown
        {
            HRESULT GetBuffer(ubyte** ppData, uint* pNumFramesToRead, DWORD* pdwFlags, ulong* pu64DevicePosition, ulong* pu64QPCPosition);
            HRESULT ReleaseBuffer(uint NumFramesRead);
            HRESULT GetNextPacketSize(uint* pNumFramesInNextPacket);
        }

        interface IAudioRenderClient : IUnknown
        {
            HRESULT GetBuffer(uint NumFramesRequested, ubyte** ppData);
            HRESULT ReleaseBuffer(uint NumFramesWritten, DWORD dwFlags);
        }
    }

    string wptrToString(const(wchar)* p) @trusted
    {
        import std.utf : toUTF8;
        if (p is null)
            return "";
        size_t len = 0;
        while (p[len] != 0)
            len++;
        return toUTF8(p[0 .. len]);
    }

    bool isFloatFormat(const(WAVEFORMATEX)* pwfx) @trusted @nogc pure nothrow
    {
        if (pwfx is null)
            return false;
        if (pwfx.wFormatTag == WAVE_FORMAT_IEEE_FLOAT)
            return true;
        if (pwfx.wFormatTag == WAVE_FORMAT_EXTENSIBLE && pwfx.cbSize >= 22)
        {
            auto ext = cast(const(WAVEFORMATEXTENSIBLE)*) pwfx;
            return ext.SubFormat == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT_GUID;
        }
        return false;
    }
}
