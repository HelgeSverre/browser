#include "COpenGL.h"
#include <stdatomic.h>
#include <stddef.h>

static _Atomic uint64_t copengl_context_id_counter = 1;
static _Thread_local CGLContextObj copengl_tls_current_context = NULL;
static _Thread_local uint64_t copengl_tls_current_context_id = 0;

uint64_t copengl_next_context_id(void) {
    return atomic_fetch_add_explicit(&copengl_context_id_counter, 1, memory_order_relaxed);
}

CGLError copengl_make_current_context(CGLContextObj _Nullable ctx, uint64_t context_id) {
    if (ctx == NULL) {
        if (copengl_tls_current_context != NULL || CGLGetCurrentContext() != NULL) {
            CGLError err = CGLSetCurrentContext(NULL);
            if (err == kCGLNoError) {
                copengl_tls_current_context = NULL;
                copengl_tls_current_context_id = 0;
            }
            return err;
        }
        return kCGLNoError;
    }
    if (context_id != 0 &&
        copengl_tls_current_context == ctx &&
        copengl_tls_current_context_id == context_id &&
        CGLGetCurrentContext() == ctx) {
        return kCGLNoError;
    }
    CGLError err = CGLSetCurrentContext(ctx);
    if (err == kCGLNoError) {
        copengl_tls_current_context = ctx;
        copengl_tls_current_context_id = context_id;
    }
    return err;
}

CGLError copengl_set_current_context(CGLContextObj _Nullable ctx) {
    return copengl_make_current_context(ctx, 0);
}

void copengl_clear_current_context(CGLContextObj _Nonnull ctx) {
    if (copengl_tls_current_context == ctx || CGLGetCurrentContext() == ctx) {
        CGLSetCurrentContext(NULL);
        copengl_tls_current_context = NULL;
        copengl_tls_current_context_id = 0;
    }
}

CGLContextObj _Nullable copengl_create_core_context(void) {
    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)24,
        kCGLPFAAlphaSize, (CGLPixelFormatAttribute)8,
        kCGLPFADepthSize, (CGLPixelFormatAttribute)24,
        kCGLPFAStencilSize, (CGLPixelFormatAttribute)8,
        kCGLPFAAllowOfflineRenderers,
        (CGLPixelFormatAttribute)0
    };
    CGLPixelFormatObj pixelFormat = NULL;
    GLint numPixelFormats = 0;
    CGLError err = CGLChoosePixelFormat(attrs, &pixelFormat, &numPixelFormats);
    if (err != kCGLNoError || pixelFormat == NULL) {
        // Fall back without kCGLPFAAccelerated for headless/software-rendered CI environments.
        CGLPixelFormatAttribute fallbackAttrs[] = {
            kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
            kCGLPFAColorSize, (CGLPixelFormatAttribute)24,
            kCGLPFAAlphaSize, (CGLPixelFormatAttribute)8,
            kCGLPFADepthSize, (CGLPixelFormatAttribute)24,
            kCGLPFAStencilSize, (CGLPixelFormatAttribute)8,
            (CGLPixelFormatAttribute)0
        };
        err = CGLChoosePixelFormat(fallbackAttrs, &pixelFormat, &numPixelFormats);
        if (err != kCGLNoError || pixelFormat == NULL) {
            return NULL;
        }
    }
    CGLContextObj ctx = NULL;
    err = CGLCreateContext(pixelFormat, NULL, &ctx);
    CGLDestroyPixelFormat(pixelFormat);
    if (err != kCGLNoError || ctx == NULL) {
        return NULL;
    }
    return ctx;
}
