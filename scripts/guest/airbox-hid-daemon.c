/*
 * airbox-hid-daemon - guest-side Siri Remote input bridge for AirBox.
 *
 * Reads packed 6-byte AirBoxHIDPacket frames from the VirtIO serial port
 * /dev/virtio-ports/com.airbox.hid and injects Linux input events through
 * /dev/uinput so the tvOS guest sees relative pointer motion and button taps.
 *
 * Build with aarch64-linux-gnu-gcc -O2 -static -o airbox-hid-daemon ...
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define AIRBOX_HID_PORT "/dev/virtio-ports/com.airbox.hid"
#define AIRBOX_UINPUT_DEV "/dev/uinput"

#define AIRBOX_HID_MOVE      0
#define AIRBOX_HID_SELECT    1
#define AIRBOX_HID_MENU      2
#define AIRBOX_HID_HOME      3
#define AIRBOX_HID_PLAYPAUSE 4

typedef struct __attribute__((packed)) {
    uint8_t type;
    int16_t dx;
    int16_t dy;
    uint8_t buttons;
} AirBoxHIDPacket;

static int airbox_uinput_open(void)
{
    int fd = open(AIRBOX_UINPUT_DEV, O_WRONLY | O_NONBLOCK);
    if (fd < 0) {
        perror("open " AIRBOX_UINPUT_DEV);
        return -1;
    }

    if (ioctl(fd, UI_SET_EVBIT, EV_KEY) < 0 ||
        ioctl(fd, UI_SET_EVBIT, EV_REL) < 0 ||
        ioctl(fd, UI_SET_EVBIT, EV_SYN) < 0 ||
        ioctl(fd, UI_SET_RELBIT, REL_X) < 0 ||
        ioctl(fd, UI_SET_RELBIT, REL_Y) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, BTN_LEFT) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, BTN_TOUCH) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, KEY_BACK) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, KEY_HOMEPAGE) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, KEY_PLAYPAUSE) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, KEY_ENTER) < 0) {
        perror("uinput capability setup");
        close(fd);
        return -1;
    }

    struct uinput_setup setup;
    memset(&setup, 0, sizeof(setup));
    setup.id.bustype = BUS_VIRTUAL;
    setup.id.vendor = 0x05ac;
    setup.id.product = 0xA1B0;
    setup.id.version = 1;
    snprintf(setup.name, UINPUT_MAX_NAME_SIZE, "AirBox Siri Remote");
    if (ioctl(fd, UI_DEV_SETUP, &setup) < 0 || ioctl(fd, UI_DEV_CREATE) < 0) {
        perror("uinput device creation");
        close(fd);
        return -1;
    }
    return fd;
}

static int airbox_emit(int fd, uint16_t type, uint16_t code, int32_t value)
{
    struct input_event event;
    memset(&event, 0, sizeof(event));
    event.type = type;
    event.code = code;
    event.value = value;
    ssize_t written = write(fd, &event, sizeof(event));
    if (written != (ssize_t)sizeof(event)) {
        return -1;
    }
    return 0;
}

static int airbox_sync(int fd)
{
    return airbox_emit(fd, EV_SYN, SYN_REPORT, 0);
}

static int airbox_tap_key(int fd, uint16_t code)
{
    if (airbox_emit(fd, EV_KEY, code, 1) < 0 ||
        airbox_sync(fd) < 0 ||
        airbox_emit(fd, EV_KEY, code, 0) < 0 ||
        airbox_sync(fd) < 0) {
        return -1;
    }
    return 0;
}

static int airbox_handle_packet(int uinput, const AirBoxHIDPacket *packet)
{
    switch (packet->type) {
    case AIRBOX_HID_MOVE:
        if (airbox_emit(uinput, EV_REL, REL_X, packet->dx) < 0 ||
            airbox_emit(uinput, EV_REL, REL_Y, packet->dy) < 0 ||
            airbox_sync(uinput) < 0) {
            return -1;
        }
        return 0;
    case AIRBOX_HID_SELECT:
        if (packet->buttons == 0) {
            return 0;
        }
        return airbox_tap_key(uinput, BTN_LEFT);
    case AIRBOX_HID_MENU:
        return airbox_tap_key(uinput, KEY_BACK);
    case AIRBOX_HID_HOME:
        return airbox_tap_key(uinput, KEY_HOMEPAGE);
    case AIRBOX_HID_PLAYPAUSE:
        return airbox_tap_key(uinput, KEY_PLAYPAUSE);
    default:
        return 0;
    }
}

int main(void)
{
    int uinput = airbox_uinput_open();
    if (uinput < 0) {
        return 1;
    }

    int port = -1;
    for (int attempt = 0; attempt < 600; ++attempt) {
        port = open(AIRBOX_HID_PORT, O_RDONLY | O_NONBLOCK);
        if (port >= 0) {
            break;
        }
        if (errno != ENOENT && errno != EAGAIN) {
            perror("open " AIRBOX_HID_PORT);
            close(uinput);
            return 1;
        }
        usleep(50000);
    }
    if (port < 0) {
        fprintf(stderr, "airbox-hid-daemon: %s did not appear\n", AIRBOX_HID_PORT);
        close(uinput);
        return 1;
    }

    uint8_t buffer[sizeof(AirBoxHIDPacket) * 64];
    size_t buffered = 0;
    for (;;) {
        struct pollfd pfd = { .fd = port, .events = POLLIN, .revents = 0 };
        int ready = poll(&pfd, 1, 250);
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            perror("poll");
            break;
        }
        if (ready == 0) {
            continue;
        }
        if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) {
            break;
        }
        ssize_t count = read(port, buffer + buffered, sizeof(buffer) - buffered);
        if (count < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue;
            }
            perror("read " AIRBOX_HID_PORT);
            break;
        }
        if (count == 0) {
            break;
        }
        buffered += (size_t)count;

        size_t offset = 0;
        while (buffered - offset >= sizeof(AirBoxHIDPacket)) {
            AirBoxHIDPacket packet;
            memcpy(&packet, buffer + offset, sizeof(packet));
            offset += sizeof(packet);
            if (airbox_handle_packet(uinput, &packet) != 0) {
                perror("input event injection");
            }
        }
        if (offset > 0) {
            memmove(buffer, buffer + offset, buffered - offset);
            buffered -= offset;
        }
    }

    close(port);
    ioctl(uinput, UI_DEV_DESTROY);
    close(uinput);
    return 0;
}
