// Remote Desktop session view for macOS, built on FreeRDP (Apache-2.0).
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, RDPState) { RDPStateIdle, RDPStateConnecting, RDPStateConnected, RDPStateDisconnected };

@interface RDPConfig : NSObject
@property(copy) NSString *host;
@property int port;
@property(copy, nullable) NSString *username;
@property(copy, nullable) NSString *domain;
@property(copy, nullable) NSString *password;
/// Set for Microsoft Entra ID sign-in: the VM's device name in Entra.
@property(copy, nullable) NSString *entraDeviceName;
@end

@class RDPView;
@protocol RDPViewDelegate <NSObject>
- (void)rdpView:(RDPView *)view stateChanged:(RDPState)state message:(NSString *)message authFailed:(BOOL)authFailed;
/// Called on the main thread. Call reply exactly once.
- (void)rdpView:(RDPView *)view verifyCertificate:(NSString *)fingerprint subject:(NSString *)subject issuer:(NSString *)issuer reply:(void (^)(BOOL accept))reply;
/// Called on the main thread. Show the sign-in page; reply with the redirect URL, or nil if cancelled.
- (void)rdpView:(RDPView *)view signInAtURL:(NSURL *)url reply:(void (^)(NSString *_Nullable redirect))reply;
- (void)rdpViewToggleFullScreen:(RDPView *)view;
@end

@interface RDPView : NSView
@property(weak, nullable) id<RDPViewDelegate> delegate;
@property(readonly) RDPState state;
@property(readonly) NSSize remoteSize;
- (void)connect:(RDPConfig *)config;
- (void)disconnect;
- (void)typeText:(NSString *)text;
- (void)sendCtrlAltDel;
/// Current picture of the remote screen, available even when the view is hidden.
- (nullable NSImage *)snapshot;
@end

/// PC keyboard scan code for a Mac key code; 0x100 marks an extended key.
uint32_t PCScanCode(unsigned short macKeyCode);

NS_ASSUME_NONNULL_END
