#ifndef MARROW_DECODER_H
#define MARROW_DECODER_H
#import <Foundation/Foundation.h>
/* Longest part of a file that is read. */
#define MW_MAX_SECONDS 30
/* The first 30 s of a sound file as interleaved stereo floats at 48 kHz, or nil. */
NSData *mw_decode(NSString *path);
/* A file's time in nanoseconds and its size. False when it isn't a readable plain file. */
bool mw_stat(NSString *path, uint64_t *mtime_ns, uint64_t *size);
/* Every sound file in these files and folders, folders within folders too, without hidden files. */
NSMutableArray<NSString *> *mw_sounds_in(NSArray<NSString *> *paths);
#endif
