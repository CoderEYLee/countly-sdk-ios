#import <Foundation/Foundation.h>

/// 把 Countly 请求转成 POST /v1/events 的 JSON。
@interface CountlyEventBatch : NSObject

/// 随 SDK halt 清空运行期公共参数和暂停状态，已持久化的事件不受影响。
+ (void)reset;

/// 用传入的字段整份替换公共参数，不与上次合并。null 不写入，其它值按原类型保留。
+ (void)setContextOverrides:(NSDictionary *)values;

/// 替换顶层事件字段名单。入队时快照到事件上，未出现在名单里的属性进入 props。
+ (void)setEventFields:(NSArray *)fields;

/// 在进入事件队列前固定 context，不修改调用方的字典。
+ (NSDictionary *)stampSegmentation:(NSDictionary *)segmentation;

/// 按连续相同的 context、最多 50 条和 50 KiB 请求体分批，返回请求队列的参数后缀。
+ (NSArray<NSString *> *)requestChunksFromEventsJSON:(NSString *)eventsJSON;

/// 生成请求体。sentAt 为本批发送瞬间的 Unix 毫秒，每次发送重新取值。没有事件时返回 nil。
+ (NSData *)jsonBodyForQuery:(NSString *)queryString;

/// 成功响应为 code == ok。pauseSeconds 大于 0 时暂停发送。
+ (BOOL)isSuccessResponse:(NSData *)data;

+ (BOOL)isPaused;

@end
