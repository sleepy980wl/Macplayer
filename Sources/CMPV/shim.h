#ifndef MACPLAYER_CMPV_SHIM_H
#define MACPLAYER_CMPV_SHIM_H

// Clean-room shim for libmpv. Only the public libmpv headers are included;
// no IINA, mpv example, or PotPlayer code is used here.
#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>

#include <dlfcn.h>
#include <OpenGL/gl.h>

// OpenGL entry-point lookup for the Render API. The OpenGL framework
// on arm64 does NOT export CGLGetProcAddress (the linker says the
// symbol does not exist), so the loader is dlsym over the process:
// the app links the OpenGL framework, so every core GL entry point
// it exports is findable through RTLD_DEFAULT. (Swift's
// `import OpenGL` does not expose these C functions, so they live
// here instead of in Swift.)
static inline void *macplayer_gl_get_proc_address(const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

// Clear the default framebuffer to black. Used by VideoView before
// the player exists.
static inline void macplayer_gl_clear_black(void) {
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}

#endif
