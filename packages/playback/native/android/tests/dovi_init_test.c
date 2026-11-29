/* This harness includes the actual patched decoder init body, not a model of it. */
#include <assert.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../dovi_choice.h"
#define av_cold
#define AV_CODEC_ID_HEVC 1
#define AV_PKT_DATA_DOVI_CONF 1
#define AV_LOG_ERROR 1
#define AV_LOG_WARNING 2
#define AV_LOG_INFO 3
#define AVERROR_EXTERNAL -1
#define AVERROR(x) (-(x))
#define ENOMEM 12
#define av_assert0 assert
#define CONFIG_HEVC_MEDIACODEC_DECODER 1

typedef struct { unsigned char dv_profile, dv_level; } AVDOVIDecoderConfigurationRecord;
typedef struct { int type; size_t size; void *data; } AVPacketSideData;
typedef struct { const char *mime; int profile, level, width, height; } FFAMediaFormat;
typedef struct { const char *codec_name; int delay_flush, use_ndk_codec; } MediaCodecDecContext;
typedef struct { MediaCodecDecContext *ctx; int use_ndk_codec, delay_flush, amlogic_mpeg2_api23_workaround; } MediaCodecH264DecContext;
typedef struct { int codec_id, width, height, nb_coded_side_data; AVPacketSideData *coded_side_data; void *priv_data; } AVCodecContext;
static int supported_profile, supported_level, reject_dv, reject_hevc, init_calls, dv_calls, hevc_calls, p5_warning, fallback_warning;
static char captured_mime[40];
static void *av_mallocz(size_t size) { return calloc(1, size); }
static void av_free(void *p) { free(p); }
static void *av_jni_get_java_vm(void *ctx) { (void)ctx; return (void*)1; }
static void av_log(void *ctx, int severity, const char *fmt, ...) {
    (void)ctx; (void)severity;
    if (strstr(fmt, "P5 has no compatible HEVC base layer")) p5_warning++;
    if (strstr(fmt, "HEVC fallback")) fallback_warning++;
}
static FFAMediaFormat *ff_AMediaFormat_new(int ndk) { (void)ndk; return calloc(1, sizeof(FFAMediaFormat)); }
static void ff_AMediaFormat_delete(FFAMediaFormat *f) { free(f); }
static void ff_AMediaFormat_setString(FFAMediaFormat *f, const char *key, const char *value) {
    assert(strcmp(key, "mime") == 0); f->mime = value;
}
static void ff_AMediaFormat_setInt32(FFAMediaFormat *f, const char *key, int value) {
    if (!strcmp(key,"profile")) f->profile=value;
    else if (!strcmp(key,"level")) f->level=value;
    else if (!strcmp(key,"width")) f->width=value;
    else if (!strcmp(key,"height")) f->height=value;
    else assert(0);
}
static int hevc_set_extradata(AVCodecContext *ctx, FFAMediaFormat *f) { (void)ctx; (void)f; return 0; }
static char *ff_AMediaCodecList_getCodecNameByTypeLevel(const char *mime, int profile, int level, int encoder, void *ctx) {
    (void)encoder; (void)ctx; assert(!strcmp(mime,"video/dolby-vision"));
    if (!vp_dovi_supports(profile,level,supported_profile,supported_level)) return NULL;
    char *name=malloc(4); assert(name); memcpy(name,"dv\0",3); return name;
}
static int ff_mediacodec_dec_init(AVCodecContext *ctx, MediaCodecDecContext *s, const char *mime, FFAMediaFormat *f) {
    (void)ctx; init_calls++;
    assert(f->width==640 && f->height==360);
    assert(s->use_ndk_codec==0 && s->delay_flush==1);
    snprintf(captured_mime,sizeof(captured_mime),"%s",mime);
    if (!strcmp(mime,"video/dolby-vision")) {
        dv_calls++;
        assert(f->profile==0x20 && f->level==0x20);
        if (reject_dv) { free(s); return -1; }
    } else {
        hevc_calls++; assert(!strcmp(mime,"video/hevc"));
        assert(f->profile==0 && f->level==0); /* Fresh format, no DV keys. */
        if (reject_hevc) { free(s); return -1; }
    }
    snprintf(captured_mime,sizeof(captured_mime),"%s",mime);
    s->codec_name="mock.decoder";
    return 0;
}
static int ff_Build_SDK_INT(void *ctx) { (void)ctx; return 34; }
static void mediacodec_decode_close(AVCodecContext *ctx) {
    MediaCodecH264DecContext *s=ctx->priv_data; free(s->ctx); s->ctx=NULL;
}
#include "dovi_init_body.inc"

static void run(int profile, int level, int reject, int expected_dv, int expected_hevc) {
    supported_profile=profile; supported_level=level; reject_dv=reject;
    reject_hevc=reject==2;
    init_calls=dv_calls=hevc_calls=p5_warning=fallback_warning=0;
    AVDOVIDecoderConfigurationRecord cfg={5,6};
    AVPacketSideData sd={AV_PKT_DATA_DOVI_CONF,sizeof(cfg),&cfg};
    MediaCodecH264DecContext s={.use_ndk_codec=-1,.delay_flush=1};
    AVCodecContext ctx={.codec_id=AV_CODEC_ID_HEVC,.width=640,.height=360,.nb_coded_side_data=1,.coded_side_data=&sd,.priv_data=&s};
    int result=mediacodec_decode_init(&ctx);
    assert(reject_hevc ? result < 0 : result == 0);
    if (reject_hevc) assert(s.ctx==NULL);
    assert(dv_calls==expected_dv && hevc_calls==expected_hevc);
    assert(init_calls==expected_dv+expected_hevc);
    assert((p5_warning>0)==(expected_hevc>0));
    assert((fallback_warning>0)==(expected_hevc>0));
    assert(!strcmp(captured_mime,expected_hevc?"video/hevc":"video/dolby-vision"));
    mediacodec_decode_close(&ctx);
}
int main(void) {
    run(0x20,0x20,0,1,0); /* exact supported profile+level */
    run(0x20,0x40,0,1,0); /* higher supported level */
    run(0x20,0x10,0,0,1); /* insufficient advertised level */
    run(0x100,0x40,0,0,1); /* mismatched advertised profile */
    run(0,0,0,0,1); /* absent DV codec */
    run(0x20,0x20,1,1,1); /* rejected DV init -> fresh HEVC init */
    run(0x20,0x20,2,1,1); /* rejected DV + HEVC failures propagate */
    puts("PASS 7 production decoder-init cases; skipped=0");
    return 0;
}
