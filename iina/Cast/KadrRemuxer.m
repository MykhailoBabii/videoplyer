//
//  KadrRemuxer.m
//  Kadr (IINA fork)
//

#import "KadrRemuxer.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation"
#import <libavcodec/avcodec.h>
#import <libavformat/avformat.h>
#import <libavutil/avutil.h>
#import <libavutil/channel_layout.h>
#import <libavutil/samplefmt.h>
#import <libavutil/mathematics.h>
#pragma clang diagnostic pop

#include <math.h>
#include <string.h>
#include <unistd.h>

#define KADR_SEGMENT_SECONDS "4"
#define KADR_AAC_FRAME 1024

@implementation KadrAudioStreamInfo
@end

@implementation KadrMediaProbe
@end

static NSString *kadrErr(int err) {
  char buf[AV_ERROR_MAX_STRING_SIZE] = {0};
  av_strerror(err, buf, sizeof(buf));
  return [NSString stringWithUTF8String:buf] ?: @"unknown error";
}

static BOOL kadrVideoCompatible(enum AVCodecID codecID) {
  return codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC;
}

static BOOL kadrAudioCopyable(enum AVCodecID codecID) {
  return codecID == AV_CODEC_ID_AAC || codecID == AV_CODEC_ID_AC3 || codecID == AV_CODEC_ID_EAC3;
}

/// Reads one sample of any FFmpeg sample format as float in [-1, 1].
static inline float kadrReadSample(const AVFrame *frame, int channel, int index) {
  enum AVSampleFormat fmt = (enum AVSampleFormat)frame->format;
  int planar = av_sample_fmt_is_planar(fmt);
  int channels = frame->ch_layout.nb_channels;
  const uint8_t *data;
  int pos;
  if (planar) {
    data = frame->extended_data[channel];
    pos = index;
  } else {
    data = frame->extended_data[0];
    pos = index * channels + channel;
  }
  switch (av_get_packed_sample_fmt(fmt)) {
    case AV_SAMPLE_FMT_U8:  return ((float)((const uint8_t *)data)[pos] - 128.0f) / 128.0f;
    case AV_SAMPLE_FMT_S16: return (float)((const int16_t *)data)[pos] / 32768.0f;
    case AV_SAMPLE_FMT_S32: return (float)((double)((const int32_t *)data)[pos] / 2147483648.0);
    case AV_SAMPLE_FMT_S64: return (float)((double)((const int64_t *)data)[pos] / 9223372036854775808.0);
    case AV_SAMPLE_FMT_FLT: return ((const float *)data)[pos];
    case AV_SAMPLE_FMT_DBL: return (float)((const double *)data)[pos];
    default: return 0.0f;
  }
}

static inline float kadrClip(float v) {
  return v > 1.0f ? 1.0f : (v < -1.0f ? -1.0f : v);
}

#pragma mark - Simple planar float FIFO

typedef struct {
  float *data[8];
  int channels;
  int count;
  int capacity;
} KadrFifo;

static void kadrFifoInit(KadrFifo *fifo, int channels) {
  memset(fifo, 0, sizeof(*fifo));
  fifo->channels = channels;
}

static void kadrFifoFree(KadrFifo *fifo) {
  for (int c = 0; c < 8; c++) {
    free(fifo->data[c]);
    fifo->data[c] = NULL;
  }
  fifo->count = fifo->capacity = 0;
}

static BOOL kadrFifoReserve(KadrFifo *fifo, int extra) {
  if (fifo->count + extra <= fifo->capacity) return YES;
  int newCapacity = (fifo->count + extra) * 2;
  for (int c = 0; c < fifo->channels; c++) {
    float *p = realloc(fifo->data[c], sizeof(float) * (size_t)newCapacity);
    if (!p) return NO;
    fifo->data[c] = p;
  }
  fifo->capacity = newCapacity;
  return YES;
}

/// Appends a decoded frame, converting to planar float and down-mixing to at most 6 channels.
static BOOL kadrFifoPush(KadrFifo *fifo, const AVFrame *frame, int skipSamples) {
  int n = frame->nb_samples - skipSamples;
  if (n <= 0) return YES;
  if (!kadrFifoReserve(fifo, n)) return NO;
  int inCh = frame->ch_layout.nb_channels;
  int outCh = fifo->channels;
  for (int i = 0; i < n; i++) {
    int src = i + skipSamples;
    int dst = fifo->count + i;
    if (inCh <= outCh) {
      for (int c = 0; c < outCh; c++) {
        fifo->data[c][dst] = c < inCh ? kadrReadSample(frame, c, src) : 0.0f;
      }
    } else {
      // More than 6 channels (7.1 etc.): FL FR FC LFE BL BR SL SR -> 5.1
      for (int c = 0; c < outCh; c++) {
        fifo->data[c][dst] = kadrReadSample(frame, c, src);
      }
      if (outCh == 6) {
        if (inCh > 6) fifo->data[4][dst] = kadrClip(fifo->data[4][dst] + 0.707f * kadrReadSample(frame, 6, src));
        if (inCh > 7) fifo->data[5][dst] = kadrClip(fifo->data[5][dst] + 0.707f * kadrReadSample(frame, 7, src));
      }
    }
  }
  fifo->count += n;
  return YES;
}

static void kadrFifoPop(KadrFifo *fifo, AVFrame *out, int n) {
  for (int c = 0; c < fifo->channels; c++) {
    float *dst = (float *)out->extended_data[c];
    memcpy(dst, fifo->data[c], sizeof(float) * (size_t)n);
    if (n < KADR_AAC_FRAME) {
      memset(dst + n, 0, sizeof(float) * (size_t)(KADR_AAC_FRAME - n));
    }
    memmove(fifo->data[c], fifo->data[c] + n, sizeof(float) * (size_t)(fifo->count - n));
  }
  fifo->count -= n;
}

#pragma mark - KadrRemuxer

@interface KadrRemuxer () {
  NSString *_inputPath;
  NSString *_outputDirectory;
  double _startTime;
  int _requestedAudioIndex;
  BOOL _forceAAC;

  AVFormatContext *_ic;
  AVFormatContext *_oc;
  AVCodecContext *_dec;
  AVCodecContext *_enc;
  AVPacket *_pkt;
  AVPacket *_encPkt;
  AVFrame *_frame;
  AVFrame *_encFrame;
  KadrFifo _fifo;

  int _inVideo, _inAudio;
  int _outVideo, _outAudio;
  BOOL _transcodeAudio;
  int64_t _baseUs;          // rebase point in microseconds (source timeline)
  BOOL _started;
  int64_t _nextAudioSample; // pts (in samples) of the next AAC frame
  BOOL _audioPtsInitialized;
  int64_t _lastDts[2];
}
@property (atomic, readwrite) double actualStartTime;
@property (atomic, readwrite) double producedSeconds;
@property (atomic, readwrite) BOOL finished;
@property (atomic, readwrite, nullable) NSString *errorMessage;
@property (atomic) BOOL cancelled;
@end

@implementation KadrRemuxer

+ (KadrMediaProbe *)probeFile:(NSString *)path {
  AVFormatContext *ic = NULL;
  if (avformat_open_input(&ic, path.fileSystemRepresentation, NULL, NULL) < 0) return nil;
  if (avformat_find_stream_info(ic, NULL) < 0) {
    avformat_close_input(&ic);
    return nil;
  }
  int v = av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
  if (v < 0) {
    avformat_close_input(&ic);
    return nil;
  }
  KadrMediaProbe *probe = [[KadrMediaProbe alloc] init];
  enum AVCodecID vid = ic->streams[v]->codecpar->codec_id;
  probe.videoCodecName = [NSString stringWithUTF8String:avcodec_get_name(vid)] ?: @"?";
  probe.videoIsAirPlayCompatible = kadrVideoCompatible(vid);
  probe.duration = ic->duration > 0 ? (double)ic->duration / AV_TIME_BASE : 0;
  NSMutableArray *audio = [NSMutableArray array];
  for (unsigned i = 0; i < ic->nb_streams; i++) {
    AVStream *st = ic->streams[i];
    if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) continue;
    KadrAudioStreamInfo *info = [[KadrAudioStreamInfo alloc] init];
    info.streamIndex = (int)i;
    info.codecName = [NSString stringWithUTF8String:avcodec_get_name(st->codecpar->codec_id)] ?: @"?";
    info.channels = st->codecpar->ch_layout.nb_channels;
    AVDictionaryEntry *lang = av_dict_get(st->metadata, "language", NULL, 0);
    AVDictionaryEntry *title = av_dict_get(st->metadata, "title", NULL, 0);
    if (lang && lang->value) info.language = [NSString stringWithUTF8String:lang->value];
    if (title && title->value) info.title = [NSString stringWithUTF8String:title->value];
    [audio addObject:info];
  }
  probe.audioStreams = audio;
  avformat_close_input(&ic);
  return probe;
}

- (instancetype)initWithInputPath:(NSString *)inputPath
                  outputDirectory:(NSString *)outputDirectory
                        startTime:(double)startTime
                 audioStreamIndex:(int)audioStreamIndex
                    forceAACAudio:(BOOL)forceAACAudio {
  self = [super init];
  if (self) {
    _inputPath = [inputPath copy];
    _outputDirectory = [outputDirectory copy];
    _startTime = startTime < 0 ? 0 : startTime;
    _requestedAudioIndex = audioStreamIndex;
    _forceAAC = forceAACAudio;
    _playlistName = @"stream.m3u8";
    _allowedProducedSeconds = INFINITY;
    _inVideo = _inAudio = _outVideo = _outAudio = -1;
    _lastDts[0] = _lastDts[1] = AV_NOPTS_VALUE;
    self.actualStartTime = _startTime;
  }
  return self;
}

- (void)start {
  NSThread *thread = [[NSThread alloc] initWithTarget:self selector:@selector(run) object:nil];
  thread.name = @"kadr.remuxer";
  thread.qualityOfService = NSQualityOfServiceUserInitiated;
  [thread start];
}

- (void)cancel {
  self.cancelled = YES;
}

- (void)fail:(NSString *)message {
  NSLog(@"[Kadr] remux error: %@", message);
  self.errorMessage = message;
}

- (void)run {
  @autoreleasepool {
    if ([self setUp]) {
      [self loop];
    }
    [self tearDown];
    self.finished = YES;
  }
}

#pragma mark Setup

- (BOOL)setUp {
  int ret;
  if ((ret = avformat_open_input(&_ic, _inputPath.fileSystemRepresentation, NULL, NULL)) < 0) {
    [self fail:[NSString stringWithFormat:@"Не вдалося відкрити файл: %@", kadrErr(ret)]];
    return NO;
  }
  if ((ret = avformat_find_stream_info(_ic, NULL)) < 0) {
    [self fail:[NSString stringWithFormat:@"Не вдалося прочитати потоки: %@", kadrErr(ret)]];
    return NO;
  }

  _inVideo = av_find_best_stream(_ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
  if (_inVideo < 0) {
    [self fail:@"У файлі немає відео."];
    return NO;
  }
  AVStream *inV = _ic->streams[_inVideo];
  if (!kadrVideoCompatible(inV->codecpar->codec_id)) {
    [self fail:[NSString stringWithFormat:@"Відеокодек %s не передається через AirPlay без перекодування. "
                "Скористайтеся DLNA або режимом AirPlay-дисплея.", avcodec_get_name(inV->codecpar->codec_id)]];
    return NO;
  }

  if (_requestedAudioIndex >= 0 && _requestedAudioIndex < (int)_ic->nb_streams &&
      _ic->streams[_requestedAudioIndex]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
    _inAudio = _requestedAudioIndex;
  } else {
    _inAudio = av_find_best_stream(_ic, AVMEDIA_TYPE_AUDIO, -1, _inVideo, NULL, 0);
    if (_inAudio < 0) _inAudio = -1;
  }

  NSString *playlistPath = [_outputDirectory stringByAppendingPathComponent:_playlistName];
  if ((ret = avformat_alloc_output_context2(&_oc, NULL, "hls", playlistPath.fileSystemRepresentation)) < 0 || !_oc) {
    [self fail:[NSString stringWithFormat:@"HLS недоступний: %@", kadrErr(ret)]];
    return NO;
  }
  _oc->avoid_negative_ts = AVFMT_AVOID_NEG_TS_MAKE_ZERO;

  // Video: stream copy.
  AVStream *outV = avformat_new_stream(_oc, NULL);
  if (!outV) { [self fail:@"Out of memory"]; return NO; }
  avcodec_parameters_copy(outV->codecpar, inV->codecpar);
  outV->codecpar->codec_tag = 0;
  if (inV->codecpar->codec_id == AV_CODEC_ID_HEVC) {
    // Apple devices require the 'hvc1' sample entry for HEVC.
    outV->codecpar->codec_tag = MKTAG('h', 'v', 'c', '1');
  }
  outV->time_base = inV->time_base;
  _outVideo = outV->index;

  // Audio
  if (_inAudio >= 0) {
    AVStream *inA = _ic->streams[_inAudio];
    _transcodeAudio = _forceAAC ? (inA->codecpar->codec_id != AV_CODEC_ID_AAC)
                                : !kadrAudioCopyable(inA->codecpar->codec_id);
    AVStream *outA = avformat_new_stream(_oc, NULL);
    if (!outA) { [self fail:@"Out of memory"]; return NO; }
    if (!_transcodeAudio) {
      avcodec_parameters_copy(outA->codecpar, inA->codecpar);
      outA->codecpar->codec_tag = 0;
      outA->time_base = inA->time_base;
    } else if (![self setUpAudioTranscoderFor:inA output:outA]) {
      return NO;
    }
    _outAudio = outA->index;
  }

  // Seek to the requested position (nearest key frame before it).
  if (_startTime > 0.5) {
    int64_t target = (int64_t)(_startTime * AV_TIME_BASE);
    if (av_seek_frame(_ic, -1, target, AVSEEK_FLAG_BACKWARD) < 0) {
      NSLog(@"[Kadr] seek failed, starting from the beginning");
    }
  }

  AVDictionary *opts = NULL;
  NSString *segmentPattern = [_outputDirectory stringByAppendingPathComponent:@"seg_%06d.m4s"];
  av_dict_set(&opts, "hls_time", KADR_SEGMENT_SECONDS, 0);
  av_dict_set(&opts, "hls_segment_type", "fmp4", 0);
  av_dict_set(&opts, "hls_playlist_type", "event", 0);
  av_dict_set(&opts, "hls_list_size", "0", 0);
  av_dict_set(&opts, "hls_fmp4_init_filename", "init.mp4", 0);
  av_dict_set(&opts, "hls_segment_filename", segmentPattern.fileSystemRepresentation, 0);
  av_dict_set(&opts, "hls_flags", "independent_segments+temp_file", 0);
  ret = avformat_write_header(_oc, &opts);
  av_dict_free(&opts);
  if (ret < 0) {
    [self fail:[NSString stringWithFormat:@"Не вдалося почати HLS: %@", kadrErr(ret)]];
    return NO;
  }

  _pkt = av_packet_alloc();
  _encPkt = av_packet_alloc();
  _frame = av_frame_alloc();
  if (!_pkt || !_encPkt || !_frame) { [self fail:@"Out of memory"]; return NO; }
  return YES;
}

- (BOOL)setUpAudioTranscoderFor:(AVStream *)inA output:(AVStream *)outA {
  int ret;
  const AVCodec *decoder = avcodec_find_decoder(inA->codecpar->codec_id);
  if (!decoder) { [self fail:@"Немає аудіодекодера"]; return NO; }
  _dec = avcodec_alloc_context3(decoder);
  avcodec_parameters_to_context(_dec, inA->codecpar);
  _dec->pkt_timebase = inA->time_base;
  if ((ret = avcodec_open2(_dec, decoder, NULL)) < 0) {
    [self fail:[NSString stringWithFormat:@"Аудіодекодер: %@", kadrErr(ret)]];
    return NO;
  }

  const AVCodec *encoder = avcodec_find_encoder(AV_CODEC_ID_AAC);
  if (!encoder) { [self fail:@"Немає AAC-кодера"]; return NO; }
  _enc = avcodec_alloc_context3(encoder);
  int inCh = inA->codecpar->ch_layout.nb_channels > 0 ? inA->codecpar->ch_layout.nb_channels : 2;
  int outCh = inCh > 6 ? 6 : inCh;
  av_channel_layout_default(&_enc->ch_layout, outCh);
  int rate = inA->codecpar->sample_rate > 0 ? inA->codecpar->sample_rate : 48000;
  if (rate > 48000) rate = 48000; // handled below by simple decimation only for 96k/192k
  _enc->sample_rate = rate;
  _enc->sample_fmt = AV_SAMPLE_FMT_FLTP;
  _enc->bit_rate = outCh > 2 ? 384000 : 192000;
  _enc->time_base = (AVRational){1, rate};
  if (_oc->oformat->flags & AVFMT_GLOBALHEADER) {
    _enc->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
  }
  if ((ret = avcodec_open2(_enc, encoder, NULL)) < 0) {
    [self fail:[NSString stringWithFormat:@"AAC-кодер: %@", kadrErr(ret)]];
    return NO;
  }
  avcodec_parameters_from_context(outA->codecpar, _enc);
  outA->time_base = _enc->time_base;
  kadrFifoInit(&_fifo, outCh);

  _encFrame = av_frame_alloc();
  _encFrame->nb_samples = KADR_AAC_FRAME;
  _encFrame->format = AV_SAMPLE_FMT_FLTP;
  _encFrame->sample_rate = rate;
  av_channel_layout_copy(&_encFrame->ch_layout, &_enc->ch_layout);
  if (av_frame_get_buffer(_encFrame, 0) < 0) { [self fail:@"Out of memory"]; return NO; }
  return YES;
}

#pragma mark Main loop

- (void)loop {
  int ret;
  while (!self.cancelled) {
    // Throttle so that we never get too far ahead of playback.
    while (!self.cancelled && self.producedSeconds > self.allowedProducedSeconds) {
      usleep(200 * 1000);
    }
    if (self.cancelled) break;

    ret = av_read_frame(_ic, _pkt);
    if (ret == AVERROR_EOF) break;
    if (ret < 0) {
      if (ret == AVERROR(EAGAIN)) { usleep(10 * 1000); continue; }
      [self fail:[NSString stringWithFormat:@"Помилка читання: %@", kadrErr(ret)]];
      return;
    }

    int si = _pkt->stream_index;
    if (si == _inVideo) {
      [self handleVideoPacket];
    } else if (si == _inAudio && _started) {
      if (_transcodeAudio) {
        [self decodeAudioPacket:_pkt];
      } else {
        [self copyPacket:_pkt from:_ic->streams[_inAudio] to:_outAudio slot:1];
      }
    }
    av_packet_unref(_pkt);
    if (self.errorMessage) return;
  }
  if (self.cancelled) return;

  if (_transcodeAudio && _dec) {
    [self decodeAudioPacket:NULL];
    [self encodeFromFifo:YES];
    [self encodeFrame:NULL];
  }
  av_write_trailer(_oc);
}

- (void)handleVideoPacket {
  AVStream *inV = _ic->streams[_inVideo];
  if (!_started) {
    if (!(_pkt->flags & AV_PKT_FLAG_KEY)) return;
    int64_t ts = _pkt->dts != AV_NOPTS_VALUE ? _pkt->dts : _pkt->pts;
    if (ts == AV_NOPTS_VALUE) return;
    _baseUs = av_rescale_q(ts, inV->time_base, AV_TIME_BASE_Q);
    self.actualStartTime = (double)_baseUs / AV_TIME_BASE;
    _started = YES;
  }
  [self copyPacket:_pkt from:inV to:_outVideo slot:0];
  if (_pkt->pts != AV_NOPTS_VALUE) {
    // _pkt is already rescaled to the output time base by copyPacket.
    double seconds = _pkt->pts * av_q2d(_oc->streams[_outVideo]->time_base);
    if (seconds > self.producedSeconds) self.producedSeconds = seconds;
  }
}

/// Rebases, rescales and writes a packet. `pkt` keeps the rescaled timestamps afterwards
/// (but not ownership — the caller unrefs it; we write a reference copy).
- (void)copyPacket:(AVPacket *)pkt from:(AVStream *)inSt to:(int)outIndex slot:(int)slot {
  AVStream *outSt = _oc->streams[outIndex];
  int64_t base = av_rescale_q(_baseUs, AV_TIME_BASE_Q, inSt->time_base);
  if (pkt->pts != AV_NOPTS_VALUE) pkt->pts -= base;
  if (pkt->dts != AV_NOPTS_VALUE) pkt->dts -= base;
  if (slot == 1 && pkt->pts != AV_NOPTS_VALUE && pkt->pts < 0) return; // audio before start
  av_packet_rescale_ts(pkt, inSt->time_base, outSt->time_base);
  if (pkt->dts == AV_NOPTS_VALUE) pkt->dts = pkt->pts;
  if (pkt->dts == AV_NOPTS_VALUE) {
    pkt->dts = _lastDts[slot] == AV_NOPTS_VALUE ? 0 : _lastDts[slot] + 1;
  }
  if (_lastDts[slot] != AV_NOPTS_VALUE && pkt->dts <= _lastDts[slot]) {
    pkt->dts = _lastDts[slot] + 1;
  }
  if (pkt->pts == AV_NOPTS_VALUE || pkt->pts < pkt->dts) pkt->pts = pkt->dts;
  _lastDts[slot] = pkt->dts;
  pkt->stream_index = outIndex;
  pkt->pos = -1;

  AVPacket *ref = av_packet_clone(pkt);
  if (!ref) return;
  int ret = av_interleaved_write_frame(_oc, ref); // takes ownership of the reference
  av_packet_free(&ref);
  if (ret < 0) {
    NSLog(@"[Kadr] write error %@", kadrErr(ret));
  }
}

#pragma mark Audio transcoding

- (void)decodeAudioPacket:(AVPacket *)pkt {
  int ret = avcodec_send_packet(_dec, pkt);
  if (ret < 0 && ret != AVERROR_EOF) return; // skip broken packets
  while ((ret = avcodec_receive_frame(_dec, _frame)) >= 0) {
    [self pushDecodedFrame:_frame];
    av_frame_unref(_frame);
  }
  [self encodeFromFifo:NO];
}

- (void)pushDecodedFrame:(AVFrame *)frame {
  int64_t ts = frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts;
  AVRational tb = _ic->streams[_inAudio]->time_base;
  int rate = _enc->sample_rate;
  int skip = 0;
  if (!_audioPtsInitialized) {
    if (ts == AV_NOPTS_VALUE) return;
    // Position of this frame relative to the rebase point, in output samples.
    int64_t rel = av_rescale_q(ts, tb, (AVRational){1, rate}) - av_rescale_q(_baseUs, AV_TIME_BASE_Q, (AVRational){1, rate});
    if (rel + frame->nb_samples <= 0) return;  // completely before the start
    if (rel < 0) { skip = (int)(-rel); rel = 0; }
    _nextAudioSample = rel;
    _audioPtsInitialized = YES;
  }
  if (frame->sample_rate > rate && frame->sample_rate % rate == 0) {
    // 96/192 kHz -> 48 kHz: keep every n-th sample (simple decimation).
    int step = frame->sample_rate / rate;
    AVFrame *tmp = av_frame_alloc();
    tmp->format = AV_SAMPLE_FMT_FLTP;
    tmp->sample_rate = rate;
    tmp->nb_samples = frame->nb_samples / step;
    av_channel_layout_copy(&tmp->ch_layout, &frame->ch_layout);
    if (tmp->nb_samples > 0 && av_frame_get_buffer(tmp, 0) >= 0) {
      for (int c = 0; c < tmp->ch_layout.nb_channels; c++) {
        float *dst = (float *)tmp->extended_data[c];
        for (int i = 0; i < tmp->nb_samples; i++) dst[i] = kadrReadSample(frame, c, i * step);
      }
      kadrFifoPush(&_fifo, tmp, skip / step);
    }
    av_frame_free(&tmp);
  } else {
    kadrFifoPush(&_fifo, frame, skip);
  }
}

- (void)encodeFromFifo:(BOOL)flush {
  while (_fifo.count >= KADR_AAC_FRAME || (flush && _fifo.count > 0)) {
    int n = _fifo.count >= KADR_AAC_FRAME ? KADR_AAC_FRAME : _fifo.count;
    if (av_frame_make_writable(_encFrame) < 0) return;
    kadrFifoPop(&_fifo, _encFrame, n);
    _encFrame->pts = _nextAudioSample;
    _nextAudioSample += KADR_AAC_FRAME;
    [self encodeFrame:_encFrame];
  }
}

- (void)encodeFrame:(AVFrame *)frame {
  int ret = avcodec_send_frame(_enc, frame);
  if (ret < 0 && ret != AVERROR_EOF) return;
  while ((ret = avcodec_receive_packet(_enc, _encPkt)) >= 0) {
    AVStream *outA = _oc->streams[_outAudio];
    av_packet_rescale_ts(_encPkt, _enc->time_base, outA->time_base);
    _encPkt->stream_index = _outAudio;
    if (_lastDts[1] != AV_NOPTS_VALUE && _encPkt->dts <= _lastDts[1]) _encPkt->dts = _lastDts[1] + 1;
    if (_encPkt->pts < _encPkt->dts) _encPkt->pts = _encPkt->dts;
    _lastDts[1] = _encPkt->dts;
    int wr = av_interleaved_write_frame(_oc, _encPkt);
    if (wr < 0) NSLog(@"[Kadr] audio write error %@", kadrErr(wr));
    av_packet_unref(_encPkt);
  }
}

#pragma mark Teardown

- (void)tearDown {
  if (_oc) {
    avformat_free_context(_oc);
    _oc = NULL;
  }
  if (_ic) avformat_close_input(&_ic);
  if (_dec) avcodec_free_context(&_dec);
  if (_enc) avcodec_free_context(&_enc);
  if (_pkt) av_packet_free(&_pkt);
  if (_encPkt) av_packet_free(&_encPkt);
  if (_frame) av_frame_free(&_frame);
  if (_encFrame) av_frame_free(&_encFrame);
  kadrFifoFree(&_fifo);
}

@end
