//
//  WQAIBridge.m
//  WQ Files
//
//  A loopback HTTP API for AI agents (dsh-go). See WQAIBridge.h.
//
//  Design notes:
//  - worse_query hands this process a sandbox extension per path; those
//    extensions are process-local, so an agent in another app can only reach
//    other apps' data through this server. Everything here therefore routes
//    through WQAccess (wq_list/wq_read/wq_write/...), never through plain
//    Foundation calls that would hit the same sandbox.
//  - The server binds 127.0.0.1 only, on a port chosen by the system, and
//    every request needs the token from Settings. Writes need a second,
//    explicit switch and are refused on container roots and backup storage.
//  - One request per connection (Connection: close), like WQWebServer.
//

#import "WQAIBridge.h"
#import "WQAccess.h"
#import "WQLocalization.h"
#import "WQUI.h"
#import <arpa/inet.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <netinet/in.h>
#import <sqlite3.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <time.h>
#import <unistd.h>

static NSString *WQErrnoText(int err)
{
    return [NSString stringWithFormat:@"%s (errno %d)", strerror(err), err];
}

static NSString *const kWQAIBridgeEnabled = @"WQAIBridgeEnabled";
static NSString *const kWQAIBridgeWrites = @"WQAIBridgeAllowWrites";
static NSString *const kWQAIBridgeToken = @"WQAIBridgeToken";

static int gListenFD = -1;
static NSUInteger gListenPort = 0;
static dispatch_source_t gAcceptSource;
static dispatch_queue_t gAcceptQueue;
static dispatch_queue_t gWorkerQueue;

#pragma mark - Settings

BOOL wq_ai_bridge_enabled(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kWQAIBridgeEnabled];
}

BOOL wq_ai_bridge_allow_writes(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kWQAIBridgeWrites];
}

void wq_set_ai_bridge_allow_writes(BOOL allowed)
{
    [NSUserDefaults.standardUserDefaults setBool:allowed forKey:kWQAIBridgeWrites];
}

static NSString *WQNewToken(void)
{
    uint8_t bytes[32];
    arc4random_buf(bytes, sizeof bytes);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof bytes * 2];
    for (size_t i = 0; i < sizeof bytes; i++) [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}

NSString *wq_ai_bridge_token(void)
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *token = [defaults stringForKey:kWQAIBridgeToken];
    if (token.length < 32) {
        token = WQNewToken();
        [defaults setObject:token forKey:kWQAIBridgeToken];
    }
    return token;
}

NSString *wq_ai_bridge_regenerate_token(void)
{
    NSString *token = WQNewToken();
    [NSUserDefaults.standardUserDefaults setObject:token forKey:kWQAIBridgeToken];
    return token;
}

#pragma mark - Small helpers

static BOOL WQTokenEquals(NSString *given, NSString *expected)
{
    if (!given.length || !expected.length) return NO;
    NSData *a = [given dataUsingEncoding:NSUTF8StringEncoding];
    NSData *b = [expected dataUsingEncoding:NSUTF8StringEncoding];
    if (a.length != b.length) return NO;
    const uint8_t *x = a.bytes;
    const uint8_t *y = b.bytes;
    uint8_t diff = 0;
    for (NSUInteger i = 0; i < a.length; i++) diff |= (uint8_t)(x[i] ^ y[i]);
    return diff == 0;
}

static NSString *WQDecodeComponent(NSString *text)
{
    NSString *plus = [text stringByReplacingOccurrencesOfString:@"+" withString:@" "];
    return [plus stringByRemovingPercentEncoding] ?: plus;
}

static NSDictionary<NSString *, NSString *> *WQParseQuery(NSString *query)
{
    NSMutableDictionary *out = [NSMutableDictionary new];
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        if (!pair.length) continue;
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound) {
            out[WQDecodeComponent(pair)] = @"";
        } else {
            NSString *key = WQDecodeComponent([pair substringToIndex:eq.location]);
            NSString *value = WQDecodeComponent([pair substringFromIndex:eq.location + 1]);
            if (key.length) out[key] = value;
        }
    }
    return out;
}

static NSString *WQParam(NSDictionary<NSString *, NSString *> *query, NSString *key)
{
    NSString *value = query[key];
    return value.length ? value : nil;
}

static NSInteger WQIntParam(NSDictionary<NSString *, NSString *> *query, NSString *key,
                            NSInteger fallback, NSInteger lo, NSInteger hi)
{
    NSString *text = WQParam(query, key);
    if (!text) return fallback;
    NSInteger value = text.integerValue;
    if (value < lo) value = lo;
    if (value > hi) value = hi;
    return value;
}

static BOOL WQBoolParam(NSDictionary<NSString *, NSString *> *query, NSString *key)
{
    NSString *text = WQParam(query, key);
    if (!text) return NO;
    return [text isEqualToString:@"1"] || [text.lowercaseString isEqualToString:@"true"]
        || [text.lowercaseString isEqualToString:@"yes"];
}

static NSString *WQAbsPath(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQParam(query, @"path");
    if (!path.length) return nil;
    if (![path isAbsolutePath]) return nil;
    return path;
}

#pragma mark - HTTP response

@interface WQAIBResponse : NSObject
@property (nonatomic) NSInteger status;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *body;
@end

@implementation WQAIBResponse
- (instancetype)init
{
    if ((self = [super init])) {
        _status = 200;
        _contentType = @"application/json; charset=utf-8";
        _headers = [NSMutableDictionary new];
        _body = [NSData data];
    }
    return self;
}
@end

static WQAIBResponse *WQJSONResponse(id object)
{
    WQAIBResponse *response = [WQAIBResponse new];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:&error];
    response.body = data ?: [@"{\"ok\":false,\"error\":\"encode\"}" dataUsingEncoding:NSUTF8StringEncoding];
    return response;
}

static WQAIBResponse *WQErrorResponse(NSInteger status, NSString *code, NSString *message)
{
    WQAIBResponse *response = WQJSONResponse(@{@"ok": @NO,
                                               @"error": code ?: @"error",
                                               @"message": message ?: @""});
    response.status = status;
    return response;
}

#pragma mark - Routes

static NSDictionary *WQEntryForPath(NSString *path)
{
    struct stat st;
    NSMutableDictionary *entry = [NSMutableDictionary new];
    entry[@"name"] = path.lastPathComponent ?: path;
    if (!wq_stat(path, &st)) {
        entry[@"exists"] = @NO;
        entry[@"error"] = WQErrnoText(errno);
        return entry;
    }
    entry[@"exists"] = @YES;
    BOOL isLink = S_ISLNK(st.st_mode);
    entry[@"link"] = @(isLink);
    BOOL isDir = S_ISDIR(st.st_mode);
    if (isLink) {
        struct stat target;
        if (stat(path.fileSystemRepresentation, &target) == 0) isDir = S_ISDIR(target.st_mode);
    }
    entry[@"dir"] = @(isDir);
    entry[@"size"] = @((unsigned long long)(isDir ? 0 : st.st_size));
    entry[@"mtime"] = @((long long)st.st_mtimespec.tv_sec);
    entry[@"mode"] = @((unsigned long long)(st.st_mode & 07777));
    entry[@"uid"] = @((long long)st.st_uid);
    entry[@"gid"] = @((long long)st.st_gid);
    entry[@"readable"] = @(wq_stat_readable(&st));
    return entry;
}

static WQAIBResponse *WQRouteRoots(void)
{
    NSMutableArray *roots = [NSMutableArray new];
    void (^add)(NSString *, NSString *) = ^(NSString *path, NSString *label) {
        struct stat st;
        if (!wq_stat(path, &st) || !S_ISDIR(st.st_mode)) return;
        [roots addObject:@{@"label": label, @"path": path}];
    };
    add(@"/var/mobile/Containers/Data/Application", @"containers/data");
    add(@"/var/mobile/Containers/Shared/AppGroup", @"app-groups");
    add(@"/var/mobile/Containers/Bundle/Application", @"app-bundles");
    add(@"/var/mobile/Containers/Data/InternalDaemon", @"daemons");
    add(@"/var/mobile/Containers/Data/System", @"system-data");
    add(@"/var/containers/Data/System", @"system-data-root");
    add(@"/var/mobile/Media", @"media");
    NSArray *containers = wq_ls_container_paths(nil);
    NSMutableArray *apps = [NSMutableArray new];
    for (NSString *path in containers) {
        if (apps.count >= 400) break;
        struct stat st;
        if (!wq_stat(path, &st) || !S_ISDIR(st.st_mode)) continue;
        NSString *bundle = wq_bundle_id_for_container(path);
        [apps addObject:@{@"path": path,
                          @"bundle": bundle ?: @"",
                          @"name": wq_display_name(bundle) ?: @""}];
    }
    return WQJSONResponse(@{@"ok": @YES, @"roots": roots, @"apps": apps});
}

static WQAIBResponse *WQRouteList(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    NSInteger limit = WQIntParam(query, @"max", 2000, 1, 20000);
    NSString *error = nil;
    NSArray<NSString *> *names = wq_list(path, &error);
    if (!names) {
        if (!wq_grant(path)) {
            return WQErrorResponse(403, @"denied", error ?: @"the sandbox refused this folder");
        }
        names = wq_list(path, &error);
    }
    if (!names) return WQErrorResponse(403, @"denied", error ?: @"cannot list this folder");
    NSMutableArray *entries = [NSMutableArray new];
    for (NSString *name in [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        if (entries.count >= (NSUInteger)limit) break;
        NSString *child = [path stringByAppendingPathComponent:name];
        [entries addObject:WQEntryForPath(child)];
    }
    return WQJSONResponse(@{@"ok": @YES, @"path": path, @"count": @(entries.count),
                            @"total": @(names.count), @"entries": entries});
}

static WQAIBResponse *WQRouteStat(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    NSMutableDictionary *entry = [WQEntryForPath(path) mutableCopy];
    entry[@"ok"] = @YES;
    entry[@"path"] = path;
    return WQJSONResponse(entry);
}

static WQAIBResponse *WQRouteRead(NSDictionary<NSString *, NSString *> *query, BOOL asText)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    struct stat st;
    if (!wq_stat(path, &st) || S_ISDIR(st.st_mode)) {
        return WQErrorResponse(404, @"not_a_file", @"no such regular file");
    }
    NSUInteger offset = (NSUInteger)WQIntParam(query, @"offset", 0, 0, NSIntegerMax);
    NSInteger defaultLength = asText ? 262144 : 1048576;
    NSInteger length = WQIntParam(query, @"length", defaultLength, 1, 8 * 1024 * 1024);
    NSString *error = nil;
    NSData *data = wq_read_range(path, offset, (NSUInteger)length, &error);
    if (!data) return WQErrorResponse(403, @"denied", error ?: WQErrnoText(errno));
    WQAIBResponse *response = [WQAIBResponse new];
    if (asText) {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        response.body = [(text ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
        response.contentType = @"text/plain; charset=utf-8";
    } else {
        response.body = data;
        response.contentType = @"application/octet-stream";
    }
    response.headers[@"X-WQ-Size"] = [NSString stringWithFormat:@"%llu", (unsigned long long)st.st_size];
    response.headers[@"X-WQ-Offset"] = [NSString stringWithFormat:@"%lu", (unsigned long)offset];
    response.headers[@"X-WQ-Bytes"] = [NSString stringWithFormat:@"%lu", (unsigned long)data.length];
    response.headers[@"X-WQ-EOF"] = (offset + data.length) >= (unsigned long long)st.st_size ? @"1" : @"0";
    response.headers[@"X-WQ-Mtime"] = [NSString stringWithFormat:@"%lld", (long long)st.st_mtimespec.tv_sec];
    return response;
}

static BOOL WQIsTextFile(NSString *path, NSData *sample)
{
    if (sample.length > 4096) sample = [sample subdataWithRange:NSMakeRange(0, 4096)];
    const uint8_t *bytes = sample.bytes;
    for (NSUInteger i = 0; i < sample.length; i++) {
        if (bytes[i] == 0) return NO;
    }
    NSString *extension = path.pathExtension.lowercaseString;
    static NSSet *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        known = [NSSet setWithArray:@[@"txt", @"md", @"json", @"js", @"ts", @"dart", @"swift", @"m", @"h",
                                      @"c", @"cc", @"cpp", @"hpp", @"py", @"rb", @"go", @"rs", @"java",
                                      @"kt", @"xml", @"plist", @"strings", @"yml", @"yaml", @"toml", @"ini",
                                      @"conf", @"log", @"csv", @"sql", @"sh", @"html", @"css", @"env"]];
    });
    return [known containsObject:extension];
}

static WQAIBResponse *WQRouteSearch(NSDictionary<NSString *, NSString *> *query)
{
    NSString *root = WQAbsPath(query);
    NSString *needle = WQParam(query, @"q");
    if (!root || !needle.length) return WQErrorResponse(400, @"bad_args", @"path and q are required");
    BOOL content = WQBoolParam(query, @"content");
    NSInteger max = WQIntParam(query, @"max", 50, 1, 500);
    NSInteger depth = WQIntParam(query, @"depth", 6, 0, 32);
    NSInteger visited = WQIntParam(query, @"visited", 4000, 1, 50000);
    NSMutableArray *results = [NSMutableArray new];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:@[root, @0]];
    NSInteger seen = 0;
    while (stack.count && results.count < (NSUInteger)max && seen < visited) {
        NSArray *item = stack.lastObject;
        [stack removeLastObject];
        NSString *dir = item[0];
        NSInteger level = [item[1] integerValue];
        seen++;
        NSArray *names = wq_list(dir, NULL);
        if (!names && wq_grant(dir)) names = wq_list(dir, NULL);
        for (NSString *name in names) {
            if (results.count >= (NSUInteger)max || seen >= visited) break;
            NSString *child = [dir stringByAppendingPathComponent:name];
            seen++;
            struct stat st;
            if (!wq_stat(child, &st)) continue;
            BOOL isDir = S_ISDIR(st.st_mode);
            if (isDir && level < depth) [stack addObject:@[child, @(level + 1)]];
            if ([name localizedCaseInsensitiveContainsString:needle]) {
                NSMutableDictionary *hit = [WQEntryForPath(child) mutableCopy];
                hit[@"match"] = @"name";
                [results addObject:hit];
                continue;
            }
            if (content && !isDir && st.st_size > 0 && st.st_size < 4 * 1024 * 1024) {
                NSString *error = nil;
                NSData *sample = wq_read_range(child, 0, 262144, &error);
                if (!sample || !WQIsTextFile(child, sample)) continue;
                NSString *text = [[NSString alloc] initWithData:sample encoding:NSUTF8StringEncoding];
                if (!text && sample.length) {
                    text = [[NSString alloc] initWithData:sample encoding:NSISOLatin1StringEncoding];
                }
                if ([text localizedCaseInsensitiveContainsString:needle]) {
                    [results addObject:@{@"name": name, @"path": child, @"dir": @NO,
                                         @"size": @((unsigned long long)st.st_size), @"match": @"content"}];
                }
            }
        }
    }
    return WQJSONResponse(@{@"ok": @YES, @"root": root, @"q": needle, @"visited": @(seen),
                            @"results": results, @"truncated": @(stack.count > 0 && results.count >= (NSUInteger)max)});
}

static WQAIBResponse *WQRouteSQLite(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    NSString *sql = WQParam(query, @"sql") ?: @"SELECT name, type, sql FROM sqlite_master LIMIT 50";
    NSInteger max = WQIntParam(query, @"max", 200, 1, 2000);
    int handle = wq_open_for_reading(path);
    if (handle < 0) return WQErrorResponse(403, @"denied", WQErrnoText(errno));
    sqlite3 *db = NULL;
    // sqlite3 needs a path for WAL journals; it is the same real file.
    wq_grant(path.stringByDeletingLastPathComponent);
    wq_grant(path);
    int flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, flags, NULL);
    close(handle);
    if (rc != SQLITE_OK) {
        NSString *message = db ? @(sqlite3_errmsg(db)) : @"cannot open";
        if (db) sqlite3_close(db);
        return WQErrorResponse(400, @"sqlite_open", message);
    }
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) {
        NSString *message = @(sqlite3_errmsg(db));
        sqlite3_close(db);
        return WQErrorResponse(400, @"sqlite_sql", message);
    }
    NSMutableArray *columns = [NSMutableArray new];
    NSMutableArray *rows = [NSMutableArray new];
    int count = sqlite3_column_count(statement);
    for (int i = 0; i < count; i++) {
        const char *name = sqlite3_column_name(statement, i);
        [columns addObject:@(name ?: "")];
    }
    int step = SQLITE_ROW;
    while ((step = sqlite3_step(statement)) == SQLITE_ROW && rows.count < (NSUInteger)max) {
        NSMutableArray *row = [NSMutableArray new];
        for (int i = 0; i < count; i++) {
            switch (sqlite3_column_type(statement, i)) {
                case SQLITE_NULL: [row addObject:NSNull.null]; break;
                case SQLITE_INTEGER: [row addObject:@(sqlite3_column_int64(statement, i))]; break;
                case SQLITE_FLOAT: [row addObject:@(sqlite3_column_double(statement, i))]; break;
                default: {
                    const unsigned char *text = sqlite3_column_text(statement, i);
                    [row addObject:text ? @((const char *)text) : @""];
                    break;
                }
            }
        }
        [rows addObject:row];
    }
    NSString *error = step == SQLITE_DONE || step == SQLITE_ROW ? nil : @(sqlite3_errmsg(db));
    sqlite3_finalize(statement);
    sqlite3_close(db);
    if (error) return WQErrorResponse(400, @"sqlite_step", error);
    return WQJSONResponse(@{@"ok": @YES, @"path": path, @"columns": columns,
                            @"rows": rows, @"truncated": @(rows.count >= (NSUInteger)max)});
}

static BOOL WQWriteAllowed(NSString *path, WQAIBResponse **failure)
{
    if (!wq_ai_bridge_allow_writes()) {
        if (failure) *failure = WQErrorResponse(403, @"writes_off", @"writing is switched off in the AI Bridge settings");
        return NO;
    }
    if (wq_is_protected_folder(path)) {
        if (failure) *failure = WQErrorResponse(403, @"protected", @"container roots and the folders above them are read-only here");
        return NO;
    }
    if (wq_is_backup_storage_path(path)) {
        if (failure) *failure = WQErrorResponse(403, @"backup_storage", @"backup storage is not writable through the AI Bridge");
        return NO;
    }
    return YES;
}

static WQAIBResponse *WQRouteWrite(NSDictionary<NSString *, NSString *> *query, NSData *body)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    WQAIBResponse *failure = nil;
    if (!WQWriteAllowed(path, &failure)) return failure;
    NSString *error = nil;
    if (!wq_write(path, body, &error)) return WQErrorResponse(500, @"write_failed", error ?: WQErrnoText(errno));
    return WQJSONResponse(@{@"ok": @YES, @"path": path, @"bytes": @((unsigned long long)body.length)});
}

static WQAIBResponse *WQRouteCreate(NSDictionary<NSString *, NSString *> *query, NSData *body)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    WQAIBResponse *failure = nil;
    if (!WQWriteAllowed(path, &failure)) return failure;
    NSString *error = nil;
    BOOL makeDir = WQBoolParam(query, @"dir");
    BOOL ok = makeDir ? wq_create_dir(path, &error) : wq_create_file(path, body ?: [NSData data], &error);
    if (!ok) return WQErrorResponse(500, @"create_failed", error ?: WQErrnoText(errno));
    return WQJSONResponse(@{@"ok": @YES, @"path": path, @"dir": @(makeDir)});
}

static WQAIBResponse *WQRouteDelete(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQAbsPath(query);
    if (!path) return WQErrorResponse(400, @"bad_path", @"path must be an absolute path");
    WQAIBResponse *failure = nil;
    if (!WQWriteAllowed(path, &failure)) return failure;
    if (wq_is_protected_folder(path)) return WQErrorResponse(403, @"protected", @"this folder can not be deleted here");
    NSString *error = nil;
    BOOL ok;
    if (WQBoolParam(query, @"recursive") && WQBoolParam(query, @"confirm")) {
        NSUInteger deleted = 0;
        ok = wq_delete_tree(path, NULL, NULL, &deleted, NULL, &error);
        if (!ok) return WQErrorResponse(500, @"delete_failed", error ?: WQErrnoText(errno));
        return WQJSONResponse(@{@"ok": @YES, @"path": path, @"deleted": @(deleted)});
    }
    ok = wq_delete(path, &error);
    if (!ok) return WQErrorResponse(500, @"delete_failed", error ?: WQErrnoText(errno));
    return WQJSONResponse(@{@"ok": @YES, @"path": path});
}

static WQAIBResponse *WQRouteRename(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQAbsPath(query);
    NSString *name = WQParam(query, @"name");
    if (!path || !name.length) return WQErrorResponse(400, @"bad_args", @"path and name are required");
    if ([name containsString:@"/"]) return WQErrorResponse(400, @"bad_name", @"name must be one path component");
    WQAIBResponse *failure = nil;
    if (!WQWriteAllowed(path, &failure)) return failure;
    NSString *error = nil;
    if (!wq_rename(path, name, &error)) return WQErrorResponse(500, @"rename_failed", error ?: WQErrnoText(errno));
    return WQJSONResponse(@{@"ok": @YES, @"path": path, @"name": name});
}

static WQAIBResponse *WQRouteMove(NSDictionary<NSString *, NSString *> *query)
{
    NSString *path = WQAbsPath(query);
    NSString *destination = WQParam(query, @"dest");
    if (!path || !destination.isAbsolutePath) return WQErrorResponse(400, @"bad_args", @"path and absolute dest are required");
    WQAIBResponse *failure = nil;
    if (!WQWriteAllowed(path, &failure)) return failure;
    if (!WQWriteAllowed(destination, &failure)) return failure;
    NSString *error = nil;
    if (!wq_move(path, destination, &error)) return WQErrorResponse(500, @"move_failed", error ?: WQErrnoText(errno));
    return WQJSONResponse(@{@"ok": @YES, @"path": path, @"dest": destination});
}

static WQAIBResponse *WQRouteRequest(NSString *method, NSString *rawPath, NSData *body)
{
    NSRange question = [rawPath rangeOfString:@"?"];
    NSString *route = question.location == NSNotFound ? rawPath : [rawPath substringToIndex:question.location];
    NSString *queryText = question.location == NSNotFound ? @"" : [rawPath substringFromIndex:question.location + 1];
    NSDictionary *query = WQParseQuery(queryText);
    if ([route isEqualToString:@"/v1/health"] || [route isEqualToString:@"/health"]) {
        return WQJSONResponse(@{@"ok": @YES, @"name": @"wq-ai-bridge",
                                @"version": @"1.0.0",
                                @"ios": NSProcessInfo.processInfo.operatingSystemVersionString,
                                @"port": @(gListenPort),
                                @"writes": @(wq_ai_bridge_allow_writes()),
                                @"systemAreas": @(wq_system_areas_reachable())});
    }
    if ([route isEqualToString:@"/v1/roots"]) return WQRouteRoots();
    if ([route isEqualToString:@"/v1/list"]) return WQRouteList(query);
    if ([route isEqualToString:@"/v1/stat"]) return WQRouteStat(query);
    if ([route isEqualToString:@"/v1/read"]) return WQRouteRead(query, NO);
    if ([route isEqualToString:@"/v1/read_text"]) return WQRouteRead(query, YES);
    if ([route isEqualToString:@"/v1/search"]) return WQRouteSearch(query);
    if ([route isEqualToString:@"/v1/sqlite"]) return WQRouteSQLite(query);
    if ([method isEqualToString:@"PUT"] && [route isEqualToString:@"/v1/write"]) return WQRouteWrite(query, body);
    if ([method isEqualToString:@"POST"] && [route isEqualToString:@"/v1/write"]) return WQRouteWrite(query, body);
    if ([method isEqualToString:@"POST"] && [route isEqualToString:@"/v1/create"]) return WQRouteCreate(query, body);
    if ([method isEqualToString:@"POST"] && [route isEqualToString:@"/v1/delete"]) return WQRouteDelete(query);
    if ([method isEqualToString:@"POST"] && [route isEqualToString:@"/v1/rename"]) return WQRouteRename(query);
    if ([method isEqualToString:@"POST"] && [route isEqualToString:@"/v1/move"]) return WQRouteMove(query);
    return WQErrorResponse(404, @"no_route", [NSString stringWithFormat:@"no route for %@ %@", method, route]);
}

#pragma mark - Connection handling

static NSInteger WQFindHeaderEnd(NSData *data)
{
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    for (NSUInteger i = 0; i + 3 < length; i++) {
        if (bytes[i] == '\r' && bytes[i + 1] == '\n' && bytes[i + 2] == '\r' && bytes[i + 3] == '\n') {
            return (NSInteger)i;
        }
    }
    return -1;
}

static BOOL WQSendAll(int fd, const void *bytes, size_t length)
{
    const uint8_t *cursor = bytes;
    size_t left = length;
    while (left > 0) {
        ssize_t written = send(fd, cursor, left, 0);
        if (written <= 0) return NO;
        cursor += written;
        left -= (size_t)written;
    }
    return YES;
}

static void WQServeConnection(int fd)
{
    @autoreleasepool {
        struct timeval timeout = {15, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        NSMutableData *buffer = [NSMutableData new];
        NSInteger headerEnd = -1;
        uint8_t chunk[8192];
        while (headerEnd < 0) {
            if (buffer.length > 65536) {
                close(fd);
                return;
            }
            ssize_t got = recv(fd, chunk, sizeof chunk, 0);
            if (got <= 0) {
                close(fd);
                return;
            }
            [buffer appendBytes:chunk length:(NSUInteger)got];
            headerEnd = WQFindHeaderEnd(buffer);
        }
        NSData *headData = [buffer subdataWithRange:NSMakeRange(0, (NSUInteger)headerEnd)];
        NSString *head = [[NSString alloc] initWithData:headData encoding:NSUTF8StringEncoding];
        NSMutableData *body = [[buffer subdataWithRange:NSMakeRange((NSUInteger)headerEnd + 4,
                                                                    buffer.length - (NSUInteger)headerEnd - 4)] mutableCopy];
        if (!head) {
            close(fd);
            return;
        }
        NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
        if (!lines.count) {
            close(fd);
            return;
        }
        NSArray<NSString *> *requestParts = [lines.firstObject componentsSeparatedByString:@" "];
        if (requestParts.count < 2) {
            close(fd);
            return;
        }
        NSString *method = requestParts[0].uppercaseString;
        NSString *rawPath = requestParts[1];
        NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary new];
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSString *line = lines[i];
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound) continue;
            NSString *name = [[line substringToIndex:colon.location] lowercaseString];
            NSString *value = [[line substringFromIndex:colon.location + 1]
                               stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (name.length) headers[name] = value;
        }
        NSUInteger contentLength = (NSUInteger)MAX(0, (NSInteger)headers[@"content-length"].integerValue);
        if (contentLength > 32 * 1024 * 1024) {
            close(fd);
            return;
        }
        while (body.length < contentLength) {
            ssize_t got = recv(fd, chunk, MIN(sizeof chunk, contentLength - body.length), 0);
            if (got <= 0) break;
            [body appendBytes:chunk length:(NSUInteger)got];
        }
        // Authorization: Bearer <token>, or ?token= for an agents' convenience.
        NSString *authorization = headers[@"authorization"] ?: @"";
        NSString *given = nil;
        if ([authorization.lowercaseString hasPrefix:@"bearer "]) {
            given = [authorization substringFromIndex:7];
        } else {
            NSRange question = [rawPath rangeOfString:@"?"];
            if (question.location != NSNotFound) {
                given = WQParam(WQParseQuery([rawPath substringFromIndex:question.location + 1]), @"token");
            }
        }
        if (!WQTokenEquals(given, wq_ai_bridge_token())) {
            NSData *deniedBody = [@"{\"ok\":false,\"error\":\"unauthorized\"}" dataUsingEncoding:NSUTF8StringEncoding];
            NSString *deniedHead = [NSString stringWithFormat:
                @"HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json; charset=utf-8\r\n"
                @"Content-Length: %lu\r\nConnection: close\r\n\r\n",
                (unsigned long)deniedBody.length];
            WQSendAll(fd, deniedHead.UTF8String, strlen(deniedHead.UTF8String));
            WQSendAll(fd, deniedBody.bytes, deniedBody.length);
            close(fd);
            return;
        }
        WQAIBResponse *response = WQRouteRequest(method, rawPath, body);
        NSMutableString *headText = [NSMutableString new];
        [headText appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)response.status,
         response.status == 200 ? @"OK" : response.status == 401 ? @"Unauthorized"
         : response.status == 403 ? @"Forbidden" : response.status == 404 ? @"Not Found"
         : response.status == 400 ? @"Bad Request" : @"Error"];
        [headText appendFormat:@"Content-Type: %@\r\n", response.contentType];
        [headText appendFormat:@"Content-Length: %lu\r\n", (unsigned long)response.body.length];
        [headText appendString:@"Connection: close\r\n"];
        [headText appendString:@"Cache-Control: no-store\r\n"];
        for (NSString *key in response.headers) {
            [headText appendFormat:@"%@: %@\r\n", key, response.headers[key]];
        }
        [headText appendString:@"\r\n"];
        NSData *headOut = [headText dataUsingEncoding:NSUTF8StringEncoding];
        BOOL ok = WQSendAll(fd, headOut.bytes, headOut.length)
            && (response.body.length == 0 || WQSendAll(fd, response.body.bytes, response.body.length));
        (void)ok;
        close(fd);
    }
}

static void WQAcceptPending(void)
{
    for (;;) {
        int fd = accept(gListenFD, NULL, NULL);
        if (fd < 0) return;
        dispatch_async(gWorkerQueue, ^{
            WQServeConnection(fd);
        });
    }
}

#pragma mark - Server life cycle

void wq_ai_bridge_stop(void)
{
    if (gAcceptSource) {
        dispatch_source_cancel(gAcceptSource);
        gAcceptSource = nil;
    }
    if (gListenFD >= 0) {
        close(gListenFD);
        gListenFD = -1;
    }
    gListenPort = 0;
}

BOOL wq_ai_bridge_running(void)
{
    return gListenFD >= 0;
}

NSUInteger wq_ai_bridge_port(void)
{
    return gListenPort;
}

void wq_ai_bridge_start(void)
{
    if (gListenFD >= 0) return;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        wq_log(@"ai bridge: socket failed (%@)", WQErrnoText(errno));
        return;
    }
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_port = 0;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        wq_log(@"ai bridge: bind 127.0.0.1 failed (%@)", WQErrnoText(errno));
        close(fd);
        return;
    }
    socklen_t length = sizeof address;
    if (getsockname(fd, (struct sockaddr *)&address, &length) == 0) {
        gListenPort = ntohs(address.sin_port);
    }
    if (listen(fd, 16) != 0) {
        wq_log(@"ai bridge: listen failed (%@)", WQErrnoText(errno));
        close(fd);
        return;
    }
    gListenFD = fd;
    if (!gWorkerQueue) {
        gWorkerQueue = dispatch_queue_create("wq.ai.bridge.worker", DISPATCH_QUEUE_CONCURRENT);
    }
    if (!gAcceptQueue) {
        gAcceptQueue = dispatch_queue_create("wq.ai.bridge.accept", DISPATCH_QUEUE_SERIAL);
    }
    gAcceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, gAcceptQueue);
    if (!gAcceptSource) {
        wq_ai_bridge_stop();
        return;
    }
    dispatch_source_set_event_handler(gAcceptSource, ^{
        WQAcceptPending();
    });
    dispatch_resume(gAcceptSource);
    wq_log(@"ai bridge: listening on 127.0.0.1:%lu", (unsigned long)gListenPort);
}

void wq_set_ai_bridge_enabled(BOOL enabled)
{
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kWQAIBridgeEnabled];
    if (enabled) wq_ai_bridge_start();
    else wq_ai_bridge_stop();
}

void wq_ai_bridge_autostart(void)
{
    if (!wq_ai_bridge_enabled()) return;
    // Give the app a moment: the LaunchServices database and the first grant
    // are cheaper once the main loop runs.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        wq_ai_bridge_start();
    });
}

#pragma mark - Settings screen

@interface WQAIBridgeViewController : UITableViewController
@end

@implementation WQAIBridgeViewController

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = WQLocalizedNullable(@"AI Bridge");
    }
    return self;
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return section == 0 ? 4 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return section == 0 ? WQLocalizedNullable(@"Local API") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section != 0) {
        return WQLocalizedNullable(@"The token is the only key: anything on this device that reads it can open other apps' data. Regenerate it when it may have leaked.");
    }
    return WQLocalizedNullable(@"A loopback-only HTTP API for an AI agent (dsh-go) on the same device. It uses the same worse_query access as the app; nothing leaves the device and the port closes when the switch is off.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ai-bridge"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"ai-bridge"];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    if (indexPath.section == 0 && indexPath.row == 0) {
        content.text = WQLocalizedNullable(@"Enable AI Bridge");
        content.image = [UIImage systemImageNamed:@"brain"];
        UISwitch *toggle = [UISwitch new];
        toggle.on = wq_ai_bridge_enabled();
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            wq_set_ai_bridge_enabled(((UISwitch *)action.sender).isOn);
            [tableView reloadData];
        }] forControlEvents:UIControlEventValueChanged];
        cell.contentConfiguration = content;
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 0 && indexPath.row == 1) {
        content.text = WQLocalizedNullable(@"Allow Writes");
        content.secondaryText = WQLocalizedNullable(@"Create, save, rename and delete; off means read-only.");
        content.image = [UIImage systemImageNamed:@"pencil"];
        UISwitch *toggle = [UISwitch new];
        toggle.on = wq_ai_bridge_allow_writes();
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            wq_set_ai_bridge_allow_writes(((UISwitch *)action.sender).isOn);
        }] forControlEvents:UIControlEventValueChanged];
        cell.contentConfiguration = content;
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 0 && indexPath.row == 2) {
        content.text = WQLocalizedNullable(@"Address");
        content.secondaryText = wq_ai_bridge_running()
            ? [NSString stringWithFormat:@"http://127.0.0.1:%lu", (unsigned long)wq_ai_bridge_port()]
            : WQLocalizedNullable(@"Off");
        content.image = [UIImage systemImageNamed:@"network"];
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    if (indexPath.section == 1 && indexPath.row == 0) {
        content.text = WQLocalizedNullable(@"Regenerate Token");
        content.secondaryText = WQLocalizedNullable(@"The old token stops working at once.");
        content.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    if (indexPath.section == 1 && indexPath.row == 1) {
        content.text = WQLocalizedNullable(@"Copy Address and Token");
        content.secondaryText = WQLocalizedNullable(@"Paste both into the dsh-go plugin settings.");
        content.image = [UIImage systemImageNamed:@"doc.on.doc"];
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    content.text = WQLocalizedNullable(@"Token");
    content.secondaryText = wq_ai_bridge_token();
    content.image = [UIImage systemImageNamed:@"key"];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 2) {
        if (!wq_ai_bridge_running()) return;
        UIPasteboard.generalPasteboard.string =
            [NSString stringWithFormat:@"http://127.0.0.1:%lu", (unsigned long)wq_ai_bridge_port()];
        return;
    }
    if (indexPath.section == 0 && indexPath.row == 3) {
        UIPasteboard.generalPasteboard.string = wq_ai_bridge_token();
        return;
    }
    if (indexPath.section == 1 && indexPath.row == 0) {
        wq_ai_bridge_regenerate_token();
        [tableView reloadData];
        return;
    }
    if (indexPath.section == 1 && indexPath.row == 1) {
        NSString *address = wq_ai_bridge_running()
            ? [NSString stringWithFormat:@"http://127.0.0.1:%lu", (unsigned long)wq_ai_bridge_port()]
            : @"off";
        NSString *text = [NSString stringWithFormat:@"{\"url\":\"%@\",\"token\":\"%@\"}",
                          address, wq_ai_bridge_token()];
        UIPasteboard.generalPasteboard.string = text;
    }
}

@end

void wq_present_ai_bridge(UIViewController *host)
{
    if (!host) return;
    WQAIBridgeViewController *controller = [WQAIBridgeViewController new];
    [host.navigationController pushViewController:controller animated:YES];
}