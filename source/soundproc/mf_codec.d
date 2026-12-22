/// Native Windows Media Foundation `.m4a` (AAC) decoder & encoder bindings.
/// Zero external ffmpeg dependency; releases all source file handles immediately on decode.
module soundproc.mf_codec;

import soundproc.types;

/// Decode an `.m4a`/`.mp4`/`.aac` file into an in-memory float32 `AudioBuffer`.
/// Releases the underlying OS file handle before returning so the file is never locked.
bool decodeM4aFile(string path, out AudioBuffer outBuf, out string errorMsg) @trusted
{
    version (Windows)
    {
        return decodeM4aWindows(path, outBuf, errorMsg);
    }
    else
    {
        errorMsg = "Native Media Foundation M4A decoding is only available on Windows.";
        return false;
    }
}

/// Probe duration/rate/channels of an `.m4a`/`.mp4`/`.aac` file without decoding all PCM.
bool probeM4aFile(string path, out AudioFormatInfo outInfo, out string errorMsg) @trusted
{
    version (Windows)
    {
        return probeM4aWindows(path, outInfo, errorMsg);
    }
    else
    {
        errorMsg = "Native Media Foundation M4A probing is only available on Windows.";
        return false;
    }
}

/// Encode an interleaved float32 `AudioBuffer` to `.m4a` (AAC-LC) via Windows Media Foundation.
bool encodeM4aFile(string path, const(AudioBuffer) buf, out string errorMsg, uint bitrateBps = 128_000) @trusted
{
    version (Windows)
    {
        return encodeM4aWindows(path, buf, errorMsg, bitrateBps);
    }
    else
    {
        errorMsg = "Native Media Foundation M4A encoding is only available on Windows.";
        return false;
    }
}

version (Windows)
{
    import core.sys.windows.com : CoInitializeEx, CoUninitialize, IUnknown, COINIT_MULTITHREADED, RPC_E_CHANGED_MODE;
    import core.sys.windows.objidl : PROPVARIANT;
    import core.sys.windows.windows : DWORD, GUID, HRESULT, LPCWSTR, LONGLONG, S_OK, SUCCEEDED, UINT32, UINT64, ULONGLONG;
    import std.utf : toUTF16z;

    private enum uint MF_VERSION = 0x00020070;
    private enum uint MFSTARTUP_NOSOCKET = 0x1;
    private enum uint MF_SOURCE_READER_FIRST_AUDIO_STREAM = 0xFFFFFFFD;
    private enum uint MF_SOURCE_READERF_ENDOFSTREAM = 0x00000002;
    private enum uint MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED = 0x00000020;

    // Media Foundation attribute GUIDs
    private enum GUID MF_MT_MAJOR_TYPE = GUID(0x48eba18e, 0xf8c9, 0x4687, [0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f]);
    private enum GUID MF_MT_SUBTYPE = GUID(0xf7e34c9a, 0x42e8, 0x4714, [0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5]);
    private enum GUID MF_MT_AUDIO_NUM_CHANNELS = GUID(0x37e48bf5, 0x645e, 0x4c5b, [0x89, 0xde, 0xad, 0xa9, 0xe2, 0x9b, 0x69, 0x6a]);
    private enum GUID MF_MT_AUDIO_SAMPLES_PER_SECOND = GUID(0x5faeeae7, 0x0290, 0x4c31, [0x9e, 0x8a, 0xc5, 0x34, 0xf6, 0x8d, 0x9d, 0xba]);
    private enum GUID MF_MT_AUDIO_BITS_PER_SAMPLE = GUID(0xf2deb57f, 0x40fa, 0x4764, [0xaa, 0x33, 0xed, 0x4f, 0x2d, 0x1f, 0xf6, 0x69]);
    private enum GUID MF_MT_AUDIO_AVG_BYTES_PER_SECOND = GUID(0x1aab75c8, 0xcfef, 0x451c, [0xab, 0x95, 0xac, 0x03, 0x4b, 0x8e, 0x17, 0x31]);
    private enum GUID MF_MT_AUDIO_BLOCK_ALIGNMENT = GUID(0x322de230, 0x9eeb, 0x43bd, [0xab, 0x7a, 0xff, 0x41, 0x22, 0x51, 0x54, 0x1d]);
    private enum GUID MF_PD_DURATION = GUID(0x6c990d33, 0xbb8e, 0x477a, [0x85, 0x98, 0x0d, 0x5d, 0x96, 0xfc, 0xd8, 0x8a]);

    private enum GUID MFMediaType_Audio = GUID(0x73647561, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]);
    private enum GUID MFAudioFormat_PCM = GUID(0x00000001, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]);
    private enum GUID MFAudioFormat_Float = GUID(0x00000003, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]);
    private enum GUID MFAudioFormat_AAC = GUID(0x00001610, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]);

    private enum GUID MF_SOURCE_READER_MEDIASOURCE = GUID(0xffffffff, 0x0000, 0x0000, [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
    private enum uint MF_SOURCE_READER_MEDIASOURCE_ID = 0xFFFFFFFF;

    extern (Windows) nothrow
    {
        HRESULT MFStartup(uint Version, DWORD dwFlags);
        HRESULT MFShutdown();
        HRESULT MFCreateMediaType(IMFMediaType* ppMFType);
        HRESULT MFCreateSample(IMFSample* ppIMFSample);
        HRESULT MFCreateMemoryBuffer(DWORD cbMaxLength, IMFMediaBuffer* ppBuffer);
        HRESULT MFCreateSourceReaderFromURL(LPCWSTR pwszURL, IMFAttributes pAttributes, IMFSourceReader* ppSourceReader);
        HRESULT MFCreateSinkWriterFromURL(LPCWSTR pwszOutputURL, void* pByteStream, IMFAttributes pAttributes, IMFSinkWriter* ppSinkWriter);

        interface IMFAttributes : IUnknown
        {
            HRESULT GetItem(const(GUID)* guidKey, PROPVARIANT* pValue);
            HRESULT GetItemType(const(GUID)* guidKey, uint* pType);
            HRESULT CompareItem(const(GUID)* guidKey, const(PROPVARIANT)* Value, int* pbResult);
            HRESULT Compare(IMFAttributes pTheirs, uint MatchType, int* pbResult);
            HRESULT GetUINT32(const(GUID)* guidKey, UINT32* punValue);
            HRESULT GetUINT64(const(GUID)* guidKey, UINT64* punValue);
            HRESULT GetDouble(const(GUID)* guidKey, double* pfValue);
            HRESULT GetGUID(const(GUID)* guidKey, GUID* pguidValue);
            HRESULT GetStringLength(const(GUID)* guidKey, UINT32* pcchLength);
            HRESULT GetString(const(GUID)* guidKey, wchar* pwszValue, UINT32 cchBufSize, UINT32* pcchLength);
            HRESULT GetAllocatedString(const(GUID)* guidKey, wchar** ppwszValue, UINT32* pcchLength);
            HRESULT GetBlobSize(const(GUID)* guidKey, UINT32* pcbBlobSize);
            HRESULT GetBlob(const(GUID)* guidKey, ubyte* pBuf, UINT32 cbBufSize, UINT32* pcbBlobSize);
            HRESULT GetAllocatedBlob(const(GUID)* guidKey, ubyte** ppBuf, UINT32* pcbSize);
            HRESULT GetUnknown(const(GUID)* guidKey, const(GUID)* riid, void** ppv);
            HRESULT SetItem(const(GUID)* guidKey, const(PROPVARIANT)* Value);
            HRESULT DeleteItem(const(GUID)* guidKey);
            HRESULT DeleteAllItems();
            HRESULT SetUINT32(const(GUID)* guidKey, UINT32 unValue);
            HRESULT SetUINT64(const(GUID)* guidKey, UINT64 unValue);
            HRESULT SetDouble(const(GUID)* guidKey, double fValue);
            HRESULT SetGUID(const(GUID)* guidKey, const(GUID)* guidValue);
            HRESULT SetString(const(GUID)* guidKey, LPCWSTR wszValue);
            HRESULT SetBlob(const(GUID)* guidKey, const(ubyte)* pBuf, UINT32 cbBufSize);
            HRESULT SetUnknown(const(GUID)* guidKey, IUnknown pUnknown);
            HRESULT LockStore();
            HRESULT UnlockStore();
            HRESULT GetCount(UINT32* pcItems);
            HRESULT GetItemByIndex(UINT32 unIndex, GUID* pguidKey, PROPVARIANT* pValue);
            HRESULT CopyAllItems(IMFAttributes pDest);
        }

        interface IMFMediaType : IMFAttributes
        {
            HRESULT GetMajorType(GUID* pguidMajorType);
            HRESULT IsCompressedFormat(int* pfCompressed);
            HRESULT IsEqual(IMFMediaType pIMediaType, DWORD* pdwFlags);
            HRESULT GetRepresentation(GUID guidRepresentation, void** ppvRepresentation);
            HRESULT FreeRepresentation(GUID guidRepresentation, void* pvRepresentation);
        }

        interface IMFMediaBuffer : IUnknown
        {
            HRESULT Lock(ubyte** ppbBuffer, DWORD* pcbMaxLength, DWORD* pcbCurrentLength);
            HRESULT Unlock();
            HRESULT GetCurrentLength(DWORD* pcbCurrentLength);
            HRESULT SetCurrentLength(DWORD cbCurrentLength);
            HRESULT GetMaxLength(DWORD* pcbMaxLength);
        }

        interface IMFSample : IMFAttributes
        {
            HRESULT GetSampleFlags(DWORD* pdwSampleFlags);
            HRESULT SetSampleFlags(DWORD dwSampleFlags);
            HRESULT GetSampleTime(LONGLONG* phnsSampleTime);
            HRESULT SetSampleTime(LONGLONG hnsSampleTime);
            HRESULT GetSampleDuration(LONGLONG* phnsSampleDuration);
            HRESULT SetSampleDuration(LONGLONG hnsSampleDuration);
            HRESULT GetBufferCount(DWORD* pdwBufferCount);
            HRESULT GetBufferByIndex(DWORD dwIndex, IMFMediaBuffer* ppBuffer);
            HRESULT ConvertToContiguousBuffer(IMFMediaBuffer* ppBuffer);
            HRESULT AddBuffer(IMFMediaBuffer pBuffer);
            HRESULT RemoveBufferByIndex(DWORD dwIndex);
            HRESULT RemoveAllBuffers();
            HRESULT GetTotalLength(DWORD* pcbTotalLength);
            HRESULT CopyToBuffer(IMFMediaBuffer pBuffer);
        }

        interface IMFSourceReader : IUnknown
        {
            HRESULT GetStreamSelection(DWORD dwStreamIndex, int* pfSelected);
            HRESULT SetStreamSelection(DWORD dwStreamIndex, int fSelected);
            HRESULT GetNativeMediaType(DWORD dwStreamIndex, DWORD dwMediaTypeIndex, IMFMediaType* ppMediaType);
            HRESULT GetCurrentMediaType(DWORD dwStreamIndex, IMFMediaType* ppMediaType);
            HRESULT SetCurrentMediaType(DWORD dwStreamIndex, DWORD* pdwReserved, IMFMediaType pMediaType);
            HRESULT SetCurrentPosition(const(GUID)* guidTimeFormat, const(PROPVARIANT)* varPosition);
            HRESULT ReadSample(DWORD dwStreamIndex, DWORD dwControlFlags, DWORD* pdwActualStreamIndex, DWORD* pdwStreamFlags, LONGLONG* pllTimestamp, IMFSample* ppSample);
            HRESULT Flush(DWORD dwStreamIndex);
            HRESULT GetServiceForStream(DWORD dwStreamIndex, const(GUID)* guidService, const(GUID)* riid, void** ppvObject);
            HRESULT GetPresentationAttribute(DWORD dwStreamIndex, const(GUID)* guidAttribute, PROPVARIANT* pvarAttribute);
        }

        interface IMFSinkWriter : IUnknown
        {
            HRESULT AddStream(IMFMediaType pTargetMediaType, DWORD* pdwStreamIndex);
            HRESULT SetInputMediaType(DWORD dwStreamIndex, IMFMediaType pInputMediaType, IMFAttributes pEncodingParameters);
            HRESULT BeginWriting();
            HRESULT WriteSample(DWORD dwStreamIndex, IMFSample pSample);
            HRESULT SendStreamTick(DWORD dwStreamIndex, LONGLONG llTimestamp);
            HRESULT PlaceMarker(DWORD dwStreamIndex, void* pvContext);
            HRESULT NotifyEndOfSegment(DWORD dwStreamIndex);
            HRESULT Flush(DWORD dwStreamIndex);
            HRESULT DoFinalize();
            HRESULT GetServiceForStream(DWORD dwStreamIndex, const(GUID)* guidService, const(GUID)* riid, void** ppvObject);
            HRESULT GetStatistics(DWORD dwStreamIndex, void* pStats);
        }
    }

    private struct MfSession
    {
        bool comInit;
        bool mfInit;

        static MfSession open(out bool ok) @trusted nothrow
        {
            MfSession s;
            const hrCom = CoInitializeEx(null, COINIT_MULTITHREADED);
            s.comInit = SUCCEEDED(hrCom);
            if (!s.comInit && hrCom != RPC_E_CHANGED_MODE)
            {
                ok = false;
                return s;
            }
            const hrMf = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
            s.mfInit = SUCCEEDED(hrMf);
            ok = s.mfInit;
            return s;
        }

        void close() @trusted nothrow
        {
            if (mfInit)
            {
                MFShutdown();
                mfInit = false;
            }
            if (comInit)
            {
                CoUninitialize();
                comInit = false;
            }
        }
    }

    private bool probeM4aWindows(string path, out AudioFormatInfo outInfo, out string errorMsg) @trusted
    {
        bool ok;
        auto sess = MfSession.open(ok);
        scope (exit)
            sess.close();
        if (!ok)
        {
            errorMsg = "MFStartup failed.";
            return false;
        }

        IMFSourceReader reader;
        auto hr = MFCreateSourceReaderFromURL(path.toUTF16z, null, &reader);
        if (!SUCCEEDED(hr) || reader is null)
        {
            errorMsg = "MFCreateSourceReaderFromURL failed.";
            return false;
        }
        scope (exit)
            reader.Release();

        IMFMediaType reqType;
        if (!SUCCEEDED(MFCreateMediaType(&reqType)) || reqType is null)
        {
            errorMsg = "MFCreateMediaType failed.";
            return false;
        }
        scope (exit)
            reqType.Release();

        const majorKey = MF_MT_MAJOR_TYPE;
        const subKey = MF_MT_SUBTYPE;
        const audioMajor = MFMediaType_Audio;
        const floatSub = MFAudioFormat_Float;
        reqType.SetGUID(&majorKey, &audioMajor);
        reqType.SetGUID(&subKey, &floatSub);
        reader.SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, null, reqType);

        IMFMediaType actualType;
        if (!SUCCEEDED(reader.GetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, &actualType)) || actualType is null)
        {
            errorMsg = "GetCurrentMediaType failed.";
            return false;
        }
        scope (exit)
            actualType.Release();

        UINT32 sr = 48_000;
        UINT32 ch = 2;
        const srKey = MF_MT_AUDIO_SAMPLES_PER_SECOND;
        const chKey = MF_MT_AUDIO_NUM_CHANNELS;
        actualType.GetUINT32(&srKey, &sr);
        actualType.GetUINT32(&chKey, &ch);

        double durationSec = 0.0;
        PROPVARIANT pv;
        const durKey = MF_PD_DURATION;
        if (SUCCEEDED(reader.GetPresentationAttribute(MF_SOURCE_READER_MEDIASOURCE_ID, &durKey, &pv)))
        {
            if (pv.vt == 21) // VT_UI8
                durationSec = cast(double) pv.uhVal.QuadPart / 10_000_000.0;
            else if (pv.vt == 20) // VT_I8
                durationSec = cast(double) pv.hVal.QuadPart / 10_000_000.0;
        }

        outInfo = AudioFormatInfo(sr, cast(ushort) ch, 32, true, cast(ulong)(durationSec * cast(double) sr));
        return outInfo.isValid;
    }

    private bool decodeM4aWindows(string path, out AudioBuffer outBuf, out string errorMsg) @trusted
    {
        bool ok;
        auto sess = MfSession.open(ok);
        scope (exit)
            sess.close();
        if (!ok)
        {
            errorMsg = "MFStartup failed.";
            return false;
        }

        IMFSourceReader reader;
        auto hr = MFCreateSourceReaderFromURL(path.toUTF16z, null, &reader);
        if (!SUCCEEDED(hr) || reader is null)
        {
            errorMsg = "MFCreateSourceReaderFromURL failed.";
            return false;
        }
        scope (exit)
            reader.Release();

        IMFMediaType reqType;
        if (!SUCCEEDED(MFCreateMediaType(&reqType)) || reqType is null)
        {
            errorMsg = "MFCreateMediaType failed.";
            return false;
        }
        scope (exit)
            reqType.Release();

        const majorKey = MF_MT_MAJOR_TYPE;
        const subKey = MF_MT_SUBTYPE;
        const audioMajor = MFMediaType_Audio;
        const floatSub = MFAudioFormat_Float;
        reqType.SetGUID(&majorKey, &audioMajor);
        reqType.SetGUID(&subKey, &floatSub);
        if (!SUCCEEDED(reader.SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, null, reqType)))
        {
            errorMsg = "Failed to request float PCM output from Media Foundation.";
            return false;
        }

        IMFMediaType actualType;
        if (!SUCCEEDED(reader.GetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, &actualType)) || actualType is null)
        {
            errorMsg = "GetCurrentMediaType failed.";
            return false;
        }
        scope (exit)
            actualType.Release();

        UINT32 sr = 48_000;
        UINT32 ch = 2;
        const srKey = MF_MT_AUDIO_SAMPLES_PER_SECOND;
        const chKey = MF_MT_AUDIO_NUM_CHANNELS;
        actualType.GetUINT32(&srKey, &sr);
        actualType.GetUINT32(&chKey, &ch);

        import std.array : Appender;

        Appender!(float[]) samples;
        samples.reserve(sr * ch * 4);

        while (true)
        {
            DWORD streamIdx = 0;
            DWORD flags = 0;
            LONGLONG ts = 0;
            IMFSample sample;
            hr = reader.ReadSample(MF_SOURCE_READER_FIRST_AUDIO_STREAM, 0, &streamIdx, &flags, &ts, &sample);
            if (!SUCCEEDED(hr))
            {
                errorMsg = "ReadSample failed while decoding M4A.";
                return false;
            }
            if (sample !is null)
            {
                scope (exit)
                    sample.Release();
                IMFMediaBuffer mb;
                if (SUCCEEDED(sample.ConvertToContiguousBuffer(&mb)) && mb !is null)
                {
                    scope (exit)
                        mb.Release();
                    ubyte* ptr = null;
                    DWORD maxLen = 0, curLen = 0;
                    if (SUCCEEDED(mb.Lock(&ptr, &maxLen, &curLen)) && ptr !is null && curLen >= 4)
                    {
                        const size_t nFloats = curLen / float.sizeof;
                        samples.put((cast(const(float)*) ptr)[0 .. nFloats]);
                        mb.Unlock();
                    }
                }
            }
            if (flags & MF_SOURCE_READERF_ENDOFSTREAM)
                break;
        }

        outBuf.samples = samples.data;
        outBuf.sampleRate = sr;
        outBuf.channels = cast(ushort) ch;
        return true;
    }

    private bool encodeM4aWindows(string path, const(AudioBuffer) buf, out string errorMsg, uint bitrateBps) @trusted
    {
        if (!buf.samples.length || buf.channels == 0 || buf.sampleRate == 0)
        {
            errorMsg = "Empty audio buffer.";
            return false;
        }

        bool ok;
        auto sess = MfSession.open(ok);
        scope (exit)
            sess.close();
        if (!ok)
        {
            errorMsg = "MFStartup failed.";
            return false;
        }

        IMFSinkWriter writer;
        auto hr = MFCreateSinkWriterFromURL(path.toUTF16z, null, null, &writer);
        if (!SUCCEEDED(hr) || writer is null)
        {
            errorMsg = "MFCreateSinkWriterFromURL failed.";
            return false;
        }
        scope (exit)
            writer.Release();

        const majorKey = MF_MT_MAJOR_TYPE;
        const subKey = MF_MT_SUBTYPE;
        const srKey = MF_MT_AUDIO_SAMPLES_PER_SECOND;
        const chKey = MF_MT_AUDIO_NUM_CHANNELS;
        const bpsKey = MF_MT_AUDIO_BITS_PER_SAMPLE;
        const brKey = MF_MT_AUDIO_AVG_BYTES_PER_SECOND;
        const baKey = MF_MT_AUDIO_BLOCK_ALIGNMENT;
        const audioMajor = MFMediaType_Audio;
        const aacSub = MFAudioFormat_AAC;
        const pcmSub = MFAudioFormat_PCM;

        // Output AAC stream (clamp rate to MF-supported 44100/48000 if needed)
        const uint encRate = (buf.sampleRate == 44_100 || buf.sampleRate == 48_000) ? buf.sampleRate : 48_000;
        IMFMediaType outType;
        if (!SUCCEEDED(MFCreateMediaType(&outType)) || outType is null)
        {
            errorMsg = "MFCreateMediaType(out) failed.";
            return false;
        }
        scope (exit)
            outType.Release();
        outType.SetGUID(&majorKey, &audioMajor);
        outType.SetGUID(&subKey, &aacSub);
        outType.SetUINT32(&bpsKey, 16);
        outType.SetUINT32(&srKey, encRate);
        outType.SetUINT32(&chKey, buf.channels);
        outType.SetUINT32(&brKey, bitrateBps / 8);

        DWORD streamIdx = 0;
        if (!SUCCEEDED(writer.AddStream(outType, &streamIdx)))
        {
            errorMsg = "IMFSinkWriter::AddStream(AAC) failed.";
            return false;
        }

        // Input 16-bit PCM
        IMFMediaType inType;
        if (!SUCCEEDED(MFCreateMediaType(&inType)) || inType is null)
        {
            errorMsg = "MFCreateMediaType(in) failed.";
            return false;
        }
        scope (exit)
            inType.Release();
        const uint blockAlign = buf.channels * 2;
        inType.SetGUID(&majorKey, &audioMajor);
        inType.SetGUID(&subKey, &pcmSub);
        inType.SetUINT32(&bpsKey, 16);
        inType.SetUINT32(&srKey, encRate);
        inType.SetUINT32(&chKey, buf.channels);
        inType.SetUINT32(&baKey, blockAlign);
        inType.SetUINT32(&brKey, encRate * blockAlign);

        if (!SUCCEEDED(writer.SetInputMediaType(streamIdx, inType, null)))
        {
            errorMsg = "IMFSinkWriter::SetInputMediaType(PCM) failed.";
            return false;
        }

        if (!SUCCEEDED(writer.BeginWriting()))
        {
            errorMsg = "IMFSinkWriter::BeginWriting failed.";
            return false;
        }

        const size_t totalFrames = buf.frames;
        const size_t chunkFrames = 4096;
        LONGLONG rtPos = 0;
        for (size_t f = 0; f < totalFrames; f += chunkFrames)
        {
            const size_t nFrames = (f + chunkFrames <= totalFrames) ? chunkFrames : (totalFrames - f);
            const size_t nSamples = nFrames * buf.channels;
            const DWORD byteLen = cast(DWORD)(nSamples * short.sizeof);

            IMFMediaBuffer mb;
            if (!SUCCEEDED(MFCreateMemoryBuffer(byteLen, &mb)) || mb is null)
            {
                errorMsg = "MFCreateMemoryBuffer failed.";
                return false;
            }
            scope (exit)
                mb.Release();
            ubyte* dst = null;
            if (!SUCCEEDED(mb.Lock(&dst, null, null)) || dst is null)
            {
                errorMsg = "IMFMediaBuffer::Lock failed.";
                return false;
            }
            auto pcmPtr = cast(short*) dst;
            const size_t base = f * buf.channels;
            foreach (k; 0 .. nSamples)
            {
                float s = buf.samples[base + k];
                if (s > 1f)
                    s = 1f;
                else if (s < -1f)
                    s = -1f;
                pcmPtr[k] = cast(short)(s * 32767.0f);
            }
            mb.Unlock();
            mb.SetCurrentLength(byteLen);

            IMFSample sample;
            if (!SUCCEEDED(MFCreateSample(&sample)) || sample is null)
            {
                errorMsg = "MFCreateSample failed.";
                return false;
            }
            scope (exit)
                sample.Release();
            sample.AddBuffer(mb);
            const LONGLONG dur = cast(LONGLONG)((cast(double) nFrames / cast(double) encRate) * 10_000_000.0);
            sample.SetSampleTime(rtPos);
            sample.SetSampleDuration(dur);
            rtPos += dur;

            if (!SUCCEEDED(writer.WriteSample(streamIdx, sample)))
            {
                errorMsg = "IMFSinkWriter::WriteSample failed.";
                return false;
            }
        }

        if (!SUCCEEDED(writer.DoFinalize()))
        {
            errorMsg = "IMFSinkWriter::Finalize failed.";
            return false;
        }
        return true;
    }
}
