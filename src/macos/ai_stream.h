// Chat Completions SSE and legacy JSON. Only validated replies reach the editor.
#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>

static const size_t LB_AI_MAX_CONTENT_BYTES = 65536;
static const size_t LB_AI_MAX_RAW_BYTES = 65536;
// Streaming adds a JSON envelope per token, including discarded reasoning.
// Budget the transport separately from the 64 KiB of usable answer text.
static const size_t LB_AI_MAX_SSE_WIRE_BYTES = 4 * 1024 * 1024;
static const size_t LB_AI_MAX_SSE_LINE_BYTES = 65536;
static const double LB_AI_PROGRESS_THROTTLE_SEC = 0.060;

// Input kind 12 carries this code or an HTTP status in count. Do not expose
// provider error bodies, credentials or the raw URL to the conversation.
typedef NS_ENUM(NSUInteger, LBAIFailure) {
    LBAIOK = 0,
    LBAITimeout = 1,
    LBAIConnection = 2,
    LBAINetwork = 3,
    LBAIOverflow = 4,
    LBAIIncomplete = 5,
    LBAILength = 6,
    LBAIFiltered = 7,
    LBAIProvider = 8,
    LBAIInvalid = 9,
    LBAIEmpty = 10,
};

typedef NS_ENUM(NSInteger, LBAIStreamMode) {
    LBAIStreamModeAuto = 0,
    LBAIStreamModeSSE = 1,
    LBAIStreamModeJSON = 2,
};

static inline bool lb_ai_is_space(uint8_t b) {
    return b == ' ' || b == '\t' || b == '\r' || b == '\n';
}

// Decode just the last complete prefix ending at a string value. Balance a
// scratch copy for Foundation only. Never finish, validate or apply that copy.
static void lb_ai_titles(NSDictionary *tree, NSMutableArray<NSString *> *out, unsigned depth) {
    if (depth>3 || out.count>=40 || ![tree isKindOfClass:NSDictionary.class]) return;
    if ([tree[@"title"] isKindOfClass:NSString.class]) [out addObject:tree[@"title"]];
    if ([tree[@"children"] isKindOfClass:NSArray.class]) {
        for (id child in tree[@"children"]) lb_ai_titles(child,out,depth+1);
    }
}

static NSString *lb_ai_extract_progress(const uint8_t *buf, size_t len) {
    if (!len) return @"";
    size_t depth=0, end=0, tail=0;
    uint8_t stack[32], close[32], previous=0;
    for (size_t i=0; i<len;) {
        uint8_t b=buf[i++];
        if (lb_ai_is_space(b)) continue;
        if (b=='{' || b=='[') {
            if (depth>=sizeof(stack)) return @"";
            stack[depth++]=(b=='{')?'}':']';
        } else if (b=='}' || b==']') {
            if (!depth || stack[--depth]!=b) return @"";
            if (!depth) break;
        } else if (b=='"') {
            // Do not display an unfinished escape, surrogate pair or UTF-8 scalar.
            while (i<len && buf[i]!='"') {
                uint8_t c=buf[i];
                size_t step=c<128 ? 1 : c<224 ? 2 : c<240 ? 3 : 4;
                if (c=='\\') {
                    step=2;
                    if (i+1<len && buf[i+1]=='u') {
                        step=6;
                        if (i+6<=len && (buf[i+2]=='d'||buf[i+2]=='D') &&
                            strchr("89abAB",buf[i+3])) step=12;
                    }
                }
                if (step>len-i) break;
                i+=step;
            }
            if (previous==':' && depth) {
                end=i; tail=depth;
                memcpy(close,stack,depth);
            }
            if (i==len || buf[i]!='"') break;
            i++;
        }
        previous=b;
    }
    if (!end) return @"";
    NSMutableData *data=[NSMutableData dataWithBytes:buf length:end];
    [data appendBytes:"\"" length:1];
    while (tail) [data appendBytes:&close[--tail] length:1];
    NSDictionary *tree=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![tree isKindOfClass:NSDictionary.class]) return @"";
    if (tree[@"answer"] || tree[@"refs"] || tree[@"suggestions"])
        return [tree[@"answer"] isKindOfClass:NSString.class] ? tree[@"answer"] : @"";
    NSMutableArray *titles=[NSMutableArray array];
    lb_ai_titles(tree,titles,0);
    return [titles componentsJoinedByString:@"\n"];
}

@interface LBAIStreamParser : NSObject
@property (nonatomic) LBAIStreamMode mode;
@property (nonatomic) LBAIFailure failure;
@property (nonatomic) BOOL sawDone;
@property (nonatomic) BOOL progressDirty;
@property (nonatomic) BOOL sawStop;
@property (nonatomic, readonly) NSString *progressText;
@property (nonatomic, readonly) NSUInteger contentLength;
- (void)configureWithContentType:(NSString *)mimeType;
- (BOOL)appendData:(NSData *)chunk;
- (NSData *)finish;
@end

@implementation LBAIStreamParser {
    NSString *_lastProgress;
    NSMutableData *_rawBuf;
    NSMutableData *_lineBuf;
    NSMutableData *_eventBuf;
    NSMutableData *_contentBuf;
    size_t _totalWireBytes;
    BOOL _prevWasCR;
    BOOL _bomChecked;
}

- (instancetype)init {
    if ((self = [super init])) {
        _mode = LBAIStreamModeAuto;
        _rawBuf = [NSMutableData data];
        _lineBuf = [NSMutableData data];
        _eventBuf = [NSMutableData data];
        _contentBuf = [NSMutableData data];
        _lastProgress = @"";
    }
    return self;
}

- (NSUInteger)contentLength { return _contentBuf.length; }

// Extract at most once per UI update, even if hundreds of tokens arrive together.
- (NSString *)progressText {
    if (self.progressDirty) {
        self.progressDirty=NO;
        _lastProgress=lb_ai_extract_progress(_contentBuf.bytes,_contentBuf.length);
    }
    return _lastProgress;
}

- (void)configureWithContentType:(NSString *)mimeType {
    NSString *lower = mimeType.lowercaseString ?: @"";
    if ([lower containsString:@"text/event-stream"]) {
        self.mode = LBAIStreamModeSSE;
    } else if ([lower containsString:@"json"]) {
        self.mode = LBAIStreamModeJSON;
    } else {
        self.mode = LBAIStreamModeAuto;
    }
}

+ (NSData *)wrapEnvelopeContent:(NSString *)content {
    if (!content) return nil;
    NSDictionary *envelope = @{
        @"choices": @[@{
            @"message": @{
                @"role": @"assistant",
                @"content": content
            }
        }]
    };
    return [NSJSONSerialization dataWithJSONObject:envelope options:0 error:NULL];
}

- (BOOL)acceptFinishReason:(id)reason {
    if (!reason || reason == NSNull.null || [reason isEqual:@""]) return YES;
    if ([reason isEqual:@"stop"]) { self.sawStop=YES; return YES; }
    if ([reason isEqual:@"length"]) self.failure=LBAILength;
    else if ([reason isEqual:@"content_filter"]) self.failure=LBAIFiltered;
    else self.failure=LBAIInvalid;
    return NO;
}

// Compact gateways can omit the blank line. Consume complete objects once,
// retain a partial data line until the next line, and fail closed at a boundary.
- (BOOL)flushEvent:(BOOL)boundary {
    if (!_eventBuf.length) return YES;
    NSDictionary *dict=[NSJSONSerialization JSONObjectWithData:_eventBuf options:0 error:NULL];
    if (![dict isKindOfClass:NSDictionary.class]) {
        if (boundary) self.failure = LBAIInvalid;
        return !boundary;
    }
    _eventBuf.length=0;
    if (dict[@"error"] && dict[@"error"] != NSNull.null) {self.failure=LBAIProvider;return NO;}
    id choicesObj = dict[@"choices"];
    if (!choicesObj || choicesObj == [NSNull null]) {
        return YES;
    }
    if (![choicesObj isKindOfClass:[NSArray class]]) {
        self.failure = LBAIInvalid;
        return NO;
    }
    NSArray *choices = (NSArray *)choicesObj;
    if (choices.count == 0) return YES;
    id first = choices[0];
    if (![first isKindOfClass:[NSDictionary class]]) {
        self.failure = LBAIInvalid;
        return NO;
    }
    NSDictionary *choice = (NSDictionary *)first;
    if (![self acceptFinishReason:choice[@"finish_reason"]]) return NO;
    // Extract ONLY content text. Deliberately ignore reasoning / reasoning_content / thinking.
    id deltaObj = choice[@"delta"];
    id piece = nil;
    if ([deltaObj isKindOfClass:[NSDictionary class]]) {
        piece = ((NSDictionary *)deltaObj)[@"content"];
    } else if ([choice[@"message"] isKindOfClass:[NSDictionary class]]) {
        piece = ((NSDictionary *)choice[@"message"])[@"content"];
    }
    if ([piece isKindOfClass:[NSString class]] && ((NSString *)piece).length > 0) {
        NSData *utf8 = [(NSString *)piece dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || _contentBuf.length + utf8.length > LB_AI_MAX_CONTENT_BYTES) {
            self.failure = LBAIOverflow;
            return NO;
        }
        [_contentBuf appendData:utf8];
        self.progressDirty=YES;
    }
    return YES;
}

- (BOOL)processSSELineBytes:(const uint8_t *)line length:(size_t)len {
    if (self.failure) return NO;
    if (len == 0) return [self flushEvent:YES];
    // SSE comment line.
    if (line[0] == ':') return YES;

    const uint8_t *colon = memchr(line, ':', len);
    if (!colon) {
        self.failure = LBAIInvalid;
        return NO;
    }
    size_t fieldLen = (size_t)(colon - line);
    const uint8_t *val = colon + 1;
    size_t valLen = len - fieldLen - 1;
    if (valLen > 0 && val[0] == ' ') {
        val++;
        valLen--;
    }

    if (fieldLen == 4 && memcmp(line, "data", 4) == 0) {
        if (self.sawDone) {self.failure = LBAIInvalid;return NO;}
        size_t s = 0, e = valLen;
        while (s < e && lb_ai_is_space(val[s])) s++;
        while (e > s && lb_ai_is_space(val[e - 1])) e--;
        bool isDone = (e - s == 6 && memcmp(val + s, "[DONE]", 6) == 0);
        if (isDone) {
            if (![self flushEvent:YES]) return NO;
            self.sawDone=YES;
            return YES;
        }
        if (s==e) return YES;
        if (_eventBuf.length > 0) {
            if (_eventBuf.length + 1 > LB_AI_MAX_SSE_LINE_BYTES) {
                self.failure = LBAIOverflow;
                return NO;
            }
            uint8_t nl = '\n';
            [_eventBuf appendBytes:&nl length:1];
        }
        if (_eventBuf.length + valLen > LB_AI_MAX_SSE_LINE_BYTES) {
            self.failure = LBAIOverflow;
            return NO;
        }
        if (valLen > 0) [_eventBuf appendBytes:val length:valLen];
        return val[e-1]!='}' || [self flushEvent:NO];
    }

    if (fieldLen == 5 && memcmp(line, "event", 5) == 0) {
        NSString *evName = [[NSString alloc] initWithBytes:val length:valLen encoding:NSUTF8StringEncoding];
        NSString *event = [evName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([event.lowercaseString isEqualToString:@"error"]) {self.failure=LBAIProvider;return NO;}
        return YES;
    }

    if ((fieldLen == 2 && memcmp(line, "id", 2) == 0) ||
        (fieldLen == 5 && memcmp(line, "retry", 5) == 0)) {
        return YES;
    }

    // Unknown non-SSE field line (e.g. raw error text / HTML).
    self.failure = LBAIInvalid;
    return NO;
}

- (BOOL)feedSSEBytes:(const uint8_t *)bytes length:(size_t)len {
    if (_totalWireBytes + len > LB_AI_MAX_SSE_WIRE_BYTES) {
        self.failure = LBAIOverflow;
        return NO;
    }
    _totalWireBytes += len;
    for (size_t i = 0; i < len; i++) {
        uint8_t b = bytes[i];
        if (_prevWasCR) {
            _prevWasCR = NO;
            if (b == '\n') continue;
        }
        if (b == '\r' || b == '\n') {
            if (b == '\r') _prevWasCR = YES;
            if (!_bomChecked) {
                _bomChecked = YES;
                if (_lineBuf.length >= 3) {
                    const uint8_t *lb = _lineBuf.bytes;
                    if (lb[0] == 0xEF && lb[1] == 0xBB && lb[2] == 0xBF) {
                        [_lineBuf replaceBytesInRange:NSMakeRange(0, 3) withBytes:NULL length:0];
                    }
                }
            }
            if (![self processSSELineBytes:_lineBuf.bytes length:_lineBuf.length]) return NO;
            _lineBuf.length = 0;
        } else {
            if (_lineBuf.length >= LB_AI_MAX_SSE_LINE_BYTES) {
                self.failure = LBAIOverflow;
                return NO;
            }
            [_lineBuf appendBytes:&b length:1];
        }
    }
    return !self.failure;
}

- (BOOL)appendData:(NSData *)chunk {
    if (self.failure || !chunk || chunk.length == 0) return !self.failure;
    if (self.mode == LBAIStreamModeSSE) {
        return [self feedSSEBytes:chunk.bytes length:chunk.length];
    }
    if (self.mode == LBAIStreamModeJSON) {
        if (_rawBuf.length + chunk.length > LB_AI_MAX_RAW_BYTES) {
            self.failure = LBAIOverflow;
            return NO;
        }
        [_rawBuf appendData:chunk];
        return YES;
    }
    // LBAIStreamModeAuto: buffer until first non-whitespace byte determines JSON vs SSE.
    if (_rawBuf.length + chunk.length > LB_AI_MAX_RAW_BYTES) {
        self.failure = LBAIOverflow;
        return NO;
    }
    [_rawBuf appendData:chunk];
    const uint8_t *bytes = _rawBuf.bytes;
    size_t len = _rawBuf.length;
    size_t i = 0;
    if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) i = 3;
    while (i < len && lb_ai_is_space(bytes[i])) i++;
    if (i < len) {
        if (bytes[i] == '{') {
            self.mode = LBAIStreamModeJSON;
        } else {
            self.mode = LBAIStreamModeSSE;
            NSData *pending = [_rawBuf copy];
            _rawBuf.length = 0;
            return [self feedSSEBytes:pending.bytes length:pending.length];
        }
    }
    return YES;
}

- (NSData *)finish {
    if (self.failure) return nil;
    if (self.mode == LBAIStreamModeSSE) {
        if (_lineBuf.length > 0) {
            if (!_bomChecked && _lineBuf.length >= 3) {
                const uint8_t *lb = _lineBuf.bytes;
                if (lb[0] == 0xEF && lb[1] == 0xBB && lb[2] == 0xBF) {
                    [_lineBuf replaceBytesInRange:NSMakeRange(0, 3) withBytes:NULL length:0];
                }
            }
            _bomChecked = YES;
            if (![self processSSELineBytes:_lineBuf.bytes length:_lineBuf.length]) return nil;
            _lineBuf.length = 0;
        }
        if (![self flushEvent:YES]) return nil;
        if (self.failure) return nil;
        if (!self.sawDone && !self.sawStop) {self.failure=LBAIIncomplete;return nil;}
        if (!_contentBuf.length) {self.failure=LBAIEmpty;return nil;}
        NSString *content = [[NSString alloc] initWithData:_contentBuf encoding:NSUTF8StringEncoding];
        if (!content || content.length == 0) return nil;
        return [LBAIStreamParser wrapEnvelopeContent:content];
    }
    // Legacy full JSON response.
    if (!_rawBuf.length) {self.failure=LBAIEmpty;return nil;}
    const uint8_t *bytes = _rawBuf.bytes;
    size_t len = _rawBuf.length;
    NSData *payload = _rawBuf;
    if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        payload = [NSData dataWithBytes:bytes + 3 length:len - 3];
    }
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:&err];
    if (err || ![obj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *dict = (NSDictionary *)obj;
    if (dict[@"error"] && dict[@"error"] != NSNull.null) {self.failure=LBAIProvider;return nil;}
    id choicesObj = dict[@"choices"];
    if (![choicesObj isKindOfClass:[NSArray class]]) return nil;
    NSArray *choices = (NSArray *)choicesObj;
    if (!choices.count) {self.failure=LBAIEmpty;return nil;}
    id first = choices[0];
    if (![first isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *choice = (NSDictionary *)first;
    if (![self acceptFinishReason:choice[@"finish_reason"]]) return nil;
    id msgObj = choice[@"message"];
    if (![msgObj isKindOfClass:[NSDictionary class]]) return nil;
    id contentObj = ((NSDictionary *)msgObj)[@"content"];
    if (![contentObj isKindOfClass:[NSString class]]) return nil;
    NSString *content = (NSString *)contentObj;
    if (!content.length) {self.failure=LBAIEmpty;return nil;}
    NSData *utf8 = [content dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8 || utf8.length > LB_AI_MAX_CONTENT_BYTES) {self.failure=LBAIOverflow;return nil;}
    return [LBAIStreamParser wrapEnvelopeContent:content];
}
@end

// NSURLSession and the notification callbacks all run on the main queue.
// A cancelled request must not publish progress or complete a newer request.
@interface LBAIResponse : NSObject <NSURLSessionDataDelegate>
@property (nonatomic,strong) LBAIStreamParser *parser;
@property (nonatomic,copy) BOOL (^current)(void);
@property (nonatomic,copy) void (^firstData)(void);
@property (nonatomic,copy) void (^progress)(NSString *);
@property (nonatomic,copy) void (^finish)(NSData *, NSUInteger);
@property (nonatomic) NSInteger httpStatus;
@property (nonatomic) BOOL success, completed, scheduled;
@property (nonatomic) NSTimeInterval lastNotify;
@property (nonatomic,copy) NSString *lastText;
@end

@implementation LBAIResponse
- (instancetype)init {
    if ((self=[super init])) _parser=[LBAIStreamParser new];
    return self;
}
- (void)emitProgress {
    self.scheduled=NO;
    if (self.completed || !self.current() || !self.success) return;
    NSString *text=self.parser.progressText;
    // A JSON opener alone must not delay the first visible text.
    if (!text.length && self.parser.contentLength<128) return;
    self.lastNotify=NSProcessInfo.processInfo.systemUptime;
    if (!text.length || [text isEqualToString:self.lastText]) return;
    self.lastText=text;
    self.progress(text);
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)req completionHandler:(void (^)(NSURLRequest *))complete {
    complete(nil);
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)r completionHandler:(void (^)(NSURLSessionResponseDisposition))complete {
    self.httpStatus=[r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
    self.success=self.current() && self.httpStatus==200;
    if (self.success) [self.parser configureWithContentType:r.MIMEType];
    complete(self.success ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)chunk {
    if (self.completed || !self.current() || !self.success) return;
    if (![self.parser appendData:chunk]) {
        self.success=NO;
        [task cancel];
        return;
    }
    // A structured response can be active long before any displayable text.
    // Report receipt once, without forwarding the bytes or the reasoning.
    if (chunk.length && self.firstData) {
        self.firstData();
        self.firstData=nil;
    }
    if (!self.parser.progressDirty || self.scheduled) return;
    NSTimeInterval delay=self.lastNotify+LB_AI_PROGRESS_THROTTLE_SEC-NSProcessInfo.processInfo.systemUptime;
    if (delay<=0) { [self emitProgress]; return; }
    self.scheduled=YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        [self emitProgress];
    });
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    self.completed=YES;
    [s finishTasksAndInvalidate];
    if (!self.current()) return;
    NSData *result=self.success && !error ? [self.parser finish] : nil;
    // Rejecting a response or stopping the parser cancels the URL task.
    // Preserve the original failure instead of reporting that cancellation.
    NSUInteger code=LBAIOK;
    if (self.httpStatus && self.httpStatus!=200) code=self.httpStatus;
    else if (self.parser.failure) code=self.parser.failure;
    else if (error) {
        code=LBAINetwork;
        if ([error.domain isEqualToString:NSURLErrorDomain]) {
            switch (error.code) {
                case NSURLErrorTimedOut: code=LBAITimeout; break;
                case NSURLErrorCannotFindHost:
                case NSURLErrorCannotConnectToHost: code=LBAIConnection; break;
                case NSURLErrorNetworkConnectionLost: if (self.success) code=LBAIIncomplete; break;
            }
        }
    } else if (!result) code=LBAIInvalid;
    self.finish(result,code);
}
@end
