/// High-level `AudioRecorder` (live capture + SPL ring) and memory-backed `AudioPlayer`
/// (zero idle file lock: rename/delete works even while a recording is loaded or paused).
module soundproc.engine;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.thread : Thread;
import core.time : dur;
import soundproc.analysis : RollingLevelRing, linearToDbFs;
import soundproc.io : decodeAudioFile, encodeM4aFile, encodeWavFile;
import soundproc.types;
import soundproc.wasapi;
import std.algorithm : clamp, min;
import std.math : fabs, sqrt;

/// Live capture recorder using WASAPI shared mode with real-time SPL ring updates.
final class AudioRecorder
{
    RollingLevelRing!256 liveLevels;

    private shared bool _recording;
    private shared bool _stopReq;
    private shared ulong _framesCaptured;
    private uint _sampleRate = 48_000;
    private ushort _channels = 1;
    private float[] _captured;
    private Thread _worker;
    private string _lastError;

    bool isRecording() const @trusted @nogc nothrow
    {
        return atomicLoad!(MemoryOrder.acq)(_recording);
    }

    string lastError() const @safe @nogc pure nothrow
    {
        return _lastError;
    }

    double elapsedSec() const @trusted @nogc nothrow
    {
        if (_sampleRate == 0)
            return 0.0;
        return cast(double) atomicLoad!(MemoryOrder.acq)(_framesCaptured) / cast(double) _sampleRate;
    }

    /// Start capturing from `deviceId` (empty = default capture device).
    bool start(string deviceId = null) @trusted
    {
        if (isRecording())
            return false;
        _lastError = null;
        _captured = null;
        liveLevels.clear();
        atomicStore!(MemoryOrder.rel)(_framesCaptured, 0);
        atomicStore!(MemoryOrder.rel)(_stopReq, false);
        atomicStore!(MemoryOrder.rel)(_recording, true);

        version (Windows)
        {
            _worker = new Thread(() { runCaptureWindows(deviceId); });
            _worker.isDaemon = true;
            _worker.start();
            return true;
        }
        else
        {
            _sampleRate = 48_000;
            _channels = 1;
            return true;
        }
    }

    /// Stop capturing and return the recorded in-memory `AudioBuffer`.
    AudioBuffer stop() @trusted
    {
        if (!isRecording())
            return AudioBuffer.init;
        atomicStore!(MemoryOrder.rel)(_stopReq, true);
        if (_worker !is null)
        {
            _worker.join();
            _worker = null;
        }
        atomicStore!(MemoryOrder.rel)(_recording, false);
        AudioBuffer buf;
        buf.samples = _captured;
        buf.sampleRate = _sampleRate;
        buf.channels = _channels;
        return buf;
    }

    /// Stop capturing and save straight to `outputPath` (`.wav` or `.m4a`).
    bool stopAndSave(string outputPath, AudioSaveFormat fmt, out AudioBuffer savedBuf, out string errorMsg) @trusted
    {
        savedBuf = stop();
        if (!savedBuf.samples.length)
        {
            errorMsg = _lastError.length ? _lastError : "No audio frames were captured.";
            return false;
        }
        if (fmt == AudioSaveFormat.m4a)
            return encodeM4aFile(outputPath, savedBuf, errorMsg);
        return encodeWavFile(outputPath, savedBuf, errorMsg);
    }

    version (Windows)
    {
        private void runCaptureWindows(string deviceId) @trusted
        {
            import core.sys.windows.com : CLSCTX_ALL, CoCreateInstance, CoInitializeEx, CoUninitialize,
                COINIT_MULTITHREADED, RPC_E_CHANGED_MODE;
            import core.sys.windows.windows : DWORD, SUCCEEDED;
            import std.array : Appender;
            import std.utf : toUTF16z;

            const hrInit = CoInitializeEx(null, COINIT_MULTITHREADED);
            const needUninit = SUCCEEDED(hrInit);
            scope (exit)
            {
                atomicStore!(MemoryOrder.rel)(_recording, false);
                if (needUninit)
                    CoUninitialize();
            }

            IMMDeviceEnumerator enumerator;
            const clsid = CLSID_MMDeviceEnumerator_GUID;
            const iid = IID_IMMDeviceEnumerator_GUID;
            if (!SUCCEEDED(CoCreateInstance(&clsid, null, CLSCTX_ALL, &iid, cast(void**) &enumerator))
                || enumerator is null)
            {
                _lastError = "Failed to create MMDeviceEnumerator.";
                return;
            }
            scope (exit)
                enumerator.Release();

            IMMDevice dev;
            HRESULT hr = deviceId.length
                ? enumerator.GetDevice(deviceId.toUTF16z, &dev)
                : enumerator.GetDefaultAudioEndpoint(EDataFlow.eCapture, ERole.eConsole, &dev);
            if (!SUCCEEDED(hr) || dev is null)
            {
                _lastError = "Failed to open capture microphone endpoint.";
                return;
            }
            scope (exit)
                dev.Release();

            IAudioClient client;
            const acIid = IID_IAudioClient_GUID;
            if (!SUCCEEDED(dev.Activate(&acIid, CLSCTX_ALL, null, cast(void**) &client)) || client is null)
            {
                _lastError = "Failed to activate IAudioClient.";
                return;
            }
            scope (exit)
                client.Release();

            WAVEFORMATEX* pwfx = null;
            if (!SUCCEEDED(client.GetMixFormat(&pwfx)) || pwfx is null)
            {
                _lastError = "Failed to query microphone mix format.";
                return;
            }
            scope (exit)
                CoTaskMemFree(pwfx);

            _sampleRate = pwfx.nSamplesPerSec;
            _channels = pwfx.nChannels;
            const bool isFlt = isFloatFormat(pwfx);
            const ushort bits = pwfx.wBitsPerSample;

            // 100 ms ring buffer (100ns units)
            if (!SUCCEEDED(client.Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 1_000_000, 0, pwfx, null)))
            {
                _lastError = "IAudioClient::Initialize failed.";
                return;
            }

            IAudioCaptureClient cap;
            const capIid = IID_IAudioCaptureClient_GUID;
            if (!SUCCEEDED(client.GetService(&capIid, cast(void**) &cap)) || cap is null)
            {
                _lastError = "Failed to get IAudioCaptureClient.";
                return;
            }
            scope (exit)
                cap.Release();

            if (!SUCCEEDED(client.Start()))
            {
                _lastError = "IAudioClient::Start failed.";
                return;
            }
            scope (exit)
                client.Stop();

            Appender!(float[]) rec;
            rec.reserve(_sampleRate * _channels * 10);

            ulong framesTotal = 0;
            while (!atomicLoad!(MemoryOrder.acq)(_stopReq))
            {
                uint packet = 0;
                if (!SUCCEEDED(cap.GetNextPacketSize(&packet)))
                    break;
                if (packet == 0)
                {
                    Thread.sleep(dur!"msecs"(10));
                    continue;
                }
                while (packet > 0 && !atomicLoad!(MemoryOrder.acq)(_stopReq))
                {
                    ubyte* pData = null;
                    uint nFrames = 0;
                    DWORD flags = 0;
                    if (!SUCCEEDED(cap.GetBuffer(&pData, &nFrames, &flags, null, null)))
                        break;

                    float pk = 0f;
                    double sumSq = 0.0;
                    const size_t nSamples = cast(size_t) nFrames * _channels;
                    if (flags & AUDCLNT_BUFFERFLAGS_SILENT || pData is null)
                    {
                        foreach (_; 0 .. nSamples)
                            rec.put(0f);
                    }
                    else if (isFlt && bits == 32)
                    {
                        auto fp = cast(const(float)*) pData;
                        foreach (k; 0 .. nSamples)
                        {
                            const float s = fp[k];
                            rec.put(s);
                            const float a = fabs(s);
                            if (a > pk) pk = a;
                            sumSq += cast(double) s * cast(double) s;
                        }
                    }
                    else if (bits == 16)
                    {
                        auto sp = cast(const(short)*) pData;
                        foreach (k; 0 .. nSamples)
                        {
                            const float s = cast(float) sp[k] / 32768.0f;
                            rec.put(s);
                            const float a = fabs(s);
                            if (a > pk) pk = a;
                            sumSq += cast(double) s * cast(double) s;
                        }
                    }
                    else
                    {
                        foreach (_; 0 .. nSamples)
                            rec.put(0f);
                    }
                    cap.ReleaseBuffer(nFrames);

                    framesTotal += nFrames;
                    atomicStore!(MemoryOrder.rel)(_framesCaptured, framesTotal);
                    const float rms = nSamples > 0 ? cast(float) sqrt(sumSq / cast(double) nSamples) : 0f;
                    liveLevels.push(SplPoint(min(1f, pk), min(1f, rms), linearToDbFs(rms)));

                    if (!SUCCEEDED(cap.GetNextPacketSize(&packet)))
                        break;
                }
            }
            _captured = rec.data;
        }
    }
}

/**
 * Memory-backed variable-speed audio player.
 * Because `loadFile` decodes into memory and closes the OS file handle immediately,
 * renaming or moving the file on disk NEVER hits Windows file-in-use errors.
 */
final class AudioPlayer
{
    private AudioBuffer _buffer;
    private string _loadedPath;
    private shared bool _playing;
    private shared bool _stopReq;
    private shared double _playheadFrame;
    private shared float _speed = 1.0f;
    private Thread _worker;

    @property string loadedPath() const @safe @nogc pure nothrow { return _loadedPath; }
    @property const(AudioBuffer) buffer() const @safe @nogc pure nothrow { return _buffer; }
    @property double durationSec() const @safe @nogc pure nothrow { return _buffer.durationSec; }

    bool isPlaying() const @trusted @nogc nothrow
    {
        return atomicLoad!(MemoryOrder.acq)(_playing);
    }

    double positionSec() const @trusted @nogc nothrow
    {
        if (_buffer.sampleRate == 0)
            return 0.0;
        return atomicLoad!(MemoryOrder.acq)(_playheadFrame) / cast(double) _buffer.sampleRate;
    }

    float playbackSpeed() const @trusted @nogc nothrow
    {
        return atomicLoad!(MemoryOrder.acq)(_speed);
    }

    void setPlaybackSpeed(float speed) @trusted @nogc nothrow
    {
        atomicStore!(MemoryOrder.rel)(_speed, clamp(speed, 0.25f, 4.0f));
    }

    /// Decode `path` into memory and close the OS file handle immediately.
    bool loadFile(string path, out string errorMsg) @trusted
    {
        stop();
        AudioBuffer decoded;
        if (!decodeAudioFile(path, decoded, errorMsg))
            return false;
        _buffer = decoded;
        _loadedPath = path;
        atomicStore!(MemoryOrder.rel)(_playheadFrame, 0.0);
        return true;
    }

    /// Load an already-decoded buffer into the player.
    void loadBuffer(AudioBuffer buf, string virtualPath = null) @trusted
    {
        stop();
        _buffer = buf;
        _loadedPath = virtualPath;
        atomicStore!(MemoryOrder.rel)(_playheadFrame, 0.0);
    }

    /// Update the tracked path after `safeRenameAudioFile` without reloading audio.
    void rebindPath(string newPath) @safe @nogc nothrow
    {
        _loadedPath = newPath;
    }

    /// Seek playhead to `timeSec`.
    void seekSec(double timeSec) @trusted @nogc nothrow
    {
        if (_buffer.sampleRate == 0)
            return;
        const double maxF = cast(double) _buffer.frames;
        const double target = clamp(timeSec * cast(double) _buffer.sampleRate, 0.0, maxF);
        atomicStore!(MemoryOrder.rel)(_playheadFrame, target);
    }

    void play() @trusted
    {
        if (isPlaying() || !_buffer.samples.length)
            return;
        if (atomicLoad!(MemoryOrder.acq)(_playheadFrame) >= cast(double) _buffer.frames)
            atomicStore!(MemoryOrder.rel)(_playheadFrame, 0.0);
        atomicStore!(MemoryOrder.rel)(_stopReq, false);
        atomicStore!(MemoryOrder.rel)(_playing, true);
        version (Windows)
        {
            _worker = new Thread(() { runRenderWindows(); });
            _worker.isDaemon = true;
            _worker.start();
        }
    }

    void pause() @trusted
    {
        if (!isPlaying())
            return;
        atomicStore!(MemoryOrder.rel)(_stopReq, true);
        if (_worker !is null)
        {
            _worker.join();
            _worker = null;
        }
        atomicStore!(MemoryOrder.rel)(_playing, false);
    }

    void stop() @trusted
    {
        pause();
        atomicStore!(MemoryOrder.rel)(_playheadFrame, 0.0);
    }

    version (Windows)
    {
        private void runRenderWindows() @trusted
        {
            import core.sys.windows.com : CLSCTX_ALL, CoCreateInstance, CoInitializeEx, CoUninitialize,
                COINIT_MULTITHREADED;
            import core.sys.windows.windows : SUCCEEDED;

            const hrInit = CoInitializeEx(null, COINIT_MULTITHREADED);
            const needUninit = SUCCEEDED(hrInit);
            scope (exit)
            {
                atomicStore!(MemoryOrder.rel)(_playing, false);
                if (needUninit)
                    CoUninitialize();
            }

            IMMDeviceEnumerator enumerator;
            const clsid = CLSID_MMDeviceEnumerator_GUID;
            const iid = IID_IMMDeviceEnumerator_GUID;
            if (!SUCCEEDED(CoCreateInstance(&clsid, null, CLSCTX_ALL, &iid, cast(void**) &enumerator))
                || enumerator is null)
                return;
            scope (exit)
                enumerator.Release();

            IMMDevice dev;
            if (!SUCCEEDED(enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eConsole, &dev)) || dev is null)
                return;
            scope (exit)
                dev.Release();

            IAudioClient client;
            const acIid = IID_IAudioClient_GUID;
            if (!SUCCEEDED(dev.Activate(&acIid, CLSCTX_ALL, null, cast(void**) &client)) || client is null)
                return;
            scope (exit)
                client.Release();

            WAVEFORMATEX* pwfx = null;
            if (!SUCCEEDED(client.GetMixFormat(&pwfx)) || pwfx is null)
                return;
            scope (exit)
                CoTaskMemFree(pwfx);

            if (!SUCCEEDED(client.Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 1_000_000, 0, pwfx, null)))
                return;

            uint bufFrames = 0;
            if (!SUCCEEDED(client.GetBufferSize(&bufFrames)) || bufFrames == 0)
                return;

            IAudioRenderClient ren;
            const renIid = IID_IAudioRenderClient_GUID;
            if (!SUCCEEDED(client.GetService(&renIid, cast(void**) &ren)) || ren is null)
                return;
            scope (exit)
                ren.Release();

            if (!SUCCEEDED(client.Start()))
                return;
            scope (exit)
                client.Stop();

            const uint outSr = pwfx.nSamplesPerSec;
            const ushort outCh = pwfx.nChannels;
            const bool outFlt = isFloatFormat(pwfx);
            const ushort outBits = pwfx.wBitsPerSample;
            const size_t srcFrames = _buffer.frames;
            const ushort srcCh = _buffer.channels;
            const double rateRatio = cast(double) _buffer.sampleRate / cast(double) outSr;

            while (!atomicLoad!(MemoryOrder.acq)(_stopReq))
            {
                uint padding = 0;
                if (!SUCCEEDED(client.GetCurrentPadding(&padding)))
                    break;
                const uint avail = bufFrames > padding ? (bufFrames - padding) : 0;
                if (avail == 0)
                {
                    Thread.sleep(dur!"msecs"(5));
                    continue;
                }

                ubyte* pData = null;
                if (!SUCCEEDED(ren.GetBuffer(avail, &pData)) || pData is null)
                    break;

                double pos = atomicLoad!(MemoryOrder.acq)(_playheadFrame);
                const double step = rateRatio * cast(double) atomicLoad!(MemoryOrder.acq)(_speed);
                bool hitEnd = false;

                foreach (uint f; 0 .. avail)
                {
                    const size_t i0 = cast(size_t) pos;
                    if (i0 >= srcFrames)
                    {
                        hitEnd = true;
                        // Fill remaining silence
                        foreach (ushort ch; 0 .. outCh)
                        {
                            const size_t idx = cast(size_t) f * outCh + ch;
                            if (outFlt && outBits == 32)
                                (cast(float*) pData)[idx] = 0f;
                            else if (outBits == 16)
                                (cast(short*) pData)[idx] = 0;
                        }
                        continue;
                    }
                    const size_t i1 = (i0 + 1 < srcFrames) ? (i0 + 1) : i0;
                    const float frac = cast(float)(pos - cast(double) i0);
                    foreach (ushort ch; 0 .. outCh)
                    {
                        const ushort sCh = ch < srcCh ? ch : 0;
                        const float s0 = _buffer.samples[i0 * srcCh + sCh];
                        const float s1 = _buffer.samples[i1 * srcCh + sCh];
                        float val = s0 + (s1 - s0) * frac;
                        if (val > 1f) val = 1f;
                        else if (val < -1f) val = -1f;
                        const size_t idx = cast(size_t) f * outCh + ch;
                        if (outFlt && outBits == 32)
                            (cast(float*) pData)[idx] = val;
                        else if (outBits == 16)
                            (cast(short*) pData)[idx] = cast(short)(val * 32767.0f);
                    }
                    pos += step;
                }
                ren.ReleaseBuffer(avail, 0);
                atomicStore!(MemoryOrder.rel)(_playheadFrame, hitEnd ? cast(double) srcFrames : pos);
                if (hitEnd)
                    break;
            }
        }
    }
}
