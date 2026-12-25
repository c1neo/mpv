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

#pragma once

#include <libplacebo/gpu.h>
#include <libplacebo/log.h>
#include <libplacebo/metal.h>
#include <libplacebo/swapchain.h>

#include "video/out/gpu/context.h"

enum mpmetal_recover_result {
    MPMETAL_RECOVER_NONE = 0, // no recoverable error observed, GPU usable
    MPMETAL_RECOVER_RECOVERED, // real recoverable error(s) reconciled
    MPMETAL_RECOVER_FAILED,    // unrecoverable GPU failure
};

// Shared struct used to hold metal context information
struct mpmetal_ctx {
    struct mp_log *log;
    pl_log pllog;
    pl_metal metal;
    pl_gpu gpu; // points to metal->gpu for convenience
    pl_swapchain swapchain;
    uint32_t display_id;
    // Owned here so they stay valid for pl_metal_swapchain_params.display_info.
    struct pl_metal_display_info display_info;
    struct pl_metal_display_info swapchain_display_info;
    // Last colorspace hint applied to the swapchain, replayed on recreation.
    struct pl_color_space last_hint;
    bool have_last_hint;
    bool hint_reset;
    bool failed; // unrecoverable GPU failure; stop retrying
};

// May be called on a ra_ctx of any type.
struct mpmetal_ctx *ra_metal_ctx_get(struct ra_ctx *ctx);

// Attempt to recover from a GPU failure, waiting for latent errors. On
// unrecoverable errors the swapchain is destroyed and the context is marked
// failed. Cache invalidation of renderer state is the caller's responsibility:
// vo_gpu_next calls mppl_video_recover(), while vo_gpu's gl_video/RA state is
// not currently invalidated after a recoverable Metal error.
enum mpmetal_recover_result mpmetal_ctx_recover(struct mpmetal_ctx *mctx,
                                                 const char *reason);

// Non-blocking frame-boundary query/consume for real recoverable command-
// buffer errors reconciled at the Metal boundary. Same failure handling and
// renderer-state caveat as mpmetal_ctx_recover().
enum mpmetal_recover_result mpmetal_ctx_take_recovery(struct mpmetal_ctx *mctx,
                                                       const char *reason);

// Remember and apply a colorspace hint, including NULL to reset it.
void ra_metal_ctx_set_colorspace_hint(struct mpmetal_ctx *mctx,
                                      const struct pl_color_space *hint);

// Notify the Metal swapchain that the current flip submitted a frame.
void ra_metal_ctx_note_submit(struct ra_ctx *ctx, bool submitted);

extern const struct ra_ctx_fns ra_ctx_metal;
