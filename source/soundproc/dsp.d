/// Pure `@nogc nothrow` DSP utilities: DC offset, normalization, gain, resampling, silence trimming.
module soundproc.dsp;

import soundproc.types : SilenceSpan;
import std.math : fabs, pow, sqrt;

/// Convert decibels to linear amplitude multiplier (`@nogc nothrow`).
float dbToLinear(float db) @safe @nogc pure nothrow
{
    return cast(float) pow(10.0, cast(double) db / 20.0);
}

/// Remove per-channel DC offset in-place (`@nogc nothrow`).
void removeDcOffset(float[] interleaved, uint channels) @safe @nogc pure nothrow
{
    if (!interleaved.length || channels == 0)
        return;
    const size_t frames = interleaved.length / channels;
    if (frames == 0)
        return;
    foreach (uint ch; 0 .. channels)
    {
        double sum = 0.0;
        for (size_t f = 0; f < frames; f++)
            sum += interleaved[f * channels + ch];
        const float mean = cast(float)(sum / cast(double) frames);
        for (size_t f = 0; f < frames; f++)
            interleaved[f * channels + ch] -= mean;
    }
}

/// Measure peak absolute sample value (`@nogc nothrow`).
float measurePeak(const(float)[] samples) @safe @nogc pure nothrow
{
    float pk = 0f;
    foreach (s; samples)
    {
        const a = fabs(s);
        if (a > pk)
            pk = a;
    }
    return pk;
}

/// Apply gain in decibels with soft hard-clip guard to `[-1, 1]` (`@nogc nothrow`).
void applyGainDb(float[] samples, float gainDb) @safe @nogc pure nothrow
{
    const float g = dbToLinear(gainDb);
    foreach (ref s; samples)
    {
        float v = s * g;
        if (v > 1f)
            v = 1f;
        else if (v < -1f)
            v = -1f;
        s = v;
    }
}

/// Peak-normalize audio in-place to `targetDb` (e.g. `-1.0` dBFS). Returns applied gain factor.
float normalizePeak(float[] samples, float targetDb = -1.0f) @safe @nogc pure nothrow
{
    const float pk = measurePeak(samples);
    if (pk <= 0.00001f)
        return 1.0f;
    const float targetLin = dbToLinear(targetDb);
    const float gain = targetLin / pk;
    foreach (ref s; samples)
    {
        float v = s * gain;
        if (v > 1f)
            v = 1f;
        else if (v < -1f)
            v = -1f;
        s = v;
    }
    return gain;
}

/// Mix interleaved multi-channel PCM down to mono (`@nogc nothrow` into `outMono`).
size_t mixToMono(const(float)[] interleaved, uint channels, float[] outMono) @safe @nogc pure nothrow
{
    if (!interleaved.length || channels == 0 || !outMono.length)
        return 0;
    const size_t frames = interleaved.length / channels;
    const size_t n = frames < outMono.length ? frames : outMono.length;
    const float inv = 1.0f / cast(float) channels;
    foreach (size_t f; 0 .. n)
    {
        float acc = 0f;
        const size_t base = f * channels;
        foreach (uint ch; 0 .. channels)
            acc += interleaved[base + ch];
        outMono[f] = acc * inv;
    }
    return n;
}

/// Linear-interpolation resampling for rate conversion or variable-speed playback (`@nogc nothrow`).
size_t linearResample(
    const(float)[] src,
    uint channels,
    double ratio,
    float[] dst
) @safe @nogc pure nothrow
{
    if (!src.length || !dst.length || channels == 0 || ratio <= 0.0)
        return 0;
    const size_t srcFrames = src.length / channels;
    const size_t dstFrames = dst.length / channels;
    if (srcFrames == 0 || dstFrames == 0)
        return 0;

    foreach (size_t outF; 0 .. dstFrames)
    {
        const double pos = cast(double) outF * ratio;
        const size_t i0 = cast(size_t) pos;
        if (i0 >= srcFrames)
            return outF;
        const size_t i1 = (i0 + 1 < srcFrames) ? (i0 + 1) : i0;
        const float frac = cast(float)(pos - cast(double) i0);
        const size_t base0 = i0 * channels;
        const size_t base1 = i1 * channels;
        const size_t dstBase = outF * channels;
        foreach (uint ch; 0 .. channels)
        {
            const float s0 = src[base0 + ch];
            const float s1 = src[base1 + ch];
            dst[dstBase + ch] = s0 + (s1 - s0) * frac;
        }
    }
    return dstFrames;
}

/// Detect silence spans whose RMS stays below `thresholdDb` for at least `minDurationSec`.
SilenceSpan[] detectSilence(
    const(float)[] interleaved,
    uint channels,
    uint sampleRate,
    float thresholdDb = -40.0f,
    double minDurationSec = 0.5
) @safe nothrow
{
    if (!interleaved.length || channels == 0 || sampleRate == 0)
        return null;
    const size_t totalFrames = interleaved.length / channels;
    const size_t winFrames = sampleRate / 50; // 20 ms windows
    if (winFrames == 0 || totalFrames < winFrames)
        return null;

    const float threshLin = dbToLinear(thresholdDb);
    SilenceSpan[] spans;
    bool inSilence = false;
    size_t silStart = 0;

    for (size_t f = 0; f < totalFrames; f += winFrames)
    {
        const size_t end = (f + winFrames < totalFrames) ? (f + winFrames) : totalFrames;
        double sumSq = 0.0;
        size_t cnt = 0;
        foreach (size_t k; f .. end)
        {
            const size_t base = k * channels;
            foreach (uint ch; 0 .. channels)
            {
                const float s = interleaved[base + ch];
                sumSq += cast(double) s * cast(double) s;
                cnt++;
            }
        }
        const float rms = cnt > 0 ? cast(float) sqrt(sumSq / cast(double) cnt) : 0f;
        const bool isSil = rms < threshLin;
        if (isSil && !inSilence)
        {
            inSilence = true;
            silStart = f;
        }
        else if (!isSil && inSilence)
        {
            const double s0 = cast(double) silStart / cast(double) sampleRate;
            const double s1 = cast(double) f / cast(double) sampleRate;
            if (s1 - s0 >= minDurationSec)
                spans ~= SilenceSpan(s0, s1);
            inSilence = false;
        }
    }
    if (inSilence)
    {
        const double s0 = cast(double) silStart / cast(double) sampleRate;
        const double s1 = cast(double) totalFrames / cast(double) sampleRate;
        if (s1 - s0 >= minDurationSec)
            spans ~= SilenceSpan(s0, s1);
    }
    return spans;
}

/// Trim leading and trailing silence below `thresholdDb` (keeping `padSec` margin).
float[] trimSilence(
    const(float)[] interleaved,
    uint channels,
    uint sampleRate,
    float thresholdDb = -42.0f,
    double padSec = 0.05
) @safe nothrow
{
    if (!interleaved.length || channels == 0 || sampleRate == 0)
        return interleaved.dup;
    const size_t totalFrames = interleaved.length / channels;
    const float threshLin = dbToLinear(thresholdDb);

    size_t firstActive = totalFrames;
    size_t lastActive = 0;
    foreach (size_t f; 0 .. totalFrames)
    {
        const size_t base = f * channels;
        float pk = 0f;
        foreach (uint ch; 0 .. channels)
        {
            const float a = fabs(interleaved[base + ch]);
            if (a > pk)
                pk = a;
        }
        if (pk >= threshLin)
        {
            if (firstActive == totalFrames)
                firstActive = f;
            lastActive = f;
        }
    }
    if (firstActive == totalFrames)
        return null;

    const size_t pad = cast(size_t)(padSec * cast(double) sampleRate);
    const size_t start = firstActive > pad ? (firstActive - pad) : 0;
    const size_t end = (lastActive + 1 + pad < totalFrames) ? (lastActive + 1 + pad) : totalFrames;
    return interleaved[start * channels .. end * channels].dup;
}

unittest
{
    float[100] buf = 0.25f;
    removeDcOffset(buf[], 1);
    assert(fabs(buf[0]) < 1e-5f);

    buf[] = 0.2f;
    const g = normalizePeak(buf[], -6.0f);
    assert(g > 2.4f && g < 2.6f);
    assert(measurePeak(buf[]) > 0.49f && measurePeak(buf[]) < 0.52f);

    float[6] stereo = [0.2f, 0.4f, 0.5f, 0.5f, -0.2f, 0.2f];
    float[3] mono;
    assert(mixToMono(stereo[], 2, mono[]) == 3);
    assert(fabs(mono[0] - 0.3f) < 1e-5f);

    // Trim silence
    float[200] sig = 0f;
    sig[80 .. 120] = 0.5f;
    auto trimmed = trimSilence(sig[], 1, 100, -40.0f, 0.05);
    assert(trimmed.length >= 40 && trimmed.length <= 60);
}
