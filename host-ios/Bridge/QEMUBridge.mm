#import "QEMUBridge.h"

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
#import <zlib.h>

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
constexpr size_t kAirBoxChunkSize = 65536;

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

static uint16_t airBoxReadLE16(const uint8_t *bytes) {
    return (uint16_t)((uint16_t)bytes[0] | ((uint16_t)bytes[1] << 8));
}

static uint32_t airBoxReadLE32(const uint8_t *bytes) {
    return (uint32_t)bytes[0]
         | ((uint32_t)bytes[1] << 8)
         | ((uint32_t)bytes[2] << 16)
         | ((uint32_t)bytes[3] << 24);
}

struct AirBoxZIPEntry {
    std::string name;
    uint64_t localHeaderOffset = 0;
    uint64_t compressedSize = 0;
    uint32_t uncompressedSize = 0;
    uint16_t method = 0;
};

class AirBoxZIPArchive {
public:
    explicit AirBoxZIPArchive(const std::string &path)
        : _fd(::open(path.c_str(), O_RDONLY)) {}

    ~AirBoxZIPArchive() {
        if (_fd >= 0) {
            ::close(_fd);
        }
    }

    AirBoxZIPArchive(const AirBoxZIPArchive &) = delete;
    AirBoxZIPArchive &operator=(const AirBoxZIPArchive &) = delete;

    bool valid() {
        return _fd >= 0 && parse();
    }

    bool extractFirstMatching(const std::string &needle, const std::string &destination) {
        if (!valid() || needle.empty()) {
            return false;
        }
        for (const AirBoxZIPEntry &entry : _entries) {
            if (entry.name.find(needle) != std::string::npos) {
                return extractEntry(entry, destination);
            }
        }
        return false;
    }

private:
    int _fd = -1;
    bool _parsed = false;
    bool _parseOK = false;
    std::vector<AirBoxZIPEntry> _entries;

    bool readAt(uint64_t offset, uint8_t *buffer, size_t length) const {
        if (_fd < 0) {
            return false;
        }
        size_t total = 0;
        while (total < length) {
            ssize_t count = ::pread(_fd, buffer + total, length - total, (off_t)(offset + total));
            if (count < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return false;
            }
            if (count == 0) {
                return false;
            }
            total += (size_t)count;
        }
        return true;
    }

    bool parse() {
        if (_parsed) {
            return _parseOK;
        }
        _parsed = true;

        struct stat info;
        if (fstat(_fd, &info) != 0 || info.st_size < 22) {
            return _parseOK = false;
        }
        uint64_t fileSize = (uint64_t)info.st_size;
        uint64_t tailLength = std::min<uint64_t>(fileSize, 65557);
        std::vector<uint8_t> tail((size_t)tailLength);
        if (!readAt(fileSize - tailLength, tail.data(), tail.size())) {
            return _parseOK = false;
        }

        ssize_t eocd = -1;
        for (ssize_t i = (ssize_t)tail.size() - 22; i >= 0; --i) {
            if (airBoxReadLE32(tail.data() + i) == 0x06054b50) {
                eocd = i;
                break;
            }
        }
        if (eocd < 0) {
            return _parseOK = false;
        }

        uint16_t entryCount = airBoxReadLE16(tail.data() + eocd + 10);
        uint32_t directorySize = airBoxReadLE32(tail.data() + eocd + 12);
        uint32_t directoryOffset = airBoxReadLE32(tail.data() + eocd + 16);
        if (entryCount == 0xFFFF || directoryOffset == 0xFFFFFFFF ||
            (uint64_t)directoryOffset + directorySize > fileSize) {
            return _parseOK = false;
        }

        std::vector<uint8_t> directory(directorySize);
        if (!readAt(directoryOffset, directory.data(), directory.size())) {
            return _parseOK = false;
        }

        size_t position = 0;
        for (uint16_t i = 0; i < entryCount; ++i) {
            if (position + 46 > directory.size()) {
                break;
            }
            const uint8_t *record = directory.data() + position;
            if (airBoxReadLE32(record) != 0x02014b50) {
                break;
            }
            AirBoxZIPEntry entry;
            entry.method = airBoxReadLE16(record + 10);
            entry.compressedSize = airBoxReadLE32(record + 20);
            entry.uncompressedSize = airBoxReadLE32(record + 24);
            uint16_t nameLength = airBoxReadLE16(record + 28);
            uint16_t extraLength = airBoxReadLE16(record + 30);
            uint16_t commentLength = airBoxReadLE16(record + 32);
            entry.localHeaderOffset = airBoxReadLE32(record + 42);
            size_t recordLength = 46 + nameLength + extraLength + commentLength;
            if (position + recordLength > directory.size()) {
                break;
            }
            entry.name.assign((const char *)(record + 46), nameLength);
            _entries.push_back(std::move(entry));
            position += recordLength;
        }
        return _parseOK = !_entries.empty();
    }

    bool extractEntry(const AirBoxZIPEntry &entry, const std::string &destination) {
        uint8_t localHeader[30];
        if (!readAt(entry.localHeaderOffset, localHeader, sizeof(localHeader)) ||
            airBoxReadLE32(localHeader) != 0x04034b50) {
            return false;
        }
        uint16_t nameLength = airBoxReadLE16(localHeader + 26);
        uint16_t extraLength = airBoxReadLE16(localHeader + 28);
        uint64_t dataOffset = entry.localHeaderOffset + 30 + nameLength + extraLength;

        FILE *output = ::fopen(destination.c_str(), "wb");
        if (!output) {
            return false;
        }

        z_stream stream;
        memset(&stream, 0, sizeof(stream));
        bool inflateReady = false;
        if (entry.method == 8) {
            if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) {
                ::fclose(output);
                return false;
            }
            inflateReady = true;
        } else if (entry.method != 0) {
            ::fclose(output);
            return false;
        }

        std::vector<uint8_t> inBuffer(kAirBoxChunkSize);
        std::vector<uint8_t> outBuffer(kAirBoxChunkSize);
        uint64_t remaining = entry.compressedSize;
        bool success = true;

        while (remaining > 0 && success) {
            size_t toRead = (size_t)std::min<uint64_t>(remaining, kAirBoxChunkSize);
            uint64_t readOffset = dataOffset + (entry.compressedSize - remaining);
            if (!readAt(readOffset, inBuffer.data(), toRead)) {
                success = false;
                break;
            }
            remaining -= toRead;

            if (entry.method == 0) {
                if (::fwrite(inBuffer.data(), 1, toRead, output) != toRead) {
                    success = false;
                }
                continue;
            }

            stream.next_in = inBuffer.data();
            stream.avail_in = (uInt)toRead;
            while (stream.avail_in > 0 && success) {
                stream.next_out = outBuffer.data();
                stream.avail_out = (uInt)outBuffer.size();
                int status = inflate(&stream, Z_NO_FLUSH);
                size_t produced = outBuffer.size() - stream.avail_out;
                if (produced > 0 && ::fwrite(outBuffer.data(), 1, produced, output) != produced) {
                    success = false;
                    break;
                }
                if (status == Z_STREAM_END) {
                    break;
                }
                if (status == Z_BUF_ERROR && produced == 0) {
                    break;
                }
                if (status != Z_OK && status != Z_BUF_ERROR) {
                    success = false;
                    break;
                }
            }
        }

        if (inflateReady) {
            inflateEnd(&stream);
        }
        if (::fclose(output) != 0) {
            success = false;
        }
        if (!success) {
            ::unlink(destination.c_str());
        }
        return success;
    }
};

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
- (void)airBoxAcceptHIDClientsOnFD:(int)fd;
- (void)airBoxAcceptFrameClientOnFD:(int)fd;
- (void)airBoxResetFrameClient;
- (BOOL)airBoxPumpFrameClient;
- (void)airBoxPresentFrameBytes:(const uint8_t *)bytes;
- (void)airBoxRenderStatusFrame;
- (BOOL)airBoxLaunchGuestWithIPSW:(NSString *)ipswPath rootfs:(NSString *)rootfsPath;
- (void)airBoxStartFrameLoop;
- (void)airBoxStopInternal;

@end

@implementation QEMUBridge {
    IOSurfaceRef _framebufferSurface;
    BOOL _hypervisorSupported;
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
    int _frameClientFD;
    size_t _frameReceivedBytes;
    pid_t _guestPID;
    uint64_t _statusFrameCounter;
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
        _hidListenFD = -1;
        _frameListenFD = -1;
        _frameClientFD = -1;
        _frameReceivedBytes = 0;
        _guestPID = -1;
        _statusFrameCounter = 0;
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
    if (_hidAcceptSource) {
        dispatch_source_cancel(_hidAcceptSource);
    }
    if (_frameAcceptSource) {
        dispatch_source_cancel(_frameAcceptSource);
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

- (void)startVMWithIPSWPath:(NSString *)ipswPath rootfsPath:(NSString *)rootfsPath {
    dispatch_async(_lifecycleQueue, ^{
        [self airBoxStopInternal];

        NSString *ipsw = [ipswPath copy];
        NSString *rootfs = [rootfsPath copy];
        BOOL hidReady = [self airBoxSetupHIDSocket];
        BOOL frameReady = [self airBoxSetupFrameSocket];
        if (!hidReady || !frameReady) {
            NSLog(@"AirBox: guest socket initialization failed (hid=%d, frame=%d)", hidReady, frameReady);
        }

        BOOL launched = [self airBoxLaunchGuestWithIPSW:ipsw rootfs:rootfs];
        NSLog(@"AirBox: accel=%@ guestLaunched=%d",
              self->_hypervisorSupported ? @"hvf" : @"tcg,thread=multi", launched);

        self->_running.store(YES, std::memory_order_release);
        [self airBoxStartFrameLoop];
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
}

- (void)airBoxRenderStatusFrame {
    IOSurfaceRef surface = _framebufferSurface;
    if (surface == NULL) {
        return;
    }
    uint32_t seed = 0;
    if (IOSurfaceLock(surface, 0, &seed) != 0) {
        return;
    }
    uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(surface);
    size_t bytesPerRow = IOSurfaceGetBytesPerRow(surface);
    uint64_t tick = ++_statusFrameCounter;

    for (uint32_t y = 0; y < kAirBoxFrameHeight; ++y) {
        uint8_t *row = base + y * bytesPerRow;
        uint8_t level = (uint8_t)(12 + (y * 18) / kAirBoxFrameHeight);
        for (uint32_t x = 0; x < kAirBoxFrameWidth; ++x) {
            size_t offset = x * 4;
            row[offset + 0] = (uint8_t)(level + 10);
            row[offset + 1] = level;
            row[offset + 2] = (uint8_t)(level + 4);
            row[offset + 3] = 255;
        }
    }

    uint32_t barWidth = 420;
    uint32_t barHeight = 8;
    uint32_t barX = (kAirBoxFrameWidth - barWidth) / 2;
    uint32_t barY = (kAirBoxFrameHeight - barHeight) / 2;
    uint32_t pulse = (uint32_t)((tick * 12) % (barWidth + 160));
    for (uint32_t y = 0; y < barHeight; ++y) {
        uint8_t *row = base + (barY + y) * bytesPerRow;
        for (uint32_t x = 0; x < barWidth; ++x) {
            int32_t distance = (int32_t)(x + 80) - (int32_t)pulse;
            uint32_t intensity = (distance >= 0 && distance < 160) ? (uint32_t)(255 - distance) : 0;
            size_t offset = (barX + x) * 4;
            row[offset + 0] = (uint8_t)(30 + intensity);
            row[offset + 1] = (uint8_t)(40 + intensity);
            row[offset + 2] = (uint8_t)(60 + intensity);
            row[offset + 3] = 255;
        }
    }
    IOSurfaceUnlock(surface, 0, &seed);
}

- (BOOL)airBoxLaunchGuestWithIPSW:(NSString *)ipswPath rootfs:(NSString *)rootfsPath {
    NSString *qemuPath = airBoxFindQEMUBinary();
    if (qemuPath.length == 0) {
        return NO;
    }

    NSString *workDirectory = airBoxTempPath(@"airbox-guest");
    [[NSFileManager defaultManager] createDirectoryAtPath:workDirectory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *kernelPath = [workDirectory stringByAppendingPathComponent:@"kernelcache"];
    NSString *ramdiskPath = [workDirectory stringByAppendingPathComponent:@"ramdisk"];

    if (ipswPath.length > 0) {
        AirBoxZIPArchive archive(ipswPath.fileSystemRepresentation);
        if (archive.valid()) {
            if (!archive.extractFirstMatching("kernelcache", kernelPath.fileSystemRepresentation)) {
                NSLog(@"AirBox: no kernelcache found in IPSW");
            }
            if (!archive.extractFirstMatching("ramdisk", ramdiskPath.fileSystemRepresentation)) {
                NSLog(@"AirBox: no ramdisk found in IPSW");
            }
        } else {
            NSLog(@"AirBox: unable to parse IPSW archive at %@", ipswPath);
        }
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObject:qemuPath];
    [arguments addObjectsFromArray:@[
        @"-accel", self->_hypervisorSupported ? @"hvf" : @"tcg,thread=multi",
        @"-machine", self->_hypervisorSupported ? @"virt,highmem=off" : @"virt",
        @"-cpu", self->_hypervisorSupported ? @"max" : @"cortex-a57",
        @"-m", @"2048",
        @"-smp", @"4",
    ]];

    if ([fileManager fileExistsAtPath:kernelPath]) {
        [arguments addObjectsFromArray:@[@"-kernel", kernelPath]];
    }
    if ([fileManager fileExistsAtPath:ramdiskPath]) {
        [arguments addObjectsFromArray:@[@"-initrd", ramdiskPath]];
    }
    if (rootfsPath.length > 0 && [fileManager fileExistsAtPath:rootfsPath]) {
        [arguments addObjectsFromArray:@[
            @"-drive", [NSString stringWithFormat:@"file=%@,format=raw,if=none,id=rootfs", rootfsPath],
            @"-device", @"virtio-blk-pci,drive=rootfs",
        ]];
    }

    NSString *hidSocketPath = airBoxTempPath(@"airbox-hid.sock");
    NSString *frameSocketPath = airBoxTempPath(@"airbox-fb.sock");
    [arguments addObjectsFromArray:@[
        @"-device", @"virtio-serial-pci,id=airbox-serial",
        @"-chardev", [NSString stringWithFormat:@"socket,path=%@,server=off,id=airbox-hid", hidSocketPath],
        @"-device", @"virtconsole,chardev=airbox-hid,name=airbox.hid",
        @"-chardev", [NSString stringWithFormat:@"socket,path=%@,server=off,id=airbox-fb", frameSocketPath],
        @"-device", @"virtserialport,chardev=airbox-fb,name=airbox.fb",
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

            BOOL hasGuestFrame = [self airBoxPumpFrameClient];
            if (!hasGuestFrame) {
                [self airBoxRenderStatusFrame];
            }
            self->_frameDirty.store(true, std::memory_order_release);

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

    if (_hidAcceptSource) {
        dispatch_source_cancel(_hidAcceptSource);
        _hidAcceptSource = nil;
    }
    if (_frameAcceptSource) {
        dispatch_source_cancel(_frameAcceptSource);
        _frameAcceptSource = nil;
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
