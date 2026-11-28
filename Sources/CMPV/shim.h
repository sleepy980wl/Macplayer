#ifndef MACPLAYER_CMPV_SHIM_H
#define MACPLAYER_CMPV_SHIM_H

// Clean-room shim for libmpv. Only the public libmpv headers are included;
// no IINA, mpv example, or PotPlayer code is used here.
#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>

#include <dlfcn.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>

// OpenGL entry-point lookup for the Render API. CGLGetProcAddress is
// the macOS loader (render_gl.h: "macOS: CGL is required"); dlsym is
// the fallback for any function CGL does not return. Declared here
// explicitly so this header does not depend on which CGL header the
// umbrella happens to pull in. (Swift's `import OpenGL` does not
// expose these C functions, so they live here instead of in Swift.)
extern void *CGLGetProcAddress(const char *functionName);

static inline void *macplayer_gl_get_proc_address(const char *name) {
    void *p = CGLGetProcAddress(name);
    return p ? p : dlsym(RTLD_DEFAULT, name);
}

// Clear the default framebuffer to black. Used by VideoView before
// the player exists.
static inline void macplayer_gl_clear_black(void) {
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}

#endif
