#import "marrow_decoder.h"
#import <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <sys/stat.h>

NSData *mw_decode(NSString *path)
{
    enum { RATE = 48000, CHUNK = 32768 };
    ExtAudioFileRef f = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], &f) != noErr) return nil;
    AudioStreamBasicDescription in = {0};
    UInt32 size = sizeof in;
    NSMutableData *out = nil;
    if (ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &in) == noErr && in.mChannelsPerFrame > 0) {
        /* A mono file is read as mono and doubled here. One with more than two channels gives its first two. */
        const UInt32 ch = in.mChannelsPerFrame == 1 ? 1 : 2;
        AudioStreamBasicDescription want = {
            .mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = 4 * ch, .mFramesPerPacket = 1, .mBytesPerFrame = 4 * ch, .mChannelsPerFrame = ch, .mBitsPerChannel = 32,
        };
        if (ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof want, &want) == noErr) {
            out = [NSMutableData data];
            float *buf = malloc(CHUNK * ch * sizeof(float));
            size_t left = RATE * MW_MAX_SECONDS;
            while (left > 0) {
                UInt32 n = (UInt32)MIN(left, (size_t)CHUNK);
                AudioBufferList list = {1, {{ch, n * 4 * ch, buf}}};
                /* A damaged file still gives what came before the damage. */
                if (ExtAudioFileRead(f, &n, &list) != noErr || n == 0) break;
                const size_t at = out.length;
                out.length = at + n * 2 * sizeof(float);
                float *to = (float *)((char *)out.mutableBytes + at);
                for (size_t i = 0; i < n; i++) {
                    const float l = buf[i * ch], r = buf[i * ch + ch - 1];
                    to[i * 2] = isfinite(l) ? l : 0;
                    to[i * 2 + 1] = isfinite(r) ? r : 0;
                }
                left -= n;
            }
            free(buf);
        }
    }
    ExtAudioFileDispose(f);
    return out.length ? out : nil;
}

bool mw_stat(NSString *path, uint64_t *mtime_ns, uint64_t *size)
{
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    *mtime_ns = (uint64_t)st.st_mtimespec.tv_sec * 1000000000ull + (uint64_t)st.st_mtimespec.tv_nsec;
    *size = (uint64_t)st.st_size;
    return true;
}

NSMutableArray<NSString *> *mw_sounds_in(NSArray<NSString *> *paths)
{
    enum { MOST = 50000 };
    NSSet *kinds = [NSSet setWithArray:@[ @"wav", @"aif", @"aiff", @"aifc", @"caf", @"mp3", @"m4a", @"flac", @"ogg" ]];
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = [[NSFileManager alloc] init];
    for (NSString *path in paths) {
        BOOL dir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&dir]) continue;
        if (!dir) {
            if ([kinds containsObject:path.pathExtension.lowercaseString]) [out addObject:path];
            continue;
        }
        NSDirectoryEnumerator *e = [fm enumeratorAtURL:[NSURL fileURLWithPath:path] includingPropertiesForKeys:nil
                                               options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:^BOOL(NSURL *u, NSError *er) { (void)u; (void)er; return YES; }];
        for (NSURL *u in e) {
            if ([kinds containsObject:u.pathExtension.lowercaseString] && u.path) [out addObject:u.path];
            if (out.count >= MOST) return out;
        }
    }
    return out;
}
