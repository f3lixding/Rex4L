// GTK samples GL_TEXTURE_2D. macOS exposes an IOSurface only as a rectangle
// texture, so copy it to an immutable (from GTK's perspective) 2D texture.
#define GL_SILENCE_DEPRECATION
#include <OpenGL/gl3.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/CGLIOSurface.h>
#include <stdlib.h>

typedef struct {
    CGLContextObj context;
    GLuint texture;
} RexImage;

// Use a private context in GDK's share group. Never bind a GTK context on
// a worker or modify the compositor's framebuffer/texture bindings.
CGLContextObj rex_blit_create(void) {
    CGLContextObj share = CGLGetCurrentContext(), ctx = NULL;
    if (!share || CGLCreateContext(CGLGetPixelFormat(share), share, &ctx)) return NULL;
    return ctx;
}

GLuint rex_image_id(RexImage *image) { return image->texture; }

void rex_image_destroy(void *data) {
    RexImage *image = data;
    CGLContextObj ctx = image->context, previous = CGLGetCurrentContext();
    if (CGLLockContext(ctx)) {
        CGLReleaseContext(ctx);
        free(image);
        return;
    }
    if (!CGLSetCurrentContext(ctx)) {
        glDeleteTextures(1, &image->texture);
        CGLSetCurrentContext(previous);
    }
    CGLUnlockContext(ctx);
    CGLReleaseContext(ctx);
    free(image);
}

RexImage *rex_blit(CGLContextObj ctx, IOSurfaceRef surface, int width, int height) {
    CGLContextObj previous = CGLGetCurrentContext();
    RexImage *image = NULL;
    GLuint source = 0, dest = 0, fbo[2] = {0};
    if (CGLLockContext(ctx)) return NULL;
    if (CGLSetCurrentContext(ctx)) goto unlock;
    glGenTextures(1, &source);
    glBindTexture(GL_TEXTURE_RECTANGLE, source);
    if (CGLTexImageIOSurface2D(ctx, GL_TEXTURE_RECTANGLE, GL_RGBA8, width, height,
                              GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, surface, 0)) goto done;
    glGenFramebuffers(2, fbo);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, fbo[0]);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, source, 0);
    if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) goto done;
    glGenTextures(1, &dest);
    glBindTexture(GL_TEXTURE_2D, dest);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, fbo[1]);
    glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, dest, 0);
    if (glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) goto done;
    glBlitFramebuffer(0, 0, width, height, 0, 0, width, height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    // The next Metal draw can overwrite the source as soon as we return.
    glFinish();
    if (glGetError() != GL_NO_ERROR) goto done;
    image = malloc(sizeof *image);
    if (image) *image = (RexImage){ CGLRetainContext(ctx), dest };
done:
    glDeleteFramebuffers(2, fbo);
    glDeleteTextures(1, &source);
    glBindTexture(GL_TEXTURE_2D, 0);
    if (!image) glDeleteTextures(1, &dest);
    CGLSetCurrentContext(previous);
unlock:
    CGLUnlockContext(ctx);
    return image;
}
