//
//  WQMCP.h
//  WQ Files
//
//  MCP (Model Context Protocol) server for local agents: JSON-RPC 2.0 over
//  HTTP on 127.0.0.1:18765/mcp, Bearer token, tools for browsing and changing
//  files across app containers. Optional LAN mode binds all IPv4 interfaces.
//  A silent audio loop keeps the app alive while the server is enabled.
//
//  GPL-3.0-or-later.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Posted on the main queue when the server starts, stops, or changes mode or
// token, so open screens can refresh.
extern NSString *const WQMCPStateChangedNotification;

@interface WQMCPServer : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) BOOL lanEnabled;          // active listener mode
@property (nonatomic, readonly, getter=isEnabled) BOOL enabled;   // saved preference
@property (nonatomic, readonly, copy) NSString *token;    // creates it on first use

// http://127.0.0.1:18765/mcp — always the loopback endpoint.
@property (nonatomic, readonly, copy) NSString *localURL;
// http://<wi-fi address>:18765/mcp, nil when there is no IPv4 address.
@property (nonatomic, readonly, copy, nullable) NSString *lanURL;
// The endpoint an MCP client should use now (LAN address when LAN mode is on).
@property (nonatomic, readonly, copy, nullable) NSString *activeURL;

// Starts (or restarts) the listener. Persists the enabled preference.
- (BOOL)startWithLAN:(BOOL)lan error:(NSString *_Nullable *_Nullable)errorText;
- (void)stop;                       // also clears the saved preference
- (void)startIfEnabled;             // app launch
- (NSString *)regenerateToken;      // restarts a running listener
- (BOOL)setLANEnabled:(BOOL)lan error:(NSString *_Nullable *_Nullable)errorText;

@end

// Settings panel: switch, mode, address, token, copy actions.
void wq_present_mcp_panel(UIViewController *host);

NS_ASSUME_NONNULL_END
