#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host test for H.264 (VideoToolbox) and AAC (AudioToolbox) wg_transform paths.

Compiles build/ntdll-unix/winegstreamer_unixlib_ios.c (which #includes
wg_transform_apple_ios.c) together with the production Apple backend
(build/ntdll-unix/wg_parser_apple_ios.c) under ASan/UBSan on macOS.

Uses macOS VideoToolbox (VTCompressionSession) and AudioToolbox (AudioConverter)
in a Wine-free helper TU to synthesize real Annex-B H.264 frames and raw/ADTS
AAC-LC frames, then drives them through wg_transform exactly as Wine's
video_decoder.c (msmpeg2vdec / CLSID_CMSH264DecoderMFT) and aac_decoder.c
(msauddecmft / CLSID_CMSAACDecMFT) do for UE5 ElectraPlayer:
  1. H.264 probe create (0x0 input, 1920x1080 I420 output, no SPS/PPS).
  2. H.264 Annex-B decode with deliberate output mismatch ->
     MF_E_TRANSFORM_STREAM_CHANGE -> get_output_type -> set_output_type ->
     read_data without dropping the first frame, verified pixel-by-pixel for
     NV12, I420, and BGRA, plus drain and flush/re-decode.
  3. MADEIRA_WG_VIDEO=0 kill switch refuses H.264 transform create.
  4. Unsupported video codec (WMV3) is still refused.
  5. AAC probe create (HEAACWAVEINFO with 0 bytes ASC).
  6. Raw AAC-LC decode to float32 and s16 (440 Hz tone verification) + flush.
  7. ADTS AAC decode with no ASC (wPayloadType=1, 440 Hz tone verification).
  8. Short Baseline-profile (profile_idc=66) H.264 clip emits NV12 frames
     immediately without MF_LOW_LATENCY or drain (while Main profile keeps
     4-frame reorder depth until depth 4 or drain).
  9. AVCC (4-byte length-prefixed) stream with in-band SPS/PPS and no
     MF_MT_MPEG_SEQUENCE_HEADER initializes VideoToolbox and outputs NV12
     frames (both combined SPS+PPS+IDR and split SPS+PPS / IDR packets).

Environment: MADEIRA_WINE_SRC, MADEIRA_WINE_BUILD, MADEIRA_FFMPEG_TARBALL,
MADEIRA_HOST_FFMPEG.
"""
from pathlib import Path
import hashlib, os, subprocess, sys, tempfile

if sys.platform != "darwin":
    sys.exit("SKIP: check-h264-aac-transform.py requires macOS (VideoToolbox / AudioToolbox)")

root = Path(__file__).resolve().parents[2]
ntdll_unix = root / "build/ntdll-unix"
wine = Path(os.environ.get("MADEIRA_WINE_SRC") or root / "wine")
wine_build = Path(os.environ.get("MADEIRA_WINE_BUILD") or wine / "build-macos")
for need in [wine_build / "include/config.h", wine_build / "include/mfobjects.h", wine / "dlls/winegstreamer/unixlib.h"]:
    if not need.exists():
        sys.exit("SKIP-FAIL: %s is missing; point MADEIRA_WINE_BUILD at a configured Wine tree" % need)

# Reuse the exact same host FFmpeg cache key as check-wma-decoder.py.
tarball = os.environ.get("MADEIRA_FFMPEG_TARBALL") or str(root / "build/ffmpeg/src/ffmpeg-7.1.5.tar.xz")
FLAGS = [
    "--disable-everything", "--disable-autodetect", "--disable-gpl", "--disable-nonfree", "--disable-version3",
    "--enable-decoder=wmav1,wmav2,wmapro,wmalossless,xma1,xma2",
    "--enable-decoder=mp1,mp2,mp3", "--enable-decoder=pcm_u8,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le",
    "--enable-demuxer=mp3,wav,mov", "--enable-parser=mpegaudio",
    "--enable-encoder=wmav1,wmav2",
    "--disable-programs", "--disable-doc", "--disable-network", "--disable-avdevice", "--disable-swscale",
    "--disable-avfilter", "--disable-postproc", "--enable-avformat", "--enable-avcodec", "--enable-swresample",
    "--disable-asm", "--disable-shared", "--enable-static", "--enable-pic", "--disable-debug",
]
prefix = os.environ.get("MADEIRA_HOST_FFMPEG")
if not prefix:
    key = hashlib.sha256(" ".join(FLAGS).encode()).hexdigest()[:12]
    prefix = str(Path.home() / ".cache/madeira-host-ffmpeg" / ("7.1.5-" + key))
    if not (Path(prefix) / "lib/libavcodec.a").exists():
        assert Path(tarball).exists(), "no FFmpeg tarball at %s" % tarball
        src = Path(prefix + "-src")
        src.mkdir(parents=True, exist_ok=True)
        if not (src / "ffmpeg-7.1.5/configure").exists():
            subprocess.run(["tar", "-xJf", tarball, "-C", str(src)], check=True)
        bld = Path(prefix + "-build"); bld.mkdir(parents=True, exist_ok=True)
        print("building host FFmpeg into", prefix, flush=True)
        log = open(str(bld) + ".log", "w")
        subprocess.run([str(src / "ffmpeg-7.1.5/configure"), "--prefix=" + prefix, "--cc=cc"] + FLAGS,
                       cwd=bld, check=True, stdout=log, stderr=subprocess.STDOUT)
        subprocess.run(["make", "-j%d" % (os.cpu_count() or 4)], cwd=bld, check=True, stdout=log, stderr=subprocess.STDOUT)
        subprocess.run(["make", "install"], cwd=bld, check=True, stdout=log, stderr=subprocess.STDOUT)
inc, lib = Path(prefix) / "include", Path(prefix) / "lib"

# Wine-free Apple encoder helper TU (VideoToolbox H.264 + AudioToolbox AAC).
apple_enc_c = r"""
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <AudioToolbox/AudioToolbox.h>

struct enc_pkt
{
    uint8_t *data;
    uint32_t size;
    int64_t pts_100ns;
    int keyframe;
};

struct enc_stream
{
    struct enc_pkt *pkts;
    uint32_t count;
    uint32_t cap;
    uint8_t asc[16];
    uint32_t asc_size;
    uint8_t sps_profile_idc;
    int avcc_format;
};

static void enc_stream_push( struct enc_stream *s, const uint8_t *data, uint32_t size, int64_t pts, int key )
{
    if (s->count == s->cap)
    {
        uint32_t ncap = s->cap ? s->cap * 2 : 16;
        s->pkts = realloc( s->pkts, ncap * sizeof(*s->pkts) );
        s->cap = ncap;
    }
    s->pkts[s->count].data = malloc( size );
    memcpy( s->pkts[s->count].data, data, size );
    s->pkts[s->count].size = size;
    s->pkts[s->count].pts_100ns = pts;
    s->pkts[s->count].keyframe = key;
    s->count++;
}

void test_enc_stream_free( struct enc_stream *s )
{
    uint32_t i;
    for (i = 0; i < s->count; i++) free( s->pkts[i].data );
    free( s->pkts );
    memset( s, 0, sizeof(*s) );
}

static void h264_append_nal( uint8_t **buf, size_t *len, size_t *cap,
                             const uint8_t *nal, size_t nal_len, int avcc_format )
{
    if (*len + 4 + nal_len > *cap)
    {
        *cap = (*len + 4 + nal_len) * 2;
        *buf = realloc( *buf, *cap );
    }
    if (avcc_format)
    {
        (*buf)[(*len)++] = (uint8_t)(nal_len >> 24);
        (*buf)[(*len)++] = (uint8_t)(nal_len >> 16);
        (*buf)[(*len)++] = (uint8_t)(nal_len >> 8);
        (*buf)[(*len)++] = (uint8_t)(nal_len & 0xff);
    }
    else
    {
        (*buf)[(*len)++] = 0; (*buf)[(*len)++] = 0;
        (*buf)[(*len)++] = 0; (*buf)[(*len)++] = 1;
    }
    memcpy( *buf + *len, nal, nal_len );
    *len += nal_len;
}

static void h264_enc_cb( void *opaque, void *src_ref, OSStatus status,
                         VTEncodeInfoFlags flags, CMSampleBufferRef sbuf )
{
    struct enc_stream *out = opaque;
    CMBlockBufferRef block;
    size_t total_len = 0, pos = 0;
    uint8_t *avcc = NULL, *pkt = NULL;
    size_t pkt_len = 0, pkt_cap = 0;
    int is_key = 1;
    CFArrayRef attachments;
    CMTime pts;
    int64_t pts_100ns;

    (void)src_ref; (void)flags;
    if (status != noErr || !sbuf) return;

    attachments = CMSampleBufferGetSampleAttachmentsArray( sbuf, false );
    if (attachments && CFArrayGetCount( attachments ) > 0)
    {
        CFDictionaryRef dict = CFArrayGetValueAtIndex( attachments, 0 );
        CFBooleanRef not_sync = CFDictionaryGetValue( dict, kCMSampleAttachmentKey_NotSync );
        if (not_sync && CFBooleanGetValue( not_sync )) is_key = 0;
    }

    if (is_key)
    {
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription( sbuf );
        size_t ps_count = 0, i;
        if (fmt && CMVideoFormatDescriptionGetH264ParameterSetAtIndex( fmt, 0, NULL, NULL, &ps_count, NULL ) == noErr)
        {
            for (i = 0; i < ps_count; i++)
            {
                const uint8_t *ps = NULL;
                size_t ps_len = 0;
                if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex( fmt, i, &ps, &ps_len, NULL, NULL ) == noErr && ps && ps_len)
                {
                    if ((ps[0] & 0x1f) == 7 && ps_len >= 2 && !out->sps_profile_idc)
                        out->sps_profile_idc = ps[1];
                    h264_append_nal( &pkt, &pkt_len, &pkt_cap, ps, ps_len, out->avcc_format );
                }
            }
        }
    }

    block = CMSampleBufferGetDataBuffer( sbuf );
    if (!block) { free( pkt ); return; }
    total_len = CMBlockBufferGetDataLength( block );
    avcc = malloc( total_len );
    if (CMBlockBufferCopyDataBytes( block, 0, total_len, avcc ) == noErr)
    {
        while (pos + 4 <= total_len)
        {
            uint32_t nlen = ((uint32_t)avcc[pos] << 24) | ((uint32_t)avcc[pos + 1] << 16) |
                            ((uint32_t)avcc[pos + 2] << 8) | (uint32_t)avcc[pos + 3];
            pos += 4;
            if (!nlen || pos + nlen > total_len) break;
            h264_append_nal( &pkt, &pkt_len, &pkt_cap, avcc + pos, nlen, out->avcc_format );
            pos += nlen;
        }
    }
    free( avcc );

    pts = CMSampleBufferGetPresentationTimeStamp( sbuf );
    pts_100ns = CMTIME_IS_VALID( pts ) && pts.timescale ? (int64_t)((double)pts.value * 10000000.0 / pts.timescale) : 0;
    if (pkt_len) enc_stream_push( out, pkt, (uint32_t)pkt_len, pts_100ns, is_key );
    free( pkt );
}

int test_encode_h264_ex( uint32_t width, uint32_t height, uint32_t nframes,
                         const uint8_t *luma_vals, uint8_t u_val, uint8_t v_val,
                         int profile_mode, int avcc_format, struct enc_stream *out )
{
    VTCompressionSessionRef sess = NULL;
    OSStatus st;
    uint32_t i;

    memset( out, 0, sizeof(*out) );
    out->avcc_format = avcc_format;
    st = VTCompressionSessionCreate( NULL, (int32_t)width, (int32_t)height, kCMVideoCodecType_H264,
                                     NULL, NULL, NULL, h264_enc_cb, out, &sess );
    if (st != noErr || !sess) return -1;
    VTSessionSetProperty( sess, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse );
    VTSessionSetProperty( sess, kVTCompressionPropertyKey_RealTime, kCFBooleanFalse );
    if (profile_mode == 1)
        VTSessionSetProperty( sess, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel );
    else if (profile_mode == 2)
        VTSessionSetProperty( sess, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel );
    VTCompressionSessionPrepareToEncodeFrames( sess );

    for (i = 0; i < nframes; i++)
    {
        CVPixelBufferRef pb = NULL;
        uint8_t *y, *uv;
        size_t y_stride, uv_stride, r;
        CMTime pts = CMTimeMake( (int64_t)i * 333333, 10000000 );
        CMTime dur = CMTimeMake( 333333, 10000000 );

        if (CVPixelBufferCreate( NULL, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 NULL, &pb ) != kCVReturnSuccess)
        {
            VTCompressionSessionInvalidate( sess );
            CFRelease( sess );
            return -2;
        }
        CVPixelBufferLockBaseAddress( pb, 0 );
        y = CVPixelBufferGetBaseAddressOfPlane( pb, 0 );
        y_stride = CVPixelBufferGetBytesPerRowOfPlane( pb, 0 );
        for (r = 0; r < height; r++) memset( y + r * y_stride, luma_vals[i], width );
        uv = CVPixelBufferGetBaseAddressOfPlane( pb, 1 );
        uv_stride = CVPixelBufferGetBytesPerRowOfPlane( pb, 1 );
        for (r = 0; r < height / 2; r++)
        {
            uint32_t c;
            for (c = 0; c < width; c += 2) { uv[r * uv_stride + c] = u_val; uv[r * uv_stride + c + 1] = v_val; }
        }
        CVPixelBufferUnlockBaseAddress( pb, 0 );

        st = VTCompressionSessionEncodeFrame( sess, pb, pts, dur, NULL, NULL, NULL );
        CFRelease( pb );
        if (st != noErr)
        {
            VTCompressionSessionInvalidate( sess );
            CFRelease( sess );
            return -3;
        }
    }

    VTCompressionSessionCompleteFrames( sess, kCMTimeInvalid );
    VTCompressionSessionInvalidate( sess );
    CFRelease( sess );
    return out->count == nframes ? 0 : -4;
}

int test_encode_h264_annexb( uint32_t width, uint32_t height, uint32_t nframes,
                             const uint8_t *luma_vals, uint8_t u_val, uint8_t v_val,
                             struct enc_stream *out )
{
    return test_encode_h264_ex( width, height, nframes, luma_vals, u_val, v_val, 0, 0, out );
}

struct pcm_src
{
    const float *samples;
    uint32_t total_frames;
    uint32_t pos;
    uint32_t channels;
};

static OSStatus aac_enc_input_cb( AudioConverterRef conv, UInt32 *num_packets,
                                  AudioBufferList *io_data, AudioStreamPacketDescription **pkt_desc,
                                  void *user_data )
{
    struct pcm_src *src = user_data;
    uint32_t avail = src->total_frames - src->pos;
    uint32_t n = *num_packets < avail ? *num_packets : avail;

    (void)conv; (void)pkt_desc;
    if (!n)
    {
        *num_packets = 0;
        io_data->mBuffers[0].mData = NULL;
        io_data->mBuffers[0].mDataByteSize = 0;
        return noErr;
    }
    io_data->mBuffers[0].mNumberChannels = src->channels;
    io_data->mBuffers[0].mData = (void *)(src->samples + (size_t)src->pos * src->channels);
    io_data->mBuffers[0].mDataByteSize = n * src->channels * sizeof(float);
    src->pos += n;
    *num_packets = n;
    return noErr;
}

int test_encode_aac_tone( uint32_t rate, uint32_t channels, double seconds, double freq_hz,
                          struct enc_stream *out )
{
    AudioStreamBasicDescription in_fmt = {0}, out_fmt = {0};
    AudioConverterRef conv = NULL;
    OSStatus st;
    uint32_t total_frames = (uint32_t)(rate * seconds), i, c;
    float *pcm;
    struct pcm_src src;
    uint8_t pkt_buf[4096];
    UInt32 cookie_size = 0;

    memset( out, 0, sizeof(*out) );
    in_fmt.mSampleRate = rate;
    in_fmt.mFormatID = kAudioFormatLinearPCM;
    in_fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    in_fmt.mBitsPerChannel = 32;
    in_fmt.mChannelsPerFrame = channels;
    in_fmt.mFramesPerPacket = 1;
    in_fmt.mBytesPerFrame = channels * sizeof(float);
    in_fmt.mBytesPerPacket = channels * sizeof(float);

    out_fmt.mSampleRate = rate;
    out_fmt.mFormatID = kAudioFormatMPEG4AAC;
    out_fmt.mChannelsPerFrame = channels;

    st = AudioConverterNew( &in_fmt, &out_fmt, &conv );
    if (st != noErr || !conv) return -1;

    /* Extract 2-byte ASC from esds magic cookie if present, else synthesize 48kHz stereo LC. */
    out->asc[0] = 0x11; out->asc[1] = 0x90; out->asc_size = 2;
    if (AudioConverterGetPropertyInfo( conv, kAudioConverterCompressionMagicCookie, &cookie_size, NULL ) == noErr && cookie_size > 2)
    {
        uint8_t *cookie = malloc( cookie_size );
        if (AudioConverterGetProperty( conv, kAudioConverterCompressionMagicCookie, &cookie_size, cookie ) == noErr)
        {
            uint32_t k;
            for (k = 0; k + 4 < cookie_size; k++)
            {
                if (cookie[k] == 0x05)
                {
                    uint32_t p = k + 1, len = 0;
                    while (p < cookie_size && (cookie[p] & 0x80)) { len = (len << 7) | (cookie[p] & 0x7f); p++; }
                    if (p < cookie_size) { len = (len << 7) | (cookie[p] & 0x7f); p++; }
                    if (len >= 2 && len <= sizeof(out->asc) && p + len <= cookie_size)
                    {
                        memcpy( out->asc, cookie + p, len );
                        out->asc_size = len;
                        break;
                    }
                }
            }
        }
        free( cookie );
    }

    pcm = malloc( (size_t)total_frames * channels * sizeof(float) );
    for (i = 0; i < total_frames; i++)
    {
        float v = 0.5f * sinf( (float)(2.0 * M_PI * freq_hz * i / rate) );
        for (c = 0; c < channels; c++) pcm[(size_t)i * channels + c] = v;
    }

    src.samples = pcm;
    src.total_frames = total_frames;
    src.pos = 0;
    src.channels = channels;

    for (;;)
    {
        AudioBufferList abl;
        AudioStreamPacketDescription desc = {0};
        UInt32 npkts = 1;

        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = channels;
        abl.mBuffers[0].mData = pkt_buf;
        abl.mBuffers[0].mDataByteSize = sizeof(pkt_buf);

        st = AudioConverterFillComplexBuffer( conv, aac_enc_input_cb, &src, &npkts, &abl, &desc );
        if (npkts == 0 || (st != noErr && abl.mBuffers[0].mDataByteSize == 0)) break;
        if (desc.mDataByteSize > 0)
        {
            int64_t pts = (int64_t)out->count * 1024 * 10000000LL / rate;
            enc_stream_push( out, pkt_buf + desc.mStartOffset, desc.mDataByteSize, pts, 1 );
        }
        if (src.pos >= src.total_frames && st != noErr) break;
    }

    AudioConverterDispose( conv );
    free( pcm );
    return out->count > 5 ? 0 : -2;
}
"""

harness_c = r"""
#include "winegstreamer_unixlib_ios.c"
#include "initguid.h"
#include "mfapi.h"
#include <math.h>

struct enc_pkt
{
    uint8_t *data;
    uint32_t size;
    int64_t pts_100ns;
    int keyframe;
};

struct enc_stream
{
    struct enc_pkt *pkts;
    uint32_t count;
    uint32_t cap;
    uint8_t asc[16];
    uint32_t asc_size;
    uint8_t sps_profile_idc;
    int avcc_format;
};

extern int test_encode_h264_ex( uint32_t width, uint32_t height, uint32_t nframes,
                                const uint8_t *luma_vals, uint8_t u_val, uint8_t v_val,
                                int profile_mode, int avcc_format, struct enc_stream *out );
extern int test_encode_h264_annexb( uint32_t width, uint32_t height, uint32_t nframes,
                                    const uint8_t *luma_vals, uint8_t u_val, uint8_t v_val,
                                    struct enc_stream *out );
extern int test_encode_aac_tone( uint32_t rate, uint32_t channels, double seconds, double freq_hz,
                                 struct enc_stream *out );
extern void test_enc_stream_free( struct enc_stream *s );

static int failures;
#define CHECK(c, ...) do { if (!(c)) { printf( "FAIL %s: ", name ); printf( __VA_ARGS__ ); printf( "\n" ); failures++; goto done; } } while (0)

static MFVIDEOFORMAT make_video_fmt( uint32_t w, uint32_t h, const GUID *subtype )
{
    MFVIDEOFORMAT f;
    memset( &f, 0, sizeof(f) );
    f.dwSize = sizeof(f);
    f.videoInfo.dwWidth = w;
    f.videoInfo.dwHeight = h;
    f.videoInfo.FramesPerSecond.Numerator = 30;
    f.videoInfo.FramesPerSecond.Denominator = 1;
    f.guidFormat = *subtype;
    return f;
}

static int test_h264_probe_and_refusals( void )
{
    const char *name = "h264 probe & refusals";
    MFVIDEOFORMAT in_mf, out_mf;
    struct wg_transform_create_params create;
    GUID wmv3_guid = MFVideoFormat_Base;

    /* 1. Exact check_video_transform_support() shape from Wine video_decoder.c: 0x0 H264 -> 1920x1080 I420 */
    in_mf = make_video_fmt( 0, 0, &madeira_MFVideoFormat_H264_ES );
    out_mf = make_video_fmt( 1920, 1080, &MFVideoFormat_I420 );
    memset( &create, 0, sizeof(create) );
    create.input_type.major = madeira_MFMediaType_Video;
    create.input_type.format_size = sizeof(in_mf);
    create.input_type.u.video = &in_mf;
    create.output_type.major = madeira_MFMediaType_Video;
    create.output_type.format_size = sizeof(out_mf);
    create.output_type.u.video = &out_mf;
    CHECK( !wma_transform_create( &create ) && create.transform, "H264_ES probe create failed" );
    CHECK( !wma_transform_destroy( &create.transform ), "H264_ES probe destroy failed" );
    create.transform = 0;

    /* 2. MADEIRA_WG_VIDEO=0 kill switch refuses H.264 create */
    setenv( "MADEIRA_WG_VIDEO", "0", 1 );
    in_mf = make_video_fmt( 0, 0, &MFVideoFormat_H264 );
    CHECK( wma_transform_create( &create ) == STATUS_NOT_SUPPORTED && !create.transform,
           "MADEIRA_WG_VIDEO=0 did not refuse H264 create" );
    unsetenv( "MADEIRA_WG_VIDEO" );

    /* 3. Unsupported video codec (WMV3) is still refused */
    wmv3_guid.Data1 = MAKEFOURCC('W','M','V','3');
    in_mf = make_video_fmt( 640, 480, &wmv3_guid );
    CHECK( wma_transform_create( &create ) == STATUS_NOT_SUPPORTED && !create.transform,
           "WMV3 was not refused" );

    printf( "PASS %s\n", name );
done:
    if (create.transform) wma_transform_destroy( &create.transform );
    return 0;
}

static int test_h264_decode_fmt( const char *name, const GUID *out_guid, int is_bgra )
{
    static const uint8_t luma[6] = { 60, 85, 110, 135, 160, 185 };
    const uint32_t W = 160, H = 120;
    struct enc_stream s = {0};
    MFVIDEOFORMAT in_mf, out_mf, got_mf;
    struct wg_transform_create_params create = {0};
    struct wg_transform_push_data_params push;
    struct wg_transform_read_data_params read;
    struct wg_transform_get_output_type_params gtype;
    struct wg_transform_set_output_type_params stype;
    struct wg_transform_get_status_params status;
    struct wg_sample sample;
    uint8_t *outbuf = NULL;
    size_t outbuf_size = W * ((H + 15) & ~15u) * 4 + 4096;
    uint32_t i, decoded = 0;
    int saw_stream_change = 0;

    CHECK( test_encode_h264_annexb( W, H, 6, luma, 100, 160, &s ) == 0, "VideoToolbox H.264 encode failed" );

    /* Deliberately start with mismatched 64x64 output to exercise MF_E_TRANSFORM_STREAM_CHANGE */
    in_mf = make_video_fmt( 0, 0, &MFVideoFormat_H264 );
    out_mf = make_video_fmt( 64, 64, out_guid );
    create.input_type.major = madeira_MFMediaType_Video;
    create.input_type.format_size = sizeof(in_mf);
    create.input_type.u.video = &in_mf;
    create.output_type.major = madeira_MFMediaType_Video;
    create.output_type.format_size = sizeof(out_mf);
    create.output_type.u.video = &out_mf;
    create.attrs.output_plane_align = 15;
    create.attrs.allow_format_change = TRUE;
    create.attrs.input_queue_length = 15;
    create.attrs.preserve_timestamps = TRUE;

    CHECK( !wma_transform_create( &create ) && create.transform, "H264 create failed" );
    outbuf = malloc( outbuf_size );

    for (i = 0; i <= s.count; i++)
    {
        if (i < s.count)
        {
            status.transform = create.transform;
            status.accepts_input = 0;
            CHECK( !wma_transform_get_status( &status ) && status.accepts_input, "expected accepts_input=1" );

            memset( &sample, 0, sizeof(sample) );
            sample.flags = WG_SAMPLE_FLAG_HAS_PTS | WG_SAMPLE_FLAG_HAS_DURATION |
                           (s.pkts[i].keyframe ? WG_SAMPLE_FLAG_SYNC_POINT : 0);
            sample.pts = s.pkts[i].pts_100ns;
            sample.duration = 333333;
            sample.size = sample.max_size = s.pkts[i].size;
            sample.data = (UINT64)(UINT_PTR)s.pkts[i].data;
            push.transform = create.transform;
            push.sample = &sample;
            push.result = E_FAIL;
            CHECK( !wma_transform_push_data( &push ) && push.result == S_OK,
                   "push #%u failed (hr=%#x)", i, (unsigned)push.result );
        }
        else
        {
            CHECK( !wma_transform_drain( &create.transform ), "drain failed" );
        }

        for (;;)
        {
            memset( &sample, 0, sizeof(sample) );
            sample.max_size = (UINT32)outbuf_size;
            sample.data = (UINT64)(UINT_PTR)outbuf;
            read.transform = create.transform;
            read.sample = &sample;
            read.result = E_FAIL;
            CHECK( !wma_transform_read_data( &read ), "read_data failed" );
            if (read.result == MF_E_TRANSFORM_NEED_MORE_INPUT) break;
            if (read.result == MF_E_TRANSFORM_STREAM_CHANGE)
            {
                saw_stream_change++;
                /* Two-phase get_output_type */
                memset( &gtype, 0, sizeof(gtype) );
                gtype.transform = create.transform;
                CHECK( wma_transform_get_output_type( &gtype ) == STATUS_BUFFER_TOO_SMALL, "expected BUFFER_TOO_SMALL" );
                CHECK( gtype.media_type.format_size == sizeof(MFVIDEOFORMAT), "unexpected format_size %u", gtype.media_type.format_size );
                gtype.media_type.u.video = &got_mf;
                CHECK( !wma_transform_get_output_type( &gtype ), "get_output_type failed" );
                /* 120 aligned to 16 (output_plane_align=15) -> 128, with MinimumDisplayAperture=160x120 */
                CHECK( got_mf.videoInfo.dwWidth == W && got_mf.videoInfo.dwHeight == ((H + 15) & ~15u),
                       "reported dims %ux%u != %ux%u", (unsigned)got_mf.videoInfo.dwWidth, (unsigned)got_mf.videoInfo.dwHeight, W, (H + 15) & ~15u );
                CHECK( got_mf.videoInfo.MinimumDisplayAperture.Area.cx == (LONG)W &&
                       got_mf.videoInfo.MinimumDisplayAperture.Area.cy == (LONG)H,
                       "aperture %ldx%ld != %ux%u",
                       (long)got_mf.videoInfo.MinimumDisplayAperture.Area.cx,
                       (long)got_mf.videoInfo.MinimumDisplayAperture.Area.cy, W, H );

                /* Set output type to the reported aligned dimensions and retry read_data (frame must NOT be dropped) */
                out_mf = make_video_fmt( got_mf.videoInfo.dwWidth, got_mf.videoInfo.dwHeight, out_guid );
                memset( &stype, 0, sizeof(stype) );
                stype.transform = create.transform;
                stype.media_type.major = madeira_MFMediaType_Video;
                stype.media_type.format_size = sizeof(out_mf);
                stype.media_type.u.video = &out_mf;
                CHECK( !wma_transform_set_output_type( &stype ), "set_output_type failed" );
                continue;
            }
            CHECK( read.result == S_OK && sample.size > 0, "read result %#x size %u", (unsigned)read.result, sample.size );
            CHECK( decoded < 6, "more than 6 frames decoded" );
            /* Verify center pixel luma (or RGB brightness) matches encoded frame */
            if (!is_bgra)
            {
                /* NV12 and I420 both start with W*H Y plane (160 is already 16-byte aligned) */
                int got_y = outbuf[(H / 2) * W + (W / 2)];
                int exp_y = luma[decoded];
                CHECK( abs( got_y - exp_y ) <= 12, "frame %u center Y=%d expected ~%d", decoded, got_y, exp_y );
            }
            else
            {
                /* BGRA: check that pixel brightness increases monotonically across frames */
                const uint8_t *px = outbuf + ((H / 2) * W + (W / 2)) * 4;
                int lum = (px[2] * 77 + px[1] * 150 + px[0] * 29) >> 8;
                int exp_approx = (int)((luma[decoded] - 16) * 1.164);
                CHECK( abs( lum - exp_approx ) <= 25, "frame %u center BGRA lum=%d expected ~%d", decoded, lum, exp_approx );
            }
            decoded++;
        }
    }

    CHECK( saw_stream_change == 1, "expected 1 stream change, got %d", saw_stream_change );
    CHECK( decoded == 6, "decoded %u frames, expected 6", decoded );

    /* Flush and re-decode the IDR frame */
    CHECK( !wma_transform_flush( &create.transform ), "flush failed" );
    memset( &sample, 0, sizeof(sample) );
    sample.flags = WG_SAMPLE_FLAG_HAS_PTS | WG_SAMPLE_FLAG_SYNC_POINT;
    sample.pts = 10000000;
    sample.size = sample.max_size = s.pkts[0].size;
    sample.data = (UINT64)(UINT_PTR)s.pkts[0].data;
    push.transform = create.transform;
    push.sample = &sample;
    CHECK( !wma_transform_push_data( &push ) && push.result == S_OK, "post-flush push failed" );
    CHECK( !wma_transform_drain( &create.transform ), "post-flush drain failed" );
    memset( &sample, 0, sizeof(sample) );
    sample.max_size = (UINT32)outbuf_size;
    sample.data = (UINT64)(UINT_PTR)outbuf;
    read.transform = create.transform;
    read.sample = &sample;
    CHECK( !wma_transform_read_data( &read ) && read.result == S_OK && sample.size > 0,
           "post-flush read failed (hr=%#x)", (unsigned)read.result );

    printf( "PASS %s: %u frames decoded (stream change verified + flush ok)\n", name, decoded );
done:
    if (create.transform) wma_transform_destroy( &create.transform );
    free( outbuf );
    test_enc_stream_free( &s );
    return 0;
}

static int test_aac_probe_and_decode( const char *name, int use_adts, int to_s16 )
{
    const uint32_t rate = 48000, channels = 2;
    struct enc_stream s = {0};
    struct { WAVEFORMATEX wfx; uint8_t extra[32]; } in_fmt;
    WAVEFORMATEXTENSIBLE out_fmt;
    struct wg_transform_create_params create = {0};
    struct wg_transform_push_data_params push;
    struct wg_transform_read_data_params read;
    struct wg_sample sample;
    uint8_t outbuf[16384], adts_pkt[4096 + 7];
    float *pcm = NULL;
    size_t frames = 0, cap = 0, i;
    double energy = 0, peak = 0;
    int crossings = 0;

    CHECK( test_encode_aac_tone( rate, channels, 0.6, 440.0, &s ) == 0, "AudioToolbox AAC encode failed" );

    memset( &in_fmt, 0, sizeof(in_fmt) );
    if (use_adts)
    {
        /* HEAACWAVEINFO: 12 bytes of payload header (wPayloadType=1 ADTS) + 0 bytes ASC */
        in_fmt.wfx.wFormatTag = WAVE_FORMAT_MPEG_HEAAC;
        in_fmt.wfx.nChannels = channels;
        in_fmt.wfx.nSamplesPerSec = rate;
        in_fmt.wfx.cbSize = 12;
        in_fmt.extra[0] = 1; /* wPayloadType = 1 (ADTS) */
    }
    else
    {
        in_fmt.wfx.wFormatTag = WAVE_FORMAT_RAW_AAC1;
        in_fmt.wfx.nChannels = channels;
        in_fmt.wfx.nSamplesPerSec = rate;
        in_fmt.wfx.cbSize = (WORD)s.asc_size;
        memcpy( in_fmt.extra, s.asc, s.asc_size );
    }

    memset( &out_fmt, 0, sizeof(out_fmt) );
    out_fmt.Format.wFormatTag = to_s16 ? WAVE_FORMAT_PCM : WAVE_FORMAT_IEEE_FLOAT;
    out_fmt.Format.nChannels = channels;
    out_fmt.Format.nSamplesPerSec = rate;
    out_fmt.Format.wBitsPerSample = to_s16 ? 16 : 32;
    out_fmt.Format.nBlockAlign = channels * (out_fmt.Format.wBitsPerSample / 8);
    out_fmt.Format.nAvgBytesPerSec = rate * out_fmt.Format.nBlockAlign;

    create.input_type.major = madeira_MFMediaType_Audio;
    create.input_type.format_size = sizeof(WAVEFORMATEX) + in_fmt.wfx.cbSize;
    create.input_type.u.audio = &in_fmt.wfx;
    create.output_type.major = madeira_MFMediaType_Audio;
    create.output_type.format_size = sizeof(WAVEFORMATEX);
    create.output_type.u.audio = &out_fmt.Format;

    CHECK( !wma_transform_create( &create ) && create.transform, "AAC create failed" );

    for (i = 0; i <= s.count; i++)
    {
        if (i < s.count)
        {
            const uint8_t *payload = s.pkts[i].data;
            uint32_t payload_len = s.pkts[i].size;
            if (use_adts)
            {
                uint32_t flen = payload_len + 7;
                /* 7-byte ADTS header: MPEG-4, AAC-LC (profile=1), 48kHz (fidx=3), stereo (ch=2) */
                adts_pkt[0] = 0xff;
                adts_pkt[1] = 0xf1;
                adts_pkt[2] = (uint8_t)((1 << 6) | (3 << 2) | (2 >> 2));
                adts_pkt[3] = (uint8_t)(((2 & 3) << 6) | ((flen >> 11) & 3));
                adts_pkt[4] = (uint8_t)((flen >> 3) & 0xff);
                adts_pkt[5] = (uint8_t)(((flen & 7) << 5) | 0x1f);
                adts_pkt[6] = 0xfc;
                memcpy( adts_pkt + 7, payload, payload_len );
                payload = adts_pkt;
                payload_len = flen;
            }
            memset( &sample, 0, sizeof(sample) );
            sample.flags = WG_SAMPLE_FLAG_HAS_PTS;
            sample.pts = s.pkts[i].pts_100ns;
            sample.size = sample.max_size = payload_len;
            sample.data = (UINT64)(UINT_PTR)payload;
            push.transform = create.transform;
            push.sample = &sample;
            CHECK( !wma_transform_push_data( &push ) && push.result == S_OK, "AAC push #%zu failed", i );
        }
        else
        {
            CHECK( !wma_transform_drain( &create.transform ), "AAC drain failed" );
        }

        for (;;)
        {
            memset( &sample, 0, sizeof(sample) );
            sample.max_size = sizeof(outbuf);
            sample.data = (UINT64)(UINT_PTR)outbuf;
            read.transform = create.transform;
            read.sample = &sample;
            CHECK( !wma_transform_read_data( &read ), "AAC read failed" );
            if (read.result == MF_E_TRANSFORM_NEED_MORE_INPUT) break;
            CHECK( read.result == S_OK && sample.size > 0, "AAC read hr=%#x size=%u", (unsigned)read.result, sample.size );
            {
                size_t n = sample.size / out_fmt.Format.nBlockAlign, k;
                if (frames + n > cap) { cap = (frames + n) * 2; pcm = realloc( pcm, cap * sizeof(float) ); }
                for (k = 0; k < n; k++)
                    pcm[frames + k] = to_s16 ? (((int16_t *)outbuf)[k * channels] / 32768.0f)
                                             : ((float *)outbuf)[k * channels];
                frames += n;
            }
        }
    }

    CHECK( frames >= rate / 4, "too few AAC frames: %zu", frames );
    {
        size_t a = frames / 4, b = frames - frames / 4;
        for (i = a; i < b; i++)
        {
            double v = pcm[i];
            energy += v * v;
            if (fabs( v ) > peak) peak = fabs( v );
            if (i > a && (pcm[i - 1] < 0) != (v < 0)) crossings++;
        }
        energy = sqrt( energy / (b - a) );
        double freq = crossings / 2.0 * rate / (b - a);
        CHECK( energy > 0.2, "silent AAC output: rms %.4f peak %.4f", energy, peak );
        CHECK( peak < 1.0, "AAC peak %.3f too high", peak );
        CHECK( fabs( freq - 440.0 ) < 15.0, "AAC fundamental %.1f Hz, expected 440", freq );
        printf( "PASS %s: %zu frames, rms %.3f, peak %.3f, %.1f Hz\n", name, frames, energy, peak, freq );
    }

done:
    if (create.transform) wma_transform_destroy( &create.transform );
    free( pcm );
    test_enc_stream_free( &s );
    return 0;
}

static int test_h264_baseline_immediate_output( void )
{
    const char *name = "h264 baseline (profile_idc=66) immediate NV12 output without low_latency";
    static const uint8_t luma[2] = { 70, 175 };
    const uint32_t W = 160, H = 120, AH = 128;
    struct enc_stream s = {0}, s_main = {0};
    MFVIDEOFORMAT in_mf, out_mf;
    struct wg_transform_create_params create = {0}, create_main = {0};
    struct wg_transform_push_data_params push;
    struct wg_transform_read_data_params read;
    struct wg_sample sample;
    uint8_t *outbuf = NULL;
    size_t outbuf_size = W * AH * 2 + 4096;
    uint32_t i;

    CHECK( test_encode_h264_ex( W, H, 2, luma, 128, 128, 1, 0, &s ) == 0,
           "VideoToolbox Baseline H.264 encode failed" );
    CHECK( s.sps_profile_idc == 66, "expected Baseline profile_idc=66, got %u", s.sps_profile_idc );

    in_mf = make_video_fmt( W, H, &MFVideoFormat_H264 );
    out_mf = make_video_fmt( W, AH, &MFVideoFormat_NV12 );
    create.input_type.major = madeira_MFMediaType_Video;
    create.input_type.format_size = sizeof(in_mf);
    create.input_type.u.video = &in_mf;
    create.output_type.major = madeira_MFMediaType_Video;
    create.output_type.format_size = sizeof(out_mf);
    create.output_type.u.video = &out_mf;
    create.attrs.output_plane_align = 15;
    create.attrs.low_latency = FALSE;
    create.attrs.allow_format_change = FALSE;
    create.attrs.preserve_timestamps = TRUE;

    CHECK( !wma_transform_create( &create ) && create.transform, "Baseline H264 create failed" );
    outbuf = malloc( outbuf_size );

    /* Push only 2 frames (below MADEIRA_H264_REORDER_DEPTH=4) without low_latency
     * and without draining; each frame must emit immediately. */
    for (i = 0; i < 2; i++)
    {
        memset( &sample, 0, sizeof(sample) );
        sample.flags = WG_SAMPLE_FLAG_HAS_PTS | WG_SAMPLE_FLAG_HAS_DURATION |
                       (s.pkts[i].keyframe ? WG_SAMPLE_FLAG_SYNC_POINT : 0);
        sample.pts = s.pkts[i].pts_100ns;
        sample.duration = 333333;
        sample.size = sample.max_size = s.pkts[i].size;
        sample.data = (UINT64)(UINT_PTR)s.pkts[i].data;
        push.transform = create.transform;
        push.sample = &sample;
        push.result = E_FAIL;
        CHECK( !wma_transform_push_data( &push ) && push.result == S_OK,
               "Baseline push #%u failed (hr=%#x)", i, (unsigned)push.result );

        memset( &sample, 0, sizeof(sample) );
        sample.max_size = (UINT32)outbuf_size;
        sample.data = (UINT64)(UINT_PTR)outbuf;
        read.transform = create.transform;
        read.sample = &sample;
        read.result = E_FAIL;
        CHECK( !wma_transform_read_data( &read ), "Baseline read #%u failed", i );
        CHECK( read.result == S_OK && sample.size > 0,
               "Baseline frame #%u stalled without drain (hr=%#x, size=%u)",
               i, (unsigned)read.result, sample.size );
        {
            int got_y = outbuf[(H / 2) * W + (W / 2)];
            CHECK( abs( got_y - (int)luma[i] ) <= 12,
                   "Baseline frame %u center Y=%d expected ~%u", i, got_y, luma[i] );
        }
    }

    /* Verify Main profile (profile_idc=77) without low_latency still holds
     * frame 0 behind the 4-frame reorder depth until drain. */
    CHECK( test_encode_h264_ex( W, H, 2, luma, 128, 128, 2, 0, &s_main ) == 0,
           "VideoToolbox Main H.264 encode failed" );
    CHECK( s_main.sps_profile_idc == 77, "expected Main profile_idc=77, got %u", s_main.sps_profile_idc );
    create_main = create;
    create_main.transform = 0;
    CHECK( !wma_transform_create( &create_main ) && create_main.transform, "Main H264 create failed" );
    memset( &sample, 0, sizeof(sample) );
    sample.flags = WG_SAMPLE_FLAG_HAS_PTS | WG_SAMPLE_FLAG_SYNC_POINT;
    sample.pts = s_main.pkts[0].pts_100ns;
    sample.size = sample.max_size = s_main.pkts[0].size;
    sample.data = (UINT64)(UINT_PTR)s_main.pkts[0].data;
    push.transform = create_main.transform;
    push.sample = &sample;
    push.result = E_FAIL;
    CHECK( !wma_transform_push_data( &push ) && push.result == S_OK, "Main push #0 failed" );
    memset( &sample, 0, sizeof(sample) );
    sample.max_size = (UINT32)outbuf_size;
    sample.data = (UINT64)(UINT_PTR)outbuf;
    read.transform = create_main.transform;
    read.sample = &sample;
    read.result = E_FAIL;
    CHECK( !wma_transform_read_data( &read ) && read.result == MF_E_TRANSFORM_NEED_MORE_INPUT,
           "Main profile frame 0 should buffer behind reorder depth 4 (got hr=%#x)",
           (unsigned)read.result );

    printf( "PASS %s (2/2 Baseline frames emitted immediately; Main profile buffered)\n", name );
done:
    if (create.transform) wma_transform_destroy( &create.transform );
    if (create_main.transform) wma_transform_destroy( &create_main.transform );
    free( outbuf );
    test_enc_stream_free( &s );
    test_enc_stream_free( &s_main );
    return 0;
}

static int test_h264_avcc_inband_sps_pps( void )
{
    const char *name = "h264 AVCC in-band SPS+PPS without sequence header -> NV12";
    static const uint8_t luma[2] = { 80, 180 };
    const uint32_t W = 160, H = 120, AH = 128;
    struct enc_stream s = {0};
    MFVIDEOFORMAT in_mf, out_mf;
    struct wg_transform_create_params create = {0}, create_split = {0};
    struct wg_transform_push_data_params push;
    struct wg_transform_read_data_params read;
    struct wg_sample sample;
    uint8_t *outbuf = NULL;
    size_t outbuf_size = W * AH * 2 + 4096;
    size_t pos = 0, ps_prefix_len = 0;
    uint32_t i;
    int saw_sps = 0, saw_pps = 0, saw_idr = 0;

    /* Encode 4-byte length-prefixed AVCC packets carrying in-band SPS(7)+PPS(8)+IDR(5). */
    CHECK( test_encode_h264_ex( W, H, 2, luma, 128, 128, 1, 1, &s ) == 0,
           "VideoToolbox AVCC H.264 encode failed" );
    CHECK( s.pkts[0].size >= 12, "AVCC packet 0 too small (%u)", s.pkts[0].size );
    CHECK( !(s.pkts[0].data[0] == 0 && s.pkts[0].data[1] == 0 &&
             (s.pkts[0].data[2] == 1 || (s.pkts[0].data[2] == 0 && s.pkts[0].data[3] == 1))),
           "AVCC packet 0 unexpectedly starts with Annex-B start code" );

    /* Walk packet 0 to confirm 4-byte AVCC SPS + PPS + IDR framing and locate split point. */
    while (pos + 4 <= s.pkts[0].size)
    {
        uint32_t nlen = ((uint32_t)s.pkts[0].data[pos] << 24) |
                        ((uint32_t)s.pkts[0].data[pos + 1] << 16) |
                        ((uint32_t)s.pkts[0].data[pos + 2] << 8) |
                        (uint32_t)s.pkts[0].data[pos + 3];
        uint8_t ntype;
        CHECK( nlen > 0 && pos + 4 + nlen <= s.pkts[0].size, "malformed AVCC fixture" );
        ntype = s.pkts[0].data[pos + 4] & 0x1f;
        if (ntype == 7) saw_sps = 1;
        else if (ntype == 8) saw_pps = 1;
        else if (ntype == 5)
        {
            if (!ps_prefix_len) ps_prefix_len = pos;
            saw_idr = 1;
        }
        pos += 4 + nlen;
    }
    CHECK( pos == s.pkts[0].size && saw_sps && saw_pps && saw_idr && ps_prefix_len > 0,
           "AVCC fixture missing SPS/PPS/IDR (sps=%d pps=%d idr=%d)", saw_sps, saw_pps, saw_idr );

    /* Create transform with NO MF_MT_MPEG_SEQUENCE_HEADER (format_size == sizeof(MFVIDEOFORMAT)). */
    in_mf = make_video_fmt( W, H, &MFVideoFormat_H264 );
    out_mf = make_video_fmt( W, AH, &MFVideoFormat_NV12 );
    create.input_type.major = madeira_MFMediaType_Video;
    create.input_type.format_size = sizeof(in_mf);
    create.input_type.u.video = &in_mf;
    create.output_type.major = madeira_MFMediaType_Video;
    create.output_type.format_size = sizeof(out_mf);
    create.output_type.u.video = &out_mf;
    create.attrs.output_plane_align = 15;
    create.attrs.low_latency = FALSE;
    create.attrs.allow_format_change = FALSE;
    create.attrs.preserve_timestamps = TRUE;

    CHECK( !wma_transform_create( &create ) && create.transform, "AVCC H264 create failed" );
    outbuf = malloc( outbuf_size );

    for (i = 0; i < 2; i++)
    {
        memset( &sample, 0, sizeof(sample) );
        sample.flags = WG_SAMPLE_FLAG_HAS_PTS | WG_SAMPLE_FLAG_HAS_DURATION |
                       (s.pkts[i].keyframe ? WG_SAMPLE_FLAG_SYNC_POINT : 0);
        sample.pts = s.pkts[i].pts_100ns;
        sample.duration = 333333;
        sample.size = sample.max_size = s.pkts[i].size;
        sample.data = (UINT64)(UINT_PTR)s.pkts[i].data;
        push.transform = create.transform;
        push.sample = &sample;
        push.result = E_FAIL;
        CHECK( !wma_transform_push_data( &push ) && push.result == S_OK,
               "AVCC push #%u failed (hr=%#x)", i, (unsigned)push.result );

        memset( &sample, 0, sizeof(sample) );
        sample.max_size = (UINT32)outbuf_size;
        sample.data = (UINT64)(UINT_PTR)outbuf;
        read.transform = create.transform;
        read.sample = &sample;
        read.result = E_FAIL;
        CHECK( !wma_transform_read_data( &read ), "AVCC read #%u failed", i );
        CHECK( read.result == S_OK && sample.size > 0,
               "AVCC frame #%u not decoded (hr=%#x, size=%u)", i, (unsigned)read.result, sample.size );
        {
            int got_y = outbuf[(H / 2) * W + (W / 2)];
            CHECK( abs( got_y - (int)luma[i] ) <= 12,
                   "AVCC frame %u center Y=%d expected ~%u", i, got_y, luma[i] );
        }
    }

    /* Also verify split AVCC delivery: packet A = SPS+PPS only, packet B = IDR only. */
    create_split = create;
    create_split.transform = 0;
    CHECK( !wma_transform_create( &create_split ) && create_split.transform, "split AVCC create failed" );

    memset( &sample, 0, sizeof(sample) );
    sample.size = sample.max_size = (UINT32)ps_prefix_len;
    sample.data = (UINT64)(UINT_PTR)s.pkts[0].data;
    push.transform = create_split.transform;
    push.sample = &sample;
    push.result = E_FAIL;
    CHECK( !wma_transform_push_data( &push ) && push.result == S_OK, "split AVCC SPS+PPS push failed" );

    memset( &sample, 0, sizeof(sample) );
    sample.flags = WG_SAMPLE_FLAG_HAS_PTS | WG_SAMPLE_FLAG_SYNC_POINT;
    sample.pts = s.pkts[0].pts_100ns;
    sample.size = sample.max_size = (UINT32)(s.pkts[0].size - ps_prefix_len);
    sample.data = (UINT64)(UINT_PTR)(s.pkts[0].data + ps_prefix_len);
    push.transform = create_split.transform;
    push.sample = &sample;
    push.result = E_FAIL;
    CHECK( !wma_transform_push_data( &push ) && push.result == S_OK, "split AVCC IDR push failed" );

    memset( &sample, 0, sizeof(sample) );
    sample.max_size = (UINT32)outbuf_size;
    sample.data = (UINT64)(UINT_PTR)outbuf;
    read.transform = create_split.transform;
    read.sample = &sample;
    read.result = E_FAIL;
    CHECK( !wma_transform_read_data( &read ) && read.result == S_OK && sample.size > 0,
           "split AVCC IDR read failed (hr=%#x, size=%u)", (unsigned)read.result, sample.size );
    {
        int got_y = outbuf[(H / 2) * W + (W / 2)];
        CHECK( abs( got_y - (int)luma[0] ) <= 12,
               "split AVCC IDR center Y=%d expected ~%u", got_y, luma[0] );
    }

    printf( "PASS %s (combined + split AVCC decoded to NV12)\n", name );
done:
    if (create.transform) wma_transform_destroy( &create.transform );
    if (create_split.transform) wma_transform_destroy( &create_split.transform );
    free( outbuf );
    test_enc_stream_free( &s );
    return 0;
}

int main( void )
{
    test_h264_probe_and_refusals();
    test_h264_decode_fmt( "h264 annex-b -> NV12", &MFVideoFormat_NV12, 0 );
    test_h264_decode_fmt( "h264 annex-b -> I420", &MFVideoFormat_I420, 0 );
    test_h264_decode_fmt( "h264 annex-b -> BGRA", &MFVideoFormat_ARGB32, 1 );
    test_h264_baseline_immediate_output();
    test_h264_avcc_inband_sps_pps();
    test_aac_probe_and_decode( "aac raw + ASC -> float32", 0, 0 );
    test_aac_probe_and_decode( "aac raw + ASC -> s16", 0, 1 );
    test_aac_probe_and_decode( "aac ADTS (no ASC) -> float32", 1, 0 );
    printf( "%s: %d failure(s)\n", failures ? "FAIL" : "PASS", failures );
    return failures ? 1 : 0;
}
"""

with tempfile.TemporaryDirectory() as tmp:
    tmp_p = Path(tmp)
    enc_c = tmp_p / "apple_enc.c"
    enc_c.write_text(apple_enc_c)
    har_c = tmp_p / "xform_host.c"
    har_c.write_text(harness_c)
    apple_o = tmp_p / "wg_parser_apple_ios.o"
    enc_o = tmp_p / "apple_enc.o"
    exe = tmp_p / "xform_host"

    cc = os.environ.get("CC", "cc")
    san = "-fsanitize=address,undefined"
    if sys.platform == "darwin":
        p_c = tmp_p / "asan_probe.c"; p_c.write_text("int main(void){return 0;}\n")
        p_exe = tmp_p / "asan_probe"
        pr = subprocess.run([cc, "-fsanitize=address", str(p_c), "-o", str(p_exe)], capture_output=True)
        if pr.returncode != 0 or subprocess.run([str(p_exe)], capture_output=True).returncode != 0:
            san = "-fsanitize=undefined"
    common = [cc, "-O1", "-g", san, "-fno-sanitize-recover=undefined"]

    # 1. Compile production Apple backend TU (Wine-free)
    r = subprocess.run(common + ["-I" + str(ntdll_unix), "-c", str(ntdll_unix / "wg_parser_apple_ios.c"), "-o", str(apple_o)],
                       capture_output=True, text=True)
    if r.returncode:
        print(r.stdout[-4000:], r.stderr[-4000:])
        sys.exit("FAIL: wg_parser_apple_ios.c did not compile")

    # 2. Compile test Apple encoder helper TU (Wine-free)
    r = subprocess.run(common + ["-c", str(enc_c), "-o", str(enc_o)], capture_output=True, text=True)
    if r.returncode:
        print(r.stdout[-4000:], r.stderr[-4000:])
        sys.exit("FAIL: apple_enc.c did not compile")

    # 3. Compile winegstreamer_unixlib_ios.c harness and link with Apple frameworks + host FFmpeg
    cmd = common + [
        "-fno-strict-aliasing", "-Wno-int-conversion", "-Wno-implicit-function-declaration",
        "-include", str(wine_build / "include/config.h"),
        "-I" + str(ntdll_unix), "-I" + str(wine / "dlls/winegstreamer"),
        "-I" + str(wine_build / "include"), "-I" + str(wine / "include"), "-I" + str(inc),
        "-D__WINESRC__", "-D_NTSYSTEM_", "-D_ACRTIMP=", "-DWINBASEAPI=", "-DWINE_UNIX_LIB",
        str(har_c), str(apple_o), str(enc_o), "-o", str(exe),
        str(lib / "libavformat.a"), str(lib / "libavcodec.a"), str(lib / "libswresample.a"), str(lib / "libavutil.a"),
        "-framework", "VideoToolbox", "-framework", "CoreMedia", "-framework", "CoreVideo",
        "-framework", "AudioToolbox", "-framework", "CoreFoundation",
        "-lm", "-lpthread",
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        print(r.stdout[-6000:], r.stderr[-6000:])
        sys.exit("FAIL: harness did not compile")

    env = dict(os.environ, ASAN_OPTIONS="detect_leaks=0")
    env.pop("MADEIRA_WG_VIDEO", None)
    r = subprocess.run([str(exe)], env=env, capture_output=True, text=True)
    sys.stdout.write(r.stdout)
    if r.returncode:
        sys.stderr.write(r.stderr[-6000:])
        sys.exit("FAIL: H.264/AAC wg_transform host test")
