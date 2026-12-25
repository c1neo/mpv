/*
 * Copyright (c) 2013 Stefano Pigozzi <stefano.pigozzi@gmail.com>
 *               2017 Aman Gupta <ffmpeg@tmm1.net>
 *               2023 rcombs <rcombs@rcombs.me>
 *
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

#include <assert.h>

#include <CoreVideo/CoreVideo.h>
#include <Metal/Metal.h>

#include <libavutil/hwcontext.h>

#include <libplacebo/renderer.h>

#include "config.h"

#if HAVE_METAL
#include <libplacebo/metal.h>
#endif

#include "video/out/gpu/hwdec.h"
#include "video/out/placebo/ra_pl.h"
#include "video/mp_image_pool.h"

#if HAVE_VULKAN
#include "video/out/vulkan/common.h"
#endif

#include "hwdec_vt.h"

#if HAVE_METAL
struct vt_pl_metal_cache {
    pl_metal_tex_cache cache;
    pl_tex tex[MP_MAX_PLANES];
    struct ra_tex ratex[MP_MAX_PLANES];
};
#endif

static bool check_hwdec(const struct ra_hwdec *hw)
{
    pl_gpu gpu = ra_pl_get(hw->ra_ctx->ra);
    if (!gpu) {
        // This is not a libplacebo RA;
        return false;
    }

    if (!(gpu->import_caps.tex & PL_HANDLE_MTL_TEX)) {
        MP_VERBOSE(hw, "VideoToolbox libplacebo interop requires support for "
                       "PL_HANDLE_MTL_TEX import.\n");
        return false;
    }

    return true;
}

static int mapper_init(struct ra_hwdec_mapper *mapper)
{
    struct priv *p = mapper->priv;

    mapper->dst_params = mapper->src_params;
    mapper->dst_params.imgfmt = mapper->src_params.hw_subfmt;
    mapper->dst_params.hw_subfmt = 0;

    if (!mapper->dst_params.imgfmt) {
        MP_ERR(mapper, "Unsupported CVPixelBuffer format.\n");
        return -1;
    }

    if (!ra_get_imgfmt_desc(mapper->ra, mapper->dst_params.imgfmt, &p->desc)) {
        MP_ERR(mapper, "Unsupported texture format.\n");
        return -1;
    }

    for (int n = 0; n < p->desc.num_planes; n++) {
        if (!p->desc.planes[n] || p->desc.planes[n]->ctype != RA_CTYPE_UNORM) {
            MP_ERR(mapper, "Format unsupported.\n");
            return -1;
        }
    }

    id<MTLDevice> mtl_device = nil;

#if HAVE_VULKAN && defined(VK_EXT_METAL_OBJECTS_SPEC_VERSION)
    pl_gpu gpu = ra_pl_get(mapper->ra);
    if (gpu) {
        pl_vulkan vulkan = pl_vulkan_get(gpu);
        if (vulkan && vulkan->device && vulkan->instance && vulkan->get_proc_addr) {
            PFN_vkExportMetalObjectsEXT pExportMetalObjects = (PFN_vkExportMetalObjectsEXT)vulkan->get_proc_addr(vulkan->instance, "vkExportMetalObjectsEXT");
            if (pExportMetalObjects) {
                VkExportMetalDeviceInfoEXT device_info = {
                    .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT,
                    .pNext = NULL,
                    .mtlDevice = nil,
                };

                VkExportMetalObjectsInfoEXT objects_info = {
                    .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT,
                    .pNext = &device_info,
                };

                pExportMetalObjects(vulkan->device, &objects_info);

                mtl_device = device_info.mtlDevice;
                [mtl_device retain];
            }
        }
    }
#endif

#if HAVE_METAL
    if (!mtl_device) {
        pl_gpu metal_gpu = ra_pl_get(mapper->ra);
        if (metal_gpu) {
            pl_metal metal = pl_metal_get(metal_gpu);
            if (metal && metal->device) {
                mtl_device = (__bridge id<MTLDevice>) metal->device;
                [mtl_device retain];
            }
        }
    }
#endif

    if (!mtl_device) {
        mtl_device = MTLCreateSystemDefaultDevice(); // caller owns
    }

    if (!mtl_device) {
        MP_ERR(mapper, "Failed to obtain a Metal device.\n");
        return -1;
    }

    CVReturn err = CVMetalTextureCacheCreate(
        kCFAllocatorDefault,
        NULL,
        mtl_device,
        NULL,
        &p->mtl_texture_cache);

    [mtl_device release];

    if (err != noErr) {
        MP_ERR(mapper, "Failure in CVMetalTextureCacheCreate: %d\n", err);
        return -1;
    }

#if HAVE_METAL
    pl_gpu metal_gpu = ra_pl_get(mapper->ra);
    pl_metal metal = metal_gpu ? pl_metal_get(metal_gpu) : NULL;
    if (metal) {
        struct vt_pl_metal_cache *mcache =
            talloc_zero(NULL, struct vt_pl_metal_cache);
        if (!mcache)
            goto error;
        mcache->cache = pl_metal_tex_cache_create(metal,
            pl_metal_tex_cache_params(.max_entries = 64));
        if (!mcache->cache) {
            talloc_free(mcache);
            goto error;
        }
        p->interop_mapper_priv = mcache;
    }
#endif

    return 0;

#if HAVE_METAL
error:
    if (p->mtl_texture_cache) {
        CFRelease(p->mtl_texture_cache);
        p->mtl_texture_cache = NULL;
    }
    return -1;
#endif
}

static void mapper_unmap(struct ra_hwdec_mapper *mapper)
{
    struct priv *p = mapper->priv;

    for (int i = 0; i < p->desc.num_planes; i++) {
#if HAVE_METAL
        struct vt_pl_metal_cache *mcache = p->interop_mapper_priv;
        if (mcache) {
            pl_metal_tex_cache_release(mcache->cache, mcache->tex[i]);
            mcache->tex[i] = NULL;
            mapper->tex[i] = NULL;
        } else
#endif
        {
            ra_tex_free(mapper->ra, &mapper->tex[i]);
        }
        if (p->mtl_planes[i]) {
            CFRelease(p->mtl_planes[i]);
            p->mtl_planes[i] = NULL;
        }
    }

    // CoreVideo requires periodic cache housekeeping to release unused
    // MTLTexture wrappers; do it after all plane references are gone.
    if (p->mtl_texture_cache)
        CVMetalTextureCacheFlush(p->mtl_texture_cache, 0);
}

static const struct {
    const char *glsl;
    MTLPixelFormat mtl;
} mtl_fmts[] = {
    {"r16f",           MTLPixelFormatR16Float     },
    {"r32f",           MTLPixelFormatR32Float     },
    {"rg16f",          MTLPixelFormatRG16Float    },
    {"rg32f",          MTLPixelFormatRG32Float    },
    {"rgba16f",        MTLPixelFormatRGBA16Float  },
    {"rgba32f",        MTLPixelFormatRGBA32Float  },
    {"r11f_g11f_b10f", MTLPixelFormatRG11B10Float },

    {"r8",             MTLPixelFormatR8Unorm      },
    {"r16",            MTLPixelFormatR16Unorm     },
    {"rg8",            MTLPixelFormatRG8Unorm     },
    {"rg16",           MTLPixelFormatRG16Unorm    },
    {"rgba8",          MTLPixelFormatRGBA8Unorm   },
    {"rgba16",         MTLPixelFormatRGBA16Unorm  },
    {"rgb10_a2",       MTLPixelFormatRGB10A2Unorm },

    {"r8_snorm",       MTLPixelFormatR8Snorm      },
    {"r16_snorm",      MTLPixelFormatR16Snorm     },
    {"rg8_snorm",      MTLPixelFormatRG8Snorm     },
    {"rg16_snorm",     MTLPixelFormatRG16Snorm    },
    {"rgba8_snorm",    MTLPixelFormatRGBA8Snorm   },
    {"rgba16_snorm",   MTLPixelFormatRGBA16Snorm  },

    {"r8ui",           MTLPixelFormatR8Uint       },
    {"r16ui",          MTLPixelFormatR16Uint      },
    {"r32ui",          MTLPixelFormatR32Uint      },
    {"rg8ui",          MTLPixelFormatRG8Uint      },
    {"rg16ui",         MTLPixelFormatRG16Uint     },
    {"rg32ui",         MTLPixelFormatRG32Uint     },
    {"rgba8ui",        MTLPixelFormatRGBA8Uint    },
    {"rgba16ui",       MTLPixelFormatRGBA16Uint   },
    {"rgba32ui",       MTLPixelFormatRGBA32Uint   },
    {"rgb10_a2ui",     MTLPixelFormatRGB10A2Uint  },

    {"r8i",            MTLPixelFormatR8Sint       },
    {"r16i",           MTLPixelFormatR16Sint      },
    {"r32i",           MTLPixelFormatR32Sint      },
    {"rg8i",           MTLPixelFormatRG8Sint      },
    {"rg16i",          MTLPixelFormatRG16Sint     },
    {"rg32i",          MTLPixelFormatRG32Sint     },
    {"rgba8i",         MTLPixelFormatRGBA8Sint    },
    {"rgba16i",        MTLPixelFormatRGBA16Sint   },
    {"rgba32i",        MTLPixelFormatRGBA32Sint   },

    { NULL,            MTLPixelFormatInvalid },
};

static MTLPixelFormat get_mtl_fmt(const char *glsl)
{
    if (!glsl)
        return MTLPixelFormatInvalid;

    for (int i = 0; mtl_fmts[i].glsl; i++) {
        if (!strcmp(glsl, mtl_fmts[i].glsl))
            return mtl_fmts[i].mtl;
    }

    return MTLPixelFormatInvalid;
}

static MTLPixelFormat get_mtl_fmt_name(const char *name)
{
    static const struct {
        const char *name;
        MTLPixelFormat mtl;
    } fmts[] = {
        {"r8",           MTLPixelFormatR8Unorm},
        {"rg8",          MTLPixelFormatRG8Unorm},
        {"rgba8",        MTLPixelFormatRGBA8Unorm},
        {"bgra8",        MTLPixelFormatBGRA8Unorm},
        {"r16",          MTLPixelFormatR16Unorm},
        {"rg16",         MTLPixelFormatRG16Unorm},
        {"rgba16",       MTLPixelFormatRGBA16Unorm},
        {"r8s",          MTLPixelFormatR8Snorm},
        {"rg8s",         MTLPixelFormatRG8Snorm},
        {"rgba8s",       MTLPixelFormatRGBA8Snorm},
        {"r16s",         MTLPixelFormatR16Snorm},
        {"rg16s",        MTLPixelFormatRG16Snorm},
        {"rgba16s",      MTLPixelFormatRGBA16Snorm},
        {"r16hf",        MTLPixelFormatR16Float},
        {"rg16hf",       MTLPixelFormatRG16Float},
        {"rgba16hf",     MTLPixelFormatRGBA16Float},
        {"r32f",         MTLPixelFormatR32Float},
        {"rg32f",        MTLPixelFormatRG32Float},
        {"rgba32f",      MTLPixelFormatRGBA32Float},
        {"r8u",          MTLPixelFormatR8Uint},
        {"rg8u",         MTLPixelFormatRG8Uint},
        {"rgba8u",       MTLPixelFormatRGBA8Uint},
        {"r16u",         MTLPixelFormatR16Uint},
        {"rg16u",        MTLPixelFormatRG16Uint},
        {"rgba16u",      MTLPixelFormatRGBA16Uint},
        {"r32u",         MTLPixelFormatR32Uint},
        {"rg32u",        MTLPixelFormatRG32Uint},
        {"rgba32u",      MTLPixelFormatRGBA32Uint},
        {"r8i",          MTLPixelFormatR8Sint},
        {"rg8i",         MTLPixelFormatRG8Sint},
        {"rgba8i",       MTLPixelFormatRGBA8Sint},
        {"r16i",         MTLPixelFormatR16Sint},
        {"rg16i",        MTLPixelFormatRG16Sint},
        {"rgba16i",      MTLPixelFormatRGBA16Sint},
        {"r32i",         MTLPixelFormatR32Sint},
        {"rg32i",        MTLPixelFormatRG32Sint},
        {"rgba32i",      MTLPixelFormatRGBA32Sint},
        {"rgb10a2",      MTLPixelFormatRGB10A2Unorm},
        {"bgr10a2",      MTLPixelFormatBGR10A2Unorm},
        {"rgb10a2u",     MTLPixelFormatRGB10A2Uint},
        {"rg11b10f",     MTLPixelFormatRG11B10Float},
        {NULL,           MTLPixelFormatInvalid},
    };
    if (!name)
        return MTLPixelFormatInvalid;

    for (int i = 0; fmts[i].name; i++) {
        if (!strcmp(name, fmts[i].name))
            return fmts[i].mtl;
    }

    return MTLPixelFormatInvalid;
}

static int mapper_map(struct ra_hwdec_mapper *mapper)
{
    struct priv *p = mapper->priv;
    pl_gpu gpu = ra_pl_get(mapper->owner->ra_ctx->ra);
#if HAVE_METAL
    struct vt_pl_metal_cache *mcache = p->interop_mapper_priv;
#endif

    CVPixelBufferRelease(p->pbuf);
    p->pbuf = (CVPixelBufferRef)mapper->src->planes[3];
    CVPixelBufferRetain(p->pbuf);

    const bool planar = CVPixelBufferIsPlanar(p->pbuf);
    const int planes  = CVPixelBufferGetPlaneCount(p->pbuf);
    mp_assert((planar && planes == p->desc.num_planes) || p->desc.num_planes == 1);

    for (int i = 0; i < p->desc.num_planes; i++) {
        const struct ra_format *fmt = p->desc.planes[i];

        pl_fmt plfmt = ra_pl_fmt_get(fmt);
        if (!plfmt) {
            MP_ERR(mapper, "Format unsupported.\n");
            return -1;
        }

        MTLPixelFormat format = get_mtl_fmt(plfmt->glsl_format);
#if HAVE_METAL
        if (mcache) {
            MTLPixelFormat name_fmt = get_mtl_fmt_name(plfmt->name);
            if (name_fmt != MTLPixelFormatInvalid)
                format = name_fmt;
        }
#endif
        if (format == MTLPixelFormatInvalid)
            format = get_mtl_fmt_name(plfmt->name);
        if (format == MTLPixelFormatInvalid) {
            MP_ERR(mapper, "Format unsupported.\n");
            return -1;
        }

        size_t width  = CVPixelBufferGetWidthOfPlane(p->pbuf, i),
               height = CVPixelBufferGetHeightOfPlane(p->pbuf, i);

        CVReturn err = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            p->mtl_texture_cache,
            p->pbuf,
            NULL,
            format,
            width,
            height,
            i,
            &p->mtl_planes[i]);

        if (err != noErr) {
            MP_ERR(mapper, "error creating texture for plane %d: %d\n", i, err);
            return -1;
        }

#if HAVE_METAL
        if (mcache) {
            pl_tex pltex = pl_metal_tex_cache_get_corevideo(mcache->cache,
                p->mtl_planes[i], plfmt, width, height);
            if (!pltex) {
                MP_ERR(mapper, "Failed importing texture for plane %d.\n", i);
                return -1;
            }
            if (!mppl_wrap_tex(mapper->ra, pltex, &mcache->ratex[i])) {
                pl_metal_tex_cache_release(mcache->cache, pltex);
                return -1;
            }
            mcache->tex[i] = pltex;
            mapper->tex[i] = &mcache->ratex[i];
            continue;
        }
#endif

        id<MTLTexture> mtex = CVMetalTextureGetTexture(p->mtl_planes[i]);
        if (!mtex) {
            MP_ERR(mapper, "Missing Metal texture for plane %d.\n", i);
            return -1;
        }

        struct pl_tex_params tex_params = {
            .w = width,
            .h = height,
            .d = 0,
            .format = plfmt,
            .sampleable = true,
            .import_handle = PL_HANDLE_MTL_TEX,
            .shared_mem = (struct pl_shared_mem) {
                .handle = {
                    .handle = mtex,
                },
            },
        };

        pl_tex pltex = pl_tex_create(gpu, &tex_params);
        if (!pltex)
            return -1;

        struct ra_tex *ratex = talloc_ptrtype(NULL, ratex);
        int ret = mppl_wrap_tex(mapper->ra, pltex, ratex);
        if (!ret) {
            pl_tex_destroy(gpu, &pltex);
            talloc_free(ratex);
            return -1;
        }
        mapper->tex[i] = ratex;
    }

    return 0;
}

static void mapper_uninit(struct ra_hwdec_mapper *mapper)
{
    struct priv *p = mapper->priv;

    CVPixelBufferRelease(p->pbuf);
    p->pbuf = NULL;
#if HAVE_METAL
    struct vt_pl_metal_cache *mcache = p->interop_mapper_priv;
    if (mcache) {
        pl_metal_tex_cache_destroy(&mcache->cache);
        talloc_free(mcache);
    }
#endif
    p->interop_mapper_priv = NULL;
    if (p->mtl_texture_cache) {
        CVMetalTextureCacheFlush(p->mtl_texture_cache, 0);
        CFRelease(p->mtl_texture_cache);
        p->mtl_texture_cache = NULL;
    }
}

bool vt_pl_init(const struct ra_hwdec *hw)
{
    struct priv_owner *p = hw->priv;

    if (!check_hwdec(hw))
        return false;

    p->interop_init   = mapper_init;
    p->interop_uninit = mapper_uninit;
    p->interop_map    = mapper_map;
    p->interop_unmap  = mapper_unmap;

    return true;
}
