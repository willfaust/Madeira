// ml1150: fills the swap tier's donor pool (virtual_ios.c) before Wine starts.
//
// The MadeiraMemoryHost extension creates owned memory regions without touching
// them, hands their memory entries over and exits. Memory owned by an exited
// task is billed to no process's footprint (runs 2-6 of MemoryHostTest.m), so
// the tier can map guest data from it at RAM speed. A dispatch memory-pressure
// source feeds the tier's guard, which stops taking pool memory under pressure.

#import <Foundation/Foundation.h>
#import "MemoryHostProtocol.h"
#import <signal.h>

int madeira_donor_pool_add(unsigned int entry, unsigned long long size);
void madeira_donor_pool_set_pressure(int level);

@protocol MPExtensionClass
+ (id)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
@end
@protocol MPExtension
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *identifier))completion;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)identifier;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *identifier))block;
- (int)pidForRequestIdentifier:(NSUUID *)identifier;
- (void)_kill:(int)signal;   // ml1153: NSExtension private; sends the signal to the extension process
@end

@interface MPListener : NSObject <NSXPCListenerDelegate, MHMemoryClient>
@property (strong) NSXPCConnection *connection;
@property (strong) dispatch_semaphore_t connected;
@end
@implementation MPListener
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    connection.remoteObjectInterface = MHMemoryServerInterface();
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MHMemoryClient)];
    connection.exportedObject = self;
    [connection resume];
    self.connection = connection;
    dispatch_semaphore_signal(self.connected);
    return YES;
}
- (void)extensionReady:(int)pid available:(uint64_t)available {}
@end

static void MPStartPressureSource(void) {
    static dispatch_source_t source;
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                    DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
                                    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(source, ^{
        unsigned long level = dispatch_source_get_data(source);
        madeira_donor_pool_set_pressure(level & DISPATCH_MEMORYPRESSURE_CRITICAL ? 2 : level & DISPATCH_MEMORYPRESSURE_WARN ? 1 : 0);
    });
    dispatch_resume(source);
}

/// Blocks for at most ~15 s. Returns the MB registered with the tier. `purgeable` picks
/// madeira.cfg donor-pool-kind = purgeable (ml1152) over the ledger-tagged default.
long MadeiraDonorPoolStart(long megabytes, int purgeable) {
    const uint64_t region = 512ull << 20;
    const int64_t timeout = 10 * NSEC_PER_SEC;
    long regions = megabytes / 512, added = 0;
    if (regions <= 0) return 0;
    NSString *identifier = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".MemoryHost"];
    Class<MPExtensionClass> cls = (Class<MPExtensionClass>)NSClassFromString(@"NSExtension");
    id<MPExtension> extension = [cls extensionWithIdentifier:identifier error:nil];
    if (!extension) { fprintf(stderr, "[swap] ml1150 donor pool: no extension %s\n", identifier.UTF8String); return 0; }
    dispatch_semaphore_t exited = dispatch_semaphore_create(0);
    [extension setRequestInterruptionBlock:^(NSUUID *uuid) { dispatch_semaphore_signal(exited); }];

    static NSXPCListener *listener;
    static MPListener *delegate;
    delegate = [MPListener new];
    delegate.connected = dispatch_semaphore_create(0);
    listener = [NSXPCListener anonymousListener];
    listener.delegate = delegate;
    [listener resume];
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{ @"endpoint": listener.endpoint };
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    __block NSUUID *request = nil;
    [extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) { request = uuid; dispatch_semaphore_signal(started); }];
    if (dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, timeout)) || !request ||
        dispatch_semaphore_wait(delegate.connected, dispatch_time(DISPATCH_TIME_NOW, timeout))) {
        fprintf(stderr, "[swap] ml1150 donor pool: the extension did not start or connect; no pool\n");
        if (request) [extension cancelExtensionRequestWithIdentifier:request];
        return 0;
    }
    NSXPCConnection *connection = delegate.connection;
    for (long i = 0; i < regions; i++) {
        dispatch_semaphore_t reply = dispatch_semaphore_create(0);
        __block mach_port_t entry = MACH_PORT_NULL;
        id<MHMemoryServer> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *e) { dispatch_semaphore_signal(reply); }];
        [proxy createRegion:region kind:(purgeable ? MHRegionPurgeableAlloc : MHRegionLedgerTagged) touch:NO reply:^(xpc_object_t handle, int kr, uint64_t fp, uint64_t av) {
            if (kr == KERN_SUCCESS && handle) entry = xpc_dictionary_copy_mach_send(handle, "entry");
            dispatch_semaphore_signal(reply);
        }];
        if (dispatch_semaphore_wait(reply, dispatch_time(DISPATCH_TIME_NOW, timeout)) || entry == MACH_PORT_NULL) break;
        if (madeira_donor_pool_add(entry, region) != 0) { mach_port_deallocate(mach_task_self(), entry); break; }
        added++;
    }
    // The extension exits; from then on its regions are billed to nobody.
    [(id<MHMemoryServer>)[connection remoteObjectProxyWithErrorHandler:^(NSError *e) {}] exitWithReply:^{}];
    BOOL gone = dispatch_semaphore_wait(exited, dispatch_time(DISPATCH_TIME_NOW, timeout)) == 0;
    if (!gone) {
        /* ml1153: a live extension would keep owning its regions and their footprint. Kill it
         * the way MeloNX's RAM donor does; the memory then belongs to nobody. */
        NSObject *object = (NSObject *)extension;
        int pid = [object respondsToSelector:@selector(pidForRequestIdentifier:)] ? [extension pidForRequestIdentifier:request] : 0;
        if ([object respondsToSelector:@selector(_kill:)]) {
            [extension _kill:SIGKILL];
            gone = dispatch_semaphore_wait(exited, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
            fprintf(stderr, "[swap] ml1150 donor pool: the extension (pid %d) did not exit on request; sent SIGKILL (%s)\n",
                    pid, gone ? "exited" : "no exit report");
        } else
            fprintf(stderr, "[swap] ml1150 donor pool: the extension (pid %d) did not exit and NSExtension has no _kill:\n", pid);
    }
    [connection invalidate];
    fprintf(stderr, "[swap] ml1150 donor pool: %ld x 512 MB registered, extension %s\n", added, gone ? "exited" : "did NOT report exiting");
    if (added) MPStartPressureSource();
    return added * 512;
}

// 2026-12-05 GPU OWNER (madeira.cfg gpu-owner = 1). Heavy D3D12 workloads can exceed the app's 8.59 GB limit
// with ~6 GB of it Metal memory: placement heaps (the sparse tile pools), textures and buffers.
// -[MTLResource setOwnerWithIdentity:] (iOS 17.4) "assigns ownership of the resource's underlying
// memory to another task for the purposes of VM accounting". winemetal_unix.c hands every Metal
// allocation of 4 MB or more to madeira_gpu_owner_give, which passes it to a live
// MadeiraMemoryHost extension's identity token. Once an extension holds gpu-owner-rotate-mb, the
// next one is started and the old one asked to exit: memory owned by an exited task is billed to
// nobody (runs 2-3 for VM memory; run 8 of MemoryHostTest.m checks Metal memory). Its limit as
// an app-type extension is ~3.3 GB, so the default rotation (2560) retires it before iOS kills it.
// rotate-mb = 0 keeps one extension alive (if an exited owner gives the memory back).

#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static _Atomic(mach_port_t) go_token;           // the live owner's token, 0 = none
static atomic_int go_pid;
static atomic_ullong go_since, go_total, go_count, go_failed, go_skipped, go_starts;
static unsigned long long go_rotate_bytes;
static atomic_int go_busy;
static dispatch_queue_t go_queue;
static SEL go_sel;

@interface GOInstance : NSObject
@property (strong) id<MPExtension> extension;
@property (strong) NSUUID *request;
@property (strong) NSXPCConnection *connection;
@property (strong) NSXPCListener *listener;
@property (strong) MPListener *delegate;
@property (strong) dispatch_semaphore_t exited;
@property mach_port_t token;
@property int pid;
@end
@implementation GOInstance
@end

static GOInstance *go_current;   // go_queue only
static void go_restart_async(const char *why);

static GOInstance *go_start_one(void) {
    const int64_t timeout = 10 * NSEC_PER_SEC;
    NSString *identifier = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".MemoryHost"];
    Class<MPExtensionClass> cls = (Class<MPExtensionClass>)NSClassFromString(@"NSExtension");
    id<MPExtension> extension = [cls extensionWithIdentifier:identifier error:nil];
    if (!extension) { fprintf(stderr, "[gpu-owner] no extension %s\n", identifier.UTF8String); return nil; }
    GOInstance *inst = [GOInstance new];
    inst.extension = extension;
    inst.exited = dispatch_semaphore_create(0);
    __weak GOInstance *weak = inst;
    [extension setRequestInterruptionBlock:^(NSUUID *uuid) {
        GOInstance *me = weak;
        if (!me) return;
        dispatch_semaphore_signal(me.exited);
        /* killed (its limit, memory pressure) while it was the owner: start another */
        if (me.token && atomic_load(&go_token) == me.token) {
            atomic_store(&go_token, 0);
            fprintf(stderr, "[gpu-owner] the owner extension (pid %d) went away; %llu MB given so far\n", me.pid, atomic_load(&go_total) >> 20);
            go_restart_async("the owner went away");
        }
    }];
    inst.delegate = [MPListener new];
    inst.delegate.connected = dispatch_semaphore_create(0);
    inst.listener = [NSXPCListener anonymousListener];
    inst.listener.delegate = inst.delegate;
    [inst.listener resume];
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{ @"endpoint": inst.listener.endpoint };
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    __block NSUUID *request = nil;
    [extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) { request = uuid; dispatch_semaphore_signal(started); }];
    if (dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, timeout)) || !request ||
        dispatch_semaphore_wait(inst.delegate.connected, dispatch_time(DISPATCH_TIME_NOW, timeout))) {
        fprintf(stderr, "[gpu-owner] the extension did not start or connect\n");
        if (request) [extension cancelExtensionRequestWithIdentifier:request];
        return nil;
    }
    inst.request = request;
    inst.connection = inst.delegate.connection;
    NSObject *object = (NSObject *)extension;
    inst.pid = [object respondsToSelector:@selector(pidForRequestIdentifier:)] ? [extension pidForRequestIdentifier:request] : 0;
    __block mach_port_t token = MACH_PORT_NULL;
    __block int tokenKr = -1;
    dispatch_semaphore_t reply = dispatch_semaphore_create(0);
    [(id<MHMemoryServer>)[inst.connection remoteObjectProxyWithErrorHandler:^(NSError *e) { dispatch_semaphore_signal(reply); }]
        identityTokenWithReply:^(xpc_object_t handle, int kr) {
            tokenKr = kr;
            if (kr == KERN_SUCCESS && handle) token = xpc_dictionary_copy_mach_send(handle, "token");
            dispatch_semaphore_signal(reply);
        }];
    dispatch_semaphore_wait(reply, dispatch_time(DISPATCH_TIME_NOW, timeout));
    if (token == MACH_PORT_NULL) {
        fprintf(stderr, "[gpu-owner] the extension (pid %d) gave no identity token (kr %d)\n", inst.pid, tokenKr);
        [extension cancelExtensionRequestWithIdentifier:request];
        return nil;
    }
    inst.token = token;
    atomic_fetch_add(&go_starts, 1);
    return inst;
}

static void go_retire(GOInstance *inst) {
    if (!inst) return;
    [(id<MHMemoryServer>)[inst.connection remoteObjectProxyWithErrorHandler:^(NSError *e) {}] exitWithReply:^{}];
    BOOL gone = dispatch_semaphore_wait(inst.exited, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
    if (!gone && [(NSObject *)inst.extension respondsToSelector:@selector(_kill:)]) {
        [inst.extension _kill:SIGKILL];
        gone = dispatch_semaphore_wait(inst.exited, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
    }
    [inst.connection invalidate];
    if (inst.token) mach_port_deallocate(mach_task_self(), inst.token);
    inst.token = 0;
    fprintf(stderr, "[gpu-owner] retired extension pid %d (%s); %llu MB given in all\n", inst.pid, gone ? "exited" : "NO exit report",
            atomic_load(&go_total) >> 20);
}

/* go_queue: the next owner first, then the old one leaves */
static void go_rotate_now(const char *why) {
    GOInstance *next = go_start_one(), *old = go_current;
    if (next) {
        go_current = next;
        atomic_store(&go_since, 0);
        atomic_store(&go_pid, next.pid);
        atomic_store(&go_token, next.token);
        fprintf(stderr, "[gpu-owner] owner is now extension pid %d (%s; start #%llu)\n", next.pid, why, atomic_load(&go_starts));
    } else {
        fprintf(stderr, "[gpu-owner] could not start another owner (%s); the old one keeps it\n", why);
        return;
    }
    if (old && old != next) go_retire(old);
}

static void go_restart_async(const char *why) {
    if (atomic_exchange(&go_busy, 1)) return;
    dispatch_async(go_queue, ^{ go_rotate_now(why); atomic_store(&go_busy, 0); });
}

__attribute__((visibility("default"), used))
int madeira_gpu_owner_give(void *obj, unsigned long long bytes) {
    mach_port_t token = atomic_load_explicit(&go_token, memory_order_acquire);
    if (!token || !obj) return 0;
    id object = (__bridge id)obj;
    if (![object respondsToSelector:go_sel]) {
        unsigned long long n = atomic_fetch_add(&go_skipped, 1) + 1;
        if (n <= 8) fprintf(stderr, "[gpu-owner] %s (%llu MB) does not answer setOwnerWithIdentity:\n",
                            class_getName(object_getClass(object)), bytes >> 20);
        return 0;
    }
    kern_return_t kr = ((kern_return_t (*)(id, SEL, task_id_token_t))objc_msgSend)(object, go_sel, token);
    if (kr != KERN_SUCCESS) {
        unsigned long long n = atomic_fetch_add(&go_failed, 1) + 1;
        if (n <= 8 || !(n & (n - 1)))
            fprintf(stderr, "[gpu-owner] %s (%llu MB): setOwnerWithIdentity kr %d (%llu failed)\n",
                    class_getName(object_getClass(object)), bytes >> 20, kr, n);
        return 0;
    }
    unsigned long long n = atomic_fetch_add(&go_count, 1) + 1;
    unsigned long long total = atomic_fetch_add(&go_total, bytes) + bytes;
    unsigned long long since = atomic_fetch_add(&go_since, bytes) + bytes;
    if (n <= 8 || !(n & (n - 1)))
        fprintf(stderr, "[gpu-owner] #%llu %s %llu MB -> extension pid %d (%llu MB given in all, %llu MB to this one)\n", n,
                class_getName(object_getClass(object)), bytes >> 20, atomic_load(&go_pid), total >> 20, since >> 20);
    if (go_rotate_bytes && since >= go_rotate_bytes) go_restart_async("rotation");
    return 1;
}

/// Starts the first owner; returns its pid (0: off). Blocks for at most ~20 s.
int MadeiraGpuOwnerStart(long rotateMB) {
    if (@available(iOS 17.4, *)) {} else return 0;
    go_sel = NSSelectorFromString(@"setOwnerWithIdentity:");
    go_rotate_bytes = rotateMB > 0 ? (unsigned long long)rotateMB << 20 : 0;
    go_queue = dispatch_queue_create("madeira.gpu-owner", DISPATCH_QUEUE_SERIAL);
    __block int pid = 0;
    dispatch_sync(go_queue, ^{
        GOInstance *inst = go_start_one();
        if (!inst) return;
        go_current = inst;
        atomic_store(&go_pid, inst.pid);
        atomic_store(&go_token, inst.token);
        pid = inst.pid;
    });
    fprintf(stderr, "[gpu-owner] %s: owner extension pid %d, Metal allocations of 4 MB or more go to it; %s\n",
            pid ? "ON" : "could not start", pid,
            go_rotate_bytes ? [NSString stringWithFormat:@"a new owner every %ld MB (the old one exits)", rotateMB].UTF8String
                            : "one owner, kept alive (gpu-owner-rotate-mb = 0)");
    return pid;
}
