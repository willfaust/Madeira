/* Copyright 2026 thebcd69 (BCD). This file was taken from https://github.com/thebcd69/bcd-games
 * under GPL-3.0-or-later and modified for Madeira in October and November 2026. See THIRD-PARTY-NOTICES.md. */
// The extension memory experiment, Madeira's side (see MemoryHostProtocol.h).
//
// Run 2 (2026-09-29): memory OWNED by the MadeiraMemoryHost extension is billed
// to the extension even when Madeira writes it. Run 3: once the extension has
// exited, that memory is billed to nobody and keeps its data (3.5 GB, every word
// checked). Run 4, the pressure test with random data: clean to 8.5 GB, no
// disk swap, then the system ran out of pages and killed Madeira
// (memory-vmpage-shortage) at ~9 GB. Run 5, the same with data that compresses
// about 2:1: clean to 14.5 GB (the compressor held 15.1 GB in 8.5 GB), killed
// at ~15 GB.
//
// Run 7 (2026-11-27, MeloNX's "RAM limit bypass" puts GPU buffers in donor memory): can the GPU
// use such memory without it counting against Madeira? 4 x 512 MB owned regions are created
// untouched and mapped, the extension exits (billed to nobody from then on), and each region
// becomes a Metal no-copy buffer that the GPU fills, then all of them sit in a residency set
// and are filled again. After every step: Madeira's footprint, Metal's graphics ledger and the
// system's free memory. A control wraps 512 MB of Madeira's own memory the same way first (it
// must show up). Run 6 (git history) measured reading such memory back once compressed:
//
// Run 8 (2026-12-05, heavy D3D12 workloads exceed the 8.59 GB limit ~6 s into gameplay with ~6 GB of it Metal):
// -[MTLResource setOwnerWithIdentity:] (iOS 17.4) "assigns ownership of the resource's underlying
// memory to another task for the purposes of VM accounting". Does it work for the placement heaps
// madeira-d3d12's sparse tiles live in (not declared there: asked with respondsToSelector:), for
// buffers and textures, and IOSurfaceSetOwnershipIdentity with kIOSurfaceMemoryLedgerFlagNoFootprint
// on Madeira's own token? And once the extension that owns it exits: billed to nobody, as owned VM
// memory is (runs 2-3), with the GPU and CPU still seeing the data?
//
// Run 6 measured reading such memory back once iOS has compressed it:
// the extension creates 22 x 512 MB (11 GB) of owned regions and exits; Madeira
// writes 4 GB (the cold set) and then 7 GB more, which in run 5 was past the
// point where the compressor took over. Then it reads the cold set back:
// regions 0-3 sequentially (throughput) and 1024 random pages in each of
// regions 4-7 (the cost of one page fault), with the kernel's decompression
// counter around each read to show how much really came out of the compressor.
// The last region written is read as the uncompressed baseline, and every
// region is verified at the end.

#import "MemoryHostTest.h"
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <objc/message.h>
#import "MemoryHostProtocol.h"
#import <mach/mach.h>
#import <os/proc.h>
#import <stdio.h>
#import <sys/sysctl.h>

@protocol MHExtensionClass
+ (id)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
@end

@protocol MHExtension
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *identifier))completion;
- (int)pidForRequestIdentifier:(NSUUID *)identifier;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)identifier;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *identifier, NSError *error))block;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *identifier))block;
@end

@interface MHListenerDelegate : NSObject <NSXPCListenerDelegate, MHMemoryClient>
@property (strong) NSXPCConnection *connection;
@property (strong) dispatch_semaphore_t connected;
@end

@implementation MHListenerDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    connection.remoteObjectInterface = MHMemoryServerInterface();
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MHMemoryClient)];
    connection.exportedObject = self;
    [connection resume];
    self.connection = connection;
    dispatch_semaphore_signal(self.connected);
    return YES;
}
- (void)extensionReady:(int)pid available:(uint64_t)available {
    NSLog(@"[memhost] extension %d ready, %llu MB available", pid, available >> 20);
}
@end

static const int64_t MHTimeout = 20 * NSEC_PER_SEC;
static const uint64_t MB = 1 << 20;

static uint64_t mh_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

/// The whole system's free, compressed and swapped memory, and the lifetime
/// compression and swap counters.
static NSString *mh_system(void) {
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) return @"system ?";
    uint64_t page = vm_kernel_page_size;
    struct xsw_usage swap = {0};
    size_t swapSize = sizeof swap;
    BOOL haveSwap = sysctlbyname("vm.swapusage", &swap, &swapSize, NULL, 0) == 0;
    return [NSString stringWithFormat:@"free %llu MB, compressor holds %llu MB in %llu MB, swap %@, compressions %llu, swapouts %llu, swapins %llu",
            (uint64_t)vm.free_count * page / MB, (uint64_t)vm.total_uncompressed_pages_in_compressor * page / MB,
            (uint64_t)vm.compressor_page_count * page / MB,
            haveSwap ? [NSString stringWithFormat:@"%llu/%llu MB", swap.xsu_used / MB, swap.xsu_total / MB] : @"n/a",
            vm.compressions, vm.swapouts, vm.swapins];
}

/// Lifetime count of pages the kernel has decompressed.
__attribute__((unused)) static uint64_t mh_decompressions(void) {
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) return 0;
    return vm.decompressions;
}

typedef struct { BOOL ok; int pid; uint64_t footprint, available; } MHStatus;

static MHStatus mh_status(NSXPCConnection *connection) {
    __block MHStatus status = {0};
    dispatch_semaphore_t reply = dispatch_semaphore_create(0);
    id<MHMemoryServer> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) { dispatch_semaphore_signal(reply); }];
    [proxy statusWithReply:^(int pid, uint64_t footprint, uint64_t available) {
        status = (MHStatus){YES, pid, footprint, available};
        dispatch_semaphore_signal(reply);
    }];
    if (dispatch_semaphore_wait(reply, dispatch_time(DISPATCH_TIME_NOW, MHTimeout))) return (MHStatus){0};
    return status;
}

typedef struct { BOOL answered; int kr; mach_port_t entry; uint64_t footprint, available; } MHRegion;

__attribute__((unused)) static MHRegion mh_create(NSXPCConnection *connection, uint64_t bytes, int kind, BOOL touch) {
    __block MHRegion region = {NO, 0, MACH_PORT_NULL, 0, 0};
    dispatch_semaphore_t reply = dispatch_semaphore_create(0);
    id<MHMemoryServer> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) { dispatch_semaphore_signal(reply); }];
    [proxy createRegion:bytes kind:kind touch:touch reply:^(xpc_object_t handle, int kr, uint64_t footprint, uint64_t available) {
        mach_port_t entry = (kr == KERN_SUCCESS && handle) ? xpc_dictionary_copy_mach_send(handle, "entry") : MACH_PORT_NULL;
        region = (MHRegion){YES, kr, entry, footprint, available};
        dispatch_semaphore_signal(reply);
    }];
    if (dispatch_semaphore_wait(reply, dispatch_time(DISPATCH_TIME_NOW, MHTimeout))) return (MHRegion){NO, 0, MACH_PORT_NULL, 0, 0};
    return region;
}

/// Run 8: the extension's task identity token (a send right), or TASK_ID_TOKEN_NULL.
static task_id_token_t mh_token(NSXPCConnection *connection) {
    __block task_id_token_t token = TASK_ID_TOKEN_NULL;
    dispatch_semaphore_t reply = dispatch_semaphore_create(0);
    id<MHMemoryServer> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) { dispatch_semaphore_signal(reply); }];
    [proxy identityTokenWithReply:^(xpc_object_t handle, int kr) {
        if (kr == KERN_SUCCESS && handle) token = xpc_dictionary_copy_mach_send(handle, "token");
        dispatch_semaphore_signal(reply);
    }];
    dispatch_semaphore_wait(reply, dispatch_time(DISPATCH_TIME_NOW, MHTimeout));
    return token;
}

/// Every 64-bit word gets a value unique to its region and position. Run 5
/// keeps only the low 32 bits: half of every page's 32-bit words are zero,
/// which iOS's memory compressor stores in a couple of bits each, so the data
/// compresses to about half (run 4 used the full 64 bits: random, ~10%).
static inline uint64_t mh_word(uint64_t tag, uint64_t index) { return (tag ^ (index * 0x9E3779B97F4A7C15ull)) & 0xFFFFFFFFull; }

__attribute__((unused)) static void mh_fill(uint64_t *words, uint64_t bytes, uint64_t tag) {
    for (uint64_t i = 0, n = bytes / 8; i < n; i++) words[i] = mh_word(tag, i);
}

/// The number of words that do not hold their pattern.
__attribute__((unused)) static uint64_t mh_verify(const uint64_t *words, uint64_t bytes, uint64_t tag) {
    uint64_t bad = 0;
    for (uint64_t i = 0, n = bytes / 8; i < n; i++) bad += words[i] != mh_word(tag, i);
    return bad;
}

static long long mh_mb(uint64_t after, uint64_t before) { return ((long long)after - (long long)before) / (long long)MB; }

void MadeiraMemoryHostTest(void (^log)(NSString *line), void (^done)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        // The extension's interruption and cancellation callbacks can arrive after
        // the test has closed the file, on another queue.
        __block FILE *out = fopen([[docs stringByAppendingPathComponent:@"memhost-test.txt"] fileSystemRepresentation], "w");
        NSObject *fileLock = [NSObject new];
        void (^say)(NSString *) = ^(NSString *line) {
            @synchronized (fileLock) {
                if (out) { fprintf(out, "%s\n", line.UTF8String); fflush(out); }
            }
            log(line);
        };
        void (^finish)(void) = ^{
            @synchronized (fileLock) {
                if (out) fclose(out);
                out = NULL;
            }
            done();
        };

        uint64_t ram = 0;
        size_t ramSize = sizeof ram;
        sysctlbyname("hw.memsize", &ram, &ramSize, NULL, 0);
        const uint64_t baseline = mh_footprint();
        say([NSString stringWithFormat:@"Run 8 (Metal memory accounting handed to the extension). Device RAM %llu MB. Madeira pid %d: footprint %llu MB, available %zu MB; %@",
             ram / MB, getpid(), baseline / MB, os_proc_available_memory() / MB, mh_system()]);

        NSString *identifier = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".MemoryHost"];
        Class<MHExtensionClass> extensionClass = (Class<MHExtensionClass>)NSClassFromString(@"NSExtension");
        NSError *error = nil;
        id<MHExtension> extension = [extensionClass extensionWithIdentifier:identifier error:&error];
        if (!extension) {
            say([NSString stringWithFormat:@"No extension %@: %@", identifier, error]);
            finish();
            return;
        }
        dispatch_semaphore_t exited = dispatch_semaphore_create(0);
        [extension setRequestInterruptionBlock:^(NSUUID *uuid) {
            say(@"Extension request INTERRUPTED (the extension exited)");
            dispatch_semaphore_signal(exited);
        }];
        [extension setRequestCancellationBlock:^(NSUUID *uuid, NSError *cancelError) {
            say([NSString stringWithFormat:@"Extension request CANCELLED: %@", cancelError.localizedDescription]);
        }];

        static NSXPCListener *listener;
        static MHListenerDelegate *delegate;
        delegate = [MHListenerDelegate new];
        delegate.connected = dispatch_semaphore_create(0);
        listener = [NSXPCListener anonymousListener];
        listener.delegate = delegate;
        [listener resume];

        NSExtensionItem *item = [NSExtensionItem new];
        item.userInfo = @{ @"endpoint": listener.endpoint };
        dispatch_semaphore_t started = dispatch_semaphore_create(0);
        __block NSUUID *request = nil;
        [extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
            request = uuid;
            dispatch_semaphore_signal(started);
        }];
        if (dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, MHTimeout)) || !request) {
            say(@"The extension did not start (no request identifier)");
            finish();
            return;
        }
        if (dispatch_semaphore_wait(delegate.connected, dispatch_time(DISPATCH_TIME_NOW, MHTimeout))) {
            say(@"The extension started but never connected back");
            [extension cancelExtensionRequestWithIdentifier:request];
            finish();
            return;
        }
        NSXPCConnection *connection = delegate.connection;
        MHStatus first = mh_status(connection);
        say([NSString stringWithFormat:@"Extension pid %d: footprint %llu MB, available %llu MB", first.pid,
             first.footprint / MB, first.available / MB]);

        // Run 8: hand the ACCOUNTING of Metal memory to the extension (setOwnerWithIdentity:),
        // then let the extension exit. Each test is 256 MB the GPU or CPU has really written.
        task_id_token_t extToken = mh_token(connection);
        task_id_token_t ownToken = TASK_ID_TOKEN_NULL;
        kern_return_t ownKr = task_create_identity_token(mach_task_self(), &ownToken);
        say([NSString stringWithFormat:@"Tokens: extension %#x, Madeira's own %#x (kr %d)", extToken, ownToken, ownKr]);

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        __block BOOL extAlive = YES;
        uint64_t (^graphics)(void) = ^uint64_t {
            task_vm_info_data_t info;
            mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
            return info.ledger_tag_graphics_footprint;
        };
        const uint64_t graphics0 = graphics();
        void (^report)(NSString *) = ^(NSString *what) {
            NSString *ext = @"extension gone";
            if (extAlive) {
                MHStatus s = mh_status(connection);
                ext = s.ok ? [NSString stringWithFormat:@"extension footprint %llu MB", s.footprint / MB] : @"extension did not answer";
            }
            say([NSString stringWithFormat:@"%@: Madeira footprint %+lld MB, graphics %+lld MB, Metal allocated %llu MB, available %zu MB; %@; %@", what,
                 mh_mb(mh_footprint(), baseline), mh_mb(graphics(), graphics0), (uint64_t)dev.currentAllocatedSize / MB,
                 os_proc_available_memory() / MB, ext, mh_system()]);
        };
        SEL ownerSel = NSSelectorFromString(@"setOwnerWithIdentity:");
        NSString *(^xfer)(id, task_id_token_t) = ^NSString *(id obj, task_id_token_t token) {
            if (!obj) return @"no object";
            if (![obj respondsToSelector:ownerSel]) return [NSString stringWithFormat:@"%@ does NOT respond", NSStringFromClass([obj class])];
            kern_return_t kr = ((kern_return_t (*)(id, SEL, task_id_token_t))objc_msgSend)(obj, ownerSel, token);
            return [NSString stringWithFormat:@"%@ kr %d", NSStringFromClass([obj class]), kr];
        };
        BOOL (^fill)(id<MTLBuffer>, uint8_t) = ^BOOL(id<MTLBuffer> b, uint8_t value) {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit fillBuffer:b range:NSMakeRange(0, b.length) value:value];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb.status == MTLCommandBufferStatusCompleted;
        };
        // one byte in every 64 KB
        uint64_t (^wrong)(const void *, uint64_t, uint8_t) = ^uint64_t(const void *p, uint64_t len, uint8_t value) {
            uint64_t bad = 0;
            for (uint64_t o = 0; o < len; o += 64 * 1024) bad += ((const volatile uint8_t *)p)[o] != value;
            return bad;
        };
        const uint64_t T = 256 * MB;
        report(@"Before Metal");

        // T1: a Private placement heap like madeira-d3d12's sparse tile heaps (winemetal op 32)
        id<MTLHeap> h1 = nil, h2 = nil;
        id<MTLBuffer> b1 = nil, b2 = nil, b3 = nil, b5 = nil;
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.size = T;
        hd.storageMode = MTLStorageModePrivate;
        hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
        if (@available(iOS 26.0, *)) hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
        h1 = [dev newHeapWithDescriptor:hd];
        b1 = [h1 newBufferWithLength:T options:MTLResourceStorageModePrivate offset:0];
        report([NSString stringWithFormat:@"T1 Private sparse-capable placement heap 256 MB made (%@), GPU fill %@", h1 ? @"ok" : @"REFUSED",
                b1 && fill(b1, 0x11) ? @"completed" : @"FAILED"]);
        report([NSString stringWithFormat:@"T1 heap -> extension: %@", xfer(h1, extToken)]);
        report([NSString stringWithFormat:@"T1 its placed buffer -> extension: %@", xfer(b1, extToken)]);
        report([NSString stringWithFormat:@"T1 GPU fill after the transfer %@", b1 && fill(b1, 0x12) ? @"completed" : @"FAILED"]);

        // T2: a Shared placement heap (the UMA zero-copy heaps), written by the CPU
        hd.storageMode = MTLStorageModeShared;
        h2 = [dev newHeapWithDescriptor:hd];
        b2 = [h2 newBufferWithLength:T options:MTLResourceStorageModeShared offset:0];
        if (b2) memset(b2.contents, 0x21, T);
        report([NSString stringWithFormat:@"T2 Shared placement heap 256 MB made and CPU-written (%@)", b2 ? @"ok" : @"REFUSED"]);
        report([NSString stringWithFormat:@"T2 heap -> extension: %@", xfer(h2, extToken)]);
        report([NSString stringWithFormat:@"T2 its buffer -> extension: %@", xfer(b2, extToken)]);

        // T3: a plain Shared buffer
        b3 = [dev newBufferWithLength:T options:MTLResourceStorageModeShared];
        if (b3) memset(b3.contents, 0x31, T);
        report([NSString stringWithFormat:@"T3 Shared buffer 256 MB made and CPU-written (%@)", b3 ? @"ok" : @"REFUSED"]);
        report([NSString stringWithFormat:@"T3 buffer -> extension: %@", xfer(b3, extToken)]);

        // T4: 4 x 64 MB Private render-target textures, cleared by the GPU
        for (int i = 0; i < 4; i++) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4096 height:4096 mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (!t) continue;
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = t;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            [textures addObject:t];
        }
        report([NSString stringWithFormat:@"T4 %lu x 64 MB Private textures made and cleared", (unsigned long)textures.count]);
        NSMutableString *t4 = [NSMutableString string];
        for (id<MTLTexture> t in textures) [t4 appendFormat:@"%@; ", xfer(t, extToken)];
        report([NSString stringWithFormat:@"T4 textures -> extension: %@", t4]);

        // T5: an IOSurface made footprint-free with Madeira's OWN token (kIOSurfaceMemoryLedgerFlagNoFootprint)
        NSDictionary *props = @{ (id)kIOSurfaceWidth: @8192, (id)kIOSurfaceHeight: @8192, (id)kIOSurfaceBytesPerElement: @4,
                                 (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') };
        IOSurfaceRef s5 = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        IOSurfaceRef s6 = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        if (s5) { IOSurfaceLock(s5, 0, NULL); memset(IOSurfaceGetBaseAddress(s5), 0x51, IOSurfaceGetAllocSize(s5)); IOSurfaceUnlock(s5, 0, NULL); }
        report([NSString stringWithFormat:@"T5 IOSurface %llu MB made and CPU-written (%@)", s5 ? (uint64_t)IOSurfaceGetAllocSize(s5) / MB : 0ull, s5 ? @"ok" : @"REFUSED"]);
        if (s5) report([NSString stringWithFormat:@"T5 IOSurfaceSetOwnershipIdentity(own token, graphics, NoFootprint) kr %d",
                        IOSurfaceSetOwnershipIdentity(s5, ownToken, kIOSurfaceMemoryLedgerTagGraphics, kIOSurfaceMemoryLedgerFlagNoFootprint)]);
        if (s5) {   // the GPU's no-copy view of it: does wrapping bring it back?
            b5 = [dev newBufferWithBytesNoCopy:IOSurfaceGetBaseAddress(s5) length:(IOSurfaceGetAllocSize(s5) & ~(uint64_t)16383)
                                       options:MTLResourceStorageModeShared deallocator:nil];
            BOOL ok = b5 && fill(b5, 0x52);
            report([NSString stringWithFormat:@"T5 no-copy MTLBuffer over it, GPU fill %@ (%llu wrong samples)", ok ? @"completed" : @"FAILED",
                    b5 ? wrong(b5.contents, b5.length, 0x52) : 0ull]);
        }
        // T6: an IOSurface handed to the extension
        if (s6) { IOSurfaceLock(s6, 0, NULL); memset(IOSurfaceGetBaseAddress(s6), 0x61, IOSurfaceGetAllocSize(s6)); IOSurfaceUnlock(s6, 0, NULL); }
        report([NSString stringWithFormat:@"T6 IOSurface made and CPU-written (%@)", s6 ? @"ok" : @"REFUSED"]);
        if (s6) report([NSString stringWithFormat:@"T6 IOSurfaceSetOwnershipIdentity(extension, graphics, 0) kr %d",
                        IOSurfaceSetOwnershipIdentity(s6, extToken, kIOSurfaceMemoryLedgerTagGraphics, 0)]);

        // the owner exits: where does the memory go, and does it still work?
        id<MHMemoryServer> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *e) {}];
        [proxy exitWithReply:^{}];
        BOOL gone = dispatch_semaphore_wait(exited, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0;
        extAlive = NO;
        sleep(1);
        report([NSString stringWithFormat:@"Extension %@", gone ? @"exited" : @"did NOT report exiting"]);
        report([NSString stringWithFormat:@"After the exit: T1 GPU fill %@, T2 CPU check %llu wrong, GPU fill %@ then %llu wrong, T3 %llu wrong, T6 %llu wrong",
                b1 && fill(b1, 0x13) ? @"completed" : @"FAILED", b2 ? wrong(b2.contents, T, 0x21) : 0ull,
                b2 && fill(b2, 0x22) ? @"completed" : @"FAILED", b2 ? wrong(b2.contents, T, 0x22) : 0ull,
                b3 ? wrong(b3.contents, T, 0x31) : 0ull, s6 ? wrong(IOSurfaceGetBaseAddress(s6), IOSurfaceGetAllocSize(s6), 0x61) : 0ull]);
        id<MTLBuffer> late = [dev newBufferWithLength:T options:MTLResourceStorageModeShared];
        if (late) memset(late.contents, 0x71, T);
        report([NSString stringWithFormat:@"T7 a new 256 MB buffer -> the exited extension's token: %@", xfer(late, extToken)]);
        sleep(3);
        report(@"After 3 s");

        late = nil; b1 = nil; b2 = nil; b3 = nil; b5 = nil; h1 = nil; h2 = nil;
        [textures removeAllObjects];
        if (s5) CFRelease(s5);
        if (s6) CFRelease(s6);
        report(@"Everything released");
        if (extToken) mach_port_deallocate(mach_task_self(), extToken);
        if (ownToken) mach_port_deallocate(mach_task_self(), ownToken);
        [extension cancelExtensionRequestWithIdentifier:request];
        [connection invalidate];
        finish();
    });
}
