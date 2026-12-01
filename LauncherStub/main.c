#include <Carbon/Carbon.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Keep the launcher arguments and notification names in sync with WindowDock.
static const char monitorArgument[] = "--edge-profile-dock-monitor";
static const AEEventID applicationEvents[] = {
    kAEOpenApplication, kAEReopenApplication, kAEQuitApplication
};

static bool isManager(pid_t pid) {
    ProcessSerialNumber process;
    if (GetProcessForPID(pid, &process) != noErr) return false;

    CFDictionaryRef info = ProcessInformationCopyDictionary(&process, kProcessDictionaryIncludeAllInformationMask);
    if (!info) return false;

    CFTypeRef identifier = CFDictionaryGetValue(info, kCFBundleIdentifierKey);
    bool matches = identifier && CFEqual(identifier, CFSTR("com.local.EdgeProfileDock"));
    CFRelease(info);
    return matches;
}

static pascal OSErr handleApplicationEvent(const AppleEvent *event, AppleEvent *reply, SRefCon context) {
    switch ((AEEventID)(uintptr_t)context) {
        case kAEReopenApplication:
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDistributedCenter(),
                CFSTR("com.local.EdgeProfileDock.focusWindow"),
                CFBundleGetIdentifier(CFBundleGetMainBundle()),
                NULL,
                true
            );
            break;
        case kAEQuitApplication:
            CFRunLoopStop(CFRunLoopGetMain());
            break;
    }
    return noErr;
}

static void handleMachMessage(CFMachPortRef port, void *message, CFIndex size, void *info) {
    AEProcessMessage(message);
}

static bool runDockTile(pid_t manager) {
    dispatch_source_t managerExit = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)manager, DISPATCH_PROC_EXIT, dispatch_get_main_queue()
    );
    if (!managerExit) return false;
    dispatch_source_set_event_handler(managerExit, ^{
        CFRunLoopStop(CFRunLoopGetMain());
    });
    dispatch_resume(managerExit);

    // Validate after arming the exit source so the tile cannot outlive its manager.
    bool ran = false;
    size_t registered = 0;
    CFMachPortRef eventPort = NULL;
    CFRunLoopSourceRef eventSource = NULL;
    if (!isManager(manager)) goto cleanup;

    for (; registered < sizeof(applicationEvents) / sizeof(applicationEvents[0]); registered++) {
        AEEventID id = applicationEvents[registered];
        if (AEInstallEventHandler(kCoreEventClass, id, handleApplicationEvent, (SRefCon)(uintptr_t)id, false) != noErr) {
            goto cleanup;
        }
    }

    mach_port_t port = AEGetRegisteredMachPort();
    if (!MACH_PORT_VALID(port)) goto cleanup;
    eventPort = CFMachPortCreateWithPort(kCFAllocatorDefault, port, handleMachMessage, NULL, NULL);
    if (!eventPort) goto cleanup;
    eventSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventPort, 0);
    if (!eventSource) goto cleanup;

    // Start as an agent like the on-demand launcher, then give the existing app bundle a Dock tile.
    ProcessSerialNumber self = {0, kCurrentProcess};
    if (TransformProcessType(&self, kProcessTransformToForegroundApplication) != noErr) goto cleanup;

    // The Carbon framework connects this process to Dock activation. Receive its
    // Apple events on the Core Foundation run loop without starting AppKit.
    CFRunLoopAddSource(CFRunLoopGetMain(), eventSource, kCFRunLoopCommonModes);
    CFRunLoopRun();
    ran = true;

cleanup:
    if (eventSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), eventSource, kCFRunLoopCommonModes);
        CFRelease(eventSource);
    }
    if (eventPort) {
        CFMachPortInvalidate(eventPort);
        CFRelease(eventPort);
    }
    for (size_t i = 0; i < registered; i++) {
        AERemoveEventHandler(kCoreEventClass, applicationEvents[i], handleApplicationEvent, false);
    }
    dispatch_source_cancel(managerExit);
    dispatch_release(managerExit);
    return ran;
}

static int runAppKitLauncher(CFBundleRef bundle) {
    CFURLRef frameworks = CFBundleCopyPrivateFrameworksURL(bundle);
    if (!frameworks) return EXIT_FAILURE;
    CFURLRef library = CFURLCreateCopyAppendingPathComponent(
        kCFAllocatorDefault, frameworks, CFSTR("LauncherAppKit.dylib"), false
    );
    CFRelease(frameworks);
    if (!library) return EXIT_FAILURE;

    UInt8 path[PATH_MAX];
    bool hasPath = CFURLGetFileSystemRepresentation(library, true, path, sizeof(path));
    CFRelease(library);
    if (!hasPath) return EXIT_FAILURE;

    void *handle = dlopen((const char *)path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        fprintf(stderr, "EdgeProfileDock: %s\n", dlerror());
        return EXIT_FAILURE;
    }
    void (*run)(void) = (void (*)(void))dlsym(handle, "EPDRunAppKitLauncher");
    if (!run) return EXIT_FAILURE;
    run();
    return EXIT_SUCCESS;
}

int main(int argc, const char *argv[]) {
    CFBundleRef bundle = CFBundleGetMainBundle();
    if (!bundle) return EXIT_FAILURE;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], monitorArgument) != 0) continue;
        if (i + 1 == argc) return EXIT_SUCCESS;

        char *end;
        long pid = strtol(argv[i + 1], &end, 10);
        CFTypeRef style = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("EPDWrapperStyle"));
        if (pid < 2 || pid > INT_MAX || *end || !style || !CFEqual(style, CFSTR("window-dock"))) {
            return EXIT_SUCCESS;
        }
        if (runDockTile((pid_t)pid)) return EXIT_SUCCESS;
        // Use the existing AppKit path if the lightweight Dock registration is unavailable.
        break;
    }
    return runAppKitLauncher(bundle);
}
