/* Made-up sample folders for the shell's tests, so they need no files of anyone's. */
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#include <math.h>

static void put_sound(NSString *dir, NSString *name, int kind, double hz, double seconds, double rate, int channels)
{
    const bool aiff = [name hasSuffix:@".aif"];
    AudioStreamBasicDescription f = {.mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | (aiff ? kAudioFormatFlagIsBigEndian : 0),
        .mBytesPerPacket = (UInt32)(2 * channels), .mFramesPerPacket = 1, .mBytesPerFrame = (UInt32)(2 * channels), .mChannelsPerFrame = (UInt32)channels, .mBitsPerChannel = 16};
    AudioFileID file;
    NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
    AudioFileCreateWithURL((__bridge CFURLRef)url, aiff ? kAudioFileAIFFType : kAudioFileWAVEType, &f, kAudioFileFlags_EraseFile, &file);
    const int n = (int)(rate * seconds);
    int16_t *x = malloc((size_t)n * (size_t)channels * 2);
    uint32_t seed = 7;
    for (int i = 0; i < n; i++) {
        const double t = i / rate, w = 2 * M_PI * t;
        seed = seed * 1664525 + 1013904223;
        const double noise = (int32_t)seed / 2147483648.0;
        double v = 0;
        if (kind == 0) v = 0.8 * exp(-14 * t) * sin(2 * M_PI * (45 * t + 5.2 * (1 - exp(-t / 0.045)))); /* kick */
        if (kind == 1) v = 0.5 * exp(-50 * t) * noise;                                                    /* hat */
        if (kind == 2) for (int h = 1; h < 9; h++) v += 0.3 * exp(-t * (4 + 3 * h)) / h * sin(w * hz * h);  /* pluck */
        if (kind == 3) v = 0.3 * fmin(1, t / 0.2) * (sin(w * hz) + 0.5 * sin(2 * w * hz));                 /* pad */
        if (kind == 4) v = 0.7 * exp(-3 * t) * sin(w * hz);                                              /* bass */
        const int16_t s = (int16_t)(32000 * fmax(-1, fmin(1, v)));
        for (int c = 0; c < channels; c++) x[i * channels + c] = aiff ? (int16_t)CFSwapInt16HostToBig((uint16_t)s) : s;
    }
    UInt32 bytes = (UInt32)(n * 2 * channels);
    AudioFileWriteBytes(file, false, 0, &bytes, x);
    AudioFileClose(file);
    free(x);
}

/* A new folder inside `in` with `n` sounds of every kind, at different rates and channel counts. */
static NSString *make_folder(NSString *in, int n)
{
    NSString *dir = [in stringByAppendingPathComponent:NSUUID.UUID.UUIDString], *deep = [dir stringByAppendingPathComponent:@"more/deep"];
    [[NSFileManager defaultManager] createDirectoryAtPath:deep withIntermediateDirectories:YES attributes:nil error:nil];
    static const double RATES[] = {44100, 48000, 96000};
    for (int i = 0; i < n; i++) {
        const int kind = i % 5;
        const double hz = kind == 4 ? 45 + 5 * (i % 7) : 180 * pow(2, (i * 5 % 24) / 12.0), len[] = {0.3, 0.15, 0.6, 1.6, 0.7};
        NSString *name = [NSString stringWithFormat:@"%@ %d \"q\" é.%@", @[ @"kick", @"hat", @"pluck", @"pad", @"bass" ][(NSUInteger)kind], i, i % 4 == 3 ? @"aif" : @"wav"];
        put_sound(i % 3 ? dir : deep, name, kind, hz, len[kind], RATES[i % 3], 1 + i % 2);
    }
    return dir;
}

static NSString *scratch(void)
{
    char at[] = "/tmp/marrow-test-XXXXXX";
    if (!mkdtemp(at)) abort();
    setenv("MARROW_HOME", [@(at) stringByAppendingPathComponent:@"home"].fileSystemRepresentation, 1);
    return @(at);
}
