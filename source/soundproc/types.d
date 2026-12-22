/// Core `@nogc` audio data types for `soundproc`.
module soundproc.types;

/// Audio stream format descriptor.
struct AudioFormatInfo
{
    uint sampleRate = 48_000;
    ushort channels = 2;
    ushort bitsPerSample = 32;
    bool isFloat = true;
    ulong totalFrames = 0;

    @property double durationSec() const @safe @nogc pure nothrow
    {
        if (sampleRate == 0)
            return 0.0;
        return cast(double) totalFrames / cast(double) sampleRate;
    }

    @property bool isValid() const @safe @nogc pure nothrow
    {
        return sampleRate >= 8_000 && sampleRate <= 384_000 && channels >= 1 && channels <= 16;
    }
}

/// Decoded interleaved float32 PCM buffer (`[-1.0, 1.0]`).
struct AudioBuffer
{
    float[] samples;
    uint sampleRate = 48_000;
    ushort channels = 1;

    @property size_t frames() const @safe @nogc pure nothrow
    {
        return channels > 0 ? samples.length / channels : 0;
    }

    @property double durationSec() const @safe @nogc pure nothrow
    {
        if (sampleRate == 0 || channels == 0)
            return 0.0;
        return cast(double) frames / cast(double) sampleRate;
    }

    @property AudioFormatInfo format() const @safe @nogc pure nothrow
    {
        return AudioFormatInfo(sampleRate, channels, 32, true, cast(ulong) frames);
    }
}

/// Single SPL/waveform envelope bucket.
struct SplPoint
{
    float peak = 0f;
    float rms = 0f;
    float dbFs = -96f;
}

/// How an SPL preview slices a recording timeline.
enum SplSliceMode : ubyte
{
    fullDuration,
    fixedSlice,
}

/// Active audio capture/render endpoint descriptor.
struct AudioDeviceInfo
{
    string id;
    string name;
    bool isInput;
    bool isDefault;
    uint sampleRate = 48_000;
    ushort channels = 2;
}

/// Timestamped marker persisted beside a recording.
struct RecordingMarker
{
    double timeSec = 0.0;
    string label;
}

/// Silence region in seconds `[startSec, endSec)`.
struct SilenceSpan
{
    double startSec = 0.0;
    double endSec = 0.0;

    @property double durationSec() const @safe @nogc pure nothrow
    {
        return endSec > startSec ? (endSec - startSec) : 0.0;
    }
}

/// Recording output container format.
enum AudioSaveFormat : ubyte
{
    wav,
    m4a,
}
