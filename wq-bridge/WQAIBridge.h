//
//  WQAIBridge.h
//  WQ Files
//
//  Local AI Bridge: a loopback-only HTTP API that hands the worse_query
//  access this app already holds to an AI agent running on the same device
//  (dsh-go). The sandbox extensions are process-local, so the agent can not
//  create them itself; it asks this process instead.
//
//  Off by default. Bound to 127.0.0.1 on a random port, every request needs
//  the token shown in Settings, writes need a second switch, and nothing
//  outside the paths the user could open in the app is reachable.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Starts the bridge when the user left it on (called at launch).
void wq_ai_bridge_autostart(void);

BOOL wq_ai_bridge_enabled(void);
void wq_set_ai_bridge_enabled(BOOL enabled);

BOOL wq_ai_bridge_allow_writes(void);
void wq_set_ai_bridge_allow_writes(BOOL allowed);

// Stable per install; regenerated from Settings.
NSString *wq_ai_bridge_token(void);
NSString *wq_ai_bridge_regenerate_token(void);

// 0 when the bridge is not running.
NSUInteger wq_ai_bridge_port(void);
BOOL wq_ai_bridge_running(void);
void wq_ai_bridge_start(void);
void wq_ai_bridge_stop(void);

// Settings screen: switch, address, token, writes.
void wq_present_ai_bridge(UIViewController *host);

NS_ASSUME_NONNULL_END