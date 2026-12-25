/*
 * This file is part of mpv.
 *
 * mpv is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * mpv is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with mpv.  If not, see <http://www.gnu.org/licenses/>.
 */

#include "osdep/mac/compat.h"

#include <dispatch/dispatch.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include "options/m_config.h"
#include "video/out/gpu/context.h"
#include "video/out/placebo/ra_pl.h"
#include "video/out/placebo/utils.h"
#include "osdep/mac/swift.h"

#include "context.h"

struct metal_opts {
    int color_bits;
    bool disable_10bit_sdr;
};

#define OPT_BASE_STRUCT struct metal_opts
const struct m_sub_options metal_conf = {
    .opts = (const struct m_option[]) {
        {"metal-color-bits", OPT_CHOICE(color_bits,
            {"auto", 0},
            {"8", 8},
            {"10", 10},
            {"16", 16}),
            .flags = UPDATE_VO,
        },
        {"metal-disable-10bit-sdr", OPT_BOOL(disable_10bit_sdr),
            .flags = UPDATE_VO,
        },
        {0}
    },
    .defaults = &(const struct metal_opts) {
        .color_bits = 0,
        .disable_10bit_sdr = false,
    },
    .size = sizeof(struct metal_opts),
};

struct metal_priv {
    struct mpmetal_ctx mctx;
    MacCommon *vo_mac;
    struct m_config_cache *opts_cache;
    struct metal_opts *opts;

    bool swapchain_alpha;
    int swapchain_color_bits;
    bool swapchain_disable_10bit_sdr;
    bool window_alpha;
    bool window_alpha_valid;
    bool recreate_failed;
};

struct priv {
    struct mpmetal_ctx *mctx;
    struct ra_ctx_params params;
    struct ra_tex proxy_tex;
};

static bool display_info_complete(const struct pl_metal_display_info *info)
{
    return info->wide_color != PL_METAL_DISPLAY_SUPPORT_UNKNOWN &&
           info->hdr != PL_METAL_DISPLAY_SUPPORT_UNKNOWN;
}

struct probe_ctx {
    MacCommon *vo_mac;
    uint32_t display_id;
    struct pl_metal_display_info info;
    bool ok;
};

static void probe_display_main(void *arg)
{
    struct probe_ctx *ctx = arg;
    ctx->display_id = [ctx->vo_mac displayID];
    ctx->ok = pl_metal_probe_display(ctx->display_id, &ctx->info);
}

// HDR/EDR probing requires the main thread; dispatch there unless already on it.
static bool mac_metal_probe_display(struct metal_priv *p, uint32_t *display_id,
                                    struct pl_metal_display_info *info)
{
    struct probe_ctx ctx = {
        .vo_mac = p->vo_mac,
    };
    if ([NSThread isMainThread]) {
        probe_display_main(&ctx);
    } else {
        dispatch_sync_f(dispatch_get_main_queue(), &ctx, probe_display_main);
    }
    if (!ctx.ok || !display_info_complete(&ctx.info))
        return false;
    *display_id = ctx.display_id;
    *info = ctx.info;
    return true;
}

static void mac_metal_get_vsync(struct ra_ctx *ctx, struct vo_vsync_info *info)
{
    struct metal_priv *p = ctx->priv;
    [p->vo_mac fillVsyncWithInfo:info];
}

static int mac_metal_color_depth(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    if (!p || !p->vo_mac.layer)
        return 0;

    switch (p->vo_mac.layer.pixelFormat) {
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB:
        return 8;
    case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatRGB10A2Unorm:
        return 10;
    case MTLPixelFormatRGBA16Float:
        return 16;
    default:
        return 0;
    }
}

static bool mac_metal_check_visible(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    return [p->vo_mac isVisible];
}

struct mpmetal_ctx *ra_metal_ctx_get(struct ra_ctx *ctx)
{
    if (!ctx || !ctx->ra)
        return NULL;

    return ra_get_native_resource(ctx->ra, "mpmetal_ctx");
}

static const struct ra_swapchain_fns metal_swapchain;

static struct pl_metal_display_info
metal_effective_display_info(struct metal_priv *p,
                             const struct pl_metal_display_info *probed)
{
    struct pl_metal_display_info info = *probed;
    // These policies prefer SDR output; don't let the implicit HDR/EDR
    // display fallback promote SDR content to 10-bit HDR behind their back.
    if (p->opts->color_bits == 8 || p->opts->disable_10bit_sdr)
        info.hdr = PL_METAL_DISPLAY_SUPPORT_UNSUPPORTED;
    return info;
}

static bool metal_swapchain_display_info(struct metal_priv *p,
                                         struct pl_metal_display_info *out)
{
    if (!display_info_complete(&p->mctx.display_info))
        return false;
    *out = metal_effective_display_info(p, &p->mctx.display_info);
    return true;
}

static void metal_apply_colorspace_hint(struct mpmetal_ctx *mctx)
{
    if (!mctx->swapchain)
        return;
    pl_swapchain_colorspace_hint(mctx->swapchain,
        mctx->hint_reset ? NULL : &mctx->last_hint);
}

void ra_metal_ctx_set_colorspace_hint(struct mpmetal_ctx *mctx,
                                      const struct pl_color_space *hint)
{
    mctx->have_last_hint = true;
    if (hint) {
        mctx->last_hint = *hint;
        mctx->hint_reset = false;
    } else {
        mctx->hint_reset = true;
    }
    metal_apply_colorspace_hint(mctx);
}

static bool mac_metal_create_swapchain(struct ra_ctx *ctx, bool alpha)
{
    struct metal_priv *p = ctx->priv;
    struct mpmetal_ctx *mctx = &p->mctx;
    if (mctx->swapchain)
        return false;

    struct pl_metal_display_info display_info;
    bool have_display_info =
        metal_swapchain_display_info(p, &display_info);

    pl_swapchain swapchain = pl_metal_create_swapchain(mctx->metal,
        pl_metal_swapchain_params(
            .layer = (__bridge void *) p->vo_mac.layer,
            .swapchain_depth = ctx->vo->opts->swapchain_depth,
            .alpha_bits = alpha ? 8 : 0,
            .color_bits = p->opts->color_bits,
            .disable_10bit_sdr = p->opts->disable_10bit_sdr,
            .display_info = have_display_info ? &display_info : NULL,
        ));
    if (!swapchain)
        return false;

    mctx->swapchain = swapchain;
    if (have_display_info)
        mctx->swapchain_display_info = display_info;
    else
        mctx->swapchain_display_info = (struct pl_metal_display_info){0};
    p->swapchain_alpha = alpha;
    p->swapchain_color_bits = p->opts->color_bits;
    p->swapchain_disable_10bit_sdr = p->opts->disable_10bit_sdr;

    if (mctx->have_last_hint)
        metal_apply_colorspace_hint(mctx);

    return true;
}

static bool mac_metal_recreate_swapchain(struct ra_ctx *ctx, bool alpha)
{
    struct metal_priv *p = ctx->priv;
    struct mpmetal_ctx *mctx = &p->mctx;

    if (mctx->swapchain) {
        pl_gpu_finish(mctx->gpu);
        pl_swapchain_destroy(&mctx->swapchain);
    }
    if (!mac_metal_create_swapchain(ctx, alpha)) {
        if (!p->recreate_failed)
            MP_ERR(ctx, "Failed to recreate Metal swapchain\n");
        p->recreate_failed = true;
        return false;
    }
    p->recreate_failed = false;
    return true;
}

static bool mac_metal_swapchain_needs_update(struct metal_priv *p, bool alpha)
{
    struct mpmetal_ctx *mctx = &p->mctx;
    if (!mctx->swapchain || p->swapchain_alpha != alpha ||
        p->swapchain_color_bits != p->opts->color_bits ||
        p->swapchain_disable_10bit_sdr != p->opts->disable_10bit_sdr)
        return true;

    struct pl_metal_display_info display_info;
    if (!metal_swapchain_display_info(p, &display_info))
        return false;
    return display_info.wide_color != mctx->swapchain_display_info.wide_color ||
           display_info.hdr != mctx->swapchain_display_info.hdr;
}

static bool mac_metal_apply_config(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    m_config_cache_update(p->opts_cache);
    bool alpha = ctx->opts.want_alpha;

    if (mac_metal_swapchain_needs_update(p, alpha)) {
        if (!mac_metal_recreate_swapchain(ctx, alpha))
            return false;
    }
    if (!p->vo_mac.window) {
        p->window_alpha_valid = false;
        return true;
    }
    if (!p->window_alpha_valid || p->window_alpha != alpha) {
        [p->vo_mac updateWithAlpha:alpha];
        p->window_alpha = alpha;
        p->window_alpha_valid = true;
    }
    return true;
}

static bool mac_metal_update_display(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    struct mpmetal_ctx *mctx = &p->mctx;

    uint32_t display_id = 0;
    struct pl_metal_display_info display_info = {0};
    if (!mac_metal_probe_display(p, &display_id, &display_info)) {
        MP_VERBOSE(ctx, "Metal display probe incomplete, keeping previous "
                   "capabilities\n");
        return true;
    }

    m_config_cache_update(p->opts_cache);
    bool display_changed = mctx->display_id != display_id;
    mctx->display_id = display_id;
    mctx->display_info = display_info;

    bool alpha = ctx->opts.want_alpha;
    if (!mac_metal_swapchain_needs_update(p, alpha)) {
        mctx->swapchain_display_info =
            metal_effective_display_info(p, &display_info);
        if (display_changed)
            MP_VERBOSE(ctx, "Metal display changed\n");
        return true;
    }

    if (!mac_metal_recreate_swapchain(ctx, alpha))
        return false;
    MP_VERBOSE(ctx, "Metal display capabilities changed, recreated swapchain\n");
    return true;
}

static void mac_metal_cleanup(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    if (!p)
        return;

    if (ctx->ra) {
        pl_gpu_finish(p->mctx.gpu);
        pl_swapchain_destroy(&p->mctx.swapchain);
        ctx->ra->fns->destroy(ctx->ra);
        ctx->ra = NULL;
    }

    p->mctx.gpu = NULL;
    pl_metal_destroy(&p->mctx.metal);
    pl_log_destroy(&p->mctx.pllog);
    TA_FREEP(&ctx->swapchain);

    if (p->vo_mac) {
        [p->vo_mac uninit:ctx->vo];
        [p->vo_mac release];
        p->vo_mac = nil;
    }
}

static bool mac_metal_init(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv = talloc_zero(ctx, struct metal_priv);
    struct mpmetal_ctx *mctx = &p->mctx;
    int msgl = ctx->opts.probing ? MSGL_V : MSGL_ERR;

    p->opts_cache = m_config_cache_alloc(ctx, ctx->global, &metal_conf);
    p->opts = p->opts_cache->opts;

    if (!NSApp) {
        MP_ERR(ctx, "Failed to initialize Metal context, no NSApplication initialized.\n");
        goto error;
    }

    mctx->pllog = mppl_log_create(ctx, ctx->log);
    if (!mctx->pllog)
        goto error;

    mppl_log_set_probing(mctx->pllog, true);
    mctx->metal = pl_metal_create(mctx->pllog, pl_metal_params());
    mppl_log_set_probing(mctx->pllog, false);
    if (!mctx->metal) {
        MP_MSG(ctx, msgl, "Failed creating Metal context\n");
        goto error;
    }
    mctx->gpu = mctx->metal->gpu;

    p->vo_mac = [[MacCommon alloc] init:ctx->vo explicitPacing:NO];
    if (!p->vo_mac)
        goto error;

    ctx->ra = ra_create_pl(mctx->gpu, ctx->log);
    if (!ctx->ra)
        goto error;
    ra_add_native_resource(ctx->ra, "mpmetal_ctx", mctx);

    struct ra_ctx_params params = {
        .get_vsync = mac_metal_get_vsync,
        .color_depth = mac_metal_color_depth,
        .check_visible = mac_metal_check_visible,
    };

    struct ra_swapchain *sw = ctx->swapchain =
        talloc_zero(NULL, struct ra_swapchain);
    sw->ctx = ctx;
    sw->fns = &metal_swapchain;

    struct priv *sp = sw->priv = talloc_zero(sw, struct priv);
    sp->mctx = mctx;
    sp->params = params;

    mac_metal_probe_display(p, &mctx->display_id, &mctx->display_info);

    if (!mac_metal_create_swapchain(ctx, ctx->opts.want_alpha))
        goto error;

    return true;

error:
    mac_metal_cleanup(ctx);
    return false;
}

static void mac_metal_uninit(struct ra_ctx *ctx)
{
    mac_metal_cleanup(ctx);
}

static int sw_color_depth(struct ra_swapchain *sw)
{
    struct priv *p = sw->priv;
    if (p->params.color_depth)
        return p->params.color_depth(sw->ctx);

    return -1;
}

static bool sw_set_color(struct ra_swapchain *sw,
                         struct mp_image_params *params)
{
    struct priv *p = sw->priv;
    if (p->params.set_color)
        return p->params.set_color(sw->ctx, params);

    return false;
}

static pl_color_space_t sw_target_csp(struct ra_swapchain *sw)
{
    struct priv *p = sw->priv;
    if (p->params.preferred_csp)
        return p->params.preferred_csp(sw->ctx);

    return (pl_color_space_t){0};
}

static float sw_target_ref_luma(struct ra_swapchain *sw)
{
    struct priv *p = sw->priv;
    if (p->params.preferred_ref_luma)
        return p->params.preferred_ref_luma(sw->ctx);

    return 0;
}

static bool sw_start_frame(struct ra_swapchain *sw, struct ra_fbo *out_fbo)
{
    struct priv *p = sw->priv;
    struct pl_swapchain_frame frame;

    bool visible = true;
    if (p->params.check_visible)
        visible = p->params.check_visible(sw->ctx);

    // If out_fbo is NULL, this was called from vo_gpu_next. Bail out.
    if (out_fbo == NULL || !visible)
        return visible;

    if (!p->mctx->swapchain ||
        !pl_swapchain_start_frame(p->mctx->swapchain, &frame))
        return false;
    if (!mppl_wrap_tex(sw->ctx->ra, frame.fbo, &p->proxy_tex))
        return false;

    *out_fbo = (struct ra_fbo) {
        .tex = &p->proxy_tex,
        .flip = frame.flipped,
    };

    return true;
}

static bool sw_submit_frame(struct ra_swapchain *sw,
                            const struct vo_frame *frame)
{
    struct priv *p = sw->priv;
    return p->mctx->swapchain &&
           pl_swapchain_submit_frame(p->mctx->swapchain);
}

static void sw_swap_buffers(struct ra_swapchain *sw)
{
    struct priv *p = sw->priv;
    // The libplacebo Metal swapchain owns presentation pacing: CAMetalLayer
    // display sync paces presents to vsync, nextDrawable() bounds the drawable
    // pool, and swap_buffers() applies swapchain_depth backpressure. Do not
    // call MacCommon.swapBuffer() here, or its display-link/timer wait would
    // throttle the same swap a second time in callback/precise modes.
    if (p->mctx->swapchain)
        pl_swapchain_swap_buffers(p->mctx->swapchain);
}

static void sw_get_vsync(struct ra_swapchain *sw, struct vo_vsync_info *info)
{
    struct priv *p = sw->priv;
    if (p->params.get_vsync)
        p->params.get_vsync(sw->ctx, info);
}

static const struct ra_swapchain_fns metal_swapchain = {
    .color_depth     = sw_color_depth,
    .set_color       = sw_set_color,
    .target_csp      = sw_target_csp,
    .target_ref_luma = sw_target_ref_luma,
    .start_frame     = sw_start_frame,
    .submit_frame    = sw_submit_frame,
    .swap_buffers    = sw_swap_buffers,
    .get_vsync       = sw_get_vsync,
};

static bool resize(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    struct mpmetal_ctx *mctx = &p->mctx;

    if (!p->vo_mac.window)
        return false;

    CGSize size = p->vo_mac.window.framePixel.size;
    int width = (int)size.width;
    int height = (int)size.height;

    if (!mctx->swapchain ||
        !pl_swapchain_resize(mctx->swapchain, &width, &height))
        return false;

    ctx->vo->dwidth = width;
    ctx->vo->dheight = height;
    return true;
}

static bool mac_metal_reconfig(struct ra_ctx *ctx)
{
    struct metal_priv *p = ctx->priv;
    if (![p->vo_mac config:ctx->vo])
        return false;

    return mac_metal_apply_config(ctx);
}

static int mac_metal_control(struct ra_ctx *ctx, int *events, int request,
                             void *arg)
{
    struct metal_priv *p = ctx->priv;
    int ret = [p->vo_mac control:ctx->vo events:events request:request data:arg];

    if (request == VOCTRL_CHECK_EVENTS && !mac_metal_apply_config(ctx))
        return VO_ERROR;

    if (*events & (VO_EVENT_WIN_STATE | VO_EVENT_ICC_PROFILE_CHANGED)) {
        if (!mac_metal_update_display(ctx))
            return VO_ERROR;
    }

    if (*events & VO_EVENT_RESIZE) {
        if (!resize(ctx))
            return VO_ERROR;
    }

    return ret;
}

static void mac_metal_update_render_opts(struct ra_ctx *ctx)
{
    mac_metal_apply_config(ctx);
}

const struct ra_ctx_fns ra_ctx_metal = {
    .type               = "metal",
    .name               = "metal",
    .description        = "mac/Metal",
    .reconfig           = mac_metal_reconfig,
    .control            = mac_metal_control,
    .update_render_opts = mac_metal_update_render_opts,
    .init               = mac_metal_init,
    .uninit             = mac_metal_uninit,
};
