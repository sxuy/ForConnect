#import "SimulatorDigitizer.h"
#import <AppKit/AppKit.h>
#import <dlfcn.h>
#import <xpc/xpc.h>

// Xcode supplies these interfaces. Resolve them only when a simulator window
// has been matched, so launching Host does not require Xcode to be installed.
@interface NSObject (FCDeveloperTools)
+ (id)sharedServiceContextForDeveloperDir:(NSString *)path error:(NSError **)error;
- (id)defaultDeviceSetWithError:(NSError **)error;
- (NSDictionary *)devicesByUDID;
- (mach_port_t)lookup:(NSString *)service error:(NSError **)error;
- (id)initWithDevice:(id)device error:(NSError **)error;
- (void)sendWithMessage:(void *)message freeWhenDone:(BOOL)freeWhenDone
        completionQueue:(dispatch_queue_t)queue completion:(void (^)(NSError *))completion;
@end

static const char *const FCDigitizerService = "com.apple.coredevice.feature.remote.hid.digitizer";
typedef void *(*FCMakeTouch)(CGPoint *, CGPoint *, uint32_t, NSUInteger, CGSize, uint32_t);
typedef void *(*FCMakeButton)(int32_t source, int32_t state, int32_t target);
typedef xpc_endpoint_t (*FCEndpointFromPort)(mach_port_t, uint64_t, uint64_t) NS_RETURNS_RETAINED;
typedef void (*FCEnableSimulatorConnection)(xpc_connection_t);

@interface FCSimulatorDigitizer ()
@property (atomic, readwrite, getter=isInterrupted) BOOL interrupted;
@end

@implementation FCSimulatorDigitizer {
    xpc_connection_t _connection;
    id _legacyClient;
    FCMakeTouch _makeTouch;
    FCMakeButton _makeButton;
    dispatch_queue_t _queue;
}

- (instancetype)initWithDeviceID:(NSUUID *)deviceID developerDirectory:(NSString *)directory {
    self = [super init];
    if (!self) return nil;
    @try {
        NSBundle *core = [NSBundle bundleWithPath:@"/Library/Developer/PrivateFrameworks/CoreSimulator.framework"];
        if (![core loadAndReturnError:nil]) return nil;
        Class contextClass = NSClassFromString(@"SimServiceContext");
        if (![contextClass respondsToSelector:@selector(sharedServiceContextForDeveloperDir:error:)]) return nil;
        id context = [contextClass sharedServiceContextForDeveloperDir:directory error:nil];
        if (![context respondsToSelector:@selector(defaultDeviceSetWithError:)]) return nil;
        id set = [context defaultDeviceSetWithError:nil];
        if (![set respondsToSelector:@selector(devicesByUDID)]) return nil;
        id device = [set devicesByUDID][deviceID];
        if (!device) return nil;
        _queue = dispatch_queue_create("org.forconnect.app.simulator-touch", DISPATCH_QUEUE_SERIAL);
        NSString *version = [core objectForInfoDictionaryKey:@"CFBundleVersion"];
        if ([version compare:@"1155.4" options:NSNumericSearch] != NSOrderedAscending) {
            if (![self connectDigitizer:device]) return nil;
        } else {
            NSString *path = [[directory stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"SharedFrameworks/SimulatorKit.framework"];
            NSBundle *kit = [NSBundle bundleWithPath:path];
            if (![kit loadAndReturnError:nil]) return nil;
            void *handle = dlopen(kit.executablePath.fileSystemRepresentation, RTLD_LAZY | RTLD_NOLOAD);
            if (!handle) return nil;
            _makeTouch = (FCMakeTouch)dlsym(handle, "IndigoHIDMessageForMouseNSEvent");
            _makeButton = (FCMakeButton)dlsym(handle, "IndigoHIDMessageForButton");
            dlclose(handle);
            Class client = NSClassFromString(@"SimulatorKit.SimDeviceLegacyHIDClient");
            if (!_makeTouch || !_makeButton || ![client instancesRespondToSelector:@selector(initWithDevice:error:)] ||
                ![client instancesRespondToSelector:@selector(sendWithMessage:freeWhenDone:completionQueue:completion:)]) return nil;
            _legacyClient = [[client alloc] initWithDevice:device error:nil];
            if (!_legacyClient) return nil;
        }
    } @catch (NSException *exception) { return nil; }
    return self;
}

- (BOOL)connectDigitizer:(id)device {
    FCEndpointFromPort endpointFromPort = (FCEndpointFromPort)dlsym(RTLD_DEFAULT, "xpc_endpoint_create_mach_port_4sim");
    FCEnableSimulatorConnection enable = (FCEnableSimulatorConnection)dlsym(RTLD_DEFAULT, "xpc_connection_enable_sim2host_4sim");
    if (!endpointFromPort || !enable || ![device respondsToSelector:@selector(lookup:error:)]) return NO;
    mach_port_t port = [device lookup:@(FCDigitizerService) error:nil];
    if (!MACH_PORT_VALID(port)) return NO;
    xpc_endpoint_t endpoint = endpointFromPort(port, 0, 0);
    if (!endpoint) return NO;
    _connection = xpc_connection_create_from_endpoint(endpoint);
    if (!_connection) return NO;
    enable(_connection);
    xpc_connection_set_target_queue(_connection, _queue);
    __weak FCSimulatorDigitizer *owner = self;
    xpc_connection_set_event_handler(_connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) owner.interrupted = YES;
    });
    xpc_connection_resume(_connection);
    // A looked-up Mach port can exist before the guest digitizer is ready.
    xpc_object_t payload = xpc_dictionary_create_empty();
    xpc_dictionary_set_uint64(payload, "usageCode", 0);
    xpc_dictionary_set_uint64(payload, "state", 2);
    xpc_object_t barrier = [self envelope:"IndigoKeyboardButtonEvent" payload:payload barrier:YES];
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block BOOL replied = NO;
    xpc_connection_send_message_with_reply(_connection, barrier, _queue, ^(xpc_object_t reply) {
        replied = xpc_get_type(reply) == XPC_TYPE_DICTIONARY;
        dispatch_semaphore_signal(ready);
    });
    return dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0 && replied;
}

- (xpc_object_t)envelope:(const char *)type payload:(xpc_object_t)payload barrier:(BOOL)barrier {
    xpc_object_t message = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(message, "messageType", type);
    xpc_dictionary_set_bool(message, "isBarrier", barrier);
    xpc_dictionary_set_string(message, "featureIdentifier", FCDigitizerService);
    xpc_dictionary_set_value(message, "payload", payload);
    return message;
}

- (void)sendPhase:(NSUInteger)phase point:(CGPoint)point otherPoint:(CGPoint)other hasOther:(BOOL)hasOther {
    if (phase > 2 || !isfinite(point.x) || !isfinite(point.y) ||
        point.x < 0 || point.x > 1 || point.y < 0 || point.y > 1) return;
    if (_connection) {
        xpc_object_t contact = xpc_dictionary_create_empty();
        xpc_dictionary_set_double(contact, "x", point.x);
        xpc_dictionary_set_double(contact, "y", point.y);
        xpc_object_t payload = xpc_dictionary_create_empty();
        xpc_dictionary_set_value(payload, "pointOne", contact);
        if (hasOther) {
            xpc_object_t second = xpc_dictionary_create_empty();
            xpc_dictionary_set_double(second, "x", other.x);
            xpc_dictionary_set_double(second, "y", other.y);
            xpc_dictionary_set_value(payload, "pointTwo", second);
        }
        xpc_dictionary_set_uint64(payload, "eventType", phase);
        xpc_dictionary_set_uint64(payload, "target", 0);
        xpc_dictionary_set_uint64(payload, "edge", 0);
        xpc_connection_send_message(_connection, [self envelope:"IndigoDigitizerEvent" payload:payload barrier:NO]);
    } else {
        NSEventType types[] = {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseDragged, NSEventTypeLeftMouseUp};
        void *message = _makeTouch(&point, hasOther ? &other : NULL, 0x32, types[phase], CGSizeMake(1, 1), 0);
        [self sendLegacyMessage:message];
    }
}

- (void)sendLegacyMessage:(void *)message {
    if (!message) { self.interrupted = YES; return; }
    __weak FCSimulatorDigitizer *owner = self;
    @try { [_legacyClient sendWithMessage:message freeWhenDone:YES completionQueue:_queue completion:^(NSError *error) {
        if (error) owner.interrupted = YES;
    }]; }
    @catch (NSException *exception) { self.interrupted = YES; }
}

- (void)pressHome {
    // Both transports use state 1 for press and 2 for release.
    for (int32_t state = 1; state <= 2; state++) {
        if (_connection) {
            xpc_object_t payload = xpc_dictionary_create_empty();
            xpc_dictionary_set_uint64(payload, "usagePage", 0x0c); // HID Consumer
            xpc_dictionary_set_uint64(payload, "usageCode", 0x40); // Menu / Home
            xpc_dictionary_set_uint64(payload, "state", state);
            xpc_connection_send_message(_connection, [self envelope:"IndigoButtonEvent" payload:payload barrier:NO]);
        } else {
            // Legacy SimulatorKit routes Home (source 0) to the hardware buttons.
            [self sendLegacyMessage:_makeButton(0, state, 0x33)];
        }
    }
}
- (void)dealloc {
    xpc_connection_t connection = _connection;
    if (connection) {
        // Deliver the final finger-up before retiring this session's connection.
        xpc_connection_send_barrier(connection, ^{ xpc_connection_cancel(connection); });
    }
}
@end
