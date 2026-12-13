//
//  WQMCP.m
//  WQ Files
//
//  GPL-3.0-or-later.
//

#import "WQMCP.h"
#import "WQAccess.h"
#import "WQCore.h"
#import "WQLaunchServices.h"
#import "WQLocalization.h"
#import "WQTrash.h"
#import "WQUI.h"
#import <AVFoundation/AVFoundation.h>
#import <Security/Security.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>

NSString *const WQMCPStateChangedNotification = @"WQMCPStateChangedNotification";

static const uint16_t kWQMCPPort = 18765;
static const NSUInteger kWQMCPMaxHeaderBytes = 32 * 1024;
static const NSUInteger kWQMCPMaxBodyBytes = 8 * 1024 * 1024;
static const NSUInteger kWQMCPMaxConnections = 4;
static const NSTimeInterval kWQMCPHeaderSeconds = 15.0;
static NSString *const kWQMCPEnabledPref = @"WQMCPEnabled";
static NSString *const kWQMCPServerVersion = @"1.0";

#pragma mark - Small helpers

static NSError *WQMCPError(NSString *message)
{
    return [NSError errorWithDomain:@"WQMCP" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message.length ? message : @"Unknown error"}];
}

static NSString *WQMCPTokenDirectory(void)
{
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *support = paths.firstObject;
    return [support stringByAppendingPathComponent:@"WQMCP"];
}

static NSString *WQMCPTokenPath(void)
{
    return [WQMCPTokenDirectory() stringByAppendingPathComponent:@"token"];
}

static NSString *WQMCPNewToken(void)
{
    uint8_t bytes[24];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof bytes, bytes) != errSecSuccess) arc4random_buf(bytes, sizeof bytes);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof bytes * 2];
    for (size_t i = 0; i < sizeof bytes; i++) [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}

static NSString *WQMCPLoadToken(void)
{
    NSString *token = [NSString stringWithContentsOfFile:WQMCPTokenPath() encoding:NSUTF8StringEncoding error:NULL];
    token = [token stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return token.length >= 16 ? token : nil;
}

static NSString *WQMCPStoreToken(NSString *token)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:WQMCPTokenDirectory() withIntermediateDirectories:YES
                   attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:NULL];
    [token writeToFile:WQMCPTokenPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [fm setAttributes:@{NSFilePosixPermissions: @0600, NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}
           ofItemAtPath:WQMCPTokenPath() error:NULL];
    return token;
}

static NSString *WQMCPString(id value)
{
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static BOOL WQMCPSecretEqual(NSString *a, NSString *b)
{
    NSData *x = [a dataUsingEncoding:NSUTF8StringEncoding];
    NSData *y = [b dataUsingEncoding:NSUTF8StringEncoding];
    if (!x || !y || x.length != y.length) return NO;
    const uint8_t *p = x.bytes, *q = y.bytes;
    uint8_t diff = 0;
    for (NSUInteger i = 0; i < x.length; i++) diff |= (uint8_t)(p[i] ^ q[i]);
    return diff == 0;
}

static NSString *WQMCPIPv4Address(void)
{
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return nil;
    NSString *wifi = nil, *wired = nil, *hotspot = nil;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        if (!(i->ifa_flags & IFF_UP) || !(i->ifa_flags & IFF_RUNNING) || (i->ifa_flags & IFF_LOOPBACK)) continue;
        char text[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, text, sizeof text);
        NSString *name = @(i->ifa_name), *address = @(text);
        if ([address hasPrefix:@"169.254."]) continue;
        if ([name isEqualToString:@"en0"]) wifi = address;
        else if ([name hasPrefix:@"en"] && !wired) wired = address;
        else if ([name hasPrefix:@"bridge"] && !hotspot) hotspot = address;
    }
    freeifaddrs(list);
    return wifi ?: wired ?: hotspot;
}

static NSData *WQMCPJSONData(id object)
{
    if (!object) return nil;
    return [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:NULL];
}

static NSString *WQMCPJSONText(id object)
{
    NSData *data = WQMCPJSONData(object);
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
}

#pragma mark - Silent audio keepalive

@interface WQMCPKeepAlive : NSObject <AVAudioPlayerDelegate>
@property (nonatomic, strong, nullable) AVAudioPlayer *player;
@property (atomic) BOOL active;
- (void)activate;
- (void)deactivate;
@end

@implementation WQMCPKeepAlive

// One second of silence, 8 kHz mono 16-bit PCM, as a WAV container.
static NSData *WQMCPWAVData(void)
{
    const uint32_t sampleRate = 8000, frames = sampleRate, dataSize = frames * 2;
    NSMutableData *d = [NSMutableData data];
    void (^u32)(uint32_t) = ^(uint32_t v) { uint32_t x = v; [d appendBytes:&x length:4]; };
    void (^u16)(uint16_t) = ^(uint16_t v) { uint16_t x = v; [d appendBytes:&x length:2]; };
    [d appendData:[@"RIFF" dataUsingEncoding:NSASCIIStringEncoding]];
    u32(36 + dataSize);
    [d appendData:[@"WAVEfmt " dataUsingEncoding:NSASCIIStringEncoding]];
    u32(16); u16(1); u16(1);
    u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16);
    [d appendData:[@"data" dataUsingEncoding:NSASCIIStringEncoding]];
    u32(dataSize);
    [d appendData:[NSMutableData dataWithLength:dataSize]];
    return d;
}

- (void)activate
{
    if (self.active) return;
    self.active = YES;
    NSError *error = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers error:&error];
    [session setActive:YES error:&error];
    if (error) wq_log(@"mcp: audio session: %@", error.localizedDescription);
    self.player = [[AVAudioPlayer alloc] initWithData:WQMCPWAVData() error:&error];
    if (error || !self.player) {
        wq_log(@"mcp: keepalive player: %@", error.localizedDescription ?: @"nil player");
        return;
    }
    self.player.numberOfLoops = -1;
    self.player.volume = 0.5;   // the samples are silent
    self.player.delegate = self;
    if (![self.player play]) wq_log(@"mcp: keepalive could not start");
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(interrupted:)
                                               name:AVAudioSessionInterruptionNotification object:nil];
}

- (void)deactivate
{
    if (!self.active) return;
    self.active = NO;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.player stop];
    self.player = nil;
    NSError *error = nil;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
}

- (void)interrupted:(NSNotification *)note
{
    if (!self.active) return;
    NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue != AVAudioSessionInterruptionTypeEnded) return;
    NSError *error = nil;
    [AVAudioSession.sharedInstance setActive:YES error:&error];
    [self.player play];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error
{
    (void)player; (void)error;
    wq_log(@"mcp: keepalive decode error");
}

@end

#pragma mark - Server

@interface WQMCPServer ()
- (void)acceptConnections;
- (void)handleClient:(int)client;
- (NSDictionary *)handleRPC:(NSDictionary *)request;
- (NSDictionary *)callTool:(NSString *)name arguments:(NSDictionary *)arguments error:(NSError **)error;
@end

@implementation WQMCPServer {
    int _listenFD;
    dispatch_source_t _source;
    dispatch_semaphore_t _slots;
    NSMutableSet<NSNumber *> *_clients;
    NSLock *_lock;
    BOOL _running;
    BOOL _lan;
    NSString *_token;
    WQMCPKeepAlive *_keepAlive;
}

+ (instancetype)shared
{
    static WQMCPServer *server;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ server = [WQMCPServer new]; });
    return server;
}

- (instancetype)init
{
    if ((self = [super init])) {
        _listenFD = -1;
        _lock = [NSLock new];
        _clients = [NSMutableSet new];
        _slots = dispatch_semaphore_create(kWQMCPMaxConnections);
        _keepAlive = [WQMCPKeepAlive new];
        _token = WQMCPLoadToken();
    }
    return self;
}

- (BOOL)isRunning
{
    [_lock lock];
    BOOL running = _running;
    [_lock unlock];
    return running;
}

- (BOOL)lanEnabled
{
    [_lock lock];
    BOOL lan = _lan;
    [_lock unlock];
    return lan;
}

- (BOOL)isEnabled
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kWQMCPEnabledPref];
}

- (NSString *)token
{
    @synchronized(self) {
        if (!_token) _token = WQMCPStoreToken(WQMCPNewToken());
        return _token;
    }
}

- (NSString *)localURL
{
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/mcp", (unsigned)kWQMCPPort];
}

- (NSString *)lanURL
{
    NSString *ip = WQMCPIPv4Address();
    return ip.length ? [NSString stringWithFormat:@"http://%@:%u/mcp", ip, (unsigned)kWQMCPPort] : nil;
}

- (NSString *)activeURL
{
    return self.lanEnabled ? (self.lanURL ?: self.localURL) : self.localURL;
}

- (void)notify
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:WQMCPStateChangedNotification object:self];
    });
}

- (BOOL)startWithLAN:(BOOL)lan error:(NSString **)errorText
{
    if (self.isRunning) [self stop];
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (errorText) *errorText = @(strerror(errno));
        return NO;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kWQMCPPort);
    addr.sin_addr.s_addr = lan ? htonl(INADDR_ANY) : htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(fd, 16) != 0) {
        if (errorText) *errorText = [NSString stringWithFormat:WQLocalized(@"Port %u is unavailable. Another app may be using it."), (unsigned)kWQMCPPort];
        close(fd);
        return NO;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    [_lock lock];
    _listenFD = fd;
    _running = YES;
    _lan = lan;
    [_lock unlock];
    // A token has to exist before the first client asks for one.
    (void)self.token;
    dispatch_queue_t queue = dispatch_queue_create("wq.mcp.accept", DISPATCH_QUEUE_SERIAL);
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, queue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_source, ^{ [weakSelf acceptConnections]; });
    dispatch_source_set_cancel_handler(_source, ^{ close(fd); });
    dispatch_resume(_source);
    [_keepAlive activate];
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kWQMCPEnabledPref];
    wq_log(@"mcp: listening on %@ (%@)", self.activeURL, lan ? @"LAN" : @"local");
    [self notify];
    return YES;
}

- (void)stop
{
    [_lock lock];
    if (!_running) {
        [_lock unlock];
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kWQMCPEnabledPref];
        return;
    }
    _running = NO;
    for (NSNumber *client in _clients) shutdown(client.intValue, SHUT_RDWR);
    [_clients removeAllObjects];
    _listenFD = -1;
    [_lock unlock];
    if (_source) dispatch_source_cancel(_source);
    _source = nil;
    [_keepAlive deactivate];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kWQMCPEnabledPref];
    wq_log(@"mcp: stopped");
    [self notify];
}

- (void)startIfEnabled
{
    if (!self.isEnabled || self.isRunning) return;
    NSString *error = nil;
    if (![self startWithLAN:NO error:&error]) wq_log(@"mcp: start failed: %@", error);
}

- (NSString *)regenerateToken
{
    BOOL wasRunning = self.isRunning;
    BOOL lan = self.lanEnabled;
    if (wasRunning) [self stop];
    @synchronized(self) { _token = WQMCPStoreToken(WQMCPNewToken()); }
    if (wasRunning) {
        NSString *error = nil;
        if (![self startWithLAN:lan error:&error]) wq_log(@"mcp: restart after token change failed: %@", error);
    } else {
        [self notify];
    }
    return self.token;
}

- (BOOL)setLANEnabled:(BOOL)lan error:(NSString **)errorText
{
    if (!self.isRunning) return YES;
    return [self startWithLAN:lan error:errorText];
}

- (void)acceptConnections
{
    for (;;) {
        struct sockaddr_storage peer = {0};
        socklen_t peerLength = sizeof peer;
        int client = accept(_listenFD, (struct sockaddr *)&peer, &peerLength);
        if (client < 0) return;
        int one = 1;
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        struct timeval timeout = {.tv_sec = 15};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        if (dispatch_semaphore_wait(_slots, DISPATCH_TIME_NOW) != 0) {
            static const char busy[] = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            (void)send(client, busy, sizeof busy - 1, 0);
            close(client);
            continue;
        }
        [_lock lock];
        BOOL running = _running;
        if (running) [_clients addObject:@(client)];
        [_lock unlock];
        if (!running) {
            close(client);
            dispatch_semaphore_signal(_slots);
            continue;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool { [self handleClient:client]; }
            [self->_lock lock];
            [self->_clients removeObject:@(client)];
            [self->_lock unlock];
            close(client);
            dispatch_semaphore_signal(self->_slots);
        });
    }
}

#pragma mark - HTTP


static BOOL WQMCPWriteAll(int fd, const void *bytes, size_t length)
{
    const uint8_t *p = bytes;
    size_t done = 0;
    while (done < length) {
        ssize_t n = send(fd, p + done, length - done, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        done += (size_t)n;
    }
    return YES;
}

- (void)sendStatus:(int)fd code:(int)code reason:(NSString *)reason body:(NSData *)body
       contentType:(NSString *)contentType extra:(NSString *)extra
{
    NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", code, reason];
    [head appendFormat:@"Content-Type: %@\r\n", contentType ?: @"text/plain; charset=utf-8"];
    [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
    [head appendString:@"Cache-Control: no-store\r\nConnection: close\r\n"];
    if (extra.length) [head appendString:extra];
    [head appendString:@"\r\n"];
    NSMutableData *response = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (body.length) [response appendData:body];
    (void)WQMCPWriteAll(fd, response.bytes, response.length);
}

// Reads one request (headers and, when declared, the body). Returns NO when
// the request is malformed or arrives too slowly.
- (BOOL)readRequestFrom:(int)fd method:(NSString **)method target:(NSString **)target
                headers:(NSDictionary **)headers body:(NSData **)body
{
    NSMutableData *buffer = [NSMutableData data];
    NSData *separator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange headerEnd = NSMakeRange(NSNotFound, 0);
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + kWQMCPHeaderSeconds;
    uint8_t chunk[4096];
    while (headerEnd.location == NSNotFound) {
        if (CFAbsoluteTimeGetCurrent() > deadline || buffer.length > kWQMCPMaxHeaderBytes) return NO;
        ssize_t n = recv(fd, chunk, sizeof chunk, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        [buffer appendBytes:chunk length:(NSUInteger)n];
        headerEnd = [buffer rangeOfData:separator options:0 range:NSMakeRange(0, buffer.length)];
    }
    NSString *head = [[NSString alloc] initWithData:[buffer subdataWithRange:NSMakeRange(0, headerEnd.location)]
                                           encoding:NSISOLatin1StringEncoding];
    if (!head) return NO;
    NSMutableArray<NSString *> *lines = [[head componentsSeparatedByString:@"\r\n"] mutableCopy];
    if (!lines.count) return NO;
    NSArray<NSString *> *requestLine = [lines[0] componentsSeparatedByString:@" "];
    if (requestLine.count < 3) return NO;
    *method = requestLine[0];
    *target = requestLine[1];
    [lines removeObjectAtIndex:0];
    NSMutableDictionary *parsed = [NSMutableDictionary dictionary];
    for (NSString *line in lines) {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (name.length) parsed[name] = value;
    }
    *headers = parsed;
    if (parsed[@"transfer-encoding"]) return NO;   // chunked bodies are refused
    long long declared = [parsed[@"content-length"] longLongValue];
    if (declared < 0 || (unsigned long long)declared > kWQMCPMaxBodyBytes) return NO;
    NSUInteger headerLength = headerEnd.location + separator.length;
    NSUInteger total = headerLength + (NSUInteger)declared;
    while (buffer.length < total) {
        if (CFAbsoluteTimeGetCurrent() > deadline) return NO;
        ssize_t n = recv(fd, chunk, MIN(sizeof chunk, total - buffer.length), 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        [buffer appendBytes:chunk length:(NSUInteger)n];
    }
    *body = [buffer subdataWithRange:NSMakeRange(headerLength, (NSUInteger)declared)];
    return YES;
}

- (void)handleClient:(int)client
{
    NSString *method = nil, *target = nil;
    NSDictionary *headers = nil;
    NSData *body = nil;
    if (![self readRequestFrom:client method:&method target:&target headers:&headers body:&body]) {
        [self sendStatus:client code:400 reason:@"Bad Request" body:nil contentType:nil extra:nil];
        return;
    }
    NSString *path = [target componentsSeparatedByString:@"?"].firstObject;
    if ([method isEqualToString:@"GET"] && ([path isEqualToString:@"/"] || [path isEqualToString:@"/health"])) {
        NSDictionary *status = @{@"name": @"WQFiles", @"version": kWQMCPServerVersion,
                                 @"running": @(self.running), @"url": self.activeURL ?: @""};
        [self sendStatus:client code:200 reason:@"OK" body:WQMCPJSONData(status)
             contentType:@"application/json; charset=utf-8" extra:nil];
        return;
    }
    if (![path isEqualToString:@"/mcp"]) {
        [self sendStatus:client code:404 reason:@"Not Found" body:nil contentType:nil extra:nil];
        return;
    }
    if ([method isEqualToString:@"DELETE"]) {
        [self sendStatus:client code:200 reason:@"OK" body:nil contentType:nil extra:nil];
        return;
    }
    if (![method isEqualToString:@"POST"]) {
        [self sendStatus:client code:405 reason:@"Method Not Allowed" body:nil contentType:nil
                   extra:@"Allow: POST, DELETE\r\n"];
        return;
    }
    NSString *authorization = headers[@"authorization"];
    NSString *expected = [@"Bearer " stringByAppendingString:self.token];
    if (!authorization || !WQMCPSecretEqual(authorization, expected)) {
        [self sendStatus:client code:401 reason:@"Unauthorized" body:nil contentType:nil
                   extra:@"WWW-Authenticate: Bearer\r\n"];
        return;
    }
    NSString *contentType = headers[@"content-type"] ?: @"";
    if ([contentType rangeOfString:@"application/json" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        [self sendStatus:client code:415 reason:@"Unsupported Media Type" body:nil contentType:nil extra:nil];
        return;
    }
    if (!body.length) {
        [self sendStatus:client code:400 reason:@"Bad Request" body:nil contentType:nil extra:nil];
        return;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        NSDictionary *error = @{@"jsonrpc": @"2.0", @"id": NSNull.null,
                                @"error": @{@"code": @(-32700), @"message": @"Parse error"}};
        [self sendStatus:client code:200 reason:@"OK" body:WQMCPJSONData(error)
             contentType:@"application/json; charset=utf-8" extra:nil];
        return;
    }
    NSDictionary *request = parsed;
    if (![request[@"jsonrpc"] isEqual:@"2.0"] || !WQMCPString(request[@"method"])) {
        NSDictionary *error = @{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null,
                                @"error": @{@"code": @(-32600), @"message": @"Invalid Request"}};
        [self sendStatus:client code:200 reason:@"OK" body:WQMCPJSONData(error)
             contentType:@"application/json; charset=utf-8" extra:nil];
        return;
    }
    NSDictionary *response = [self handleRPC:request];
    if (!response) {
        [self sendStatus:client code:202 reason:@"Accepted" body:nil contentType:nil extra:nil];
        return;
    }
    [self sendStatus:client code:200 reason:@"OK" body:WQMCPJSONData(response)
         contentType:@"application/json; charset=utf-8" extra:nil];
}

#pragma mark - JSON-RPC

static NSArray<NSString *> *WQMCPProtocolVersions(void)
{
    return @[@"2025-11-25", @"2025-06-18", @"2025-03-26", @"2024-11-05"];
}

static NSString *WQMCPInstructions(void)
{
    return @"WQ Files MCP: browse and change files across iOS app containers.\n"
           @"Paths are absolute (for example /private/var/mobile/Containers/Data/Application/<UUID>/Documents).\n"
           @"Start with apps to find a bundle's data container. list and read are safe; write, mkdir, rename, move and delete change files.\n"
           @"Deleting moves files to WQ Files' Backups and needs Settings > Allow Deleting in the app.\n"
           @"read and write use at most 4 MiB per call; use offset for larger reads.";
}

- (NSDictionary *)handleRPC:(NSDictionary *)request
{
    id identifier = request[@"id"];
    NSString *method = WQMCPString(request[@"method"]);
    NSDictionary *params = [request[@"params"] isKindOfClass:NSDictionary.class] ? request[@"params"] : @{};
    if (!identifier) return nil;   // notification: nothing to answer
    NSMutableDictionary *response = [NSMutableDictionary dictionary];
    response[@"jsonrpc"] = @"2.0";
    response[@"id"] = identifier;
    if ([method isEqualToString:@"initialize"]) {
        NSString *asked = WQMCPString(params[@"protocolVersion"]);
        NSString *version = [WQMCPProtocolVersions() containsObject:asked] ? asked : @"2025-06-18";
        response[@"result"] = @{
            @"protocolVersion": version,
            @"capabilities": @{@"tools": @{@"listChanged": @NO}},
            @"serverInfo": @{@"name": @"WQFiles", @"version": [NSString stringWithFormat:@"%@-%@", kWQMCPServerVersion,
                                                              NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"0"]},
            @"instructions": WQMCPInstructions(),
        };
        return response;
    }
    if ([method isEqualToString:@"ping"]) {
        response[@"result"] = @{};
        return response;
    }
    if ([method isEqualToString:@"tools/list"]) {
        response[@"result"] = @{@"tools": [self toolDefinitions]};
        return response;
    }
    if ([method isEqualToString:@"tools/call"]) {
        NSString *name = WQMCPString(params[@"name"]);
        NSDictionary *arguments = [params[@"arguments"] isKindOfClass:NSDictionary.class] ? params[@"arguments"] : @{};
        if (!name.length) {
            response[@"error"] = @{@"code": @(-32602), @"message": @"Missing tool name"};
            return response;
        }
        __block NSDictionary *output = nil;
        __block NSError *toolError = nil;
        dispatch_sync(wq_io(), ^{
            output = [self callTool:name arguments:arguments error:&toolError];
        });
        if (!output) {
            response[@"result"] = @{@"content": @[@{@"type": @"text",
                                                    @"text": toolError.localizedDescription ?: @"Tool failed"}],
                                    @"isError": @YES};
        } else {
            response[@"result"] = @{@"content": @[@{@"type": @"text", @"text": WQMCPJSONText(output)}],
                                    @"isError": @NO};
        }
        return response;
    }
    response[@"error"] = @{@"code": @(-32601), @"message": [NSString stringWithFormat:@"Method not found: %@", method ?: @""]};
    return response;
}

static NSDictionary *WQMCPBoolSchema(NSString *description)
{
    return @{@"type": @"boolean", @"description": description};
}

static NSDictionary *WQMCPIntSchema(NSString *description)
{
    return @{@"type": @"integer", @"description": description};
}

- (NSArray<NSDictionary *> *)toolDefinitions
{
    NSDictionary *pathProperty = @{@"type": @"string", @"description": @"Absolute path, for example /private/var/mobile/Containers/Data/Application/<UUID>/Documents"};
    return @[
        @{@"name": @"info",
          @"description": @"Server status: version, device, access route, app group, tools.",
          @"inputSchema": @{@"type": @"object", @"properties": @{}}},
        @{@"name": @"apps",
          @"description": @"List installed apps and extensions with bundle id, display name, data container and bundle path. Optional query filters by name or bundle id.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"query": @{@"type": @"string", @"description": @"Case-insensitive filter"},
              @"limit": WQMCPIntSchema(@"Maximum entries (default 500)")}}},
        @{@"name": @"app_info",
          @"description": @"Details for one bundle id: data container, bundle path, display name.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"bundle_id": @{@"type": @"string", @"description": @"For example com.apple.mobilenotes"}},
              @"required": @[@"bundle_id"]}},
        @{@"name": @"list",
          @"description": @"List a folder. Returns name, path, type, size, mtime, mode and readability per entry.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"path": pathProperty,
              @"offset": WQMCPIntSchema(@"First entry (default 0)"),
              @"limit": WQMCPIntSchema(@"Maximum entries (default 500, max 5000)")},
              @"required": @[@"path"]}},
        @{@"name": @"stat",
          @"description": @"Details for one path: type, size, mode, owner, timestamps, link target.",
          @"inputSchema": @{@"type": @"object", @"properties": @{@"path": pathProperty}, @"required": @[@"path"]}},
        @{@"name": @"read",
          @"description": @"Read a file range. encoding utf8 (default) or base64 for binary. At most 4 MiB per call.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"path": pathProperty,
              @"offset": WQMCPIntSchema(@"Byte offset (default 0)"),
              @"length": WQMCPIntSchema(@"Byte count (default 262144, max 4194304)"),
              @"encoding": @{@"type": @"string", @"enum": @[@"utf8", @"base64"], @"description": @"Default utf8"}},
              @"required": @[@"path"]}},
        @{@"name": @"write",
          @"description": @"Write a whole file (existing contents are backed up first). encoding utf8 or base64. At most 4 MiB.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"path": pathProperty,
              @"content": @{@"type": @"string", @"description": @"File contents"},
              @"encoding": @{@"type": @"string", @"enum": @[@"utf8", @"base64"], @"description": @"Default utf8"},
              @"create_parents": WQMCPBoolSchema(@"Create missing parent folders (default true)")},
              @"required": @[@"path", @"content"]}},
        @{@"name": @"mkdir",
          @"description": @"Create a folder, including missing parents.",
          @"inputSchema": @{@"type": @"object", @"properties": @{@"path": pathProperty}, @"required": @[@"path"]}},
        @{@"name": @"rename",
          @"description": @"Rename an item inside its folder (new name only, no slash).",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"path": pathProperty,
              @"name": @{@"type": @"string", @"description": @"New file name"}},
              @"required": @[@"path", @"name"]}},
        @{@"name": @"move",
          @"description": @"Move an item into another folder.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"path": pathProperty,
              @"to": @{@"type": @"string", @"description": @"Destination folder"}},
              @"required": @[@"path", @"to"]}},
        @{@"name": @"delete",
          @"description": @"Delete a file or folder. Files are backed up to Recently Deleted first. Needs Settings > Allow Deleting in WQ Files.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"path": pathProperty,
              @"recursive": WQMCPBoolSchema(@"Required for folders with contents (default false)")},
              @"required": @[@"path"]}},
        @{@"name": @"search",
          @"description": @"Search file and folder names under a root. Case-insensitive by default.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"root": @{@"type": @"string", @"description": @"Folder to search"},
              @"query": @{@"type": @"string", @"description": @"Substring of the name"},
              @"depth": WQMCPIntSchema(@"Maximum folder depth (default 4)"),
              @"limit": WQMCPIntSchema(@"Maximum matches (default 200, max 2000)"),
              @"case_sensitive": WQMCPBoolSchema(@"Default false")},
              @"required": @[@"root", @"query"]}},
        @{@"name": @"clean_caches",
          @"description": @"Empty Library/Caches and tmp of one app container. Needs Settings > Allow Deleting. Apps should be closed for a complete clean.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"bundle_id": @{@"type": @"string", @"description": @"Target app bundle id"}},
              @"required": @[@"bundle_id"]}},
        @{@"name": @"trash_list",
          @"description": @"Recently Deleted: files deleted or replaced through WQ Files, newest first.",
          @"inputSchema": @{@"type": @"object", @"properties": @{}}},
        @{@"name": @"trash_restore",
          @"description": @"Restore one Recently Deleted item by backup_path or original_path.",
          @"inputSchema": @{@"type": @"object", @"properties": @{
              @"backup_path": @{@"type": @"string", @"description": @"Backup file path from trash_list"},
              @"original_path": @{@"type": @"string", @"description": @"Original path, instead of backup_path"}}}},
    ];
}

#pragma mark - Tool helpers

static NSString *WQMCPPathArgument(NSDictionary *arguments, NSString *key, NSError **error)
{
    NSString *path = WQMCPString(arguments[key]);
    if (!path.length) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ is required", key]);
        return nil;
    }
    if (![path isAbsolutePath]) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ must be an absolute path", key]);
        return nil;
    }
    return [path stringByStandardizingPath];
}

static NSInteger WQMCPIntegerArgument(NSDictionary *arguments, NSString *key, NSInteger fallback)
{
    id value = arguments[key];
    if ([value isKindOfClass:NSNumber.class]) return [value integerValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value integerValue];
    return fallback;
}

static BOOL WQMCPBoolArgument(NSDictionary *arguments, NSString *key, BOOL fallback)
{
    id value = arguments[key];
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value boolValue];
    return fallback;
}

static NSString *WQMCPTypeForMode(mode_t mode)
{
    if (S_ISDIR(mode)) return @"dir";
    if (S_ISREG(mode)) return @"file";
    if (S_ISLNK(mode)) return @"link";
    if (S_ISCHR(mode) || S_ISBLK(mode)) return @"device";
    if (S_ISFIFO(mode)) return @"fifo";
    if (S_ISSOCK(mode)) return @"socket";
    return @"other";
}

static NSDictionary *WQMCPEntryForPath(NSString *path, NSString *name)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) {
        return @{@"name": name ?: path.lastPathComponent, @"path": path, @"error": @(strerror(errno))};
    }
    return @{@"name": name ?: path.lastPathComponent,
             @"path": path,
             @"type": WQMCPTypeForMode(st.st_mode),
             @"size": @((unsigned long long)st.st_size),
             @"mtime": @((long long)st.st_mtimespec.tv_sec),
             @"mode": @(st.st_mode & 07777),
             @"uid": @(st.st_uid),
             @"gid": @(st.st_gid),
             @"readable": @(wq_stat_readable(&st))};
}

static BOOL WQMCPEnsureDirectory(NSString *directory, NSError **error)
{
    if ([directory isEqualToString:@"/"]) return YES;
    struct stat st;
    if (wq_stat(directory, &st)) {
        if (S_ISDIR(st.st_mode)) return YES;
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ is not a folder", directory]);
        return NO;
    }
    NSString *parent = directory.stringByDeletingLastPathComponent;
    if (!WQMCPEnsureDirectory(parent, error)) return NO;
    NSString *reason = nil;
    if (!wq_create_dir(directory, &reason)) {
        if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot create %@", directory]);
        return NO;
    }
    return YES;
}

// The data container of a bundle id. Loads the LaunchServices database when
// needed (blocking), so call it on the I/O queue.
static NSString *WQMCPAppContainer(NSString *bundleID)
{
    if (!bundleID.length) return nil;
    if (!wq_display_names_loaded()) wq_load_display_names();
    for (NSString *path in wq_ls_container_paths(nil) ?: @[]) {
        BOOL app = [path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"];
        BOOL extension = [path hasPrefix:@"/private/var/mobile/Containers/Data/PluginKitPlugin/"];
        if (!app && !extension) continue;
        if (![wq_bundle_id_for_container(path) isEqualToString:bundleID]) continue;
        struct stat st;
        if (wq_grant(path) && wq_stat(path, &st) && S_ISDIR(st.st_mode)) return path;
    }
    return nil;
}

#pragma mark - Tools

- (NSDictionary *)callTool:(NSString *)name arguments:(NSDictionary *)arguments error:(NSError **)error
{
    @autoreleasepool {
        if ([name isEqualToString:@"info"]) return [self toolInfo];
        if ([name isEqualToString:@"apps"]) return [self toolApps:arguments];
        if ([name isEqualToString:@"app_info"]) return [self toolAppInfo:arguments error:error];
        if ([name isEqualToString:@"list"]) return [self toolList:arguments error:error];
        if ([name isEqualToString:@"stat"]) return [self toolStat:arguments error:error];
        if ([name isEqualToString:@"read"]) return [self toolRead:arguments error:error];
        if ([name isEqualToString:@"write"]) return [self toolWrite:arguments error:error];
        if ([name isEqualToString:@"mkdir"]) return [self toolMkdir:arguments error:error];
        if ([name isEqualToString:@"rename"]) return [self toolRename:arguments error:error];
        if ([name isEqualToString:@"move"]) return [self toolMove:arguments error:error];
        if ([name isEqualToString:@"delete"]) return [self toolDelete:arguments error:error];
        if ([name isEqualToString:@"search"]) return [self toolSearch:arguments error:error];
        if ([name isEqualToString:@"clean_caches"]) return [self toolCleanCaches:arguments error:error];
        if ([name isEqualToString:@"trash_list"]) return [self toolTrashList];
        if ([name isEqualToString:@"trash_restore"]) return [self toolTrashRestore:arguments error:error];
        if (error) *error = WQMCPError([NSString stringWithFormat:@"Unknown tool: %@", name]);
        return nil;
    }
}

- (NSDictionary *)toolInfo
{
    NSMutableDictionary *info = [@{
        @"server": @"WQFiles",
        @"server_version": kWQMCPServerVersion,
        @"app": wq_app_version_line(),
        @"device": wq_device_line(),
        @"running": @(self.running),
        @"mode": self.lanEnabled ? @"lan" : @"local",
        @"url": self.activeURL ?: @"",
        @"tools": @(self.toolDefinitions.count),
        @"worse_query": @(wq_worse_query_available()),
        @"deleting_allowed": @(wq_deleting_allowed()),
    } mutableCopy];
    NSString *group = wq_app_group();
    if (group.length) info[@"app_group"] = group;
    return info;
}

- (NSDictionary *)toolApps:(NSDictionary *)arguments
{
    NSString *query = [WQMCPString(arguments[@"query"]) lowercaseString];
    NSInteger limit = MAX(1, MIN(WQMCPIntegerArgument(arguments, @"limit", 500), 2000));
    if (!wq_display_names_loaded()) wq_load_display_names();
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byBundle = [NSMutableDictionary dictionary];
    for (NSString *path in wq_ls_container_paths(nil) ?: @[]) {
        BOOL app = [path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"];
        BOOL extension = [path hasPrefix:@"/private/var/mobile/Containers/Data/PluginKitPlugin/"];
        if (!app && !extension) continue;
        NSString *bundle = wq_bundle_id_for_container(path);
        if (!bundle.length || byBundle[bundle]) continue;
        struct stat st;
        if (!(wq_grant(path) && wq_stat(path, &st) && S_ISDIR(st.st_mode))) continue;
        NSString *display = wq_display_name(bundle) ?: bundle;
        if (query.length &&
            [display.lowercaseString rangeOfString:query].location == NSNotFound &&
            [bundle.lowercaseString rangeOfString:query].location == NSNotFound) continue;
        NSMutableDictionary *entry = [@{@"bundle_id": bundle, @"name": display, @"data_path": path,
                                        @"kind": app ? @"app" : @"extension"} mutableCopy];
        NSString *bundlePath = wq_bundle_path_for_id(bundle);
        if (bundlePath.length) entry[@"bundle_path"] = bundlePath;
        byBundle[bundle] = entry;
    }
    NSArray<NSDictionary *> *all = [byBundle.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    NSArray *limited = all.count > (NSUInteger)limit ? [all subarrayWithRange:NSMakeRange(0, (NSUInteger)limit)] : all;
    return @{@"total": @(all.count), @"count": @(limited.count), @"apps": limited};
}

- (NSDictionary *)toolAppInfo:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *bundle = WQMCPString(arguments[@"bundle_id"]);
    if (!bundle.length) {
        if (error) *error = WQMCPError(@"bundle_id is required");
        return nil;
    }
    NSString *container = WQMCPAppContainer(bundle);
    NSString *bundlePath = wq_bundle_path_for_id(bundle);
    if (!container.length && !bundlePath.length) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"No app with bundle id %@ was found", bundle]);
        return nil;
    }
    NSMutableDictionary *info = [@{@"bundle_id": bundle, @"name": wq_display_name(bundle) ?: bundle} mutableCopy];
    if (container.length) info[@"data_path"] = container;
    if (bundlePath.length) info[@"bundle_path"] = bundlePath;
    return info;
}

- (NSDictionary *)toolList:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    struct stat st;
    if (!wq_stat(path, &st)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"Cannot open %@: %s", path, strerror(errno)]);
        return nil;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ is not a folder", path]);
        return nil;
    }
    NSString *reason = nil;
    NSArray<NSString *> *names = wq_list(path, &reason);
    if (!names) {
        if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot list %@", path]);
        return nil;
    }
    NSInteger offset = MAX(0, WQMCPIntegerArgument(arguments, @"offset", 0));
    NSInteger limit = MAX(1, MIN(WQMCPIntegerArgument(arguments, @"limit", 500), 5000));
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *name in names) [entries addObject:WQMCPEntryForPath([path stringByAppendingPathComponent:name], name)];
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL da = [a[@"type"] isEqual:@"dir"], db = [b[@"type"] isEqual:@"dir"];
        if (da != db) return da ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    NSInteger total = (NSInteger)entries.count;
    NSArray *page = offset < total ? [entries subarrayWithRange:NSMakeRange((NSUInteger)offset, (NSUInteger)MIN(limit, total - offset))] : @[];
    return @{@"path": path, @"total": @(total), @"offset": @(offset),
             @"has_more": @((NSUInteger)offset + page.count < (NSUInteger)total), @"entries": page};
}

- (NSDictionary *)toolStat:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    NSMutableDictionary *entry = [WQMCPEntryForPath(path, path.lastPathComponent) mutableCopy];
    if (entry[@"error"]) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"Cannot stat %@: %@", path, entry[@"error"]]);
        return nil;
    }
    struct stat lst;
    if (lstat(path.fileSystemRepresentation, &lst) == 0 && S_ISLNK(lst.st_mode)) {
        char target[PATH_MAX];
        ssize_t n = readlink(path.fileSystemRepresentation, target, sizeof target - 1);
        if (n > 0) { target[n] = 0; entry[@"link_target"] = @(target); }
    }
    entry[@"path"] = path;
    return entry;
}

- (NSDictionary *)toolRead:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    struct stat st;
    if (!wq_stat(path, &st)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"Cannot open %@: %s", path, strerror(errno)]);
        return nil;
    }
    if (!S_ISREG(st.st_mode)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ is not a regular file", path]);
        return nil;
    }
    unsigned long long size = (unsigned long long)st.st_size;
    long long offset = WQMCPIntegerArgument(arguments, @"offset", 0);
    if (offset < 0) offset = 0;
    NSInteger length = WQMCPIntegerArgument(arguments, @"length", 262144);
    length = MAX(1, MIN(length, 4 * 1024 * 1024));
    NSString *encoding = WQMCPString(arguments[@"encoding"]) ?: @"utf8";
    NSData *data = nil;
    if ((unsigned long long)offset < size) {
        unsigned long long want = MIN((unsigned long long)length, size - (unsigned long long)offset);
        NSString *reason = nil;
        data = wq_read_range(path, (unsigned long long)offset, (NSUInteger)want, &reason);
        if (!data) {
            if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot read %@", path]);
            return nil;
        }
    } else {
        data = [NSData data];
    }
    NSMutableDictionary *out = [@{@"path": path, @"size": @(size), @"offset": @(offset),
                                  @"bytes": @(data.length), @"eof": @((unsigned long long)offset + data.length >= size)} mutableCopy];
    if ([encoding.lowercaseString isEqualToString:@"base64"]) {
        out[@"encoding"] = @"base64";
        out[@"content"] = [data base64EncodedStringWithOptions:0];
    } else {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text && data.length) {
            if (error) *error = WQMCPError(@"The range is not valid UTF-8 (it may split a character); use encoding base64");
            return nil;
        }
        out[@"encoding"] = @"utf8";
        out[@"content"] = text ?: @"";
    }
    return out;
}

- (NSDictionary *)toolWrite:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    NSString *content = WQMCPString(arguments[@"content"]);
    if (!content) {
        if (error) *error = WQMCPError(@"content is required");
        return nil;
    }
    NSString *encoding = (WQMCPString(arguments[@"encoding"]) ?: @"utf8").lowercaseString;
    NSData *data = nil;
    if ([encoding isEqualToString:@"base64"]) {
        data = [[NSData alloc] initWithBase64EncodedString:content options:0];
        if (!data) {
            if (error) *error = WQMCPError(@"content is not valid base64");
            return nil;
        }
    } else {
        data = [content dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (data.length > (NSUInteger)(4 * 1024 * 1024)) {
        if (error) *error = WQMCPError(@"Files over 4 MiB are not supported by this tool");
        return nil;
    }
    struct stat st;
    BOOL exists = wq_stat(path, &st);
    if (exists && !S_ISREG(st.st_mode)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ is not a regular file", path]);
        return nil;
    }
    NSString *reason = nil;
    if (!exists && WQMCPBoolArgument(arguments, @"create_parents", YES)) {
        if (!WQMCPEnsureDirectory(path.stringByDeletingLastPathComponent, error)) return nil;
    }
    BOOL ok = exists ? wq_write(path, data, &reason) : wq_create_file(path, data, &reason);
    if (!ok) {
        if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot write %@", path]);
        return nil;
    }
    return @{@"path": path, @"bytes": @(data.length), @"created": @(!exists)};
}

- (NSDictionary *)toolMkdir:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    struct stat st;
    if (wq_stat(path, &st)) {
        if (S_ISDIR(st.st_mode)) return @{@"path": path, @"created": @NO};
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ exists and is not a folder", path]);
        return nil;
    }
    if (!WQMCPEnsureDirectory(path, error)) return nil;
    return @{@"path": path, @"created": @YES};
}

- (NSDictionary *)toolRename:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    NSString *name = WQMCPString(arguments[@"name"]);
    if (!name.length || [name containsString:@"/"] || [name isEqualToString:@"."] || [name isEqualToString:@".."]) {
        if (error) *error = WQMCPError(@"name must be one file name without a slash");
        return nil;
    }
    NSString *reason = nil;
    if (!wq_rename(path, name, &reason)) {
        if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot rename %@", path]);
        return nil;
    }
    return @{@"path": [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:name]};
}

- (NSDictionary *)toolMove:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    NSString *to = WQMCPPathArgument(arguments, @"to", error);
    if (!to) return nil;
    struct stat st;
    if (!wq_stat(to, &st) || !S_ISDIR(st.st_mode)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"%@ is not an existing folder", to]);
        return nil;
    }
    NSString *reason = nil;
    if (!wq_move(path, to, &reason)) {
        if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot move %@", path]);
        return nil;
    }
    return @{@"path": [to stringByAppendingPathComponent:path.lastPathComponent]};
}

- (NSDictionary *)toolDelete:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *path = WQMCPPathArgument(arguments, @"path", error);
    if (!path) return nil;
    if (!wq_deleting_allowed()) {
        if (error) *error = WQMCPError(@"Allow Deleting is off in WQ Files (Settings).");
        return nil;
    }
    if ([path isEqualToString:@"/"] || [path isEqualToString:@"/private"] || [path isEqualToString:@"/private/var"] ||
        [path isEqualToString:@"/private/var/mobile"] || wq_is_protected_folder(path)) {
        if (error) *error = WQMCPError(@"This system folder cannot be deleted through MCP");
        return nil;
    }
    struct stat st;
    if (!wq_stat(path, &st)) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"Cannot stat %@: %s", path, strerror(errno)]);
        return nil;
    }
    NSString *reason = nil;
    if (S_ISDIR(st.st_mode)) {
        if (!WQMCPBoolArgument(arguments, @"recursive", NO)) {
            if (error) *error = WQMCPError(@"recursive must be true to delete a folder");
            return nil;
        }
        NSUInteger deleted = 0;
        NSString *unit = nil;
        if (!wq_delete_tree(path, NULL, NULL, &deleted, &unit, &reason)) {
            if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot delete %@", path]);
            return nil;
        }
        NSMutableDictionary *out = [@{@"path": path, @"deleted": @(deleted)} mutableCopy];
        if (unit.length) out[@"backup_unit"] = unit;
        return out;
    }
    if (!wq_delete(path, &reason)) {
        if (error) *error = WQMCPError(reason ?: [NSString stringWithFormat:@"Cannot delete %@", path]);
        return nil;
    }
    return @{@"path": path, @"deleted": @1};
}

- (NSDictionary *)toolSearch:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *root = WQMCPPathArgument(arguments, @"root", error);
    if (!root) return nil;
    NSString *query = WQMCPString(arguments[@"query"]);
    if (!query.length) {
        if (error) *error = WQMCPError(@"query is required");
        return nil;
    }
    BOOL caseSensitive = WQMCPBoolArgument(arguments, @"case_sensitive", NO);
    NSInteger depth = MAX(0, MIN(WQMCPIntegerArgument(arguments, @"depth", 4), 12));
    NSInteger limit = MAX(1, MIN(WQMCPIntegerArgument(arguments, @"limit", 200), 2000));
    NSString *needle = caseSensitive ? query : query.lowercaseString;
    NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *queue = [@[@{@"path": root, @"depth": @0}] mutableCopy];
    NSUInteger visited = 0;
    BOOL truncated = NO;
    while (queue.count && results.count < (NSUInteger)limit && visited < (NSUInteger)2000) {
        NSDictionary *item = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        NSString *dir = item[@"path"];
        NSInteger level = [item[@"depth"] integerValue];
        NSArray<NSString *> *names = wq_list(dir, NULL);
        for (NSString *name in names) {
            NSString *path = [dir stringByAppendingPathComponent:name];
            NSString *haystack = caseSensitive ? name : name.lowercaseString;
            if ([haystack rangeOfString:needle].location != NSNotFound) {
                [results addObject:WQMCPEntryForPath(path, name)];
                if (results.count >= (NSUInteger)limit) { truncated = YES; break; }
            }
            struct stat st;
            if (level < depth && lstat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode))
                [queue addObject:@{@"path": path, @"depth": @(level + 1)}];
        }
    }
    if (queue.count) truncated = YES;
    return @{@"root": root, @"query": query, @"count": @(results.count),
             @"truncated": @(truncated), @"results": results};
}

- (NSDictionary *)toolCleanCaches:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *bundle = WQMCPString(arguments[@"bundle_id"]);
    if (!bundle.length) {
        if (error) *error = WQMCPError(@"bundle_id is required");
        return nil;
    }
    if (!wq_deleting_allowed()) {
        if (error) *error = WQMCPError(@"Allow Deleting is off in WQ Files (Settings).");
        return nil;
    }
    if ([bundle isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        if (error) *error = WQMCPError(@"WQ Files' own caches cannot be cleaned through MCP");
        return nil;
    }
    NSString *container = WQMCPAppContainer(bundle);
    if (!container.length) {
        if (error) *error = WQMCPError([NSString stringWithFormat:@"No data container for %@", bundle]);
        return nil;
    }
    unsigned long long freed = 0;
    NSUInteger cleaned = 0;
    for (NSString *relative in @[@"Library/Caches", @"tmp"]) {
        NSString *path = [container stringByAppendingPathComponent:relative];
        struct stat st;
        if (!wq_stat(path, &st)) continue;
        if (!S_ISDIR(st.st_mode)) continue;
        if (wq_purge_contents(path, &freed)) cleaned++;
    }
    return @{@"bundle_id": bundle, @"container": container, @"freed_bytes": @(freed), @"folders_cleaned": @(cleaned)};
}

- (NSDictionary *)toolTrashList
{
    NSMutableArray *items = [NSMutableArray array];
    for (WQDeletedItem *item in wq_recently_deleted()) {
        NSMutableDictionary *entry = [@{@"original_path": item.originalPath,
                                        @"backup_path": item.backupPath,
                                        @"unit_path": item.unitPath,
                                        @"files": @(item.unitFileCount),
                                        @"size": @(item.size),
                                        @"deleted_at": @(item.date.timeIntervalSince1970)} mutableCopy];
        [items addObject:entry];
    }
    return @{@"count": @(items.count), @"items": items};
}

- (NSDictionary *)toolTrashRestore:(NSDictionary *)arguments error:(NSError **)error
{
    NSString *backup = WQMCPString(arguments[@"backup_path"]);
    NSString *original = WQMCPString(arguments[@"original_path"]);
    if (!backup.length && !original.length) {
        if (error) *error = WQMCPError(@"backup_path or original_path is required");
        return nil;
    }
    for (WQDeletedItem *item in wq_recently_deleted()) {
        if ((backup.length && [item.backupPath isEqualToString:backup]) ||
            (!backup.length && [item.originalPath isEqualToString:original])) {
            NSString *reason = nil;
            if (!wq_restore_deleted(item, &reason)) {
                if (error) *error = WQMCPError(reason ?: @"Restore failed");
                return nil;
            }
            return @{@"restored": item.originalPath, @"from": item.backupPath};
        }
    }
    if (error) *error = WQMCPError(@"No matching item in Recently Deleted");
    return nil;
}

@end

#pragma mark - Settings panel

@interface WQMCPPanelViewController : UITableViewController
@end

@implementation WQMCPPanelViewController

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) self.title = WQLocalizedNullable(@"MCP Server");
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Done")
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(done)];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(changed:)
                                               name:WQMCPStateChangedNotification object:nil];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)done
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self refresh];
}

- (void)changed:(NSNotification *)note
{
    (void)note;
    [self refresh];
}

- (void)refresh
{
    WQMCPServer *server = WQMCPServer.shared;
    self.navigationItem.prompt = server.running
        ? [NSString stringWithFormat:WQLocalized(@"Running at %@"), server.activeURL ?: server.localURL]
        : WQLocalized(@"Stopped");
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return section == 0 ? 4 : section == 1 ? 3 : 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return section == 0 ? WQLocalized(@"Server") : section == 1 ? WQLocalized(@"Actions") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section != 2) return nil;
    return WQLocalized(@"Local only listens on 127.0.0.1 and is reachable only from this iPhone. LAN listens on all IPv4 interfaces: the Bearer token and file contents travel unencrypted, so use it only on a trusted network.\n\nWhile MCP is on, silent audio keeps WQ Files running in the background. Force-quitting the app stops it. The switch is remembered; LAN mode is not.\n\nDeleting and cleaning need Settings > Allow Deleting. Files deleted through MCP go to Recently Deleted first.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    WQMCPServer *server = WQMCPServer.shared;
    if (indexPath.section == 0 && indexPath.row == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mcp-switch"]
            ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"mcp-switch"];
        UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
        c.text = WQLocalizedNullable(@"MCP Server");
        c.secondaryText = server.running ? WQLocalized(@"Enabled") : WQLocalized(@"Disabled");
        c.image = [UIImage systemImageNamed:@"point.3.connected.trianglepath.dotted"];
        cell.contentConfiguration = c;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *toggle = [UISwitch new];
        toggle.on = server.running;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            [self toggleServer:((UISwitch *)action.sender).isOn sender:action.sender];
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mcp"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"mcp"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *v = [UIListContentConfiguration valueCellConfiguration];
    if (indexPath.section == 0 && indexPath.row == 1) {
        v.text = WQLocalizedNullable(@"Mode");
        v.image = [UIImage systemImageNamed:@"network"];
        v.secondaryText = server.lanEnabled ? WQLocalized(@"LAN (all IPv4 interfaces)") : WQLocalized(@"Local only (127.0.0.1)");
        v.secondaryTextProperties.color = server.lanEnabled ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;
        cell.contentConfiguration = v;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (indexPath.section == 0 && indexPath.row == 2) {
        v.text = WQLocalizedNullable(@"Address");
        v.image = [UIImage systemImageNamed:@"link"];
        v.secondaryText = server.running ? (server.activeURL ?: server.localURL) : WQLocalized(@"Start the server to get an address");
        cell.contentConfiguration = v;
        cell.accessoryType = server.running ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    } else if (indexPath.section == 0 && indexPath.row == 3) {
        v.text = WQLocalizedNullable(@"Bearer Token");
        v.image = [UIImage systemImageNamed:@"key.horizontal"];
        NSString *token = server.token;
        v.secondaryText = token.length > 10
            ? [NSString stringWithFormat:@"••••••%@", [token substringFromIndex:token.length - 6]]
            : token;
        cell.contentConfiguration = v;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (indexPath.section == 1 && indexPath.row == 0) {
        v.text = WQLocalizedNullable(@"Copy Minis Config");
        v.image = [UIImage systemImageNamed:@"doc.on.doc"];
        v.secondaryText = WQLocalized(@"servers.json entry with URL, token and note");
        cell.contentConfiguration = v;
    } else if (indexPath.section == 1 && indexPath.row == 1) {
        v.text = WQLocalizedNullable(@"Open Minis MCP Settings");
        v.image = [UIImage systemImageNamed:@"arrow.up.right.square"];
        v.secondaryText = WQLocalized(@"Add the copied server on the iPhone");
        cell.contentConfiguration = v;
    } else {
        v.text = WQLocalizedNullable(@"New Token");
        v.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
        v.secondaryText = WQLocalized(@"Invalidates the old one and restarts the server");
        v.textProperties.color = UIColor.systemRedColor;
        cell.contentConfiguration = v;
    }
    return cell;
}

- (void)toggleServer:(BOOL)on sender:(id)sender
{
    WQMCPServer *server = WQMCPServer.shared;
    if (on) {
        NSString *error = nil;
        if (![server startWithLAN:NO error:&error]) {
            [(UISwitch *)sender setOn:NO animated:YES];
            wq_alert(self, @"MCP Server", error ?: @"The server could not start");
        }
    } else {
        [server stop];
    }
    [self refresh];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    WQMCPServer *server = WQMCPServer.shared;
    if (indexPath.section == 0 && indexPath.row == 1) {
        if (!server.running) {
            wq_alert(self, @"Mode", @"Start the server first, then choose Local only or LAN.");
            return;
        }
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:WQLocalized(@"Mode")
                                                                      message:WQLocalized(@"LAN listens on every IPv4 interface. HTTP is not encrypted; anyone with the token can use every tool.")
                                                               preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:wq_alert_action(@"Local only (127.0.0.1)", UIAlertActionStyleDefault, ^(UIAlertAction *a) {
            (void)a;
            NSString *error = nil;
            if (![server setLANEnabled:NO error:&error]) wq_alert(self, @"MCP Server", error);
            [self refresh];
        })];
        [sheet addAction:wq_alert_action(@"LAN (all IPv4 interfaces)", UIAlertActionStyleDestructive, ^(UIAlertAction *a) {
            (void)a;
            NSString *error = nil;
            if (![server setLANEnabled:YES error:&error]) wq_alert(self, @"MCP Server", error);
            [self refresh];
        })];
        [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        sheet.popoverPresentationController.sourceView = [tableView cellForRowAtIndexPath:indexPath];
        sheet.popoverPresentationController.sourceRect = sheet.popoverPresentationController.sourceView.bounds;
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    if (indexPath.section == 0 && indexPath.row == 2) {
        if (!server.running) return;
        UIPasteboard.generalPasteboard.string = server.activeURL ?: server.localURL;
        wq_alert(self, @"Address", @"Copied.");
        return;
    }
    if (indexPath.section == 0 && indexPath.row == 3) {
        UIPasteboard.generalPasteboard.string = server.token;
        wq_alert(self, @"Bearer Token", @"Copied. Any client with this token can use every MCP tool.");
        return;
    }
    if (indexPath.section == 1 && indexPath.row == 0) {
        NSDictionary *config = @{@"mcpServers": @{@"wqfiles": @{
            @"url": server.activeURL ?: server.localURL,
            @"headers": @{@"Authorization": [@"Bearer " stringByAppendingString:server.token]},
            @"note": @"WQ Files on-device MCP",
        }}};
        UIPasteboard.generalPasteboard.string = WQMCPJSONText(config);
        wq_alert(self, @"Copy Minis Config", @"Copied. In Minis: Settings > MCP Integrations, add or import this server. Keep the token with the server entry.");
        return;
    }
    if (indexPath.section == 1 && indexPath.row == 1) {
        NSURL *url = [NSURL URLWithString:@"minis://settings/mcp-servers"];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        return;
    }
    if (indexPath.section == 1 && indexPath.row == 2) {
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:WQLocalized(@"New Token")
                                                                        message:WQLocalized(@"The old token stops working and the server restarts. Update the server entry in Minis afterwards.")
                                                                 preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        __weak typeof(self) weakSelf = self;
        [confirm addAction:wq_alert_action(@"New Token", UIAlertActionStyleDestructive, ^(UIAlertAction *a) {
            (void)a;
            NSString *token = [WQMCPServer.shared regenerateToken];
            UIPasteboard.generalPasteboard.string = token;
            [weakSelf refresh];
            wq_alert(weakSelf, @"New Token", @"Copied to the clipboard.");
        })];
        [self presentViewController:confirm animated:YES completion:nil];
    }
}

@end

void wq_present_mcp_panel(UIViewController *host)
{
    WQMCPPanelViewController *panel = [WQMCPPanelViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:panel];
    [host presentViewController:nav animated:YES completion:nil];
}
