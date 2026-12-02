#import <Foundation/Foundation.h>
#import <Security/AuthorizationPlugin.h>
#import <Security/Security.h>
#import <bsm/libbsm.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <os/log.h>

@protocol FCUnlockPluginProtocol
- (void)consumePermitForUser:(uint32_t)uid auditSession:(uint32_t)session authorizationSession:(uint64_t)attempt withReply:(void (^)(BOOL))reply;
@end

typedef struct { const AuthorizationCallbacks *callbacks; } FCPlugin;
typedef struct { FCPlugin *plugin; AuthorizationEngineRef engine; } FCMechanism;

static OSStatus DestroyPlugin(AuthorizationPluginRef plugin) { free(plugin); return errAuthorizationSuccess; }
static OSStatus CreateMechanism(AuthorizationPluginRef plugin, AuthorizationEngineRef engine, AuthorizationMechanismId name, AuthorizationMechanismRef *out) {
    if (strcmp(name, "remote") != 0) return errAuthorizationInternal;
    FCMechanism *mechanism = calloc(1, sizeof(FCMechanism));
    if (!mechanism) return errAuthorizationInternal;
    mechanism->plugin = (FCPlugin *)plugin; mechanism->engine = engine; *out = (AuthorizationMechanismRef)mechanism;
    return errAuthorizationSuccess;
}

static BOOL IsScreenUnlockRight(const AuthorizationValue *value) {
    static const char right[] = "system.login.screensaver";
    // authd string hints normally carry strlen bytes. Also accept the same name with a terminal NUL.
    return value && value->data &&
        (value->length == sizeof(right) - 1 || value->length == sizeof(right)) &&
        memcmp(value->data, right, value->length) == 0;
}

static OSStatus Invoke(AuthorizationMechanismRef ref) {
    @autoreleasepool {
        os_log_info(os_log_create("org.forconnect.app.locked-use", "authorization"), "Authorization mechanism invoked");
        FCMechanism *mechanism = (FCMechanism *)ref;
        const AuthorizationCallbacks *callbacks = mechanism->plugin->callbacks;
        BOOL allowed = NO;
        // Never treat GetSessionId (one authorization evaluation) as the user's audit session.
        // authd supplies creator-audit-token (AuthorizationTagsPriv.h). Validate that token
        // against the live signed loginwindow, plus the engine's immutable Apple-signature hint.
        const AuthorizationValue *tokenValue = NULL, *signedValue = NULL, *rightValue = NULL;
        AuthorizationSessionId attempt = NULL;
        if (callbacks->GetImmutableHintValue &&
            callbacks->GetHintValue(mechanism->engine, "creator-audit-token", &tokenValue) == errAuthorizationSuccess &&
            callbacks->GetHintValue(mechanism->engine, "authorize-right", &rightValue) == errAuthorizationSuccess &&
            callbacks->GetImmutableHintValue(mechanism->engine, "creator-apple-signed", &signedValue) == errAuthorizationSuccess &&
            tokenValue && tokenValue->data && tokenValue->length == sizeof(audit_token_t) && signedValue && signedValue->data && signedValue->length == sizeof(bool) && *(const bool *)signedValue->data &&
            IsScreenUnlockRight(rightValue) &&
            callbacks->GetSessionId(mechanism->engine, &attempt) == errAuthorizationSuccess && attempt) {
            audit_token_t token; memcpy(&token, tokenValue->data, sizeof(token));
            uid_t owner = 0; CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, &owner, NULL);
            if (user) CFRelease(user);
            SecCodeRef code = NULL; SecRequirementRef requirement = NULL;
            NSDictionary *attributes = @{(__bridge NSString *)kSecGuestAttributeAudit: [NSData dataWithBytes:&token length:sizeof(token)]};
            OSStatus status = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes, kSecCSDefaultFlags, &code);
            SecRequirementCreateWithString(CFSTR("anchor apple and identifier \"com.apple.loginwindow\""), kSecCSDefaultFlags, &requirement);
            if (status == errSecSuccess && code && requirement && owner != 0 &&
                SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess) {
                NSXPCConnection *connection = [[NSXPCConnection alloc] initWithMachServiceName:@"org.forconnect.app.locked-use.authorization" options:NSXPCConnectionPrivileged];
                // The service is installed by a signed root helper. Bind its Team as well as identifier.
                SecCodeRef ownCode = NULL; CFDictionaryRef signingInfo = NULL;
                SecCodeCopySelf(kSecCSDefaultFlags, &ownCode);
                // Our bundle's signature, not authorizationhost's signature, identifies the service Team.
                NSBundle *bundle = [NSBundle bundleWithPath:@"/Library/Security/SecurityAgentPlugins/ForConnectAuthorization.bundle"];
                SecStaticCodeRef bundleCode = NULL;
                SecStaticCodeCreateWithPath((__bridge CFURLRef)bundle.bundleURL, kSecCSDefaultFlags, &bundleCode);
                if (bundleCode) SecCodeCopySigningInformation(bundleCode, kSecCSSigningInformation, &signingInfo);
                NSString *team = ((__bridge NSDictionary *)signingInfo)[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
                if (team.length == 10 && [team rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet]].location == NSNotFound) {
                    [connection setCodeSigningRequirement:[NSString stringWithFormat:@"anchor apple generic and identifier \"org.forconnect.app.locked-use\" and certificate leaf[subject.OU] = \"%@\"", team]];
                    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(FCUnlockPluginProtocol)];
                    [connection resume];
                    dispatch_semaphore_t done = dispatch_semaphore_create(0);
                    // Late replies cannot change the returned authorization decision.
                    NSMutableDictionary *answer = [@{@"allow": @NO, @"closed": @NO} mutableCopy];
                    id<FCUnlockPluginProtocol> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) { dispatch_semaphore_signal(done); }];
                    [proxy consumePermitForUser:owner auditSession:audit_token_to_asid(token) authorizationSession:(uint64_t)(uintptr_t)attempt withReply:^(BOOL result) {
                        @synchronized (answer) { if (![answer[@"closed"] boolValue]) answer[@"allow"] = @(result); }
                        dispatch_semaphore_signal(done);
                    }];
                    long wait = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 750 * NSEC_PER_MSEC));
                    @synchronized (answer) { allowed = wait == 0 && [answer[@"allow"] boolValue]; answer[@"closed"] = @YES; }
                    [connection invalidate];
                }
                if (ownCode) CFRelease(ownCode);
                if (signingInfo) CFRelease(signingInfo);
                if (bundleCode) CFRelease(bundleCode);
            }
            if (code) CFRelease(code);
            if (requirement) CFRelease(requirement);
        }
        // Denying only our alternative branch leaves the original system policy available.
        return callbacks->SetResult(mechanism->engine, allowed ? kAuthorizationResultAllow : kAuthorizationResultDeny);
    }
}
static OSStatus Deactivate(AuthorizationMechanismRef ref) {
    FCMechanism *mechanism = (FCMechanism *)ref;
    return mechanism->plugin->callbacks->DidDeactivate(mechanism->engine);
}
static OSStatus DestroyMechanism(AuthorizationMechanismRef mechanism) { free(mechanism); return errAuthorizationSuccess; }
static const AuthorizationPluginInterface interface = { kAuthorizationPluginInterfaceVersion, DestroyPlugin, CreateMechanism, Invoke, Deactivate, DestroyMechanism };
OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks, AuthorizationPluginRef *plugin, const AuthorizationPluginInterface **outInterface) {
    if (!callbacks || !plugin || !outInterface) return errAuthorizationInternal;
    FCPlugin *value = calloc(1, sizeof(FCPlugin)); if (!value) return errAuthorizationInternal;
    value->callbacks = callbacks; *plugin = (AuthorizationPluginRef)value; *outInterface = &interface;
    return errAuthorizationSuccess;
}
