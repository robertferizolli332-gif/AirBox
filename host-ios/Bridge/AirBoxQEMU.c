/*
 * AirBoxQEMU.c - in-process libqemu-system-aarch64 integration for iOS.
 *
 * Compiled only when AIRBOX_ENABLE_LIBQEMU=1 (set by scripts/build-engine.sh
 * after Husk's iOS arm64 QEMU dylib has been staged into build-deps/).
 * A DisplayChangeListener receives dirty rectangles from QEMU's virtio-gpu
 * console and forwards BGRA frames to QEMUBridge for zero-copy IOSurface blits.
 */
#include "AirBoxQEMU.h"

typedef int airbox_qemu_translation_unit_guard;

#if AIRBOX_ENABLE_LIBQEMU

#include "qemu/osdep.h"
#include "ui/console.h"
#include "system/runstate.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int argc;
    char **argv;
    AirBoxQEMUFrameCallback frameCallback;
    void *context;
} AirBoxQEMUThreadArgs;

static DisplayChangeListener s_listener;
static DisplaySurface *s_surface = NULL;
static uint8_t *s_framebuffer = NULL;
static size_t s_framebufferBytes = 0;
static int s_frameWidth = 0;
static int s_frameHeight = 0;
static AirBoxQEMUFrameCallback s_frameCallback = NULL;
static void *s_frameContext = NULL;
static pthread_t s_vmThread;
static bool s_threadValid = false;
static bool s_running = false;
static pthread_mutex_t s_stateMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t s_stateCond = PTHREAD_COND_INITIALIZER;
static bool s_initialized = false;
static int s_initResult = -1;

/* QEMU's virtio-gpu 2D console uses PIXMAN_a8r8g8b8 (BGRA byte order on
 * little-endian arm64). Accept the equivalent 32-bit RGBA variant too. */
static bool airbox_format_bgra(pixman_format_code_t format)
{
    return format == PIXMAN_a8r8g8b8 || format == PIXMAN_x8r8g8b8;
}

static bool airbox_format_rgba(pixman_format_code_t format)
{
    return format == PIXMAN_b8g8r8a8 || format == PIXMAN_b8g8r8x8;
}

static void airbox_dcl_gfx_update(DisplayChangeListener *dcl, int x, int y, int w, int h)
{
    (void)dcl;
    if (s_surface == NULL || s_framebuffer == NULL || s_frameCallback == NULL) {
        return;
    }
    int surfaceWidth = surface_width(s_surface);
    int surfaceHeight = surface_height(s_surface);
    if (surfaceWidth != s_frameWidth || surfaceHeight != s_frameHeight) {
        return;
    }
    x = x < 0 ? 0 : x;
    y = y < 0 ? 0 : y;
    if (x + w > surfaceWidth) {
        w = surfaceWidth - x;
    }
    if (y + h > surfaceHeight) {
        h = surfaceHeight - y;
    }
    if (w <= 0 || h <= 0) {
        return;
    }

    const uint8_t *src = surface_data(s_surface);
    int srcStride = surface_stride(s_surface);
    int srcBpp = surface_bits_per_pixel(s_surface) / 8;
    pixman_format_code_t format = surface_format(s_surface);
    bool swapRB = airbox_format_rgba(format);

    for (int row = 0; row < h; ++row) {
        const uint8_t *in = src + (size_t)(y + row) * (size_t)srcStride + (size_t)x * (size_t)srcBpp;
        uint8_t *out = s_framebuffer + (size_t)(y + row) * (size_t)s_frameWidth * 4 + (size_t)x * 4;
        if (srcBpp != 4) {
            return;
        }
        for (int col = 0; col < w; ++col) {
            uint8_t b = swapRB ? in[2] : in[0];
            uint8_t g = in[1];
            uint8_t r = swapRB ? in[0] : in[2];
            out[0] = b;
            out[1] = g;
            out[2] = r;
            out[3] = 0xff;
            in += 4;
            out += 4;
        }
    }
    s_frameCallback(s_framebuffer, s_frameWidth, s_frameHeight, s_frameWidth * 4, 4, s_frameContext);
}

static void airbox_dcl_gfx_switch(DisplayChangeListener *dcl, struct DisplaySurface *new_surface)
{
    (void)dcl;
    s_surface = new_surface;
    if (new_surface == NULL) {
        return;
    }
    int width = surface_width(new_surface);
    int height = surface_height(new_surface);
    size_t bytes = (size_t)width * (size_t)height * 4;
    if (bytes != s_framebufferBytes) {
        uint8_t *buffer = (uint8_t *)calloc(1, bytes);
        if (buffer == NULL) {
            s_surface = NULL;
            return;
        }
        free(s_framebuffer);
        s_framebuffer = buffer;
        s_framebufferBytes = bytes;
        s_frameWidth = width;
        s_frameHeight = height;
    }
    airbox_dcl_gfx_update(dcl, 0, 0, width, height);
}

static bool airbox_dcl_gfx_check_format(DisplayChangeListener *dcl, pixman_format_code_t format)
{
    (void)dcl;
    return airbox_format_bgra(format) || airbox_format_rgba(format);
}

static const DisplayChangeListenerOps s_listenerOps = {
    .dpy_name = "airbox-iosurface",
    .dpy_gfx_update = airbox_dcl_gfx_update,
    .dpy_gfx_switch = airbox_dcl_gfx_switch,
    .dpy_gfx_check_format = airbox_dcl_gfx_check_format,
};

static void *airbox_qemu_thread(void *opaque)
{
    AirBoxQEMUThreadArgs *args = (AirBoxQEMUThreadArgs *)opaque;
    s_frameCallback = args->frameCallback;
    s_frameContext = args->context;

    qemu_init(args->argc, args->argv);
    memset(&s_listener, 0, sizeof(s_listener));
    register_displaychangelistener(&s_listener);

    pthread_mutex_lock(&s_stateMutex);
    s_running = true;
    s_initResult = 0;
    s_initialized = true;
    pthread_cond_broadcast(&s_stateCond);
    pthread_mutex_unlock(&s_stateMutex);

    qemu_main_loop();
    qemu_cleanup();

    pthread_mutex_lock(&s_stateMutex);
    s_running = false;
    pthread_mutex_unlock(&s_stateMutex);

    unregister_displaychangelistener(&s_listener);
    free(s_framebuffer);
    s_framebuffer = NULL;
    s_framebufferBytes = 0;
    s_surface = NULL;
    free(args->argv);
    free(args);
    return NULL;
}

int airbox_qemu_start(int argc,
                      char **argv,
                      AirBoxQEMUFrameCallback frameCallback,
                      void *context)
{
    pthread_mutex_lock(&s_stateMutex);
    if (s_running) {
        pthread_mutex_unlock(&s_stateMutex);
        return -1;
    }
    s_initialized = false;
    s_initResult = -1;
    pthread_mutex_unlock(&s_stateMutex);

    AirBoxQEMUThreadArgs *args = (AirBoxQEMUThreadArgs *)calloc(1, sizeof(*args));
    char **argvCopy = (char **)calloc((size_t)(argc + 1), sizeof(char *));
    if (args == NULL || argvCopy == NULL) {
        free(args);
        free(argvCopy);
        return -1;
    }
    for (int i = 0; i < argc; ++i) {
        argvCopy[i] = strdup(argv[i]);
        if (argvCopy[i] == NULL) {
            for (int j = 0; j < i; ++j) {
                free(argvCopy[j]);
            }
            free(argvCopy);
            free(args);
            return -1;
        }
    }
    args->argc = argc;
    args->argv = argvCopy;
    args->frameCallback = frameCallback;
    args->context = context;

    if (pthread_create(&s_vmThread, NULL, airbox_qemu_thread, args) != 0) {
        for (int i = 0; i < argc; ++i) {
            free(argvCopy[i]);
        }
        free(argvCopy);
        free(args);
        return -1;
    }
    s_threadValid = true;

    pthread_mutex_lock(&s_stateMutex);
    while (!s_initialized) {
        pthread_cond_wait(&s_stateCond, &s_stateMutex);
    }
    int result = s_initResult;
    pthread_mutex_unlock(&s_stateMutex);
    return result;
}

void airbox_qemu_stop(void)
{
    pthread_mutex_lock(&s_stateMutex);
    bool active = s_running;
    pthread_mutex_unlock(&s_stateMutex);
    if (active) {
        qemu_system_shutdown_request(SHUTDOWN_CAUSE_HOST_QMP_QUIT);
    }
    if (s_threadValid) {
        pthread_join(s_vmThread, NULL);
        s_threadValid = false;
    }
}

bool airbox_qemu_is_running(void)
{
    pthread_mutex_lock(&s_stateMutex);
    bool running = s_running;
    pthread_mutex_unlock(&s_stateMutex);
    return running;
}

#else /* !AIRBOX_ENABLE_LIBQEMU */

/* Stub implementations so the native shell always links when the preloaded
 * QEMU dylib is unavailable (for example when Husk's iOS build fails on a CI
 * runner). QEMUBridge still calls airbox_qemu_stop() on shutdown regardless
 * of which engine was selected at build time. */

int airbox_qemu_start(int argc,
                      char **argv,
                      AirBoxQEMUFrameCallback frameCallback,
                      void *context)
{
    (void)argc;
    (void)argv;
    (void)frameCallback;
    (void)context;
    return -1;
}

void airbox_qemu_stop(void)
{
}

bool airbox_qemu_is_running(void)
{
    return false;
}

#endif /* AIRBOX_ENABLE_LIBQEMU */
