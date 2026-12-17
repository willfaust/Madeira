/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright 2026 mugnimaestra
 * Madeira Converter Exception: see LICENSE-EXCEPTION.md
 *
 * H.264 (VideoToolbox) and AAC (AudioToolbox) wg_transform decoders.
 *                                                        (MADEIRA, 2026-12-10)
 *
 * #included by winegstreamer_unixlib_ios.c (after wg_parser_av_ios.c and the
 * Wine headers).  Provides the unix side of:
 *   - CLSID_CMSH264DecoderMFT (msmpeg2vdec.dll -> CLSID_wg_h264_decoder)
 *   - CLSID_CMSAACDecMFT      (msauddecmft.dll -> CLSID_wg_aac_decoder)
 *
 * Unreal Engine 5's ElectraPlayer demuxes MP4/ISOBMFF itself and instantiates
 * Microsoft's H.264 (and AAC) Media Foundation Transforms directly rather than
 * using MF's source resolver / wg_parser.  Both MFTs forward to winegstreamer's
 * wg_transform; reusing mav_apple_video_backend (VideoToolbox) and
 * mav_apple_audio_backend (AudioToolbox) from wg_parser_apple_ios.c keeps all
 * Apple media framework calls in that single Wine-free translation unit.
 */

#define MADEIRA_WG_H264_TRANSFORM_MAGIC 0x48323634  /* 'H264' */
#define MADEIRA_WG_AAC_TRANSFORM_MAGIC  0x41414344  /* 'AACD' */

#define MADEIRA_H264_MAX_PS         8
#define MADEIRA_H264_QUEUE_CAP      16
#define MADEIRA_H264_REORDER_DEPTH  4
#define MADEIRA_WG_XFORM_MAX_LOGS   128

static const GUID madeira_MFMediaType_Video =
    { 0x73646976, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 } };

static const GUID madeira_MFVideoFormat_H264_ES =
    { 0x3f40f4f0, 0x5622, 0x4ff8, { 0xb6, 0xd8, 0xa1, 0x7a, 0x58, 0x4b, 0xee, 0x5e } };

#ifndef WAVE_FORMAT_RAW_AAC1
#define WAVE_FORMAT_RAW_AAC1        0x00ff
#endif
#ifndef WAVE_FORMAT_MPEG_ADTS_AAC
#define WAVE_FORMAT_MPEG_ADTS_AAC   0x1600
#endif
#ifndef WAVE_FORMAT_MPEG_HEAAC
#define WAVE_FORMAT_MPEG_HEAAC      0x1610
#endif

/* Backends used by wg_transform; default to the Apple platform decoders on
 * Darwin, overridable by host unit tests. */
#ifdef __APPLE__
static const struct mav_video_backend *wg_xform_vbackend = &mav_apple_video_backend;
static const struct mav_audio_backend *wg_xform_abackend = &mav_apple_audio_backend;
#else
static const struct mav_video_backend *wg_xform_vbackend;
static const struct mav_audio_backend *wg_xform_abackend;
#endif

static unsigned int wg_xform_log_count;

#define WG_XFORM_LOG( fmt, ... )                                                          \
    do {                                                                                  \
        unsigned int _n = __atomic_add_fetch( &wg_xform_log_count, 1, __ATOMIC_RELAXED ); \
        if (_n <= MADEIRA_WG_XFORM_MAX_LOGS)                                              \
            dprintf( 2, "[wg-transform] " fmt, ## __VA_ARGS__ );                          \
        else if (_n == MADEIRA_WG_XFORM_MAX_LOGS + 1)                                     \
            dprintf( 2, "[wg-transform] further lines suppressed after %u "               \
                        "(MADEIRA_DIAG=1 removes the cap)\n",                             \
                     (unsigned int)MADEIRA_WG_XFORM_MAX_LOGS );                           \
        else if (wma_diag_on())                                                           \
            dprintf( 2, "[wg-transform] " fmt, ## __VA_ARGS__ );                          \
    } while (0)

static BOOL wg_xform_video_enabled( void )
{
    const char *v = getenv( "MADEIRA_WG_VIDEO" );
    return !(v && v[0] == '0' && !v[1]);
}

/***********************************************************************
 *           H.264 video transform (VideoToolbox)
 */
struct h264_ps
{
    uint8_t *data;
    uint32_t size;
};

struct h264_qframe
{
    void *frame;
    INT64 pts;
    UINT64 duration;
    BOOL has_pts;
    BOOL has_duration;
    BOOL sync_point;
    BOOL discontinuity;
};

struct h264_transform
{
    UINT32 magic;
    pthread_mutex_t lock;

    const struct mav_video_backend *backend;
    void *dec;

    struct wg_transform_attrs attrs;
    MFVIDEOFORMAT out_mf;
    enum mav_pixel_format out_pix_fmt;
    GUID out_subtype;
    uint32_t out_width;
    uint32_t out_height;
    uint32_t stream_width;
    uint32_t stream_height;
    uint32_t decoded_width;
    uint32_t decoded_height;
    BOOL format_confirmed;
    BOOL bt709;

    /* Annex-B parameter sets (SPS/PPS) and optional raw avcC extradata */
    struct h264_ps sps[MADEIRA_H264_MAX_PS];
    uint32_t sps_count;
    struct h264_ps pps[MADEIRA_H264_MAX_PS];
    uint32_t pps_count;
    BOOL ps_dirty;
    uint8_t *raw_avcc;
    uint32_t raw_avcc_size;
    BOOL raw_avcc_used;
    uint32_t nal_len_size;

    /* Reusable scratch buffer for Annex-B -> 4-byte AVCC conversion */
    uint8_t *avcc_buf;
    size_t avcc_cap;

    /* Decoded picture reorder queue */
    struct h264_qframe queue[MADEIRA_H264_QUEUE_CAP];
    uint32_t queue_len;
    BOOL draining;
    BOOL pending_discontinuity;

    /* Metadata of the decode() call currently in progress */
    BOOL in_has_pts;
    BOOL in_has_duration;
    BOOL in_sync_point;
    UINT64 in_duration;

    uint32_t push_count;
    uint32_t decoded_count;
    uint32_t fail_count;
};

static const MFVIDEOFORMAT *video_format( const struct wg_media_type *type )
{
    if (!IsEqualGUID( &type->major, &madeira_MFMediaType_Video )) return NULL;
    if (!type->u.video || type->format_size < sizeof(MFVIDEOFORMAT)) return NULL;
    return type->u.video;
}

static BOOL is_h264_subtype( const GUID *guid )
{
    UINT tag;

    if (IsEqualGUID( guid, &madeira_MFVideoFormat_H264_ES )) return TRUE;
    if (madeira_subtype_tag( guid, &tag ) && tag == MAKEFOURCC('H','2','6','4')) return TRUE;
    return FALSE;
}

static enum mav_pixel_format pix_fmt_from_subtype( const GUID *guid )
{
    UINT tag;

    if (!madeira_subtype_tag( guid, &tag )) return MAV_PIX_UNKNOWN;
    switch (tag)
    {
    case MAKEFOURCC('N','V','1','2'): return MAV_PIX_NV12;
    case MAKEFOURCC('I','4','2','0'):
    case MAKEFOURCC('I','Y','U','V'): return MAV_PIX_I420;
    case MAKEFOURCC('Y','V','1','2'): return MAV_PIX_YV12;
    case MAKEFOURCC('Y','U','Y','2'): return MAV_PIX_YUY2;
    case 22: /* D3DFMT_X8R8G8B8 / MFVideoFormat_RGB32 */  return MAV_PIX_BGRx;
    case 21: /* D3DFMT_A8R8G8B8 / MFVideoFormat_ARGB32 */ return MAV_PIX_BGRA;
    case 32: /* D3DFMT_A8B8G8R8 / MFVideoFormat_ABGR32 */ return MAV_PIX_RGBA;
    default: return MAV_PIX_UNKNOWN;
    }
}

static void h264_free_ps( struct h264_ps *arr, uint32_t *count )
{
    uint32_t i;

    for (i = 0; i < *count; i++)
    {
        free( arr[i].data );
        arr[i].data = NULL;
        arr[i].size = 0;
    }
    *count = 0;
}

static BOOL h264_store_ps( struct h264_ps *arr, uint32_t *count, const uint8_t *nal, uint32_t len, BOOL *changed )
{
    uint32_t i;
    uint8_t *copy;

    if (!len) return TRUE;
    for (i = 0; i < *count; i++)
    {
        if (arr[i].size == len && !memcmp( arr[i].data, nal, len ))
            return TRUE;
    }
    /* Replace all existing sets when full or when the primary set changes so
     * mid-stream resolution switches do not accumulate stale parameter sets. */
    if (*count >= MADEIRA_H264_MAX_PS) h264_free_ps( arr, count );
    if (!(copy = malloc( len ))) return FALSE;
    memcpy( copy, nal, len );
    arr[*count].data = copy;
    arr[*count].size = len;
    (*count)++;
    *changed = TRUE;
    return TRUE;
}

/* Find the next Annex-B start code (00 00 01 or 00 00 00 01) starting at or
 * after `pos`.  Returns 1 if found, setting *sc_pos (start of zero prefix)
 * and *nal_pos (first byte after the 0x01). */
static int h264_find_start_code( const uint8_t *buf, size_t size, size_t pos,
                                 size_t *sc_pos, size_t *nal_pos )
{
    size_t i;

    for (i = pos; i + 3 <= size; i++)
    {
        if (buf[i] == 0 && buf[i + 1] == 0)
        {
            if (buf[i + 2] == 1)
            {
                *sc_pos = i;
                *nal_pos = i + 3;
                return 1;
            }
            if (i + 4 <= size && buf[i + 2] == 0 && buf[i + 3] == 1)
            {
                *sc_pos = i;
                *nal_pos = i + 4;
                return 1;
            }
        }
    }
    return 0;
}

static BOOL h264_append_avcc_nal( struct h264_transform *t, size_t *used, const uint8_t *nal, uint32_t len )
{
    size_t need = *used + 4 + len;

    if (!buffer_reserve( &t->avcc_buf, &t->avcc_cap, need )) return FALSE;
    t->avcc_buf[*used + 0] = (uint8_t)(len >> 24);
    t->avcc_buf[*used + 1] = (uint8_t)(len >> 16);
    t->avcc_buf[*used + 2] = (uint8_t)(len >> 8);
    t->avcc_buf[*used + 3] = (uint8_t)(len);
    memcpy( t->avcc_buf + *used + 4, nal, len );
    *used = need;
    return TRUE;
}

static BOOL h264_ingest_extradata( struct h264_transform *t, const uint8_t *data, uint32_t size )
{
    size_t sc, nal_pos;

    if (!data || !size) return TRUE;
    if (h264_find_start_code( data, size, 0, &sc, &nal_pos ))
    {
        /* Annex-B sequence header (MF_MT_MPEG_SEQUENCE_HEADER) */
        size_t pos = nal_pos;
        while (pos < size)
        {
            size_t next_sc, next_nal, nal_end;
            uint8_t nal_type;

            if (h264_find_start_code( data, size, pos, &next_sc, &next_nal ))
                nal_end = next_sc;
            else
            {
                nal_end = size;
                next_nal = size;
            }
            while (nal_end > pos && data[nal_end - 1] == 0) nal_end--;
            if (nal_end > pos)
            {
                nal_type = data[pos] & 0x1f;
                if (nal_type == 7)
                {
                    if (!h264_store_ps( t->sps, &t->sps_count, data + pos, (uint32_t)(nal_end - pos), &t->ps_dirty ))
                        return FALSE;
                }
                else if (nal_type == 8)
                {
                    if (!h264_store_ps( t->pps, &t->pps_count, data + pos, (uint32_t)(nal_end - pos), &t->ps_dirty ))
                        return FALSE;
                }
            }
            pos = next_nal;
        }
        return TRUE;
    }

    /* Otherwise check for raw ISO/IEC 14496-15 avcC configuration record. */
    if (size >= 7 && data[0] == 1)
    {
        uint32_t nls = (data[4] & 3) + 1;
        uint32_t pos = 6, num_sps = data[5] & 0x1f, i;

        t->nal_len_size = (nls == 1 || nls == 2 || nls == 4) ? nls : 4;
        free( t->raw_avcc );
        if (!(t->raw_avcc = malloc( size ))) return FALSE;
        memcpy( t->raw_avcc, data, size );
        t->raw_avcc_size = size;
        t->raw_avcc_used = FALSE;

        for (i = 0; i < num_sps && pos + 2 <= size; i++)
        {
            uint32_t len = ((uint32_t)data[pos] << 8) | data[pos + 1];
            pos += 2;
            if (!len || len > size - pos) { pos = size; break; }
            if (!h264_store_ps( t->sps, &t->sps_count, data + pos, len, &t->ps_dirty ))
                return FALSE;
            pos += len;
        }
        if (pos < size)
        {
            uint32_t num_pps = data[pos++];
            for (i = 0; i < num_pps && pos + 2 <= size; i++)
            {
                uint32_t len = ((uint32_t)data[pos] << 8) | data[pos + 1];
                pos += 2;
                if (!len || len > size - pos) break;
                if (!h264_store_ps( t->pps, &t->pps_count, data + pos, len, &t->ps_dirty ))
                    return FALSE;
                pos += len;
            }
        }
    }
    return TRUE;
}

static BOOL h264_is_avcc_packet( const uint8_t *buf, size_t size, uint32_t nal_len_size )
{
    size_t pos = 0;
    uint32_t nal_count = 0;

    if (!nal_len_size || nal_len_size > 4 || size <= nal_len_size) return FALSE;
    while (pos < size)
    {
        uint32_t nal_len = 0, k;

        if (size - pos < nal_len_size) return FALSE;
        for (k = 0; k < nal_len_size; k++)
            nal_len = (nal_len << 8) | buf[pos + k];
        pos += nal_len_size;
        if (!nal_len || nal_len > size - pos) return FALSE;
        if (buf[pos] & 0x80) return FALSE; /* H.264 NAL forbidden_zero_bit must be 0 */
        pos += nal_len;
        nal_count++;
    }
    return nal_count > 0 && pos == size;
}

static uint32_t h264_reorder_depth( const struct h264_transform *t )
{
    uint8_t profile_idc = 0;

    if (t->attrs.low_latency)
        return 1;
    if (t->sps_count && t->sps[0].size >= 2)
        profile_idc = t->sps[0].data[1];
    else if (t->raw_avcc && t->raw_avcc_size >= 2)
        profile_idc = t->raw_avcc[1];
    /* ITU-T H.264 Table A-1: Baseline / Constrained Baseline (profile_idc 66)
     * forbids B-frames, so frames are already in display order and can emit
     * immediately without stalling behind MADEIRA_H264_REORDER_DEPTH. */
    if (profile_idc == 66)
        return 1;
    return MADEIRA_H264_REORDER_DEPTH;
}

static uint8_t *h264_build_avcc( const struct h264_transform *t, uint32_t *out_size )
{
    size_t total = 7;
    uint32_t i;
    uint8_t *buf, *p;

    if (!t->sps_count || !t->pps_count || t->sps[0].size < 4) return NULL;
    for (i = 0; i < t->sps_count; i++) total += 2 + t->sps[i].size;
    for (i = 0; i < t->pps_count; i++) total += 2 + t->pps[i].size;
    if (!(buf = malloc( total ))) return NULL;
    p = buf;
    *p++ = 1;
    *p++ = t->sps[0].data[1];
    *p++ = t->sps[0].data[2];
    *p++ = t->sps[0].data[3];
    *p++ = 0xff; /* 4-byte NAL length prefix */
    *p++ = (uint8_t)(0xe0 | (t->sps_count & 0x1f));
    for (i = 0; i < t->sps_count; i++)
    {
        *p++ = (uint8_t)(t->sps[i].size >> 8);
        *p++ = (uint8_t)(t->sps[i].size & 0xff);
        memcpy( p, t->sps[i].data, t->sps[i].size );
        p += t->sps[i].size;
    }
    *p++ = (uint8_t)(t->pps_count & 0xff);
    for (i = 0; i < t->pps_count; i++)
    {
        *p++ = (uint8_t)(t->pps[i].size >> 8);
        *p++ = (uint8_t)(t->pps[i].size & 0xff);
        memcpy( p, t->pps[i].data, t->pps[i].size );
        p += t->pps[i].size;
    }
    *out_size = (uint32_t)(p - buf);
    return buf;
}

static BOOL h264_ensure_decoder( struct h264_transform *t )
{
    char why[256] = "";
    const uint8_t *avcc = NULL;
    uint8_t *built = NULL;
    uint32_t avcc_size = 0;

    if (t->dec && !t->ps_dirty) return TRUE;

    if (t->sps_count && t->pps_count)
    {
        if (!(built = h264_build_avcc( t, &avcc_size ))) return FALSE;
        avcc = built;
    }
    else if (t->raw_avcc && t->raw_avcc_size && !t->raw_avcc_used)
    {
        avcc = t->raw_avcc;
        avcc_size = t->raw_avcc_size;
        t->raw_avcc_used = TRUE;
    }
    else
    {
        return FALSE;
    }

    if (t->dec)
    {
        t->backend->close( t->dec );
        t->dec = NULL;
    }

    t->dec = t->backend->open( MAV_BACKEND_H264, avcc, avcc_size, t->out_width, t->out_height,
                               why, sizeof(why) );
    free( built );
    if (!t->dec)
    {
        WG_XFORM_LOG( "h264 backend %s open failed: %s\n", t->backend->name, why );
        return FALSE;
    }
    t->ps_dirty = FALSE;
    WG_XFORM_LOG( "h264 decoder opened on %s (sps=%u pps=%u out=%ux%u %s)\n",
                  t->backend->name, t->sps_count, t->pps_count,
                  t->out_width, t->out_height, mav_pix_name( t->out_pix_fmt ) );
    return TRUE;
}

static void h264_emit_frame( void *ctx, void *frame, int64_t pts, int64_t duration )
{
    struct h264_transform *t = ctx;
    struct h264_qframe *q;

    if (t->queue_len >= MADEIRA_H264_QUEUE_CAP)
    {
        /* Drop oldest if caller ignored MF_E_NOTACCEPTING */
        t->backend->release( t->queue[0].frame );
        memmove( &t->queue[0], &t->queue[1], (t->queue_len - 1) * sizeof(t->queue[0]) );
        t->queue_len--;
    }

    q = &t->queue[t->queue_len++];
    memset( q, 0, sizeof(*q) );
    q->frame = frame;
    if (pts != INT64_MIN)
    {
        q->pts = pts;
        q->has_pts = TRUE;
    }
    if (duration != INT64_MIN)
    {
        q->duration = (UINT64)duration;
        q->has_duration = TRUE;
    }
    else if (t->in_has_duration)
    {
        q->duration = t->in_duration;
        q->has_duration = TRUE;
    }
    q->sync_point = t->in_sync_point;
    if (t->pending_discontinuity)
    {
        q->discontinuity = TRUE;
        t->pending_discontinuity = FALSE;
    }
    t->decoded_count++;
}

static void h264_clear_queue( struct h264_transform *t )
{
    uint32_t i;

    for (i = 0; i < t->queue_len; i++)
        t->backend->release( t->queue[i].frame );
    t->queue_len = 0;
}

static uint32_t h264_pick_next_index( const struct h264_transform *t )
{
    uint32_t i, best = 0;

    for (i = 1; i < t->queue_len; i++)
    {
        if (t->queue[i].has_pts && (!t->queue[best].has_pts || t->queue[i].pts < t->queue[best].pts))
            best = i;
    }
    return best;
}

static NTSTATUS h264_transform_create( struct wg_transform_create_params *params )
{
    const MFVIDEOFORMAT *in = video_format( &params->input_type );
    const MFVIDEOFORMAT *out = video_format( &params->output_type );
    const struct mav_video_backend *backend = wg_xform_vbackend;
    enum mav_pixel_format pix_fmt;
    struct h264_transform *t;

    if (!in || !out) return STATUS_NOT_SUPPORTED;
    if (!is_h264_subtype( &in->guidFormat )) return STATUS_NOT_SUPPORTED;
    if (!wg_xform_video_enabled()) return STATUS_NOT_SUPPORTED;
    if (!backend || !backend->supports || !backend->open || !backend->decode ||
        !backend->map || !backend->unmap || !backend->release || !backend->close ||
        !backend->supports( MAV_BACKEND_H264 ))
        return STATUS_NOT_SUPPORTED;

    pix_fmt = pix_fmt_from_subtype( &out->guidFormat );
    if (pix_fmt == MAV_PIX_UNKNOWN)
    {
        WG_XFORM_LOG( "h264: refusing unsupported output video subtype\n" );
        return STATUS_NOT_SUPPORTED;
    }

    if (!(t = calloc( 1, sizeof(*t) ))) return STATUS_NO_MEMORY;
    pthread_mutex_init( &t->lock, NULL );
    t->magic = MADEIRA_WG_H264_TRANSFORM_MAGIC;
    t->backend = backend;
    t->attrs = params->attrs;
    t->out_mf = *out;
    t->out_mf.dwSize = sizeof(MFVIDEOFORMAT);
    t->out_pix_fmt = pix_fmt;
    t->out_subtype = out->guidFormat;
    t->out_width = out->videoInfo.dwWidth;
    t->out_height = out->videoInfo.dwHeight;
    t->stream_width = t->out_width;
    t->stream_height = t->out_height;
    t->bt709 = (t->out_height == 0 || t->out_height >= 720);
    t->nal_len_size = 4;

    if (!t->out_mf.videoInfo.FramesPerSecond.Denominator && in->videoInfo.FramesPerSecond.Denominator)
        t->out_mf.videoInfo.FramesPerSecond = in->videoInfo.FramesPerSecond;
    if (!t->out_mf.videoInfo.PixelAspectRatio.Denominator && in->videoInfo.PixelAspectRatio.Denominator)
        t->out_mf.videoInfo.PixelAspectRatio = in->videoInfo.PixelAspectRatio;

    if (params->input_type.format_size > sizeof(MFVIDEOFORMAT))
    {
        if (!h264_ingest_extradata( t, (const uint8_t *)(in + 1),
                                    params->input_type.format_size - (uint32_t)sizeof(MFVIDEOFORMAT) ))
        {
            pthread_mutex_destroy( &t->lock );
            free( t );
            return STATUS_NO_MEMORY;
        }
    }

    /* Open immediately only if parameter sets were already supplied; otherwise
     * open lazily on the first in-band SPS/PPS (check_video_transform_support
     * probes with an empty MFVIDEOFORMAT). */
    if ((t->sps_count && t->pps_count) || t->raw_avcc)
        h264_ensure_decoder( t );

    params->transform = (wg_transform_t)(UINT_PTR)t;
    WG_XFORM_LOG( "h264 transform created (%ux%u -> %ux%u %s, align=%u low_latency=%d allow_fc=%d, %p)\n",
                  (unsigned)in->videoInfo.dwWidth, (unsigned)in->videoInfo.dwHeight,
                  (unsigned)t->out_width, (unsigned)t->out_height, mav_pix_name( pix_fmt ),
                  (unsigned)t->attrs.output_plane_align, (int)t->attrs.low_latency,
                  (int)t->attrs.allow_format_change, t );
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_destroy( struct h264_transform *t )
{
    pthread_mutex_lock( &t->lock );
    t->magic = 0;
    h264_clear_queue( t );
    if (t->dec) t->backend->close( t->dec );
    h264_free_ps( t->sps, &t->sps_count );
    h264_free_ps( t->pps, &t->pps_count );
    free( t->raw_avcc );
    free( t->avcc_buf );
    pthread_mutex_unlock( &t->lock );
    pthread_mutex_destroy( &t->lock );
    free( t );
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_push_data( struct h264_transform *t, struct wg_sample *sample,
                                          const void *data, HRESULT *result )
{
    const uint8_t *bytes = data;
    size_t avcc_used = 0, sc = 0, nal_pos = 0;
    uint32_t nal_len_size;
    BOOL is_annexb = FALSE, has_vcl = FALSE, is_idr = FALSE;
    int err;

    if (sample->size && !data) return STATUS_INVALID_PARAMETER;

    pthread_mutex_lock( &t->lock );
    if (t->queue_len >= MADEIRA_H264_QUEUE_CAP)
    {
        *result = MF_E_NOTACCEPTING;
        pthread_mutex_unlock( &t->lock );
        return STATUS_SUCCESS;
    }

    t->draining = FALSE;
    t->push_count++;
    if (sample->flags & WG_SAMPLE_FLAG_DISCONTINUITY) t->pending_discontinuity = TRUE;

    if (!sample->size)
    {
        pthread_mutex_unlock( &t->lock );
        *result = S_OK;
        return STATUS_SUCCESS;
    }

    nal_len_size = t->nal_len_size ? t->nal_len_size : 4;
    if (sample->size >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1)
    {
        is_annexb = TRUE;
        sc = 0;
        nal_pos = 4;
    }
    else if (h264_is_avcc_packet( bytes, sample->size, nal_len_size ))
    {
        is_annexb = FALSE;
    }
    else if (h264_find_start_code( bytes, sample->size, 0, &sc, &nal_pos ))
    {
        is_annexb = TRUE;
    }

    if (is_annexb)
    {
        /* Annex-B byte-stream (standard MF H.264 MFT input) */
        size_t pos = nal_pos;
        while (pos < sample->size)
        {
            size_t next_sc, next_nal, nal_end;
            uint8_t nal_type;

            if (h264_find_start_code( bytes, sample->size, pos, &next_sc, &next_nal ))
                nal_end = next_sc;
            else
            {
                nal_end = sample->size;
                next_nal = sample->size;
            }
            while (nal_end > pos && bytes[nal_end - 1] == 0) nal_end--;
            if (nal_end > pos)
            {
                uint32_t nal_len = (uint32_t)(nal_end - pos);
                nal_type = bytes[pos] & 0x1f;
                if (nal_type == 7)
                {
                    if (!h264_store_ps( t->sps, &t->sps_count, bytes + pos, nal_len, &t->ps_dirty ))
                    {
                        pthread_mutex_unlock( &t->lock );
                        return STATUS_NO_MEMORY;
                    }
                }
                else if (nal_type == 8)
                {
                    if (!h264_store_ps( t->pps, &t->pps_count, bytes + pos, nal_len, &t->ps_dirty ))
                    {
                        pthread_mutex_unlock( &t->lock );
                        return STATUS_NO_MEMORY;
                    }
                }
                else if (nal_type == 9 || nal_type == 12)
                {
                    /* AUD / filler: skip */
                }
                else
                {
                    if (nal_type >= 1 && nal_type <= 5) has_vcl = TRUE;
                    if (nal_type == 5) is_idr = TRUE;
                    if (!h264_append_avcc_nal( t, &avcc_used, bytes + pos, nal_len ))
                    {
                        pthread_mutex_unlock( &t->lock );
                        return STATUS_NO_MEMORY;
                    }
                }
            }
            pos = next_nal;
        }
    }
    else if (sample->size > nal_len_size)
    {
        /* Length-prefixed AVCC packet (4-byte default, or avcC lengthSizeMinusOne + 1) */
        size_t pos = 0;
        while (pos + nal_len_size <= sample->size)
        {
            uint32_t nal_len = 0, k;
            uint8_t nal_type;

            for (k = 0; k < nal_len_size; k++)
                nal_len = (nal_len << 8) | bytes[pos + k];
            pos += nal_len_size;
            if (!nal_len || nal_len > sample->size - pos) break;
            nal_type = bytes[pos] & 0x1f;
            if (nal_type == 7)
            {
                if (!h264_store_ps( t->sps, &t->sps_count, bytes + pos, nal_len, &t->ps_dirty ))
                {
                    pthread_mutex_unlock( &t->lock );
                    return STATUS_NO_MEMORY;
                }
            }
            else if (nal_type == 8)
            {
                if (!h264_store_ps( t->pps, &t->pps_count, bytes + pos, nal_len, &t->ps_dirty ))
                {
                    pthread_mutex_unlock( &t->lock );
                    return STATUS_NO_MEMORY;
                }
            }
            else if (nal_type == 9 || nal_type == 12)
            {
                /* AUD / filler: skip */
            }
            else
            {
                if (nal_type >= 1 && nal_type <= 5) has_vcl = TRUE;
                if (nal_type == 5) is_idr = TRUE;
                if (!h264_append_avcc_nal( t, &avcc_used, bytes + pos, nal_len ))
                {
                    pthread_mutex_unlock( &t->lock );
                    return STATUS_NO_MEMORY;
                }
            }
            pos += nal_len;
        }
    }

    if (!has_vcl || !avcc_used)
    {
        /* SPS/PPS-only sample: parameter sets stored, nothing to decode yet. */
        pthread_mutex_unlock( &t->lock );
        *result = S_OK;
        return STATUS_SUCCESS;
    }

    if (!h264_ensure_decoder( t ))
    {
        /* Waiting for SPS+PPS before first picture can be decoded. */
        pthread_mutex_unlock( &t->lock );
        *result = S_OK;
        return STATUS_SUCCESS;
    }

    t->in_has_pts = !!(sample->flags & WG_SAMPLE_FLAG_HAS_PTS);
    t->in_has_duration = !!(sample->flags & WG_SAMPLE_FLAG_HAS_DURATION);
    t->in_duration = sample->duration;
    t->in_sync_point = is_idr || !!(sample->flags & WG_SAMPLE_FLAG_SYNC_POINT);

    err = t->backend->decode( t->dec, t->avcc_buf, (uint32_t)avcc_used,
                              t->in_has_pts ? sample->pts : INT64_MIN,
                              t->in_has_duration ? (int64_t)sample->duration : INT64_MIN,
                              is_idr, h264_emit_frame, t );
    if (err < 0)
    {
        t->fail_count++;
        if (t->fail_count <= 8)
            WG_XFORM_LOG( "h264 decode failed (%d) on push #%u (%zu bytes)\n",
                          err, t->push_count, avcc_used );
    }

    pthread_mutex_unlock( &t->lock );
    *result = S_OK;
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_read_data( struct h264_transform *t, struct wg_sample *sample,
                                          void *data, HRESULT *result )
{
    uint32_t depth, idx, align, aligned_w, aligned_h;
    struct h264_qframe *q;
    struct mav_vplanes planes;
    struct mav_layout layout;

    if (sample->max_size && !data) return STATUS_INVALID_PARAMETER;

    pthread_mutex_lock( &t->lock );
    depth = h264_reorder_depth( t );
    if (!t->queue_len || (!t->draining && t->queue_len < depth))
    {
        sample->size = 0;
        pthread_mutex_unlock( &t->lock );
        *result = MF_E_TRANSFORM_NEED_MORE_INPUT;
        return STATUS_SUCCESS;
    }

    idx = h264_pick_next_index( t );
    q = &t->queue[idx];
    if (t->backend->map( q->frame, &planes ) < 0)
    {
        t->backend->release( q->frame );
        if (idx + 1 < t->queue_len)
            memmove( &t->queue[idx], &t->queue[idx + 1], (t->queue_len - 1 - idx) * sizeof(t->queue[0]) );
        t->queue_len--;
        sample->size = 0;
        pthread_mutex_unlock( &t->lock );
        *result = MF_E_TRANSFORM_NEED_MORE_INPUT;
        return STATUS_SUCCESS;
    }

    t->decoded_width = planes.width;
    t->decoded_height = planes.height;
    t->bt709 = (planes.height >= 720);

    align = t->attrs.output_plane_align;
    aligned_w = align ? ((planes.width + align) & ~align) : planes.width;
    aligned_h = align ? ((planes.height + align) & ~align) : planes.height;

    if (t->attrs.allow_format_change &&
        (aligned_w != t->out_width || aligned_h != t->out_height) &&
        (!t->format_confirmed || aligned_w != t->stream_width || aligned_h != t->stream_height))
    {
        t->backend->unmap( q->frame );
        t->out_mf.dwSize = sizeof(MFVIDEOFORMAT);
        t->out_mf.guidFormat = t->out_subtype;
        t->out_mf.videoInfo.dwWidth = aligned_w;
        t->out_mf.videoInfo.dwHeight = aligned_h;
        memset( &t->out_mf.videoInfo.MinimumDisplayAperture, 0,
                sizeof(t->out_mf.videoInfo.MinimumDisplayAperture) );
        if (aligned_w != planes.width || aligned_h != planes.height)
        {
            t->out_mf.videoInfo.MinimumDisplayAperture.Area.cx = (LONG)planes.width;
            t->out_mf.videoInfo.MinimumDisplayAperture.Area.cy = (LONG)planes.height;
        }
        t->out_mf.videoInfo.GeometricAperture = t->out_mf.videoInfo.MinimumDisplayAperture;
        t->out_mf.videoInfo.PanScanAperture = t->out_mf.videoInfo.MinimumDisplayAperture;
        t->stream_width = aligned_w;
        t->stream_height = aligned_h;
        t->format_confirmed = TRUE;
        sample->size = 0;
        pthread_mutex_unlock( &t->lock );
        WG_XFORM_LOG( "h264 stream format change: decoded=%ux%u aligned=%ux%u (was %ux%u)\n",
                      planes.width, planes.height, aligned_w, aligned_h, t->out_width, t->out_height );
        *result = MF_E_TRANSFORM_STREAM_CHANGE;
        return STATUS_SUCCESS;
    }

    if (!t->out_width || !t->out_height)
    {
        t->out_width = aligned_w;
        t->out_height = aligned_h;
    }

    if (!mav_video_layout( t->out_pix_fmt, t->out_width, t->out_height, &layout ))
    {
        t->backend->unmap( q->frame );
        pthread_mutex_unlock( &t->lock );
        *result = E_FAIL;
        return STATUS_SUCCESS;
    }

    if (sample->max_size < layout.size)
    {
        t->backend->unmap( q->frame );
        sample->size = (UINT32)layout.size;
        pthread_mutex_unlock( &t->lock );
        *result = MF_E_BUFFERTOOSMALL;
        return STATUS_SUCCESS;
    }

    {
        uint32_t copy_w = planes.width < t->out_width ? planes.width : t->out_width;
        uint32_t copy_h = planes.height < t->out_height ? planes.height : t->out_height;
        if (copy_w < t->out_width || copy_h < t->out_height)
            memset( data, 0, layout.size );
        mav_convert_planes( t->out_pix_fmt, copy_w, (int32_t)copy_h, t->bt709,
                            &planes, data, &layout );
    }
    t->backend->unmap( q->frame );

    sample->size = (UINT32)layout.size;
    sample->stride = layout.stride[0];
    sample->flags &= ~(WG_SAMPLE_FLAG_INCOMPLETE | WG_SAMPLE_FLAG_HAS_PTS |
                       WG_SAMPLE_FLAG_HAS_DURATION | WG_SAMPLE_FLAG_SYNC_POINT |
                       WG_SAMPLE_FLAG_DISCONTINUITY | WG_SAMPLE_FLAG_PRESERVE_TIMESTAMPS);
    if (q->sync_point) sample->flags |= WG_SAMPLE_FLAG_SYNC_POINT;
    if (q->discontinuity) sample->flags |= WG_SAMPLE_FLAG_DISCONTINUITY;
    if (q->has_pts)
    {
        sample->flags |= WG_SAMPLE_FLAG_HAS_PTS;
        sample->pts = q->pts;
        if (t->attrs.preserve_timestamps) sample->flags |= WG_SAMPLE_FLAG_PRESERVE_TIMESTAMPS;
    }
    if (q->has_duration)
    {
        sample->flags |= WG_SAMPLE_FLAG_HAS_DURATION;
        sample->duration = q->duration;
    }

    t->backend->release( q->frame );
    if (idx + 1 < t->queue_len)
        memmove( &t->queue[idx], &t->queue[idx + 1], (t->queue_len - 1 - idx) * sizeof(t->queue[0]) );
    t->queue_len--;

    pthread_mutex_unlock( &t->lock );
    *result = S_OK;
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_get_output_type( struct h264_transform *t, struct wg_media_type *type )
{
    UINT32 size = (UINT32)sizeof(MFVIDEOFORMAT);

    pthread_mutex_lock( &t->lock );
    type->major = madeira_MFMediaType_Video;
    if (!type->u.format || type->format_size < size)
    {
        type->format_size = size;
        pthread_mutex_unlock( &t->lock );
        return STATUS_BUFFER_TOO_SMALL;
    }
    memcpy( type->u.format, &t->out_mf, size );
    type->format_size = size;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_set_output_type( struct h264_transform *t, const struct wg_media_type *type )
{
    const MFVIDEOFORMAT *out = video_format( type );
    enum mav_pixel_format pix_fmt;

    if (!out) return STATUS_NOT_SUPPORTED;
    pix_fmt = pix_fmt_from_subtype( &out->guidFormat );
    if (pix_fmt == MAV_PIX_UNKNOWN) return STATUS_NOT_SUPPORTED;

    pthread_mutex_lock( &t->lock );
    t->out_pix_fmt = pix_fmt;
    t->out_subtype = out->guidFormat;
    t->out_mf = *out;
    t->out_mf.dwSize = sizeof(MFVIDEOFORMAT);
    t->out_width = out->videoInfo.dwWidth;
    t->out_height = out->videoInfo.dwHeight;
    t->stream_width = t->out_width;
    t->stream_height = t->out_height;
    t->format_confirmed = TRUE;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_get_status( struct h264_transform *t, UINT32 *accepts_input )
{
    pthread_mutex_lock( &t->lock );
    *accepts_input = (t->queue_len < MADEIRA_H264_QUEUE_CAP);
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_drain( struct h264_transform *t )
{
    pthread_mutex_lock( &t->lock );
    t->draining = TRUE;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS h264_transform_flush( struct h264_transform *t )
{
    pthread_mutex_lock( &t->lock );
    h264_clear_queue( t );
    if (t->dec && t->backend->flush) t->backend->flush( t->dec );
    t->draining = FALSE;
    t->pending_discontinuity = TRUE;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

/***********************************************************************
 *           AAC audio transform (AudioToolbox)
 */
struct aac_transform
{
    UINT32 magic;
    pthread_mutex_t lock;

    const struct mav_audio_backend *backend;
    void *dec;

    uint32_t payload_type;
    uint8_t asc[64];
    uint32_t asc_size;
    uint32_t in_rate;
    uint32_t in_channels;
    uint32_t dec_rate;
    uint32_t dec_channels;

    enum AVSampleFormat out_sample_fmt;
    AVChannelLayout out_layout;
    uint32_t out_channels;
    uint32_t out_frame_size;

    BYTE *out_format;
    UINT32 out_format_size;

    SwrContext *swr;
    float *decode_tmp;

    BYTE *pcm_buf;
    size_t pcm_cap, pcm_pos, pcm_len;

    INT64 pts;
    BOOL have_pts;
    BOOL draining;
    BOOL discontinuity;
    uint32_t push_count;
    uint32_t fail_count;
};

static BOOL is_aac_tag( UINT tag )
{
    return tag == WAVE_FORMAT_MPEG_HEAAC || tag == WAVE_FORMAT_RAW_AAC1 || tag == WAVE_FORMAT_MPEG_ADTS_AAC;
}

static int aac_freq_index( uint32_t rate )
{
    static const uint32_t rates[13] =
        { 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };
    int i;

    for (i = 0; i < 13; i++)
        if (rates[i] == rate) return i;
    return 3; /* 48000 Hz fallback */
}

static void aac_synth_asc( uint8_t asc[2], uint32_t object_type, uint32_t freq_idx, uint32_t chan_cfg )
{
    if (!object_type || object_type > 31) object_type = 2; /* AAC-LC */
    if (freq_idx > 12) freq_idx = 3;
    if (chan_cfg == 8) chan_cfg = 7;
    if (chan_cfg > 7) chan_cfg = 2;
    asc[0] = (uint8_t)((object_type << 3) | ((freq_idx >> 1) & 0x07));
    asc[1] = (uint8_t)(((freq_idx & 1) << 7) | ((chan_cfg & 0x0f) << 3));
}

static BOOL aac_ensure_decoder( struct aac_transform *t, const uint8_t *asc_override, uint32_t asc_override_len )
{
    char why[256] = "";
    uint8_t synth[2];
    const uint8_t *asc;
    uint32_t asc_len, rate, ch;

    if (t->dec) return TRUE;

    if (asc_override && asc_override_len >= 2)
    {
        asc = asc_override;
        asc_len = asc_override_len;
    }
    else if (t->asc_size >= 2)
    {
        asc = t->asc;
        asc_len = t->asc_size;
    }
    else
    {
        aac_synth_asc( synth, 2, (uint32_t)aac_freq_index( t->in_rate ? t->in_rate : 48000 ),
                       t->in_channels ? t->in_channels : 2 );
        asc = synth;
        asc_len = 2;
    }

    rate = t->in_rate ? t->in_rate : 48000;
    ch = t->in_channels ? t->in_channels : 2;
    t->dec = t->backend->open( MAV_BACKEND_AAC, asc, asc_len, &rate, &ch, why, sizeof(why) );
    if (!t->dec)
    {
        WG_XFORM_LOG( "aac backend %s open failed: %s\n", t->backend->name, why );
        return FALSE;
    }
    t->dec_rate = rate;
    t->dec_channels = ch;
    WG_XFORM_LOG( "aac decoder opened on %s (%uHz %uch -> %s %uch)\n",
                  t->backend->name, t->dec_rate, t->dec_channels,
                  t->out_sample_fmt == AV_SAMPLE_FMT_FLT ? "float32" : "s16", t->out_channels );
    return TRUE;
}

static NTSTATUS aac_append_pcm( struct aac_transform *t, const float *in_pcm, int frames )
{
    size_t out_bytes;

    if (frames <= 0) return STATUS_SUCCESS;

    if (t->out_channels == t->dec_channels)
    {
        out_bytes = (size_t)frames * t->out_frame_size;
        if (!buffer_reserve( &t->pcm_buf, &t->pcm_cap, t->pcm_len + out_bytes ))
            return STATUS_NO_MEMORY;
        if (t->out_sample_fmt == AV_SAMPLE_FMT_FLT)
        {
            memcpy( t->pcm_buf + t->pcm_len, in_pcm, out_bytes );
        }
        else
        {
            int16_t *dst = (int16_t *)(t->pcm_buf + t->pcm_len);
            size_t samples = (size_t)frames * t->out_channels, i;
            for (i = 0; i < samples; i++)
            {
                float v = in_pcm[i];
                if (v > 1.0f) v = 1.0f;
                else if (v < -1.0f) v = -1.0f;
                dst[i] = (int16_t)(v >= 0.0f ? v * 32767.0f + 0.5f : v * 32768.0f - 0.5f);
            }
        }
        t->pcm_len += out_bytes;
        return STATUS_SUCCESS;
    }

    if (!t->swr)
    {
        AVChannelLayout in_layout = {0};
        av_channel_layout_default( &in_layout, t->dec_channels );
        if (swr_alloc_set_opts2( &t->swr, &t->out_layout, t->out_sample_fmt, t->dec_rate,
                                 &in_layout, AV_SAMPLE_FMT_FLT, t->dec_rate, 0, NULL ) < 0 ||
            swr_init( t->swr ) < 0)
        {
            av_channel_layout_uninit( &in_layout );
            swr_free( &t->swr );
            return STATUS_NO_MEMORY;
        }
        av_channel_layout_uninit( &in_layout );
    }

    out_bytes = (size_t)frames * t->out_frame_size;
    if (!buffer_reserve( &t->pcm_buf, &t->pcm_cap, t->pcm_len + out_bytes ))
        return STATUS_NO_MEMORY;
    {
        uint8_t *dst_planes[1] = { t->pcm_buf + t->pcm_len };
        const uint8_t *src_planes[1] = { (const uint8_t *)in_pcm };
        int got = swr_convert( t->swr, dst_planes, frames, src_planes, frames );
        if (got > 0) t->pcm_len += (size_t)got * t->out_frame_size;
    }
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_create( struct wg_transform_create_params *params )
{
    const WAVEFORMATEX *in = audio_format( &params->input_type );
    const WAVEFORMATEX *out = audio_format( &params->output_type );
    const struct mav_audio_backend *backend = wg_xform_abackend;
    struct aac_transform *t;
    UINT in_tag, out_tag;

    if (!in || !out) return STATUS_NOT_SUPPORTED;
    in_tag = format_tag( in, params->input_type.format_size );
    out_tag = format_tag( out, params->output_type.format_size );
    if (!is_aac_tag( in_tag )) return STATUS_NOT_SUPPORTED;
    if (out_tag != WAVE_FORMAT_PCM && out_tag != WAVE_FORMAT_IEEE_FLOAT) return STATUS_NOT_SUPPORTED;
    if (out_tag == WAVE_FORMAT_PCM && out->wBitsPerSample != 16) return STATUS_NOT_SUPPORTED;
    if (out_tag == WAVE_FORMAT_IEEE_FLOAT && out->wBitsPerSample != 32) return STATUS_NOT_SUPPORTED;
    if (!out->nChannels || !out->nSamplesPerSec) return STATUS_INVALID_PARAMETER;
    if (!backend || !backend->supports || !backend->open || !backend->decode || !backend->close ||
        !backend->supports( MAV_BACKEND_AAC ))
        return STATUS_NOT_SUPPORTED;

    if (!(t = calloc( 1, sizeof(*t) ))) return STATUS_NO_MEMORY;
    pthread_mutex_init( &t->lock, NULL );
    t->magic = MADEIRA_WG_AAC_TRANSFORM_MAGIC;
    t->backend = backend;
    t->in_rate = in->nSamplesPerSec;
    t->in_channels = in->nChannels;
    t->dec_rate = out->nSamplesPerSec;
    t->dec_channels = out->nChannels;
    t->out_channels = out->nChannels;
    t->out_sample_fmt = (out_tag == WAVE_FORMAT_IEEE_FLOAT) ? AV_SAMPLE_FMT_FLT : AV_SAMPLE_FMT_S16;
    t->out_frame_size = out->nChannels * (out->wBitsPerSample / 8);
    layout_from_mask( &t->out_layout, channel_mask( out, params->output_type.format_size ), out->nChannels );

    t->out_format_size = params->output_type.format_size;
    if (!(t->out_format = malloc( t->out_format_size )) ||
        !(t->decode_tmp = malloc( (size_t)MAV_AUDIO_BACKEND_MAX_FRAMES * 8 * sizeof(float) )))
    {
        free( t->out_format );
        free( t->decode_tmp );
        av_channel_layout_uninit( &t->out_layout );
        pthread_mutex_destroy( &t->lock );
        free( t );
        return STATUS_NO_MEMORY;
    }
    memcpy( t->out_format, out, t->out_format_size );

    if (in_tag == WAVE_FORMAT_MPEG_HEAAC && params->input_type.format_size >= sizeof(HEAACWAVEINFO))
    {
        const HEAACWAVEINFO *heaac = (const HEAACWAVEINFO *)in;
        t->payload_type = heaac->wPayloadType;
        if (params->input_type.format_size > sizeof(HEAACWAVEINFO))
        {
            uint32_t asc_len = params->input_type.format_size - (uint32_t)sizeof(HEAACWAVEINFO);
            if (asc_len > sizeof(t->asc)) asc_len = sizeof(t->asc);
            memcpy( t->asc, (const uint8_t *)in + sizeof(HEAACWAVEINFO), asc_len );
            t->asc_size = asc_len;
        }
    }
    else if (in_tag == WAVE_FORMAT_RAW_AAC1)
    {
        t->payload_type = 0;
        if (params->input_type.format_size > sizeof(WAVEFORMATEX) && in->cbSize)
        {
            uint32_t asc_len = in->cbSize;
            uint32_t avail = params->input_type.format_size - (uint32_t)sizeof(WAVEFORMATEX);
            if (asc_len > avail) asc_len = avail;
            if (asc_len > sizeof(t->asc)) asc_len = sizeof(t->asc);
            memcpy( t->asc, (const uint8_t *)in + sizeof(WAVEFORMATEX), asc_len );
            t->asc_size = asc_len;
        }
    }
    else if (in_tag == WAVE_FORMAT_MPEG_ADTS_AAC)
    {
        t->payload_type = 1;
    }

    /* Open eagerly when AudioSpecificConfig was provided; defer when absent
     * (check_audio_transform_support passes an empty HEAACWAVEINFO, and ADTS
     * carries its config in each frame header). */
    if (t->asc_size >= 2 && !aac_ensure_decoder( t, NULL, 0 ))
    {
        free( t->out_format );
        free( t->decode_tmp );
        av_channel_layout_uninit( &t->out_layout );
        pthread_mutex_destroy( &t->lock );
        free( t );
        return STATUS_NOT_SUPPORTED;
    }

    params->transform = (wg_transform_t)(UINT_PTR)t;
    WG_XFORM_LOG( "aac transform created tag=%#x payload=%u asc=%u %uHz %uch -> %s %uHz %uch (%p)\n",
                  in_tag, t->payload_type, t->asc_size, t->in_rate, t->in_channels,
                  t->out_sample_fmt == AV_SAMPLE_FMT_FLT ? "float32" : "s16",
                  (unsigned)out->nSamplesPerSec, t->out_channels, t );
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_destroy( struct aac_transform *t )
{
    pthread_mutex_lock( &t->lock );
    t->magic = 0;
    if (t->dec) t->backend->close( t->dec );
    if (t->swr) swr_free( &t->swr );
    av_channel_layout_uninit( &t->out_layout );
    free( t->out_format );
    free( t->decode_tmp );
    free( t->pcm_buf );
    pthread_mutex_unlock( &t->lock );
    pthread_mutex_destroy( &t->lock );
    free( t );
    return STATUS_SUCCESS;
}

static void aac_pcm_compact( struct aac_transform *t )
{
    if (!t->pcm_pos) return;
    if (t->pcm_pos < t->pcm_len)
        memmove( t->pcm_buf, t->pcm_buf + t->pcm_pos, t->pcm_len - t->pcm_pos );
    t->pcm_len -= t->pcm_pos;
    t->pcm_pos = 0;
}

static NTSTATUS aac_transform_push_data( struct aac_transform *t, struct wg_sample *sample,
                                         const void *data, HRESULT *result )
{
    const uint8_t *bytes = data;
    NTSTATUS status = STATUS_SUCCESS;
    BOOL is_adts;

    if (sample->size && !data) return STATUS_INVALID_PARAMETER;

    pthread_mutex_lock( &t->lock );
    if (t->pcm_len > t->pcm_pos)
    {
        *result = MF_E_NOTACCEPTING;
        pthread_mutex_unlock( &t->lock );
        return STATUS_SUCCESS;
    }

    t->push_count++;
    if (!t->have_pts && (sample->flags & WG_SAMPLE_FLAG_HAS_PTS))
    {
        t->pts = sample->pts;
        t->have_pts = TRUE;
    }
    if (sample->flags & WG_SAMPLE_FLAG_DISCONTINUITY) t->discontinuity = TRUE;
    t->draining = FALSE;
    aac_pcm_compact( t );

    if (!sample->size)
    {
        pthread_mutex_unlock( &t->lock );
        *result = S_OK;
        return STATUS_SUCCESS;
    }

    is_adts = (t->payload_type == 1) ||
              (!t->dec && !t->asc_size && sample->size >= 7 && bytes[0] == 0xff && (bytes[1] & 0xf0) == 0xf0);

    if (is_adts)
    {
        size_t pos = 0;
        while (pos + 7 <= sample->size)
        {
            uint32_t frame_len, hdr_len;
            if (bytes[pos] != 0xff || (bytes[pos + 1] & 0xf0) != 0xf0) break;
            hdr_len = (bytes[pos + 1] & 1) ? 7 : 9;
            frame_len = ((uint32_t)(bytes[pos + 3] & 3) << 11) |
                        ((uint32_t)bytes[pos + 4] << 3) |
                        ((uint32_t)(bytes[pos + 5] >> 5) & 7);
            if (frame_len <= hdr_len || pos + frame_len > sample->size) break;
            if (!t->dec)
            {
                uint8_t asc[2];
                uint32_t obj = ((bytes[pos + 2] >> 6) & 3) + 1;
                uint32_t fidx = (bytes[pos + 2] >> 2) & 0x0f;
                uint32_t ccfg = ((uint32_t)(bytes[pos + 2] & 1) << 2) | ((bytes[pos + 3] >> 6) & 3);
                aac_synth_asc( asc, obj, fidx, ccfg );
                if (!aac_ensure_decoder( t, asc, 2 )) break;
            }
            {
                int frames = t->backend->decode( t->dec, bytes + pos + hdr_len, frame_len - hdr_len,
                                                 t->decode_tmp, MAV_AUDIO_BACKEND_MAX_FRAMES );
                if (frames > 0)
                {
                    status = aac_append_pcm( t, t->decode_tmp, frames );
                    if (status) break;
                }
                else if (frames < 0)
                {
                    t->fail_count++;
                }
            }
            pos += frame_len;
        }
    }
    else
    {
        if (aac_ensure_decoder( t, NULL, 0 ))
        {
            int frames = t->backend->decode( t->dec, bytes, sample->size,
                                             t->decode_tmp, MAV_AUDIO_BACKEND_MAX_FRAMES );
            if (frames > 0)
                status = aac_append_pcm( t, t->decode_tmp, frames );
            else if (frames < 0)
            {
                t->fail_count++;
                if (t->fail_count <= 8)
                    WG_XFORM_LOG( "aac decode failed (%d) on push #%u (%u bytes)\n",
                                  frames, t->push_count, (unsigned)sample->size );
            }
        }
    }

    pthread_mutex_unlock( &t->lock );
    *result = status ? E_FAIL : S_OK;
    return status ? status : STATUS_SUCCESS;
}

static NTSTATUS aac_transform_read_data( struct aac_transform *t, struct wg_sample *sample,
                                         void *data, HRESULT *result )
{
    size_t avail, copy, frames;

    if (sample->max_size && !data) return STATUS_INVALID_PARAMETER;

    pthread_mutex_lock( &t->lock );
    avail = t->pcm_len - t->pcm_pos;
    if (!avail)
    {
        sample->size = 0;
        pthread_mutex_unlock( &t->lock );
        *result = MF_E_TRANSFORM_NEED_MORE_INPUT;
        return STATUS_SUCCESS;
    }

    copy = avail < sample->max_size ? avail : sample->max_size;
    copy -= copy % t->out_frame_size;
    if (!copy)
    {
        sample->size = 0;
        pthread_mutex_unlock( &t->lock );
        *result = MF_E_TRANSFORM_NEED_MORE_INPUT;
        return STATUS_SUCCESS;
    }

    memcpy( data, t->pcm_buf + t->pcm_pos, copy );
    sample->size = (UINT32)copy;
    frames = copy / t->out_frame_size;

    sample->flags &= ~(WG_SAMPLE_FLAG_INCOMPLETE | WG_SAMPLE_FLAG_HAS_PTS |
                       WG_SAMPLE_FLAG_HAS_DURATION | WG_SAMPLE_FLAG_DISCONTINUITY);
    sample->flags |= WG_SAMPLE_FLAG_SYNC_POINT;
    if (t->have_pts)
    {
        sample->flags |= WG_SAMPLE_FLAG_HAS_PTS;
        sample->pts = t->pts;
    }
    sample->flags |= WG_SAMPLE_FLAG_HAS_DURATION;
    sample->duration = t->dec_rate ? ((UINT64)frames * 10000000 / t->dec_rate) : 0;
    t->pts += (INT64)sample->duration;
    if (t->discontinuity)
    {
        sample->flags |= WG_SAMPLE_FLAG_DISCONTINUITY;
        t->discontinuity = FALSE;
    }

    t->pcm_pos += copy;
    if (t->pcm_pos < t->pcm_len)
        sample->flags |= WG_SAMPLE_FLAG_INCOMPLETE;
    else
        aac_pcm_compact( t );

    pthread_mutex_unlock( &t->lock );
    *result = S_OK;
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_get_output_type( struct aac_transform *t, struct wg_media_type *type )
{
    UINT32 size;

    pthread_mutex_lock( &t->lock );
    size = t->out_format_size;
    type->major = madeira_MFMediaType_Audio;
    if (!type->u.format || type->format_size < size)
    {
        type->format_size = size;
        pthread_mutex_unlock( &t->lock );
        return STATUS_BUFFER_TOO_SMALL;
    }
    memcpy( type->u.format, t->out_format, size );
    type->format_size = size;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_set_output_type( struct aac_transform *t, const struct wg_media_type *type )
{
    const WAVEFORMATEX *out = audio_format( type );
    enum AVSampleFormat sample_fmt;
    AVChannelLayout layout = {0};
    BYTE *copy;
    UINT tag;

    if (!out) return STATUS_NOT_SUPPORTED;
    tag = format_tag( out, type->format_size );
    if (tag == WAVE_FORMAT_IEEE_FLOAT && out->wBitsPerSample == 32)
        sample_fmt = AV_SAMPLE_FMT_FLT;
    else if (tag == WAVE_FORMAT_PCM && out->wBitsPerSample == 16)
        sample_fmt = AV_SAMPLE_FMT_S16;
    else
        return STATUS_NOT_SUPPORTED;
    if (!out->nChannels || !out->nSamplesPerSec) return STATUS_NOT_SUPPORTED;

    if (!(copy = malloc( type->format_size ))) return STATUS_NO_MEMORY;
    memcpy( copy, out, type->format_size );
    layout_from_mask( &layout, channel_mask( out, type->format_size ), out->nChannels );

    pthread_mutex_lock( &t->lock );
    swr_free( &t->swr );
    t->pcm_pos = t->pcm_len = 0;
    av_channel_layout_uninit( &t->out_layout );
    t->out_layout = layout;
    t->out_sample_fmt = sample_fmt;
    t->out_channels = out->nChannels;
    t->out_frame_size = out->nChannels * (out->wBitsPerSample / 8);
    free( t->out_format );
    t->out_format = copy;
    t->out_format_size = type->format_size;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_get_status( struct aac_transform *t, UINT32 *accepts_input )
{
    pthread_mutex_lock( &t->lock );
    *accepts_input = (t->pcm_len == t->pcm_pos);
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_drain( struct aac_transform *t )
{
    pthread_mutex_lock( &t->lock );
    t->draining = TRUE;
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}

static NTSTATUS aac_transform_flush( struct aac_transform *t )
{
    pthread_mutex_lock( &t->lock );
    t->pcm_pos = t->pcm_len = 0;
    t->have_pts = FALSE;
    t->pts = 0;
    t->draining = FALSE;
    t->discontinuity = TRUE;
    if (t->dec && t->backend->flush) t->backend->flush( t->dec );
    swr_free( &t->swr );
    pthread_mutex_unlock( &t->lock );
    return STATUS_SUCCESS;
}
