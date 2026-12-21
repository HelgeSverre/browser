#ifndef COPENGL_H
#define COPENGL_H

#ifndef GL_SILENCE_DEPRECATION
#define GL_SILENCE_DEPRECATION 1
#endif

#include <OpenGL/CGLCurrent.h>
#include <OpenGL/CGLTypes.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <OpenGL/gl3ext.h>
#include <stdint.h>

#include "COpenGLWrappers.h"

/// Creates an offscreen hardware-accelerated OpenGL 4.1 Core Profile CGL context.
/// Returns NULL if no matching pixel format or context can be created.
CGLContextObj _Nullable copengl_create_core_context(void);

/// Returns a process-wide monotonically increasing identifier for a CGL context.
uint64_t copengl_next_context_id(void);

/// Ensures `ctx` is current on the calling thread, using a thread-local cache
/// guarded against external `CGLSetCurrentContext` calls and pointer reuse.
CGLError copengl_make_current_context(CGLContextObj _Nullable ctx, uint64_t context_id);

/// Sets the current context without a cache hit key, keeping the thread-local cache synchronized.
CGLError copengl_set_current_context(CGLContextObj _Nullable ctx);

/// Unbinds `ctx` from the calling thread and clears the thread-local cache if it matches `ctx`.
void copengl_clear_current_context(CGLContextObj _Nonnull ctx);

#endif
