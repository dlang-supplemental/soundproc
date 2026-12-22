/// `soundproc` — Native D audio analysis, DSP, codec I/O, safe rename, and WASAPI engine.
module soundproc;

public import soundproc.types;
public import soundproc.analysis;
public import soundproc.dsp;
public import soundproc.io;
public import soundproc.engine;

enum string soundprocVersion = {
    import std.string : strip;
    return import("VERSION").strip;
}();
