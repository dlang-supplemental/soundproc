/// Zero-idle-lock audio I/O (`audio-formats` + Windows Media Foundation M4A),
/// safe atomic rename with retry backoff, and marker sidecar persistence.
module soundproc.io;

import audioformats : AudioFileFormat, AudioSampleFormat, AudioStream, EncodingOptions, saveAsWAV;
import core.thread : Thread;
import core.time : dur;
import soundproc.mf_codec : decodeM4aFile, encodeM4aFile, probeM4aFile;
import soundproc.types;
import std.array : Appender;
import std.file : exists, getSize, read, rename, timeLastModified;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : extension, stripExtension;

private bool asciiEqLower(const(char)[] a, string lowerLiteral) @safe @nogc pure nothrow
{
    if (a.length != lowerLiteral.length)
        return false;
    foreach (i; 0 .. a.length)
    {
        char c = a[i];
        if (c >= 'A' && c <= 'Z')
            c = cast(char)(c + 32);
        if (c != lowerLiteral[i])
            return false;
    }
    return true;
}

/// Return true if `path` uses an M4A/MP4/AAC container handled by Media Foundation.
bool isM4aPath(string path) @safe pure nothrow
{
    const ext = path.extension;
    return asciiEqLower(ext, ".m4a") || asciiEqLower(ext, ".mp4") || asciiEqLower(ext, ".aac");
}

/// Return true if `path` is a supported audio recording file extension.
bool isSupportedAudioPath(string path) @safe pure nothrow
{
    const ext = path.extension;
    return asciiEqLower(ext, ".wav") || asciiEqLower(ext, ".m4a") || asciiEqLower(ext, ".mp4")
        || asciiEqLower(ext, ".aac") || asciiEqLower(ext, ".flac") || asciiEqLower(ext, ".ogg")
        || asciiEqLower(ext, ".mp3") || asciiEqLower(ext, ".qoa");
}

/// Probe metadata (`sampleRate`, `channels`, `durationSec`) without retaining an OS file lock.
bool probeAudioFile(string path, out AudioFormatInfo outInfo, out string errorMsg) @trusted
{
    if (!exists(path))
    {
        errorMsg = "File does not exist.";
        return false;
    }
    if (isM4aPath(path))
        return probeM4aFile(path, outInfo, errorMsg);

    try
    {
        auto raw = cast(const(ubyte)[]) read(path);
        AudioStream stream;
        stream.openFromMemory(raw);
        if (stream.isError)
        {
            errorMsg = stream.errorMessage.idup;
            return false;
        }
        const long frames = stream.getLengthInFrames();
        outInfo = AudioFormatInfo(
            cast(uint) stream.getSamplerate(),
            cast(ushort) stream.getNumChannels(),
            32,
            true,
            frames > 0 ? cast(ulong) frames : 0
        );
        return outInfo.isValid;
    }
    catch (Exception e)
    {
        errorMsg = e.msg;
        return false;
    }
}

/// Decode an audio file fully into memory (`AudioBuffer`) and close the OS file handle immediately.
bool decodeAudioFile(string path, out AudioBuffer outBuf, out string errorMsg) @trusted
{
    if (!exists(path))
    {
        errorMsg = "File does not exist.";
        return false;
    }
    if (isM4aPath(path))
        return decodeM4aFile(path, outBuf, errorMsg);

    try
    {
        auto raw = cast(const(ubyte)[]) read(path);
        AudioStream stream;
        stream.openFromMemory(raw);
        if (stream.isError)
        {
            errorMsg = stream.errorMessage.idup;
            return false;
        }

        const int ch = stream.getNumChannels();
        const uint sr = cast(uint) stream.getSamplerate();
        if (ch <= 0 || sr == 0)
        {
            errorMsg = "Invalid audio format header.";
            return false;
        }

        enum int chunkFrames = 4096;
        float[] scratch;
        scratch.length = chunkFrames * ch;

        Appender!(float[]) all;
        const long estFrames = stream.getLengthInFrames();
        if (estFrames > 0)
            all.reserve(cast(size_t) estFrames * ch);

        while (true)
        {
            const int got = stream.readSamplesFloat(scratch.ptr, chunkFrames);
            if (stream.isError)
            {
                errorMsg = stream.errorMessage.idup;
                return false;
            }
            if (got <= 0)
                break;
            all.put(scratch[0 .. got * ch]);
            if (got < chunkFrames)
                break;
        }

        outBuf.samples = all.data;
        outBuf.sampleRate = sr;
        outBuf.channels = cast(ushort) ch;
        return true;
    }
    catch (Exception e)
    {
        errorMsg = e.msg;
        return false;
    }
}

/// Encode an interleaved float32 `AudioBuffer` to a WAV file (16-bit PCM by default).
bool encodeWavFile(
    string path,
    const(AudioBuffer) buf,
    out string errorMsg,
    AudioSampleFormat sampleFmt = AudioSampleFormat.s16
) @trusted
{
    if (!buf.samples.length || buf.channels == 0 || buf.sampleRate == 0)
    {
        errorMsg = "Empty audio buffer.";
        return false;
    }
    EncodingOptions opts;
    opts.sampleFormat = sampleFmt;
    opts.enableDither = (sampleFmt != AudioSampleFormat.fp32 && sampleFmt != AudioSampleFormat.fp64);
    const ok = saveAsWAV(buf.samples, path, cast(int) buf.channels, cast(float) buf.sampleRate, opts);
    if (!ok)
    {
        errorMsg = "Failed to encode WAV file.";
        return false;
    }
    return true;
}

public import soundproc.mf_codec : encodeM4aFile;

/// Sidecar path for timestamped markers (`<audio>.markers.json`).
string markerSidecarPath(string audioPath) @safe pure nothrow
{
    return audioPath ~ ".markers.json";
}

/// Sidecar path for binary waveform cache (`<audio>.wfcache`).
string waveformCachePath(string audioPath) @safe pure nothrow
{
    return audioPath ~ ".wfcache";
}

/**
 * Safely rename an audio file (and its `.markers.json` / `.wfcache` sidecars)
 * with retry-backoff for transient Windows indexer/antivirus locks.
 * Rejects empty names or overwriting an existing distinct file.
 */
bool safeRenameAudioFile(string oldPath, string newPath, out string errorMsg, int maxRetries = 6) @trusted
{
    if (!oldPath.length || !newPath.length)
    {
        errorMsg = "Source and destination paths must not be empty.";
        return false;
    }
    if (oldPath == newPath)
        return true;
    if (!exists(oldPath))
    {
        errorMsg = "Source file does not exist.";
        return false;
    }
    if (exists(newPath))
    {
        errorMsg = "A recording with that name already exists.";
        return false;
    }

    Exception lastEx;
    foreach (attempt; 0 .. maxRetries)
    {
        try
        {
            rename(oldPath, newPath);
            // Move sidecars opportunistically (non-fatal if absent)
            const oldMk = markerSidecarPath(oldPath);
            const newMk = markerSidecarPath(newPath);
            if (exists(oldMk) && !exists(newMk))
                rename(oldMk, newMk);
            const oldWf = waveformCachePath(oldPath);
            const newWf = waveformCachePath(newPath);
            if (exists(oldWf) && !exists(newWf))
                rename(oldWf, newWf);
            return true;
        }
        catch (Exception e)
        {
            lastEx = e;
            Thread.sleep(dur!"msecs"(50 * (attempt + 1)));
        }
    }
    errorMsg = lastEx !is null ? lastEx.msg : "Failed to rename audio file.";
    return false;
}

/// Load timestamped markers from `<audioPath>.markers.json`.
RecordingMarker[] loadMarkers(string audioPath) @trusted
{
    import std.file : readText;

    const p = markerSidecarPath(audioPath);
    if (!exists(p))
        return null;
    try
    {
        auto root = parseJSON(readText(p));
        if (root.type != JSONType.array)
            return null;
        RecordingMarker[] outList;
        foreach (item; root.array)
        {
            if (item.type != JSONType.object)
                continue;
            RecordingMarker m;
            if (auto tv = "timeSec" in item)
                m.timeSec = tv.type == JSONType.integer ? cast(double) tv.integer : tv.floating;
            if (auto lv = "label" in item)
                if (lv.type == JSONType.string)
                    m.label = lv.str;
            outList ~= m;
        }
        return outList;
    }
    catch (Exception)
    {
        return null;
    }
}

/// Persist timestamped markers to `<audioPath>.markers.json`.
bool saveMarkers(string audioPath, const(RecordingMarker)[] markers) @trusted
{
    import std.file : write;

    try
    {
        JSONValue[] arr;
        arr.reserve(markers.length);
        foreach (ref m; markers)
        {
            JSONValue obj = JSONValue([
                "timeSec": JSONValue(m.timeSec),
                "label": JSONValue(m.label),
            ]);
            arr ~= obj;
        }
        write(markerSidecarPath(audioPath), JSONValue(arr).toPrettyString());
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}

unittest
{
    import std.file : remove, tempDir;
    import std.math : sin, PI;
    import std.path : buildPath;

    // 1. Round-trip WAV encode/decode + probe
    AudioBuffer src;
    src.sampleRate = 48_000;
    src.channels = 1;
    src.samples.length = 4800; // 0.1s
    foreach (i, ref s; src.samples)
        s = cast(float)(0.5 * sin(2.0 * PI * 440.0 * cast(double) i / 48_000.0));

    const tmp1 = buildPath(tempDir(), "soundproc_ut_a.wav");
    const tmp2 = buildPath(tempDir(), "soundproc_ut_b.wav");
    scope (exit)
    {
        if (exists(tmp1)) remove(tmp1);
        if (exists(tmp2)) remove(tmp2);
        if (exists(markerSidecarPath(tmp1))) remove(markerSidecarPath(tmp1));
        if (exists(markerSidecarPath(tmp2))) remove(markerSidecarPath(tmp2));
    }

    string err;
    assert(encodeWavFile(tmp1, src, err), err);

    AudioFormatInfo info;
    assert(probeAudioFile(tmp1, info, err), err);
    assert(info.sampleRate == 48_000 && info.channels == 1);

    AudioBuffer dec;
    assert(decodeAudioFile(tmp1, dec, err), err);
    assert(dec.frames == 4800);

    // 2. Markers + safeRenameAudioFile while buffer is still live (zero file lock!)
    assert(saveMarkers(tmp1, [RecordingMarker(0.05, "Tone")]));
    assert(safeRenameAudioFile(tmp1, tmp2, err), err);
    assert(!exists(tmp1) && exists(tmp2));
    auto mk = loadMarkers(tmp2);
    assert(mk.length == 1 && mk[0].label == "Tone");

    // 3. Real Windows Media Foundation M4A round-trip check
    version (Windows)
    {
        const m4aPath = buildPath(tempDir(), "soundproc_ut_c.m4a");
        scope (exit)
        {
            if (exists(m4aPath)) remove(m4aPath);
        }
        AudioBuffer src1s;
        src1s.sampleRate = 48_000;
        src1s.channels = 2;
        src1s.samples.length = 48_000 * 2;
        foreach (i; 0 .. 48_000)
        {
            const float v = cast(float)(0.4 * sin(2.0 * PI * 440.0 * cast(double) i / 48_000.0));
            src1s.samples[i * 2] = v;
            src1s.samples[i * 2 + 1] = v;
        }
        assert(encodeM4aFile(m4aPath, src1s, err), err);
        AudioFormatInfo m4aInfo;
        assert(probeM4aFile(m4aPath, m4aInfo, err), err);
        assert(m4aInfo.sampleRate == 48_000);
        AudioBuffer m4aDec;
        assert(decodeM4aFile(m4aPath, m4aDec, err), err);
        assert(m4aDec.frames > 40_000);
    }
}
