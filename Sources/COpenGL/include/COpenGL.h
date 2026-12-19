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

#include "COpenGLWrappers.h"

/// Creates an offscreen hardware-accelerated OpenGL 4.1 Core Profile CGL context.
/// Returns NULL if no matching pixel format or context can be created.
CGLContextObj _Nullable copengl_create_core_context(void);

#endif
