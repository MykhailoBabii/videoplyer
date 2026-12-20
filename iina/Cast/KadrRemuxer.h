//
//  KadrRemuxer.h
//  Kadr (IINA fork)
//
//  Repackages (remuxes) any container that FFmpeg can read (MKV, AVI, TS, WebM...)
//  into fragmented-MP4 HLS on the fly, so that AVPlayer can send it to an AirPlay
//  receiver. Video is never re-encoded (H.264 / HEVC only). Audio is copied when the
//  receiver is likely to support it (AAC, AC-3, E-AC-3) and otherwise converted to AAC.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KadrAudioStreamInfo : NSObject
@property (nonatomic) int streamIndex;
@property (nonatomic, copy) NSString *codecName;
@property (nonatomic, copy, nullable) NSString *language;
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic) int channels;
@end

@interface KadrMediaProbe : NSObject
@property (nonatomic, copy) NSString *videoCodecName;
/// YES when the video stream can be sent to AirPlay without re-encoding (H.264 / HEVC).
@property (nonatomic) BOOL videoIsAirPlayCompatible;
@property (nonatomic) double duration;
@property (nonatomic, copy) NSArray<KadrAudioStreamInfo *> *audioStreams;
@end

@interface KadrRemuxer : NSObject

/// Reads stream information. Returns nil if the file cannot be opened or has no video.
+ (nullable KadrMediaProbe *)probeFile:(NSString *)path;

- (instancetype)initWithInputPath:(NSString *)inputPath
                  outputDirectory:(NSString *)outputDirectory
                        startTime:(double)startTime
                 audioStreamIndex:(int)audioStreamIndex
                    forceAACAudio:(BOOL)forceAACAudio;

/// Name of the playlist file inside the output directory.
@property (nonatomic, readonly) NSString *playlistName;
/// Real start position in the source file (the nearest key frame before `startTime`).
@property (atomic, readonly) double actualStartTime;
/// How many seconds of media (counted from `actualStartTime`) have been written.
@property (atomic, readonly) double producedSeconds;
/// The remuxer waits while `producedSeconds` is larger than this value. Used to avoid
/// filling the disk when casting very large files. Defaults to "no limit".
@property (atomic) double allowedProducedSeconds;
@property (atomic, readonly) BOOL finished;
@property (atomic, readonly, nullable) NSString *errorMessage;

/// Starts remuxing on a background thread.
- (void)start;
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
