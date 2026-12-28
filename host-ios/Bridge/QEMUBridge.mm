#import "QEMUBridge.h"
#import "AirBoxQEMU.h"

#import <CoreFoundation/CoreFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <stddef.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/types.h>
#import <sys/un.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

#import <algorithm>
#import <atomic>
#import <chrono>
#import <cstdint>
#import <cstring>
#import <mutex>
#import <string>
#import <unordered_set>
#import <vector>

extern char **environ;

namespace {

constexpr uint32_t kAirBoxFrameWidth = 1280;
constexpr uint32_t kAirBoxFrameHeight = 720;
constexpr size_t kAirBoxFrameBytes = kAirBoxFrameWidth * kAirBoxFrameHeight * 4;
constexpr int64_t kAirBoxFrameBudgetMicroseconds = 33333;

typedef struct __attribute__((packed)) {
    uint8_t type;
    int16_t dx;
    int16_t dy;
    uint8_t buttons;
} AirBoxHIDPacket;

static_assert(sizeof(AirBoxHIDPacket) == 6, "AirBox HID packets must be packed to 6 bytes");

// HID event type codes shared with the tvOS guest agent:
// 0 = relative pointer move, 1 = select, 2 = menu/back, 3 = home, 4 = play/pause.

static NSString *airBoxTempPath(NSString *fileName) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
}

static BOOL airBoxSetNonBlocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        return NO;
    }
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static void airBoxCloseAndUnlink(int &fd, NSString *path) {
    if (fd >= 0) {
        close(fd);
        fd = -1;
    }
    if (path.length > 0) {
        unlink(path.fileSystemRepresentation);
    }
}

static NSString *airBoxFindQEMUBinary(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    const char *configuredPath = getenv("AIRBOX_QEMU_PATH");
    if (configuredPath != NULL && configuredPath[0] != '\0') {
        [candidates addObject:@(configuredPath)];
    }
    NSString *bundledPath = [[NSBundle mainBundle] pathForResource:@"qemu-system-aarch64" ofType:nil];
    if (bundledPath.length > 0) {
        [candidates addObject:bundledPath];
    }
    [candidates addObjectsFromArray:@[
        @"/opt/homebrew/bin/qemu-system-aarch64",
        @"/usr/local/bin/qemu-system-aarch64",
        @"/usr/bin/qemu-system-aarch64",
        @"/app/bin/qemu-system-aarch64",
    ]];
    NSString *pathVariable = [[[NSProcessInfo processInfo] environment] objectForKey:@"PATH"] ?: @"/usr/bin:/bin";
    for (NSString *directory in [pathVariable componentsSeparatedByString:@":"]) {
        if (directory.length > 0) {
            [candidates addObject:[directory stringByAppendingPathComponent:@"qemu-system-aarch64"]];
        }
    }
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *candidate in candidates) {
        if ([fileManager isExecutableFileAtPath:candidate]) {
            return candidate;
        }
    }
    return nil;
}

} // namespace

@interface QEMUBridge ()

- (BOOL)airBoxDetectHypervisor;
- (IOSurfaceRef)airBoxCreateFramebufferSurface;
- (BOOL)airBoxSetupServerSocket:(int *)fdOut
                            path:(NSString *)path
                           queue:(dispatch_queue_t)queue
                          source:(dispatch_source_t *)sourceOut
                         handler:(dispatch_block_t)handler;
- (BOOL)airBoxSetupHIDSocket;
- (BOOL)airBoxSetupFrameSocket;
- (BOOL)airBoxConnectHIDClientToPath:(NSString *)path;
- (void)airBoxAcceptHIDClientsOnFD:(int)fd;
- (void)airBoxAcceptFrameClientOnFD:(int)fd;
- (void)airBoxResetFrameClient;
- (BOOL)airBoxPumpFrameClient;
- (void)airBoxPresentFrameBytes:(const uint8_t *)bytes;
- (void)airBoxPresentQEMUFrame:(const void *)pixels
                         width:(int)width
                        height:(int)height
                        stride:(int)stride
                 bytesPerPixel:(int)bytesPerPixel;
- (BOOL)airBoxStartInProcessQEMUWithIPSW:(NSString *)ipswPath
                                 rootfs:(NSString *)rootfsPath
                           hidSocketPath:(NSString *)hidSocketPath
                               memoryMB:(NSUInteger)memoryMB;
- (BOOL)airBoxLaunchGuestWithIPSW:(NSString *)ipswPath
                           rootfs:(NSString *)rootfsPath
                         memoryMB:(NSUInteger)memoryMB;
- (void)airBoxStartFrameLoop;
- (void)airBoxStopInternal;

@end

#if AIRBOX_ENABLE_LIBQEMU
static void airBoxForwardFrame(void *pixels, int width, int height, int stride, int bpp, void *context) {
    QEMUBridge *bridge = (__bridge QEMUBridge *)context;
    [bridge airBoxPresentQEMUFrame:pixels width:width height:height stride:stride bytesPerPixel:bpp];
}
#endif

@implementation QEMUBridge {
    IOSurfaceRef _framebufferSurface;
    BOOL _hypervisorSupported;
    BOOL _inProcessQEMU;
    NSUInteger _memoryMB;
    std::atomic<bool> _running;
    std::atomic<bool> _frameDirty;
    std::mutex _clientsMutex;
    std::unordered_set<int> _hidClients;
    std::vector<uint8_t> _stagingFrame;
    dispatch_queue_t _lifecycleQueue;
    dispatch_queue_t _vmQueue;
    dispatch_semaphore_t _wakeSemaphore;
    dispatch_source_t _hidAcceptSource;
    dispatch_source_t _frameAcceptSource;
    int _hidListenFD;
    int _frameListenFD;
    int _hidClientFd;
    int _frameClientFD;
    size_t _frameReceivedBytes;
    pid_t _guestPID;
}

+ (QEMUBridge *)shared {
    static QEMUBridge *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[self alloc] init];
    });
    return sharedInstance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _running.store(false, std::memory_order_release);
        _frameDirty.store(false, std::memory_order_release);
        _inProcessQEMU = NO;
        _memoryMB = 3072;
        _hidListenFD = -1;
        _frameListenFD = -1;
        _hidClientFd = -1;
        _frameClientFD = -1;
        _frameReceivedBytes = 0;
        _guestPID = -1;
        _stagingFrame.resize(kAirBoxFrameBytes);
        _hypervisorSupported = [self airBoxDetectHypervisor];
        _lifecycleQueue = dispatch_queue_create(
            "com.airbox.lifecycle",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        _vmQueue = dispatch_queue_create(
            "com.airbox.vm",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _wakeSemaphore = dispatch_semaphore_create(0);
        _framebufferSurface = [self airBoxCreateFramebufferSurface];
        if (_framebufferSurface == NULL) {
            NSLog(@"AirBox: unable to allocate 1280x720 IOSurface framebuffer");
        }
    }
    return self;
}

- (void)dealloc {
#if AIRBOX_ENABLE_LIBQEMU
    if (_inProcessQEMU) {
        airbox_qemu_stop();
    }
#endif
    if (_hidAcceptSource) {
        dispatch_source_cancel(_hidAcceptSource);
    }
    if (_frameAcceptSource) {
        dispatch_source_cancel(_frameAcceptSource);
    }
    if (_hidClientFd >= 0) {
        close(_hidClientFd);
    }
    if (_frameClientFD >= 0) {
        close(_frameClientFD);
    }
    airBoxCloseAndUnlink(_hidListenFD, airBoxTempPath(@"airbox-hid.sock"));
    airBoxCloseAndUnlink(_frameListenFD, airBoxTempPath(@"airbox-fb.sock"));
    for (int client : _hidClients) {
        close(client);
    }
    if (_framebufferSurface != NULL) {
        CFRelease(_framebufferSurface);
        _framebufferSurface = NULL;
    }
}

- (IOSurfaceRef)framebufferSurface {
    return _framebufferSurface;
}

- (BOOL)isHypervisorSupported {
    return _hypervisorSupported;
}

- (BOOL)isRunning {
    return _running.load(std::memory_order_acquire);
}

- (BOOL)consumeDirtyFrame {
    return _frameDirty.exchange(false, std::memory_order_acq_rel);
}

- (void)startVMWithIPSWPath:(NSString *)ipswPath
                 rootfsPath:(NSString *)rootfsPath
                  memoryMB:(NSUInteger)memoryMB {
    NSUInteger selectedMemory = (memoryMB == 2048 || memoryMB == 4096) ? memoryMB : 3072;
    dispatch_async(_lifecycleQueue, ^{
        [self airBoxStopInternal];

        NSString *ipsw = [ipswPath copy];
        NSString *rootfs = [rootfsPath copy];
        NSString *hidSocketPath = airBoxTempPath(@"airbox-hid.sock");
        unlink(hidSocketPath.fileSystemRepresentation);
        self->_memoryMB = selectedMemory;

#if AIRBOX_ENABLE_LIBQEMU
        BOOL launched = [self airBoxStartInProcessQEMUWithIPSW:ipsw
                                                        rootfs:rootfs
                                                  hidSocketPath:hidSocketPath
                                                      memoryMB:selectedMemory];
#else
        BOOL hidReady = [self airBoxSetupHIDSocket];
        BOOL frameReady = [self airBoxSetupFrameSocket];
        if (!hidReady || !frameReady) {
            NSLog(@"AirBox: guest socket initialization failed (hid=%d, frame=%d)", hidReady, frameReady);
        }
        BOOL launched = [self airBoxLaunchGuestWithIPSW:ipsw
                                                 rootfs:rootfs
                                               memoryMB:selectedMemory];
#endif
        NSLog(@"AirBox: accel=%@ engine=%@ memory=%luMB guestLaunched=%d",
              self->_hypervisorSupported ? @"hvf" : @"tcg,thread=multi",
              self->_inProcessQEMU ? @"qemu_init" : @"qemu-system-aarch64",
              (unsigned long)self->_memoryMB, launched);

        self->_running.store(YES, std::memory_order_release);
        if (!self->_inProcessQEMU) {
            [self airBoxStartFrameLoop];
        }
    });
}

- (void)stopVM {
    dispatch_async(_lifecycleQueue, ^{
        [self airBoxStopInternal];
    });
}

- (void)sendHIDEventWithType:(uint8_t)type dx:(int16_t)dx dy:(int16_t)dy buttons:(uint8_t)buttons {
    AirBoxHIDPacket packet;
    memset(&packet, 0, sizeof(packet));
    packet.type = type;
    packet.dx = dx;
    packet.dy = dy;
    packet.buttons = buttons;

    const uint8_t *payload = (const uint8_t *)&packet;
    std::vector<int> disconnectedClients;
    {
        std::lock_guard<std::mutex> lock(_clientsMutex);
        if (_hidClientFd >= 0) {
            ssize_t written = write(_hidClientFd, payload, sizeof(packet));
            if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
                // Non-blocking socket backpressure; next HID event retries.
            } else if (written != (ssize_t)sizeof(packet)) {
                close(_hidClientFd);
                _hidClientFd = -1;
            }
        }
        for (int client : _hidClients) {
            ssize_t written = write(client, payload, sizeof(packet));
            if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
                continue;
            }
            if (written != (ssize_t)sizeof(packet)) {
                disconnectedClients.push_back(client);
            }
        }
        for (int client : disconnectedClients) {
            close(client);
            _hidClients.erase(client);
        }
    }
}

- (BOOL)airBoxDetectHypervisor {
    void *handle = dlopen("/System/Library/Frameworks/Hypervisor.framework/Hypervisor", RTLD_LAZY);
    if (handle == NULL) {
        handle = dlopen("Hypervisor.framework/Hypervisor", RTLD_LAZY);
    }
    if (handle == NULL) {
        NSLog(@"AirBox: Hypervisor.framework unavailable, using TCG acceleration");
        return NO;
    }

    typedef int (*AirBoxHVCreateFn)(void *config);
    typedef int (*AirBoxHVDestroyFn)(void);
    AirBoxHVCreateFn create = (AirBoxHVCreateFn)dlsym(handle, "hv_vm_create");
    AirBoxHVDestroyFn destroy = (AirBoxHVDestroyFn)dlsym(handle, "hv_vm_destroy");

    BOOL supported = NO;
    if (create != NULL && destroy != NULL) {
        if (create(NULL) == 0) {
            destroy();
            supported = YES;
        }
    }
    dlclose(handle);
    NSLog(@"AirBox: Hypervisor.framework runtime check %@", supported ? @"passed" : @"failed");
    return supported;
}

- (IOSurfaceRef)airBoxCreateFramebufferSurface {
    NSDictionary *properties = @{
        (__bridge id)kIOSurfaceWidth: @(kAirBoxFrameWidth),
        (__bridge id)kIOSurfaceHeight: @(kAirBoxFrameHeight),
        (__bridge id)kIOSurfaceBytesPerElement: @(4),
        (__bridge id)kIOSurfaceBytesPerRow: @(kAirBoxFrameWidth * 4),
        (__bridge id)kIOSurfaceAllocSize: @((NSUInteger)kAirBoxFrameBytes),
        (__bridge id)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
    };
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (surface != NULL) {
        uint32_t seed = 0;
        if (IOSurfaceLock(surface, 0, &seed) == 0) {
            memset(IOSurfaceGetBaseAddress(surface), 0, kAirBoxFrameBytes);
            IOSurfaceUnlock(surface, 0, &seed);
        }
    }
    return surface;
}

- (BOOL)airBoxSetupServerSocket:(int *)fdOut
                            path:(NSString *)path
                           queue:(dispatch_queue_t)queue
                          source:(dispatch_source_t *)sourceOut
                         handler:(dispatch_block_t)handler {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return NO;
    }

    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    const char *socketPath = path.fileSystemRepresentation;
    size_t pathLength = strlen(socketPath);
    if (pathLength >= sizeof(address.sun_path)) {
        close(fd);
        return NO;
    }
    memcpy(address.sun_path, socketPath, pathLength + 1);
    socklen_t addressLength = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + pathLength + 1);

    unlink(socketPath);
    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    if (bind(fd, (struct sockaddr *)&address, addressLength) != 0 ||
        listen(fd, 8) != 0 ||
        !airBoxSetNonBlocking(fd)) {
        close(fd);
        unlink(socketPath);
        return NO;
    }

    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, queue);
    if (source == nil) {
        close(fd);
        unlink(socketPath);
        return NO;
    }
    dispatch_source_set_event_handler(source, handler);
    dispatch_resume(source);

    *fdOut = fd;
    *sourceOut = source;
    return YES;
}

- (BOOL)airBoxSetupHIDSocket {
    __weak QEMUBridge *weakSelf = self;
    dispatch_source_t acceptSource = nil;
    BOOL configured = [self airBoxSetupServerSocket:&_hidListenFD
                                               path:airBoxTempPath(@"airbox-hid.sock")
                                              queue:_vmQueue
                                             source:&acceptSource
                                            handler:^{
        QEMUBridge *strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf airBoxAcceptHIDClientsOnFD:strongSelf->_hidListenFD];
        }
    }];
    if (configured) {
        _hidAcceptSource = acceptSource;
    }
    return configured;
}

- (BOOL)airBoxSetupFrameSocket {
    __weak QEMUBridge *weakSelf = self;
    dispatch_source_t acceptSource = nil;
    BOOL configured = [self airBoxSetupServerSocket:&_frameListenFD
                                               path:airBoxTempPath(@"airbox-fb.sock")
                                              queue:_vmQueue
                                             source:&acceptSource
                                            handler:^{
        QEMUBridge *strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf airBoxAcceptFrameClientOnFD:strongSelf->_frameListenFD];
        }
    }];
    if (configured) {
        _frameAcceptSource = acceptSource;
    }
    return configured;
}

- (BOOL)airBoxConnectHIDClientToPath:(NSString *)path {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return NO;
    }
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    const char *socketPath = path.fileSystemRepresentation;
    size_t pathLength = strlen(socketPath);
    if (pathLength >= sizeof(address.sun_path)) {
        close(fd);
        return NO;
    }
    memcpy(address.sun_path, socketPath, pathLength + 1);
    socklen_t addressLength = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + pathLength + 1);

    for (int attempt = 0; attempt < 40; ++attempt) {
        if (connect(fd, (struct sockaddr *)&address, addressLength) == 0) {
            if (!airBoxSetNonBlocking(fd)) {
                close(fd);
                return NO;
            }
            _hidClientFd = fd;
            return YES;
        }
        usleep(50000);
    }
    close(fd);
    return NO;
}

- (void)airBoxAcceptHIDClientsOnFD:(int)fd {
    while (true) {
        int client = accept(fd, NULL, NULL);
        if (client < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (!airBoxSetNonBlocking(client)) {
            close(client);
            continue;
        }
        {
            std::lock_guard<std::mutex> lock(_clientsMutex);
            _hidClients.insert(client);
        }
        NSLog(@"AirBox: HID client connected (fd=%d)", client);
    }
}

- (void)airBoxAcceptFrameClientOnFD:(int)fd {
    while (true) {
        int client = accept(fd, NULL, NULL);
        if (client < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (!airBoxSetNonBlocking(client)) {
            close(client);
            continue;
        }
        [self airBoxResetFrameClient];
        _frameClientFD = client;
        NSLog(@"AirBox: framebuffer client connected (fd=%d)", client);
    }
}

- (void)airBoxResetFrameClient {
    if (_frameClientFD >= 0) {
        close(_frameClientFD);
        _frameClientFD = -1;
    }
    _frameReceivedBytes = 0;
}

- (BOOL)airBoxPumpFrameClient {
    if (_frameClientFD < 0) {
        return NO;
    }
    while (_frameReceivedBytes < kAirBoxFrameBytes) {
        uint8_t *destination = _stagingFrame.data() + _frameReceivedBytes;
        ssize_t count = read(_frameClientFD, destination, kAirBoxFrameBytes - _frameReceivedBytes);
        if (count > 0) {
            _frameReceivedBytes += (size_t)count;
            continue;
        }
        if (count == 0) {
            [self airBoxResetFrameClient];
            return NO;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        }
        [self airBoxResetFrameClient];
        return NO;
    }
    if (_frameReceivedBytes != kAirBoxFrameBytes) {
        return NO;
    }
    _frameReceivedBytes = 0;
    [self airBoxPresentFrameBytes:_stagingFrame.data()];
    return YES;
}

- (void)airBoxPresentFrameBytes:(const uint8_t *)bytes {
    IOSurfaceRef surface = _framebufferSurface;
    if (surface == NULL || bytes == NULL) {
        return;
    }
    uint32_t seed = 0;
    if (IOSurfaceLock(surface, 0, &seed) != 0) {
        return;
    }
    uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(surface);
    size_t bytesPerRow = IOSurfaceGetBytesPerRow(surface);
    for (uint32_t y = 0; y < kAirBoxFrameHeight; ++y) {
        memcpy(base + y * bytesPerRow, bytes + y * kAirBoxFrameWidth * 4, kAirBoxFrameWidth * 4);
    }
    IOSurfaceUnlock(surface, 0, &seed);
    _frameDirty.store(true, std::memory_order_release);
    dispatch_semaphore_signal(_wakeSemaphore);
}

- (void)airBoxPresentQEMUFrame:(const void *)pixels
                         width:(int)width
                        height:(int)height
                        stride:(int)stride
                 bytesPerPixel:(int)bytesPerPixel {
    IOSurfaceRef surface = _framebufferSurface;
    if (surface == NULL || pixels == NULL || width <= 0 || height <= 0 || stride <= 0 || bytesPerPixel < 3) {
        return;
    }
    uint32_t surfaceWidth = IOSurfaceGetWidth(surface);
    uint32_t surfaceHeight = IOSurfaceGetHeight(surface);
    uint32_t copyWidth = (uint32_t)std::min<int>(width, (int)surfaceWidth);
    uint32_t copyHeight = (uint32_t)std::min<int>(height, (int)surfaceHeight);

    uint32_t seed = 0;
    if (IOSurfaceLock(surface, 0, &seed) != 0) {
        return;
    }
    const uint8_t *src = (const uint8_t *)pixels;
    uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(surface);
    size_t dstBytesPerRow = IOSurfaceGetBytesPerRow(surface);
    for (uint32_t y = 0; y < copyHeight; ++y) {
        const uint8_t *srcRow = src + (size_t)y * (size_t)stride;
        uint8_t *dstRow = base + (size_t)y * dstBytesPerRow;
        for (uint32_t x = 0; x < copyWidth; ++x) {
            size_t offset = (size_t)x * 4;
            dstRow[offset + 0] = srcRow[(size_t)x * (size_t)bytesPerPixel + 0];
            dstRow[offset + 1] = srcRow[(size_t)x * (size_t)bytesPerPixel + 1];
            dstRow[offset + 2] = srcRow[(size_t)x * (size_t)bytesPerPixel + 2];
            dstRow[offset + 3] = 255;
        }
    }
    IOSurfaceUnlock(surface, 0, &seed);
    _frameDirty.store(true, std::memory_order_release);
    dispatch_semaphore_signal(_wakeSemaphore);
}

#pragma mark - In-process QEMU (qemu_init + DisplayChangeListener)

- (BOOL)airBoxStartInProcessQEMUWithIPSW:(NSString *)ipswPath
                                 rootfs:(NSString *)rootfsPath
                           hidSocketPath:(NSString *)hidSocketPath
                               memoryMB:(NSUInteger)memoryMB {
#if AIRBOX_ENABLE_LIBQEMU
    NSString *kernelPath = [[NSBundle mainBundle] pathForResource:@"Image" ofType:@"gz"];
    NSString *initrdPath = [[NSBundle mainBundle] pathForResource:@"initramfs.cpio" ofType:@"gz"];
    if (kernelPath.length == 0 || initrdPath.length == 0) {
        NSLog(@"AirBox: bundled Image.gz or initramfs.cpio.gz is missing");
        return NO;
    }

    NSString *console = self->_hypervisorSupported ? @"hvf" : @"tcg,thread=multi";
    NSString *cpu = self->_hypervisorSupported ? @"host" : @"max";
    NSString *append = [NSString stringWithFormat:@"console=hvc0 quiet panic=-1 rdinit=/init ipsw=%@",
                        ipswPath.length > 0 ? ipswPath : @"none"];
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObjects:
        @"qemu-system-aarch64",
        @"-M", @"virt,highmem=on",
        @"-cpu", cpu,
        @"-accel", console,
        @"-m", [NSString stringWithFormat:@"%lu", (unsigned long)memoryMB],
        @"-smp", @"4",
        @"-kernel", kernelPath,
        @"-initrd", initrdPath,
        @"-append", append,
        nil];

    if (rootfsPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:rootfsPath]) {
        [arguments addObjectsFromArray:@[
            @"-drive", [NSString stringWithFormat:@"if=none,id=tvos0,file=%@,format=raw", rootfsPath],
            @"-device", @"virtio-blk-device,drive=tvos0",
        ]];
    }
    [arguments addObjectsFromArray:@[
        @"-device", @"virtio-gpu-pci,xres=1280,yres=720",
        @"-device", @"virtio-net-device,netdev=net0",
        @"-netdev", @"user,id=net0",
        @"-chardev", [NSString stringWithFormat:@"socket,id=hid0,path=%@,server=on,wait=off", hidSocketPath],
        @"-device", @"virtio-serial-device",
        @"-device", @"virtserialport,chardev=hid0,name=com.airbox.hid",
        @"-display", @"none",
    ]];

    std::vector<char *> cArguments;
    cArguments.reserve(arguments.count + 1);
    for (NSString *argument in arguments) {
        cArguments.push_back(const_cast<char *>(argument.fileSystemRepresentation));
    }
    cArguments.push_back(nullptr);

    int result = airbox_qemu_start((int)arguments.count,
                                   cArguments.data(),
                                   airBoxForwardFrame,
                                   (__bridge void *)self);
    if (result != 0) {
        NSLog(@"AirBox: airbox_qemu_start failed");
        return NO;
    }
    self->_inProcessQEMU = YES;
    return [self airBoxConnectHIDClientToPath:hidSocketPath];
#else
    (void)ipswPath;
    (void)rootfsPath;
    (void)hidSocketPath;
    (void)memoryMB;
    return NO;
#endif
}

#pragma mark - External QEMU process

- (BOOL)airBoxLaunchGuestWithIPSW:(NSString *)ipswPath
                           rootfs:(NSString *)rootfsPath
                         memoryMB:(NSUInteger)memoryMB {
    NSString *qemuPath = airBoxFindQEMUBinary();
    if (qemuPath.length == 0) {
        return NO;
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *kernelPath = [[NSBundle mainBundle] pathForResource:@"Image" ofType:@"gz"];
    NSString *initrdPath = [[NSBundle mainBundle] pathForResource:@"initramfs.cpio" ofType:@"gz"];
    NSString *hidSocketPath = airBoxTempPath(@"airbox-hid.sock");
    NSString *frameSocketPath = airBoxTempPath(@"airbox-fb.sock");

    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObject:qemuPath];
    [arguments addObjectsFromArray:@[
        @"-M", @"virt,highmem=on",
        @"-cpu", self->_hypervisorSupported ? @"host" : @"max",
        @"-accel", self->_hypervisorSupported ? @"hvf" : @"tcg,thread=multi",
        @"-m", [NSString stringWithFormat:@"%lu", (unsigned long)memoryMB],
        @"-smp", @"4",
    ]];
    if (kernelPath.length > 0) {
        [arguments addObjectsFromArray:@[@"-kernel", kernelPath]];
    }
    if (initrdPath.length > 0) {
        [arguments addObjectsFromArray:@[@"-initrd", initrdPath]];
    }
    NSString *append = [NSString stringWithFormat:@"console=hvc0 quiet panic=-1 rdinit=/init ipsw=%@",
                        ipswPath.length > 0 ? ipswPath : @"none"];
    [arguments addObjectsFromArray:@[@"-append", append]];

    if (rootfsPath.length > 0 && [fileManager fileExistsAtPath:rootfsPath]) {
        [arguments addObjectsFromArray:@[
            @"-drive", [NSString stringWithFormat:@"if=none,id=tvos0,file=%@,format=raw", rootfsPath],
            @"-device", @"virtio-blk-device,drive=tvos0",
        ]];
    }
    [arguments addObjectsFromArray:@[
        @"-device", @"virtio-gpu-pci,xres=1280,yres=720",
        @"-device", @"virtio-net-device,netdev=net0",
        @"-netdev", @"user,id=net0",
        @"-chardev", [NSString stringWithFormat:@"socket,id=hid0,path=%@,server=off", hidSocketPath],
        @"-device", @"virtio-serial-device",
        @"-device", @"virtserialport,chardev=hid0,name=com.airbox.hid",
        @"-chardev", [NSString stringWithFormat:@"socket,id=fb0,path=%@,server=off", frameSocketPath],
        @"-device", @"virtserialport,chardev=fb0,name=com.airbox.framebuffer",
        @"-display", @"none",
    ]];

    std::vector<char *> cArguments;
    cArguments.reserve(arguments.count + 1);
    for (NSString *argument in arguments) {
        cArguments.push_back(const_cast<char *>(argument.fileSystemRepresentation));
    }
    cArguments.push_back(nullptr);

    posix_spawn_file_actions_t fileActions;
    posix_spawn_file_actions_init(&fileActions);
    posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    pid_t childPID = -1;
    int spawnResult = posix_spawn(&childPID,
                                  qemuPath.fileSystemRepresentation,
                                  &fileActions,
                                  NULL,
                                  cArguments.data(),
                                  environ);
    posix_spawn_file_actions_destroy(&fileActions);
    if (spawnResult != 0) {
        NSLog(@"AirBox: posix_spawn failed with error %s", strerror(spawnResult));
        return NO;
    }
    _guestPID = childPID;
    NSLog(@"AirBox: launched %@ (pid=%d)", qemuPath, (int)childPID);
    return YES;
}

- (void)airBoxStartFrameLoop {
    dispatch_async(_vmQueue, ^{
        while (self->_running.load(std::memory_order_acquire)) {
            auto frameStart = std::chrono::steady_clock::now();

            if (self->_guestPID > 0) {
                int status = 0;
                pid_t reaped = waitpid(self->_guestPID, &status, WNOHANG);
                if (reaped == self->_guestPID || reaped < 0) {
                    NSLog(@"AirBox: guest process exited (status=%d)", status);
                    dispatch_async(self->_lifecycleQueue, ^{
                        [self airBoxStopInternal];
                    });
                    break;
                }
            }

            [self airBoxPumpFrameClient];

            auto elapsed = std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - frameStart).count();
            int64_t remaining = kAirBoxFrameBudgetMicroseconds - elapsed;
            if (remaining > 0) {
                dispatch_semaphore_wait(self->_wakeSemaphore,
                                        dispatch_time(DISPATCH_TIME_NOW, remaining * 1000));
            }
        }
    });
}

- (void)airBoxStopInternal {
    _running.store(false, std::memory_order_release);
    dispatch_semaphore_signal(_wakeSemaphore);

#if AIRBOX_ENABLE_LIBQEMU
    if (_inProcessQEMU) {
        airbox_qemu_stop();
        _inProcessQEMU = NO;
    }
#endif
    if (_hidAcceptSource) {
        dispatch_source_cancel(_hidAcceptSource);
        _hidAcceptSource = nil;
    }
    if (_frameAcceptSource) {
        dispatch_source_cancel(_frameAcceptSource);
        _frameAcceptSource = nil;
    }
    if (_hidClientFd >= 0) {
        close(_hidClientFd);
        _hidClientFd = -1;
    }

    if (_guestPID > 0) {
        kill(_guestPID, SIGTERM);
        int status = 0;
        for (int attempt = 0; attempt < 20; ++attempt) {
            pid_t result = waitpid(_guestPID, &status, WNOHANG);
            if (result == _guestPID || result < 0) {
                break;
            }
            usleep(50000);
        }
        _guestPID = -1;
    }

    {
        std::lock_guard<std::mutex> lock(_clientsMutex);
        for (int client : _hidClients) {
            close(client);
        }
        _hidClients.clear();
    }
    [self airBoxResetFrameClient];
    airBoxCloseAndUnlink(_hidListenFD, airBoxTempPath(@"airbox-hid.sock"));
    airBoxCloseAndUnlink(_frameListenFD, airBoxTempPath(@"airbox-fb.sock"));
    _frameDirty.store(true, std::memory_order_release);
}

@end
