// The private parts of macOS that the helper calls. Those of CoreSimulator, for
// Simulator.swift, are protocols only: nothing is linked, and the classes are found at run time, so
// the helper also builds and runs on a Mac without Xcode. Selectors as on
// Xcode 27.3. Everything on the other side is a proxy into another process and
// can turn nil when the device shuts down.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <sys/socket.h>

// CoreGraphics' display that only exists in memory. It lives as long as the object
// and the process. As on macOS 27.3.
@interface CGVirtualDisplayMode : NSObject
- (nonnull instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic, retain, nonnull) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) uint32_t hiDPI; // 1: the modes are in points of 2 pixels, 0: of 1
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, retain, nonnull) dispatch_queue_t queue;
@property (nonatomic, copy, nonnull) NSString *name;
@property (nonatomic) uint32_t maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property (nonatomic) CGSize sizeInMillimeters;
@end

@interface CGVirtualDisplay : NSObject
- (nullable instancetype)initWithDescriptor:(nonnull CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(nonnull CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

// Hands three file descriptors to another process of this user, over a Unix socket.
static inline int mw_send_fds(int socket, const int fds[_Nonnull 3]) {
    char byte = 0, room[CMSG_SPACE(3 * sizeof(int))] = { 0 };
    struct iovec part = { &byte, 1 };
    struct msghdr message = { .msg_iov = &part, .msg_iovlen = 1, .msg_control = room, .msg_controllen = sizeof room };
    struct cmsghdr *head = CMSG_FIRSTHDR(&message);
    head->cmsg_level = SOL_SOCKET;
    head->cmsg_type = SCM_RIGHTS;
    head->cmsg_len = CMSG_LEN(3 * sizeof(int));
    memcpy(CMSG_DATA(head), fds, 3 * sizeof(int));
    return sendmsg(socket, &message, 0) == 1 ? 0 : -1;
}
static inline int mw_receive_fds(int socket, int fds[_Nonnull 3]) {
    char byte, room[CMSG_SPACE(3 * sizeof(int))];
    struct iovec part = { &byte, 1 };
    struct msghdr message = { .msg_iov = &part, .msg_iovlen = 1, .msg_control = room, .msg_controllen = sizeof room };
    if (recvmsg(socket, &message, 0) != 1) return -1;
    struct cmsghdr *head = CMSG_FIRSTHDR(&message);
    if (!head || head->cmsg_type != SCM_RIGHTS || head->cmsg_len != CMSG_LEN(3 * sizeof(int))) return -1;
    memcpy(fds, CMSG_DATA(head), 3 * sizeof(int));
    return 0;
}

@protocol MWSimServiceContextClass <NSObject>
- (nullable id)sharedServiceContextForDeveloperDir:(NSString *_Nonnull)dir error:(NSError *_Nullable *_Nullable)error;
@end

@protocol MWSimServiceContext <NSObject>
- (nullable id)defaultDeviceSetWithError:(NSError *_Nullable *_Nullable)error;
@end

@protocol MWSimDeviceSet <NSObject>
@property (nonatomic, readonly, nullable) NSArray *devices;
@end

@protocol MWSimDeviceType <NSObject>
@property (nonatomic, readonly) float mainScreenScale;
@end

@protocol MWSimDevice <NSObject>
@property (nonatomic, readonly, nullable) NSUUID *UDID;
@property (nonatomic, readonly, nullable) NSString *name;
@property (nonatomic, readonly, nullable) NSString *stateString;
@property (nonatomic, readonly, nullable) id deviceType;
@property (nonatomic, readonly, nullable) id io;
- (BOOL)darwinNotificationGetState:(uint64_t *_Nonnull)state name:(NSString *_Nonnull)name error:(NSError *_Nullable *_Nullable)error;
- (BOOL)darwinNotificationSetState:(uint64_t)state name:(NSString *_Nonnull)name error:(NSError *_Nullable *_Nullable)error;
- (mach_port_t)lookup:(NSString *_Nonnull)service error:(NSError *_Nullable *_Nullable)error;
- (BOOL)setHardwareKeyboardEnabled:(BOOL)enabled keyboardType:(unsigned char)type error:(NSError *_Nullable *_Nullable)error;
@end

@protocol MWSimDeviceIO <NSObject>
@property (nonatomic, readonly, nullable) NSArray *ioPorts;
@end

@protocol MWSimDeviceIOPort <NSObject>
@property (nonatomic, readonly, nullable) id descriptor;
@end

@protocol MWSimScreenProperties <NSObject>
@property (nonatomic, readonly) unsigned int uiOrientation;
@property (nonatomic, readonly) unsigned int screenID;
@end

@protocol MWSimDescriptor <NSObject>
@property (nonatomic, readonly, nullable) id state;
@property (nonatomic, readonly, nullable) id screenProperties;
@property (nonatomic, readonly) CGSize displaySize;
@property (nonatomic, readonly, nullable) id framebufferSurface;
// The same with the corners of the screen cut out.
@property (nonatomic, readonly, nullable) id maskedFramebufferSurface;
- (void)registerScreenCallbacksWithUUID:(NSUUID *_Nonnull)uuid
                          callbackQueue:(dispatch_queue_t _Nonnull)queue
                          frameCallback:(void (^_Nonnull)(void))frame
                surfacesChangedCallback:(void (^_Nonnull)(id _Nullable, id _Nullable))surfaces
              propertiesChangedCallback:(void (^_Nonnull)(id _Nullable))properties;
@end

@protocol MWSimDisplayState <NSObject>
// 0 is a screen of the device, 1 a port for an external display.
@property (nonatomic, readonly) unsigned short displayClass;
@end

@protocol MWSimHIDClient <NSObject>
- (void)sendWithMessage:(void *_Nonnull)message
           freeWhenDone:(BOOL)freeWhenDone
        completionQueue:(dispatch_queue_t _Nullable)queue
             completion:(void (^_Nonnull)(NSError *_Nullable))completion;
@end
