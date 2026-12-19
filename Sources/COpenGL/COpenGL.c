#include "COpenGL.h"
#include <stddef.h>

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
