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

// Shared struct used to hold metal context information
struct mpmetal_ctx {
    pl_log pllog;
    pl_metal metal;
    pl_gpu gpu; // points to metal->gpu for convenience
    pl_swapchain swapchain;
};

// May be called on a ra_ctx of any type.
struct mpmetal_ctx *ra_metal_ctx_get(struct ra_ctx *ctx);

extern const struct ra_ctx_fns ra_ctx_metal;
