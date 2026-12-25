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
 * License along with mpv.  If not, see <https://www.gnu.org/licenses/>.
 */

#pragma once

#include <libplacebo/renderer.h>

struct mp_log;
struct ra;
struct ra_ctx;
struct ra_tex;

enum gpu_recover_result {
    GPU_RECOVER_NONE = 0,   // no recoverable error observed
    GPU_RECOVER_RECOVERED,  // real recoverable error(s) reconciled
    GPU_RECOVER_FAILED,     // unrecoverable GPU failure
};

struct gpu_ctx {
    struct mp_log *log;
    struct ra_ctx *ra_ctx;

    pl_log pllog;
    pl_gpu gpu;
    pl_swapchain swapchain;

    // Ownership of the libplacebo objects above. Contexts backed by an ra_ctx
    // (Metal, Vulkan) borrow them from the ra_ctx, which destroys them.
    bool owns_pllog;
    bool owns_gpu;
    bool owns_swapchain;

    // Optional backend hooks for GPU recovery and dynamic swapchain lookup.
    // Unrecoverable failures stay failed.
    enum gpu_recover_result (*recover_gpu)(struct gpu_ctx *ctx,
                                           const char *reason);
    enum gpu_recover_result (*take_recovery)(struct gpu_ctx *ctx,
                                             const char *reason);
    bool (*gpu_failed)(struct gpu_ctx *ctx);
    pl_swapchain (*get_swapchain)(struct gpu_ctx *ctx);

    // Backend-private borrow (Metal: struct mpmetal_ctx *).
    void *priv;
};

// The ra_ctx has to outlive the returned context.
struct gpu_ctx *gpu_ctx_create(struct mp_log *log, struct ra_ctx *ra_ctx, bool probing);
bool gpu_ctx_create_swapchain(struct gpu_ctx *ctx, int swapchain_depth);
pl_swapchain gpu_ctx_get_swapchain(struct gpu_ctx *ctx);
bool gpu_ctx_is_failed(struct gpu_ctx *ctx);
enum gpu_recover_result gpu_ctx_recover(struct gpu_ctx *ctx,
                                        const char *reason);
enum gpu_recover_result gpu_ctx_take_recovery(struct gpu_ctx *ctx,
                                              const char *reason);
void gpu_ctx_colorspace_hint(struct gpu_ctx *ctx,
                             const struct pl_color_space *hint);
bool gpu_ctx_resize(struct gpu_ctx *ctx, int w, int h);
void gpu_ctx_swap_buffers(struct gpu_ctx *ctx, bool submitted);
pl_tex gpu_ctx_wrap_ra_tex(pl_gpu gpu, struct ra *ra, struct ra_tex *ratex);
void gpu_ctx_unwrap_ra_tex(pl_gpu gpu, struct ra *ra, pl_tex *tex);
void gpu_ctx_destroy(struct gpu_ctx **ctxp);
