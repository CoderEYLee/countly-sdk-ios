#import "CountlyEventBatch.h"

static const NSUInteger kMaxEvents = 50;
static const NSUInteger kMaxBodyBytes = 50 * 1024;
static NSString * const kContextKey = @"_batch_context";
static NSString * const kFieldsKey = @"_batch_fields";

// 公共参数由 Dart 在启动时同步，只随事件持久化。
static NSDictionary *batchContext;
static NSArray<NSString *> *batchEventFields;
static NSTimeInterval batchPauseUntil = 0;

static NSData *BatchJSON(id object);

@implementation CountlyEventBatch

+ (void)reset
{
    @synchronized (self) {
        batchContext = nil;
        batchEventFields = nil;
        batchPauseUntil = 0;
    }
}

static NSString *BatchString(id value)
{
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID())
        return [value stringValue];
    return @"";
}

static NSNumber *BatchInteger(id value)
{
    if ([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID())
        return @([value longLongValue]);
    if ([value isKindOfClass:NSString.class]) {
        NSScanner *scanner = [NSScanner scannerWithString:value];
        long long n;
        if ([scanner scanLongLong:&n] && scanner.isAtEnd) return @(n);
    }
    return @0;
}

static NSDictionary *BatchContext(NSDictionary *values)
{
    if (![values isKindOfClass:NSDictionary.class]) return @{};
    NSMutableDictionary *context = [NSMutableDictionary new];
    for (NSString *key in values) {
        id value = values[key];
        if (!value || value == NSNull.null) continue;
        if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) {
            context[key] = value;
        } else {
            context[key] = [value description];
        }
    }
    return context.copy;
}

+ (void)setEventFields:(NSArray *)fields
{
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    for (id field in fields) {
        if ([field isKindOfClass:NSString.class] && [field length] && ![names containsObject:field])
            [names addObject:field];
    }
    @synchronized (self) {
        batchEventFields = names.copy;
    }
}

+ (void)setContextOverrides:(NSDictionary *)values
{
    @synchronized (self) {
        batchContext = BatchContext([values isKindOfClass:NSDictionary.class] ? values : nil);
    }
}

+ (NSDictionary *)stampSegmentation:(NSDictionary *)segmentation
{
    NSMutableDictionary *stamped = segmentation.mutableCopy ?: [NSMutableDictionary new];
    @synchronized (self) {
        stamped[kContextKey] = batchContext ?: BatchContext(nil);
        NSArray *fields = batchEventFields ?: @[];
        stamped[kFieldsKey] = [[NSString alloc] initWithData:BatchJSON(fields) encoding:NSUTF8StringEncoding] ?: @"[]";
    }
    return stamped.copy;
}

static NSData *BatchJSON(id object)
{
    return [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
}

static id BatchParse(NSString *json)
{
    if (!json.length) return nil;
    return [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                           options:NSJSONReadingMutableContainers error:NULL];
}

static NSString *BatchEscape(NSString *value)
{
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

static long long BatchNowMs(void)
{
    return (long long)(NSDate.date.timeIntervalSince1970 * 1000.0);
}

static NSString *BatchRequestChunk(NSArray *events, NSDictionary *context)
{
    NSString *eventsJSON = [[NSString alloc] initWithData:BatchJSON(events) encoding:NSUTF8StringEncoding];
    NSString *contextJSON = [[NSString alloc] initWithData:BatchJSON(context) encoding:NSUTF8StringEncoding];
    return [NSString stringWithFormat:@"&events=%@&%@=%@", BatchEscape(eventsJSON), kContextKey, BatchEscape(contextJSON)];
}

static NSArray<NSString *> *BatchEventFields(NSDictionary *segmentation)
{
    id raw = segmentation[kFieldsKey];
    if ([raw isKindOfClass:NSString.class]) {
        id parsed = BatchParse(raw);
        if ([parsed isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *fields = [NSMutableArray new];
            for (id field in parsed) {
                if ([field isKindOfClass:NSString.class] && [field length]) [fields addObject:field];
            }
            return fields;
        }
    }
    @synchronized (CountlyEventBatch.class) {
        return batchEventFields ?: @[];
    }
}

static NSDictionary *BatchAPIEvent(NSDictionary *event)
{
    if (![event isKindOfClass:NSDictionary.class]) return nil;
    NSString *name = event[@"key"];
    if (![name isKindOfClass:NSString.class] || !name.length || [name hasPrefix:@"[CLY]_"]) return nil;
    NSDictionary *seg = [event[@"segmentation"] isKindOfClass:NSDictionary.class] ? event[@"segmentation"] : @{};
    NSMutableDictionary *result = [NSMutableDictionary new];
    result[@"eventName"] = name;
    for (NSString *key in BatchEventFields(seg)) {
        id value = seg[key];
        if (!value || value == NSNull.null) continue;
        if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) result[key] = value;
        else result[key] = [value description];
    }

    NSMutableDictionary *props = [NSMutableDictionary new];
    for (NSString *key in seg) {
        if (result[key] || [key hasPrefix:@"_batch_"] || [key hasPrefix:@"cly_"]) continue;
        id value = seg[key];
        if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) {
            props[key] = value;
        } else if ([NSJSONSerialization isValidJSONObject:value]) {
            props[key] = [[NSString alloc] initWithData:BatchJSON(value) encoding:NSUTF8StringEncoding];
        }
    }
    result[@"props"] = props;
    return result;
}

static NSData *BatchBody(long long sentAt, NSDictionary *context, NSArray *events)
{
    return BatchJSON(@{@"sentAt": @(sentAt), @"context": context, @"events": events});
}

+ (NSArray<NSString *> *)requestChunksFromEventsJSON:(NSString *)eventsJSON
{
    NSArray *events = BatchParse(eventsJSON.stringByRemovingPercentEncoding);
    if (![events isKindOfClass:NSArray.class]) return @[];
    NSDictionary *fallback;
    @synchronized (self) {
        fallback = batchContext ?: BatchContext(nil);
    }
    long long sentAt = BatchNowMs();

    NSMutableArray *chunks = [NSMutableArray new];
    NSMutableArray *current = [NSMutableArray new];
    NSDictionary *batchContext = nil;
    NSUInteger bytes = 0;
    for (NSDictionary *event in events) {
        NSDictionary *apiEvent = BatchAPIEvent(event);
        if (!apiEvent) continue;
        NSMutableDictionary *seg = event[@"segmentation"];
        if (![seg isKindOfClass:NSMutableDictionary.class]) seg = nil;
        // 旧事件可能没有快照；损坏的快照不能套用当前用户的 context。
        if (seg[kContextKey] && ![seg[kContextKey] isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *context = seg[kContextKey] ?: fallback;
        [seg removeObjectForKey:kContextKey];

        // 用最终 JSON 的 UTF-8 大小分批；队列里只保留一份 context。
        NSUInteger eventBytes = BatchJSON(apiEvent).length;
        if (![batchContext isEqualToDictionary:context] || current.count >= kMaxEvents ||
            bytes + eventBytes + 1 > kMaxBodyBytes) {
            if (current.count) [chunks addObject:BatchRequestChunk(current, batchContext)];
            [current removeAllObjects];
            batchContext = context;
            bytes = BatchBody(sentAt, BatchContext(context), @[]).length;
        }
        if (bytes + eventBytes > kMaxBodyBytes) continue;
        bytes += eventBytes + (current.count ? 1 : 0);
        [current addObject:event];
    }
    if (current.count) [chunks addObject:BatchRequestChunk(current, batchContext)];
    return chunks;
}

+ (NSData *)jsonBodyForQuery:(NSString *)queryString
{
    NSMutableDictionary *params = [NSMutableDictionary new];
    for (NSString *pair in [queryString componentsSeparatedByString:@"&"]) {
        NSRange r = [pair rangeOfString:@"="];
        if (r.location == NSNotFound) continue;
        NSString *key = [pair substringToIndex:r.location];
        if ([key isEqualToString:@"events"] || [key isEqualToString:kContextKey])
            params[key] = [[pair substringFromIndex:r.location + 1] stringByRemovingPercentEncoding];
    }
    NSArray *raw = BatchParse(params[@"events"]);
    if (![raw isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *events = [NSMutableArray new];
    for (NSDictionary *event in raw) {
        NSDictionary *apiEvent = BatchAPIEvent(event);
        if (apiEvent) [events addObject:apiEvent];
    }
    if (!events.count) return nil;
    NSDictionary *context = BatchParse(params[kContextKey]);
    if (params[kContextKey] && ![context isKindOfClass:NSDictionary.class]) return nil;
    @synchronized (self) {
        if (!context) context = batchContext;
    }
    return BatchBody(BatchNowMs(), BatchContext(context), events);
}

+ (BOOL)isSuccessResponse:(NSData *)data
{
    if (!data.length) return NO;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) return NO;
    if (![obj[@"code"] isEqual:@"ok"]) return NO;
    NSDictionary *payload = [obj[@"data"] isKindOfClass:NSDictionary.class] ? obj[@"data"] : nil;
    NSInteger pause = BatchInteger(payload[@"pauseSeconds"]).integerValue;
    if (pause > 0) {
        @synchronized (self) {
            batchPauseUntil = NSDate.date.timeIntervalSince1970 + pause;
        }
    }
    return YES;
}

+ (BOOL)isPaused
{
    @synchronized (self) {
        return NSDate.date.timeIntervalSince1970 < batchPauseUntil;
    }
}

@end
