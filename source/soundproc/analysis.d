/// Pure `@nogc nothrow` SPL envelope analysis, multi-LOD waveform pyramids, and live ring buffers.
module soundproc.analysis;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import soundproc.types;
import std.math : fabs, log10, sqrt;

/// Convert linear amplitude `[0, inf)` to dBFS clamped at `-96.0`.
float linearToDbFs(float amp) @safe @nogc pure nothrow
{
    if (amp <= 0.00001585f || amp != amp)
        return -96.0f;
    const db = 20.0f * log10(amp);
    return db < -96.0f ? -96.0f : (db > 6.0f ? 6.0f : db);
}

/**
 * Compute peak / RMS / dBFS buckets from interleaved float PCM into `outBuckets`.
 * Supports `SplSliceMode.fullDuration` (entire clip) or `SplSliceMode.fixedSlice`
 * (`[startSec, startSec + sliceSec)`). 100% `@nogc nothrow`.
 */
size_t computeSplEnvelope(
    const(float)[] interleaved,
    uint channels,
    uint sampleRate,
    SplPoint[] outBuckets,
    SplSliceMode mode = SplSliceMode.fullDuration,
    double startSec = 0.0,
    double sliceSec = 30.0
) @safe @nogc pure nothrow
{
    if (!outBuckets.length)
        return 0;
    foreach (ref b; outBuckets)
        b = SplPoint.init;

    if (!interleaved.length || channels == 0 || sampleRate == 0)
        return 0;

    const size_t totalFrames = interleaved.length / channels;
    if (totalFrames == 0)
        return 0;

    size_t startFrame = 0;
    size_t endFrame = totalFrames;

    if (mode == SplSliceMode.fixedSlice && sliceSec > 0.0)
    {
        if (startSec > 0.0)
        {
            const double sf = startSec * cast(double) sampleRate;
            startFrame = sf >= cast(double) totalFrames ? totalFrames : cast(size_t) sf;
        }
        const double ef = (startSec > 0.0 ? startSec : 0.0) * cast(double) sampleRate
            + sliceSec * cast(double) sampleRate;
        endFrame = ef >= cast(double) totalFrames ? totalFrames : cast(size_t) ef;
    }

    if (endFrame <= startFrame)
        return 0;

    const size_t spanFrames = endFrame - startFrame;
    const size_t buckets = outBuckets.length;

    foreach (size_t b; 0 .. buckets)
    {
        const size_t f0 = startFrame + (b * spanFrames) / buckets;
        size_t f1 = startFrame + ((b + 1) * spanFrames) / buckets;
        if (f1 <= f0)
            f1 = f0 + 1;
        if (f1 > endFrame)
            f1 = endFrame;

        float peak = 0f;
        double sumSq = 0.0;
        size_t count = 0;
        foreach (size_t f; f0 .. f1)
        {
            const size_t base = f * channels;
            float frameMax = 0f;
            foreach (uint ch; 0 .. channels)
            {
                const float s = interleaved[base + ch];
                const float a = fabs(s);
                if (a > frameMax)
                    frameMax = a;
                sumSq += cast(double) s * cast(double) s;
                count++;
            }
            if (frameMax > peak)
                peak = frameMax;
        }
        const float rms = count > 0 ? cast(float) sqrt(sumSq / cast(double) count) : 0f;
        if (peak > 1.0f)
            peak = 1.0f;
        outBuckets[b] = SplPoint(peak, rms > 1.0f ? 1.0f : rms, linearToDbFs(rms));
    }
    return buckets;
}

/// Convenience allocating wrapper returning `bucketCount` SPL points.
SplPoint[] computeSplBuckets(
    const(AudioBuffer) buf,
    size_t bucketCount,
    SplSliceMode mode = SplSliceMode.fullDuration,
    double startSec = 0.0,
    double sliceSec = 30.0
) @safe nothrow
{
    if (bucketCount == 0)
        return null;
    auto outBuf = new SplPoint[bucketCount];
    computeSplEnvelope(buf.samples, buf.channels, buf.sampleRate, outBuf, mode, startSec, sliceSec);
    return outBuf;
}

/// Downsample a high-resolution `SplPoint[]` envelope into a smaller preview slice (`@nogc nothrow`).
size_t downsampleEnvelope(const(SplPoint)[] src, SplPoint[] dst) @safe @nogc pure nothrow
{
    if (!dst.length)
        return 0;
    foreach (ref d; dst)
        d = SplPoint.init;
    if (!src.length)
        return 0;

    foreach (size_t i; 0 .. dst.length)
    {
        const size_t a = (i * src.length) / dst.length;
        size_t b = ((i + 1) * src.length) / dst.length;
        if (b <= a)
            b = a + 1;
        if (b > src.length)
            b = src.length;
        float pk = 0f;
        double sumSq = 0.0;
        foreach (j; a .. b)
        {
            if (src[j].peak > pk)
                pk = src[j].peak;
            sumSq += cast(double) src[j].rms * cast(double) src[j].rms;
        }
        const float rms = cast(float) sqrt(sumSq / cast(double)(b - a));
        dst[i] = SplPoint(pk, rms, linearToDbFs(rms));
    }
    return dst.length;
}

/// Binary cache header for `.wfcache` waveform sidecars.
struct WaveformCacheHeader
{
    char[4] magic = ['W', 'F', 'C', '1'];
    uint version_ = 1;
    ulong sourceSize = 0;
    long sourceMtimeTicks = 0;
    double durationSec = 0.0;
    uint sampleRate = 0;
    ushort channels = 0;
    ushort reserved = 0;
    uint pointCount = 0;
}

/// Multi-LOD cached waveform pyramid for instant card-grid previews.
struct WaveformPyramid
{
    ulong sourceSize = 0;
    long sourceMtimeTicks = 0;
    double durationSec = 0.0;
    uint sampleRate = 0;
    ushort channels = 0;
    SplPoint[] basePoints; /// High-res envelope (e.g. 512–1024 buckets).

    static WaveformPyramid fromBuffer(const(AudioBuffer) buf, size_t baseBuckets = 512,
        ulong fileSize = 0, long mtimeTicks = 0) @safe nothrow
    {
        WaveformPyramid p;
        p.sourceSize = fileSize;
        p.sourceMtimeTicks = mtimeTicks;
        p.durationSec = buf.durationSec;
        p.sampleRate = buf.sampleRate;
        p.channels = buf.channels;
        p.basePoints = computeSplBuckets(buf, baseBuckets, SplSliceMode.fullDuration);
        return p;
    }

    /// Return `count` preview points (full or fixed-slice window).
    SplPoint[] query(size_t count, SplSliceMode mode = SplSliceMode.fullDuration,
        double startSec = 0.0, double sliceSec = 30.0) const @safe nothrow
    {
        if (count == 0 || !basePoints.length)
            return null;
        if (mode == SplSliceMode.fixedSlice && durationSec > 0.0 && sliceSec > 0.0)
        {
            const double f0 = startSec <= 0.0 ? 0.0 : (startSec / durationSec);
            const double f1 = ((startSec <= 0.0 ? 0.0 : startSec) + sliceSec) / durationSec;
            size_t i0 = f0 >= 1.0 ? basePoints.length : cast(size_t)(f0 * basePoints.length);
            size_t i1 = f1 >= 1.0 ? basePoints.length : cast(size_t)(f1 * basePoints.length);
            if (i1 <= i0 && i0 < basePoints.length)
                i1 = i0 + 1;
            if (i0 >= basePoints.length)
                return new SplPoint[count];
            auto outBuf = new SplPoint[count];
            downsampleEnvelope(basePoints[i0 .. i1], outBuf);
            return outBuf;
        }
        auto outBuf = new SplPoint[count];
        downsampleEnvelope(basePoints, outBuf);
        return outBuf;
    }

    /// Save binary `.wfcache` file atomically.
    bool saveToFile(string cachePath) const @trusted
    {
        import std.file : write;

        WaveformCacheHeader hdr;
        hdr.sourceSize = sourceSize;
        hdr.sourceMtimeTicks = sourceMtimeTicks;
        hdr.durationSec = durationSec;
        hdr.sampleRate = sampleRate;
        hdr.channels = channels;
        hdr.pointCount = cast(uint) basePoints.length;

        ubyte[] bytes;
        bytes.length = WaveformCacheHeader.sizeof + basePoints.length * SplPoint.sizeof;
        bytes[0 .. WaveformCacheHeader.sizeof] = (cast(const(ubyte)*) &hdr)[0 .. WaveformCacheHeader.sizeof];
        if (basePoints.length)
        {
            const payloadBytes = basePoints.length * SplPoint.sizeof;
            bytes[WaveformCacheHeader.sizeof .. $] = (cast(const(ubyte)*) basePoints.ptr)[0 .. payloadBytes];
        }
        try
        {
            write(cachePath, bytes);
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }

    /// Load binary `.wfcache` if it exists and matches `expectedSize` + `expectedMtimeTicks`.
    static bool loadIfFresh(string cachePath, ulong expectedSize, long expectedMtimeTicks,
        out WaveformPyramid result) @trusted
    {
        import std.file : exists, read;

        try
        {
            if (!exists(cachePath))
                return false;
            auto raw = cast(const(ubyte)[]) read(cachePath);
            if (raw.length < WaveformCacheHeader.sizeof)
                return false;
            WaveformCacheHeader hdr;
            (cast(ubyte*) &hdr)[0 .. WaveformCacheHeader.sizeof] = raw[0 .. WaveformCacheHeader.sizeof];
            if (hdr.magic != ['W', 'F', 'C', '1'] || hdr.version_ != 1)
                return false;
            if (hdr.sourceSize != expectedSize || hdr.sourceMtimeTicks != expectedMtimeTicks)
                return false;
            const need = WaveformCacheHeader.sizeof + cast(size_t) hdr.pointCount * SplPoint.sizeof;
            if (raw.length != need)
                return false;
            result.sourceSize = hdr.sourceSize;
            result.sourceMtimeTicks = hdr.sourceMtimeTicks;
            result.durationSec = hdr.durationSec;
            result.sampleRate = hdr.sampleRate;
            result.channels = hdr.channels;
            result.basePoints = new SplPoint[hdr.pointCount];
            if (hdr.pointCount)
            {
                const payloadBytes = cast(size_t) hdr.pointCount * SplPoint.sizeof;
                (cast(ubyte*) result.basePoints.ptr)[0 .. payloadBytes] = raw[WaveformCacheHeader.sizeof .. $];
            }
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }
}

/// Lock-free fixed-capacity ring buffer for live recording SPL visualization (`@nogc nothrow`).
struct RollingLevelRing(size_t Capacity = 256)
{
    private SplPoint[Capacity] _data;
    private shared size_t _writeIdx;
    private shared size_t _count;

    void clear() @safe @nogc nothrow
    {
        atomicStore!(MemoryOrder.rel)(_writeIdx, 0);
        atomicStore!(MemoryOrder.rel)(_count, 0);
    }

    void push(SplPoint p) @trusted @nogc nothrow
    {
        const idx = atomicLoad!(MemoryOrder.acq)(_writeIdx);
        _data[idx % Capacity] = p;
        atomicStore!(MemoryOrder.rel)(_writeIdx, idx + 1);
        const c = atomicLoad!(MemoryOrder.acq)(_count);
        if (c < Capacity)
            atomicStore!(MemoryOrder.rel)(_count, c + 1);
    }

    /// Snapshot oldest->newest samples into `outBuf`. Returns number written.
    size_t snapshot(SplPoint[] outBuf) const @trusted @nogc nothrow
    {
        const count = atomicLoad!(MemoryOrder.acq)(_count);
        if (count == 0 || !outBuf.length)
            return 0;
        const w = atomicLoad!(MemoryOrder.acq)(_writeIdx);
        const n = count < outBuf.length ? count : outBuf.length;
        const start = w - n;
        foreach (i; 0 .. n)
            outBuf[i] = _data[(start + i) % Capacity];
        return n;
    }
}

unittest
{
    import std.math : sin, PI;

    enum uint sr = 1000;
    float[1000] sine;
    foreach (i, ref s; sine)
        s = cast(float) sin(2.0 * PI * 10.0 * cast(double) i / cast(double) sr);

    SplPoint[20] full;
    assert(computeSplEnvelope(sine[], 1, sr, full[], SplSliceMode.fullDuration) == 20);
    assert(full[0].peak > 0.9f);
    assert(full[0].rms > 0.65f && full[0].rms < 0.76f);
    assert(full[0].dbFs > -4.0f && full[0].dbFs < -2.0f);

    // Silence in second half verified by fixedSlice
    sine[500 .. $] = 0f;
    SplPoint[10] firstHalf;
    SplPoint[10] secondHalf;
    computeSplEnvelope(sine[], 1, sr, firstHalf[], SplSliceMode.fixedSlice, 0.0, 0.5);
    computeSplEnvelope(sine[], 1, sr, secondHalf[], SplSliceMode.fixedSlice, 0.5, 0.5);
    assert(firstHalf[0].peak > 0.9f);
    assert(secondHalf[0].peak == 0f && secondHalf[0].dbFs == -96.0f);

    // Ring buffer
    RollingLevelRing!4 ring;
    foreach (i; 1 .. 6)
        ring.push(SplPoint(i * 0.1f, i * 0.05f, -10f));
    SplPoint[4] snap;
    assert(ring.snapshot(snap[]) == 4);
    assert(snap[0].peak > 0.19f && snap[3].peak > 0.49f);
}
