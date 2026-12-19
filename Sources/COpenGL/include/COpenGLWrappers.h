#ifndef COPENGL_WRAPPERS_H
#define COPENGL_WRAPPERS_H

#include <OpenGL/CGLCurrent.h>
#include <OpenGL/CGLTypes.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <OpenGL/gl3ext.h>
#include <stdint.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// MARK: - CGL Context Management

static inline CGLError copengl_set_current_context(CGLContextObj _Nullable ctx) {
    return CGLSetCurrentContext(ctx);
}

static inline void copengl_release_context(CGLContextObj _Nonnull ctx) {
    CGLReleaseContext(ctx);
}

// MARK: - Shaders & Programs

static inline GLuint copengl_glCreateShader(GLenum type) {
    return glCreateShader(type);
}

static inline void copengl_glShaderSource(
    GLuint shader,
    GLsizei count,
    const GLchar * _Nullable const * _Nonnull string,
    const GLint * _Nullable length
) {
    glShaderSource(shader, count, string, length);
}

static inline void copengl_glCompileShader(GLuint shader) {
    glCompileShader(shader);
}

static inline void copengl_glGetShaderiv(GLuint shader, GLenum pname, GLint * _Nonnull params) {
    glGetShaderiv(shader, pname, params);
}

static inline void copengl_glGetShaderInfoLog(
    GLuint shader,
    GLsizei bufSize,
    GLsizei * _Nullable length,
    GLchar * _Nonnull infoLog
) {
    glGetShaderInfoLog(shader, bufSize, length, infoLog);
}

static inline void copengl_glDeleteShader(GLuint shader) {
    glDeleteShader(shader);
}

static inline GLboolean copengl_glIsShader(GLuint shader) {
    return glIsShader(shader);
}

static inline GLuint copengl_glCreateProgram(void) {
    return glCreateProgram();
}

static inline void copengl_glAttachShader(GLuint program, GLuint shader) {
    glAttachShader(program, shader);
}

static inline void copengl_glDetachShader(GLuint program, GLuint shader) {
    glDetachShader(program, shader);
}

static inline void copengl_glLinkProgram(GLuint program) {
    glLinkProgram(program);
}

static inline void copengl_glValidateProgram(GLuint program) {
    glValidateProgram(program);
}

static inline void copengl_glUseProgram(GLuint program) {
    glUseProgram(program);
}

static inline void copengl_glGetProgramiv(GLuint program, GLenum pname, GLint * _Nonnull params) {
    glGetProgramiv(program, pname, params);
}

static inline void copengl_glGetProgramInfoLog(
    GLuint program,
    GLsizei bufSize,
    GLsizei * _Nullable length,
    GLchar * _Nonnull infoLog
) {
    glGetProgramInfoLog(program, bufSize, length, infoLog);
}

static inline void copengl_glDeleteProgram(GLuint program) {
    glDeleteProgram(program);
}

static inline GLboolean copengl_glIsProgram(GLuint program) {
    return glIsProgram(program);
}

static inline void copengl_glGetAttachedShaders(
    GLuint program,
    GLsizei maxCount,
    GLsizei * _Nullable count,
    GLuint * _Nonnull shaders
) {
    glGetAttachedShaders(program, maxCount, count, shaders);
}

static inline void copengl_glBindAttribLocation(GLuint program, GLuint index, const GLchar * _Nonnull name) {
    glBindAttribLocation(program, index, name);
}

static inline GLint copengl_glGetAttribLocation(GLuint program, const GLchar * _Nonnull name) {
    return glGetAttribLocation(program, name);
}

static inline void copengl_glGetActiveAttrib(
    GLuint program,
    GLuint index,
    GLsizei bufSize,
    GLsizei * _Nullable length,
    GLint * _Nonnull size,
    GLenum * _Nonnull type,
    GLchar * _Nonnull name
) {
    glGetActiveAttrib(program, index, bufSize, length, size, type, name);
}

static inline void copengl_glGetActiveUniform(
    GLuint program,
    GLuint index,
    GLsizei bufSize,
    GLsizei * _Nullable length,
    GLint * _Nonnull size,
    GLenum * _Nonnull type,
    GLchar * _Nonnull name
) {
    glGetActiveUniform(program, index, bufSize, length, size, type, name);
}

static inline GLint copengl_glGetUniformLocation(GLuint program, const GLchar * _Nonnull name) {
    return glGetUniformLocation(program, name);
}

static inline GLuint copengl_glGetUniformBlockIndex(GLuint program, const GLchar * _Nonnull name) {
    return glGetUniformBlockIndex(program, name);
}

static inline void copengl_glUniformBlockBinding(GLuint program, GLuint blockIndex, GLuint binding) {
    glUniformBlockBinding(program, blockIndex, binding);
}

static inline void copengl_glGetActiveUniformBlockiv(
    GLuint program,
    GLuint blockIndex,
    GLenum pname,
    GLint * _Nonnull params
) {
    glGetActiveUniformBlockiv(program, blockIndex, pname, params);
}

static inline void copengl_glGetActiveUniformBlockName(
    GLuint program,
    GLuint blockIndex,
    GLsizei bufSize,
    GLsizei * _Nullable length,
    GLchar * _Nonnull name
) {
    glGetActiveUniformBlockName(program, blockIndex, bufSize, length, name);
}

static inline void copengl_glGetUniformIndices(
    GLuint program,
    GLsizei uniformCount,
    const GLchar * _Nullable const * _Nonnull uniformNames,
    GLuint * _Nonnull uniformIndices
) {
    glGetUniformIndices(program, uniformCount, uniformNames, uniformIndices);
}

static inline void copengl_glGetActiveUniformsiv(
    GLuint program,
    GLsizei uniformCount,
    const GLuint * _Nonnull uniformIndices,
    GLenum pname,
    GLint * _Nonnull params
) {
    glGetActiveUniformsiv(program, uniformCount, uniformIndices, pname, params);
}

static inline void copengl_glTransformFeedbackVaryings(
    GLuint program,
    GLsizei count,
    const GLchar * _Nullable const * _Nonnull varyings,
    GLenum bufferMode
) {
    glTransformFeedbackVaryings(program, count, varyings, bufferMode);
}

static inline void copengl_glGetTransformFeedbackVarying(
    GLuint program,
    GLuint index,
    GLsizei bufSize,
    GLsizei * _Nullable length,
    GLsizei * _Nonnull size,
    GLenum * _Nonnull type,
    GLchar * _Nonnull name
) {
    glGetTransformFeedbackVarying(program, index, bufSize, length, size, type, name);
}

static inline GLint copengl_glGetFragDataLocation(GLuint program, const GLchar * _Nonnull name) {
    return glGetFragDataLocation(program, name);
}

static inline void copengl_glGetUniformfv(GLuint program, GLint location, GLfloat * _Nonnull params) {
    glGetUniformfv(program, location, params);
}

static inline void copengl_glGetUniformiv(GLuint program, GLint location, GLint * _Nonnull params) {
    glGetUniformiv(program, location, params);
}

static inline void copengl_glGetUniformuiv(GLuint program, GLint location, GLuint * _Nonnull params) {
    glGetUniformuiv(program, location, params);
}

// MARK: - Uniforms

static inline void copengl_glUniform1f(GLint location, GLfloat v0) { glUniform1f(location, v0); }
static inline void copengl_glUniform2f(GLint location, GLfloat v0, GLfloat v1) { glUniform2f(location, v0, v1); }
static inline void copengl_glUniform3f(GLint location, GLfloat v0, GLfloat v1, GLfloat v2) { glUniform3f(location, v0, v1, v2); }
static inline void copengl_glUniform4f(GLint location, GLfloat v0, GLfloat v1, GLfloat v2, GLfloat v3) { glUniform4f(location, v0, v1, v2, v3); }

static inline void copengl_glUniform1i(GLint location, GLint v0) { glUniform1i(location, v0); }
static inline void copengl_glUniform2i(GLint location, GLint v0, GLint v1) { glUniform2i(location, v0, v1); }
static inline void copengl_glUniform3i(GLint location, GLint v0, GLint v1, GLint v2) { glUniform3i(location, v0, v1, v2); }
static inline void copengl_glUniform4i(GLint location, GLint v0, GLint v1, GLint v2, GLint v3) { glUniform4i(location, v0, v1, v2, v3); }

static inline void copengl_glUniform1ui(GLint location, GLuint v0) { glUniform1ui(location, v0); }
static inline void copengl_glUniform2ui(GLint location, GLuint v0, GLuint v1) { glUniform2ui(location, v0, v1); }
static inline void copengl_glUniform3ui(GLint location, GLuint v0, GLuint v1, GLuint v2) { glUniform3ui(location, v0, v1, v2); }
static inline void copengl_glUniform4ui(GLint location, GLuint v0, GLuint v1, GLuint v2, GLuint v3) { glUniform4ui(location, v0, v1, v2, v3); }

static inline void copengl_glUniform1fv(GLint location, GLsizei count, const GLfloat * _Nonnull value) { glUniform1fv(location, count, value); }
static inline void copengl_glUniform2fv(GLint location, GLsizei count, const GLfloat * _Nonnull value) { glUniform2fv(location, count, value); }
static inline void copengl_glUniform3fv(GLint location, GLsizei count, const GLfloat * _Nonnull value) { glUniform3fv(location, count, value); }
static inline void copengl_glUniform4fv(GLint location, GLsizei count, const GLfloat * _Nonnull value) { glUniform4fv(location, count, value); }

static inline void copengl_glUniform1iv(GLint location, GLsizei count, const GLint * _Nonnull value) { glUniform1iv(location, count, value); }
static inline void copengl_glUniform2iv(GLint location, GLsizei count, const GLint * _Nonnull value) { glUniform2iv(location, count, value); }
static inline void copengl_glUniform3iv(GLint location, GLsizei count, const GLint * _Nonnull value) { glUniform3iv(location, count, value); }
static inline void copengl_glUniform4iv(GLint location, GLsizei count, const GLint * _Nonnull value) { glUniform4iv(location, count, value); }

static inline void copengl_glUniform1uiv(GLint location, GLsizei count, const GLuint * _Nonnull value) { glUniform1uiv(location, count, value); }
static inline void copengl_glUniform2uiv(GLint location, GLsizei count, const GLuint * _Nonnull value) { glUniform2uiv(location, count, value); }
static inline void copengl_glUniform3uiv(GLint location, GLsizei count, const GLuint * _Nonnull value) { glUniform3uiv(location, count, value); }
static inline void copengl_glUniform4uiv(GLint location, GLsizei count, const GLuint * _Nonnull value) { glUniform4uiv(location, count, value); }

static inline void copengl_glUniformMatrix2fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix2fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix3fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix3fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix4fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix4fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix2x3fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix2x3fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix3x2fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix3x2fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix2x4fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix2x4fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix4x2fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix4x2fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix3x4fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix3x4fv(location, count, transpose, value); }
static inline void copengl_glUniformMatrix4x3fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat * _Nonnull value) { glUniformMatrix4x3fv(location, count, transpose, value); }

// MARK: - Buffers & Vertex Arrays

static inline void copengl_glGenBuffers(GLsizei n, GLuint * _Nonnull buffers) { glGenBuffers(n, buffers); }
static inline void copengl_glDeleteBuffers(GLsizei n, const GLuint * _Nonnull buffers) { glDeleteBuffers(n, buffers); }
static inline GLboolean copengl_glIsBuffer(GLuint buffer) { return glIsBuffer(buffer); }
static inline void copengl_glBindBuffer(GLenum target, GLuint buffer) { glBindBuffer(target, buffer); }
static inline void copengl_glBindBufferBase(GLenum target, GLuint index, GLuint buffer) { glBindBufferBase(target, index, buffer); }
static inline void copengl_glBindBufferRange(GLenum target, GLuint index, GLuint buffer, GLintptr offset, GLsizeiptr size) { glBindBufferRange(target, index, buffer, offset, size); }
static inline void copengl_glBufferData(GLenum target, GLsizeiptr size, const GLvoid * _Nullable data, GLenum usage) { glBufferData(target, size, data, usage); }
static inline void copengl_glBufferSubData(GLenum target, GLintptr offset, GLsizeiptr size, const GLvoid * _Nonnull data) { glBufferSubData(target, offset, size, data); }
static inline void copengl_glCopyBufferSubData(GLenum readTarget, GLenum writeTarget, GLintptr readOffset, GLintptr writeOffset, GLsizeiptr size) { glCopyBufferSubData(readTarget, writeTarget, readOffset, writeOffset, size); }
static inline void copengl_glGetBufferSubData(GLenum target, GLintptr offset, GLsizeiptr size, GLvoid * _Nonnull data) { glGetBufferSubData(target, offset, size, data); }
static inline void copengl_glGetBufferParameteri64v(GLenum target, GLenum pname, GLint64 * _Nonnull params) { glGetBufferParameteri64v(target, pname, params); }

static inline void copengl_glGenVertexArrays(GLsizei n, GLuint * _Nonnull arrays) { glGenVertexArrays(n, arrays); }
static inline void copengl_glDeleteVertexArrays(GLsizei n, const GLuint * _Nonnull arrays) { glDeleteVertexArrays(n, arrays); }
static inline GLboolean copengl_glIsVertexArray(GLuint array) { return glIsVertexArray(array); }
static inline void copengl_glBindVertexArray(GLuint array) { glBindVertexArray(array); }
static inline void copengl_glEnableVertexAttribArray(GLuint index) { glEnableVertexAttribArray(index); }
static inline void copengl_glDisableVertexAttribArray(GLuint index) { glDisableVertexAttribArray(index); }
static inline void copengl_glVertexAttribPointer(GLuint index, GLint size, GLenum type, GLboolean normalized, GLsizei stride, uintptr_t offset) {
    glVertexAttribPointer(index, size, type, normalized, stride, (const GLvoid *)offset);
}
static inline void copengl_glVertexAttribIPointer(GLuint index, GLint size, GLenum type, GLsizei stride, uintptr_t offset) {
    glVertexAttribIPointer(index, size, type, stride, (const GLvoid *)offset);
}
static inline void copengl_glVertexAttribDivisor(GLuint index, GLuint divisor) { glVertexAttribDivisor(index, divisor); }
static inline void copengl_glVertexAttrib1f(GLuint index, GLfloat x) { glVertexAttrib1f(index, x); }
static inline void copengl_glVertexAttrib2f(GLuint index, GLfloat x, GLfloat y) { glVertexAttrib2f(index, x, y); }
static inline void copengl_glVertexAttrib3f(GLuint index, GLfloat x, GLfloat y, GLfloat z) { glVertexAttrib3f(index, x, y, z); }
static inline void copengl_glVertexAttrib4f(GLuint index, GLfloat x, GLfloat y, GLfloat z, GLfloat w) { glVertexAttrib4f(index, x, y, z, w); }
static inline void copengl_glVertexAttribI4i(GLuint index, GLint x, GLint y, GLint z, GLint w) { glVertexAttribI4i(index, x, y, z, w); }
static inline void copengl_glVertexAttribI4ui(GLuint index, GLuint x, GLuint y, GLuint z, GLuint w) { glVertexAttribI4ui(index, x, y, z, w); }
static inline void copengl_glGetVertexAttribiv(GLuint index, GLenum pname, GLint * _Nonnull params) { glGetVertexAttribiv(index, pname, params); }
static inline void copengl_glGetVertexAttribfv(GLuint index, GLenum pname, GLfloat * _Nonnull params) { glGetVertexAttribfv(index, pname, params); }
static inline uintptr_t copengl_glGetVertexAttribOffset(GLuint index) {
    GLvoid *ptr = NULL;
    glGetVertexAttribPointerv(index, GL_VERTEX_ATTRIB_ARRAY_POINTER, &ptr);
    return (uintptr_t)ptr;
}

// MARK: - Textures & Samplers

static inline void copengl_glGenTextures(GLsizei n, GLuint * _Nonnull textures) { glGenTextures(n, textures); }
static inline void copengl_glDeleteTextures(GLsizei n, const GLuint * _Nonnull textures) { glDeleteTextures(n, textures); }
static inline GLboolean copengl_glIsTexture(GLuint texture) { return glIsTexture(texture); }
static inline void copengl_glActiveTexture(GLenum texture) { glActiveTexture(texture); }
static inline void copengl_glBindTexture(GLenum target, GLuint texture) { glBindTexture(target, texture); }
static inline void copengl_glTexImage2D(GLenum target, GLint level, GLint internalformat, GLsizei width, GLsizei height, GLint border, GLenum format, GLenum type, const GLvoid * _Nullable data) {
    glTexImage2D(target, level, internalformat, width, height, border, format, type, data);
}
static inline void copengl_glTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLsizei width, GLsizei height, GLenum format, GLenum type, const GLvoid * _Nullable data) {
    glTexSubImage2D(target, level, xoffset, yoffset, width, height, format, type, data);
}
static inline void copengl_glTexImage3D(GLenum target, GLint level, GLint internalformat, GLsizei width, GLsizei height, GLsizei depth, GLint border, GLenum format, GLenum type, const GLvoid * _Nullable data) {
    glTexImage3D(target, level, internalformat, width, height, depth, border, format, type, data);
}
static inline void copengl_glTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint zoffset, GLsizei width, GLsizei height, GLsizei depth, GLenum format, GLenum type, const GLvoid * _Nullable data) {
    glTexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height, depth, format, type, data);
}
static inline void copengl_glTexStorage2D(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width, GLsizei height) {
    glTexStorage2D(target, levels, internalformat, width, height);
}
static inline void copengl_glTexStorage3D(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width, GLsizei height, GLsizei depth) {
    glTexStorage3D(target, levels, internalformat, width, height, depth);
}
static inline void copengl_glCopyTexImage2D(GLenum target, GLint level, GLenum internalformat, GLint x, GLint y, GLsizei width, GLsizei height, GLint border) {
    glCopyTexImage2D(target, level, internalformat, x, y, width, height, border);
}
static inline void copengl_glCopyTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint x, GLint y, GLsizei width, GLsizei height) {
    glCopyTexSubImage2D(target, level, xoffset, yoffset, x, y, width, height);
}
static inline void copengl_glCopyTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint zoffset, GLint x, GLint y, GLsizei width, GLsizei height) {
    glCopyTexSubImage3D(target, level, xoffset, yoffset, zoffset, x, y, width, height);
}
static inline void copengl_glCompressedTexImage2D(GLenum target, GLint level, GLenum internalformat, GLsizei width, GLsizei height, GLint border, GLsizei imageSize, const GLvoid * _Nullable data) {
    glCompressedTexImage2D(target, level, internalformat, width, height, border, imageSize, data);
}
static inline void copengl_glCompressedTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLsizei width, GLsizei height, GLenum format, GLsizei imageSize, const GLvoid * _Nullable data) {
    glCompressedTexSubImage2D(target, level, xoffset, yoffset, width, height, format, imageSize, data);
}
static inline void copengl_glCompressedTexImage3D(GLenum target, GLint level, GLenum internalformat, GLsizei width, GLsizei height, GLsizei depth, GLint border, GLsizei imageSize, const GLvoid * _Nullable data) {
    glCompressedTexImage3D(target, level, internalformat, width, height, depth, border, imageSize, data);
}
static inline void copengl_glCompressedTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint zoffset, GLsizei width, GLsizei height, GLsizei depth, GLenum format, GLsizei imageSize, const GLvoid * _Nullable data) {
    glCompressedTexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height, depth, format, imageSize, data);
}
static inline void copengl_glGenerateMipmap(GLenum target) { glGenerateMipmap(target); }
static inline void copengl_glTexParameteri(GLenum target, GLenum pname, GLint param) { glTexParameteri(target, pname, param); }
static inline void copengl_glTexParameterf(GLenum target, GLenum pname, GLfloat param) { glTexParameterf(target, pname, param); }
static inline void copengl_glTexParameteriv(GLenum target, GLenum pname, const GLint * _Nonnull params) { glTexParameteriv(target, pname, params); }
static inline void copengl_glGetTexParameteriv(GLenum target, GLenum pname, GLint * _Nonnull params) { glGetTexParameteriv(target, pname, params); }
static inline void copengl_glGetTexParameterfv(GLenum target, GLenum pname, GLfloat * _Nonnull params) { glGetTexParameterfv(target, pname, params); }

static inline void copengl_glGenSamplers(GLsizei count, GLuint * _Nonnull samplers) { glGenSamplers(count, samplers); }
static inline void copengl_glDeleteSamplers(GLsizei count, const GLuint * _Nonnull samplers) { glDeleteSamplers(count, samplers); }
static inline GLboolean copengl_glIsSampler(GLuint sampler) { return glIsSampler(sampler); }
static inline void copengl_glBindSampler(GLuint unit, GLuint sampler) { glBindSampler(unit, sampler); }
static inline void copengl_glSamplerParameteri(GLuint sampler, GLenum pname, GLint param) { glSamplerParameteri(sampler, pname, param); }
static inline void copengl_glSamplerParameterf(GLuint sampler, GLenum pname, GLfloat param) { glSamplerParameterf(sampler, pname, param); }
static inline void copengl_glGetSamplerParameteriv(GLuint sampler, GLenum pname, GLint * _Nonnull params) { glGetSamplerParameteriv(sampler, pname, params); }
static inline void copengl_glGetSamplerParameterfv(GLuint sampler, GLenum pname, GLfloat * _Nonnull params) { glGetSamplerParameterfv(sampler, pname, params); }

// MARK: - Framebuffers & Renderbuffers

static inline void copengl_glGenFramebuffers(GLsizei n, GLuint * _Nonnull framebuffers) { glGenFramebuffers(n, framebuffers); }
static inline void copengl_glDeleteFramebuffers(GLsizei n, const GLuint * _Nonnull framebuffers) { glDeleteFramebuffers(n, framebuffers); }
static inline GLboolean copengl_glIsFramebuffer(GLuint framebuffer) { return glIsFramebuffer(framebuffer); }
static inline void copengl_glBindFramebuffer(GLenum target, GLuint framebuffer) { glBindFramebuffer(target, framebuffer); }
static inline void copengl_glFramebufferTexture2D(GLenum target, GLenum attachment, GLenum textarget, GLuint texture, GLint level) {
    glFramebufferTexture2D(target, attachment, textarget, texture, level);
}
static inline void copengl_glFramebufferTextureLayer(GLenum target, GLenum attachment, GLuint texture, GLint level, GLint layer) {
    glFramebufferTextureLayer(target, attachment, texture, level, layer);
}
static inline void copengl_glFramebufferRenderbuffer(GLenum target, GLenum attachment, GLenum renderbuffertarget, GLuint renderbuffer) {
    glFramebufferRenderbuffer(target, attachment, renderbuffertarget, renderbuffer);
}
static inline GLenum copengl_glCheckFramebufferStatus(GLenum target) { return glCheckFramebufferStatus(target); }
static inline void copengl_glDrawBuffers(GLsizei n, const GLenum * _Nonnull bufs) { glDrawBuffers(n, bufs); }
static inline void copengl_glReadBuffer(GLenum src) { glReadBuffer(src); }
static inline void copengl_glBlitFramebuffer(GLint srcX0, GLint srcY0, GLint srcX1, GLint srcY1, GLint dstX0, GLint dstY0, GLint dstX1, GLint dstY1, GLbitfield mask, GLenum filter) {
    glBlitFramebuffer(srcX0, srcY0, srcX1, srcY1, dstX0, dstY0, dstX1, dstY1, mask, filter);
}
static inline void copengl_glGetFramebufferAttachmentParameteriv(GLenum target, GLenum attachment, GLenum pname, GLint * _Nonnull params) {
    glGetFramebufferAttachmentParameteriv(target, attachment, pname, params);
}

static inline void copengl_glGenRenderbuffers(GLsizei n, GLuint * _Nonnull renderbuffers) { glGenRenderbuffers(n, renderbuffers); }
static inline void copengl_glDeleteRenderbuffers(GLsizei n, const GLuint * _Nonnull renderbuffers) { glDeleteRenderbuffers(n, renderbuffers); }
static inline GLboolean copengl_glIsRenderbuffer(GLuint renderbuffer) { return glIsRenderbuffer(renderbuffer); }
static inline void copengl_glBindRenderbuffer(GLenum target, GLuint renderbuffer) { glBindRenderbuffer(target, renderbuffer); }
static inline void copengl_glRenderbufferStorage(GLenum target, GLenum internalformat, GLsizei width, GLsizei height) {
    glRenderbufferStorage(target, internalformat, width, height);
}
static inline void copengl_glRenderbufferStorageMultisample(GLenum target, GLsizei samples, GLenum internalformat, GLsizei width, GLsizei height) {
    glRenderbufferStorageMultisample(target, samples, internalformat, width, height);
}
static inline void copengl_glGetRenderbufferParameteriv(GLenum target, GLenum pname, GLint * _Nonnull params) {
    glGetRenderbufferParameteriv(target, pname, params);
}

// MARK: - Draw, Clear & State

static inline void copengl_glClear(GLbitfield mask) { glClear(mask); }
static inline void copengl_glClearColor(GLfloat red, GLfloat green, GLfloat blue, GLfloat alpha) { glClearColor(red, green, blue, alpha); }
static inline void copengl_glClearDepth(GLdouble depth) { glClearDepth(depth); }
static inline void copengl_glClearStencil(GLint s) { glClearStencil(s); }
static inline void copengl_glClearBufferfv(GLenum buffer, GLint drawbuffer, const GLfloat * _Nonnull value) { glClearBufferfv(buffer, drawbuffer, value); }
static inline void copengl_glClearBufferiv(GLenum buffer, GLint drawbuffer, const GLint * _Nonnull value) { glClearBufferiv(buffer, drawbuffer, value); }
static inline void copengl_glClearBufferuiv(GLenum buffer, GLint drawbuffer, const GLuint * _Nonnull value) { glClearBufferuiv(buffer, drawbuffer, value); }
static inline void copengl_glClearBufferfi(GLenum buffer, GLint drawbuffer, GLfloat depth, GLint stencil) { glClearBufferfi(buffer, drawbuffer, depth, stencil); }

static inline void copengl_glDrawArrays(GLenum mode, GLint first, GLsizei count) { glDrawArrays(mode, first, count); }
static inline void copengl_glDrawElements(GLenum mode, GLsizei count, GLenum type, uintptr_t offset) {
    glDrawElements(mode, count, type, (const GLvoid *)offset);
}
static inline void copengl_glDrawArraysInstanced(GLenum mode, GLint first, GLsizei count, GLsizei instancecount) {
    glDrawArraysInstanced(mode, first, count, instancecount);
}
static inline void copengl_glDrawElementsInstanced(GLenum mode, GLsizei count, GLenum type, uintptr_t offset, GLsizei instancecount) {
    glDrawElementsInstanced(mode, count, type, (const GLvoid *)offset, instancecount);
}
static inline void copengl_glDrawRangeElements(GLenum mode, GLuint start, GLuint end, GLsizei count, GLenum type, uintptr_t offset) {
    glDrawRangeElements(mode, start, end, count, type, (const GLvoid *)offset);
}
static inline void copengl_glPrimitiveRestartIndex(GLuint index) { glPrimitiveRestartIndex(index); }

static inline void copengl_glViewport(GLint x, GLint y, GLsizei width, GLsizei height) { glViewport(x, y, width, height); }
static inline void copengl_glScissor(GLint x, GLint y, GLsizei width, GLsizei height) { glScissor(x, y, width, height); }
static inline void copengl_glEnable(GLenum cap) { glEnable(cap); }
static inline void copengl_glDisable(GLenum cap) { glDisable(cap); }
static inline GLboolean copengl_glIsEnabled(GLenum cap) { return glIsEnabled(cap); }

static inline void copengl_glBlendFunc(GLenum sfactor, GLenum dfactor) { glBlendFunc(sfactor, dfactor); }
static inline void copengl_glBlendFuncSeparate(GLenum sfactorRGB, GLenum dfactorRGB, GLenum sfactorAlpha, GLenum dfactorAlpha) {
    glBlendFuncSeparate(sfactorRGB, dfactorRGB, sfactorAlpha, dfactorAlpha);
}
static inline void copengl_glBlendEquation(GLenum mode) { glBlendEquation(mode); }
static inline void copengl_glBlendEquationSeparate(GLenum modeRGB, GLenum modeAlpha) { glBlendEquationSeparate(modeRGB, modeAlpha); }
static inline void copengl_glBlendColor(GLfloat red, GLfloat green, GLfloat blue, GLfloat alpha) { glBlendColor(red, green, blue, alpha); }

static inline void copengl_glDepthFunc(GLenum func) { glDepthFunc(func); }
static inline void copengl_glDepthMask(GLboolean flag) { glDepthMask(flag); }
static inline void copengl_glDepthRange(GLdouble nearVal, GLdouble farVal) { glDepthRange(nearVal, farVal); }

static inline void copengl_glStencilFunc(GLenum func, GLint ref, GLuint mask) { glStencilFunc(func, ref, mask); }
static inline void copengl_glStencilFuncSeparate(GLenum face, GLenum func, GLint ref, GLuint mask) { glStencilFuncSeparate(face, func, ref, mask); }
static inline void copengl_glStencilMask(GLuint mask) { glStencilMask(mask); }
static inline void copengl_glStencilMaskSeparate(GLenum face, GLuint mask) { glStencilMaskSeparate(face, mask); }
static inline void copengl_glStencilOp(GLenum sfail, GLenum dpfail, GLenum dppass) { glStencilOp(sfail, dpfail, dppass); }
static inline void copengl_glStencilOpSeparate(GLenum face, GLenum sfail, GLenum dpfail, GLenum dppass) { glStencilOpSeparate(face, sfail, dpfail, dppass); }

static inline void copengl_glColorMask(GLboolean red, GLboolean green, GLboolean blue, GLboolean alpha) { glColorMask(red, green, blue, alpha); }
static inline void copengl_glCullFace(GLenum mode) { glCullFace(mode); }
static inline void copengl_glFrontFace(GLenum mode) { glFrontFace(mode); }
static inline void copengl_glLineWidth(GLfloat width) { glLineWidth(width); }
static inline void copengl_glPolygonOffset(GLfloat factor, GLfloat units) { glPolygonOffset(factor, units); }
static inline void copengl_glSampleCoverage(GLfloat value, GLboolean invert) { glSampleCoverage(value, invert); }
static inline void copengl_glHint(GLenum target, GLenum mode) { glHint(target, mode); }
static inline void copengl_glPixelStorei(GLenum pname, GLint param) { glPixelStorei(pname, param); }
static inline void copengl_glFlush(void) { glFlush(); }
static inline void copengl_glFinish(void) { glFinish(); }
static inline void copengl_glReadPixels(GLint x, GLint y, GLsizei width, GLsizei height, GLenum format, GLenum type, GLvoid * _Nullable data) {
    glReadPixels(x, y, width, height, format, type, data);
}

// MARK: - Queries, Sync & Transform Feedback

static inline void copengl_glGenQueries(GLsizei n, GLuint * _Nonnull ids) { glGenQueries(n, ids); }
static inline void copengl_glDeleteQueries(GLsizei n, const GLuint * _Nonnull ids) { glDeleteQueries(n, ids); }
static inline GLboolean copengl_glIsQuery(GLuint id) { return glIsQuery(id); }
static inline void copengl_glBeginQuery(GLenum target, GLuint id) { glBeginQuery(target, id); }
static inline void copengl_glEndQuery(GLenum target) { glEndQuery(target); }
static inline void copengl_glGetQueryiv(GLenum target, GLenum pname, GLint * _Nonnull params) { glGetQueryiv(target, pname, params); }
static inline void copengl_glGetQueryObjectuiv(GLuint id, GLenum pname, GLuint * _Nonnull params) { glGetQueryObjectuiv(id, pname, params); }

static inline GLsync _Nullable copengl_glFenceSync(GLenum condition, GLbitfield flags) { return glFenceSync(condition, flags); }
static inline void copengl_glDeleteSync(GLsync _Nullable sync) { glDeleteSync(sync); }
static inline GLboolean copengl_glIsSync(GLsync _Nullable sync) { return glIsSync(sync); }
static inline GLenum copengl_glClientWaitSync(GLsync _Nonnull sync, GLbitfield flags, GLuint64 timeout) { return glClientWaitSync(sync, flags, timeout); }
static inline void copengl_glWaitSync(GLsync _Nonnull sync, GLbitfield flags, GLuint64 timeout) { glWaitSync(sync, flags, timeout); }
static inline void copengl_glGetSynciv(GLsync _Nonnull sync, GLenum pname, GLsizei bufSize, GLsizei * _Nullable length, GLint * _Nonnull values) {
    glGetSynciv(sync, pname, bufSize, length, values);
}

static inline void copengl_glGenTransformFeedbacks(GLsizei n, GLuint * _Nonnull ids) { glGenTransformFeedbacks(n, ids); }
static inline void copengl_glDeleteTransformFeedbacks(GLsizei n, const GLuint * _Nonnull ids) { glDeleteTransformFeedbacks(n, ids); }
static inline GLboolean copengl_glIsTransformFeedback(GLuint id) { return glIsTransformFeedback(id); }
static inline void copengl_glBindTransformFeedback(GLenum target, GLuint id) { glBindTransformFeedback(target, id); }
static inline void copengl_glBeginTransformFeedback(GLenum primitiveMode) { glBeginTransformFeedback(primitiveMode); }
static inline void copengl_glEndTransformFeedback(void) { glEndTransformFeedback(); }
static inline void copengl_glPauseTransformFeedback(void) { glPauseTransformFeedback(); }
static inline void copengl_glResumeTransformFeedback(void) { glResumeTransformFeedback(); }

// MARK: - Capabilities & State Queries

static inline GLenum copengl_glGetError(void) { return glGetError(); }
static inline void copengl_glGetIntegerv(GLenum pname, GLint * _Nonnull data) { glGetIntegerv(pname, data); }
static inline void copengl_glGetInteger64v(GLenum pname, GLint64 * _Nonnull data) { glGetInteger64v(pname, data); }
static inline void copengl_glGetIntegeri_v(GLenum target, GLuint index, GLint * _Nonnull data) { glGetIntegeri_v(target, index, data); }
static inline void copengl_glGetInteger64i_v(GLenum target, GLuint index, GLint64 * _Nonnull data) { glGetInteger64i_v(target, index, data); }
static inline void copengl_glGetFloatv(GLenum pname, GLfloat * _Nonnull data) { glGetFloatv(pname, data); }
static inline void copengl_glGetDoublev(GLenum pname, GLdouble * _Nonnull data) { glGetDoublev(pname, data); }
static inline void copengl_glGetBooleanv(GLenum pname, GLboolean * _Nonnull data) { glGetBooleanv(pname, data); }
static inline const GLubyte * _Nullable copengl_glGetString(GLenum name) { return glGetString(name); }
static inline const GLubyte * _Nullable copengl_glGetStringi(GLenum name, GLuint index) { return glGetStringi(name, index); }

#pragma clang diagnostic pop

#endif
