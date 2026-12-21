#include "COpenGL.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>

static _Atomic uint64_t copengl_context_id_counter = 1;
static _Thread_local CGLContextObj copengl_tls_current_context = NULL;
static _Thread_local uint64_t copengl_tls_current_context_id = 0;
static pthread_once_t copengl_tls_key_once = PTHREAD_ONCE_INIT;
static pthread_key_t copengl_tls_cleanup_key;

static void copengl_tls_destructor(void *value) {
    CGLContextObj ctx = (CGLContextObj)value;
    if (ctx != NULL) {
        if (CGLGetCurrentContext() == ctx) {
            CGLSetCurrentContext(NULL);
        }
        CGLReleaseContext(ctx);
    }
    copengl_tls_current_context = NULL;
    copengl_tls_current_context_id = 0;
}

static void copengl_create_tls_key(void) {
    pthread_key_create(&copengl_tls_cleanup_key, copengl_tls_destructor);
}

static inline void copengl_ensure_tls_key(void) {
    pthread_once(&copengl_tls_key_once, copengl_create_tls_key);
}

uint64_t copengl_next_context_id(void) {
    return atomic_fetch_add_explicit(&copengl_context_id_counter, 1, memory_order_relaxed);
}

CGLError copengl_make_current_context(CGLContextObj _Nullable ctx, uint64_t context_id) {
    if (ctx == NULL) {
        CGLContextObj prev = copengl_tls_current_context;
        if (prev != NULL || CGLGetCurrentContext() != NULL) {
            CGLError err = CGLSetCurrentContext(NULL);
            if (err == kCGLNoError) {
                copengl_tls_current_context = NULL;
                copengl_tls_current_context_id = 0;
                if (prev != NULL) {
                    pthread_setspecific(copengl_tls_cleanup_key, NULL);
                    CGLReleaseContext(prev);
                }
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
    CGLContextObj prev = copengl_tls_current_context;
    uint64_t prev_id = copengl_tls_current_context_id;
    CGLError err = CGLSetCurrentContext(ctx);
    if (err != kCGLNoError) {
        return err;
    }
    // External CGLSetCurrentContext call may have replaced the active context while
    // this exact live context remained retained in TLS: do not double-retain.
    if (context_id != 0 && prev == ctx && prev_id == context_id) {
        return kCGLNoError;
    }
    // Retain the new context before releasing the previous one so refcount never hits 0
    // if the pointers match across an unkeyed (context_id == 0) rebind.
    CGLRetainContext(ctx);
    copengl_ensure_tls_key();
    copengl_tls_current_context = ctx;
    copengl_tls_current_context_id = context_id;
    pthread_setspecific(copengl_tls_cleanup_key, ctx);
    if (prev != NULL) {
        CGLReleaseContext(prev);
    }
    return kCGLNoError;
}

CGLError copengl_set_current_context(CGLContextObj _Nullable ctx) {
    return copengl_make_current_context(ctx, 0);
}

void copengl_clear_current_context(CGLContextObj _Nonnull ctx) {
    if (copengl_tls_current_context == ctx) {
        if (CGLGetCurrentContext() == ctx) {
            CGLSetCurrentContext(NULL);
        }
        copengl_tls_current_context = NULL;
        copengl_tls_current_context_id = 0;
        pthread_setspecific(copengl_tls_cleanup_key, NULL);
        CGLReleaseContext(ctx);
    } else if (CGLGetCurrentContext() == ctx) {
        CGLSetCurrentContext(NULL);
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
