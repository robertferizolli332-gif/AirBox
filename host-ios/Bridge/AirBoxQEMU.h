#ifndef AIRBOX_QEMU_H
#define AIRBOX_QEMU_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*AirBoxQEMUFrameCallback)(const uint8_t *pixels,
                                       int width,
                                       int height,
                                       int stride,
                                       int bytesPerPixel,
                                       void *context);

/* Starts an in-process QEMU instance on a dedicated thread. Returns 0 on
 * success, -1 if the embedded QEMU engine was not compiled into this build. */
int airbox_qemu_start(int argc,
                      char **argv,
                      AirBoxQEMUFrameCallback frameCallback,
                      void *context);

void airbox_qemu_stop(void);
bool airbox_qemu_is_running(void);

#ifdef __cplusplus
}
#endif

#endif /* AIRBOX_QEMU_H */
