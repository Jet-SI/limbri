// Offline chunked tests for Limbri's AI streaming network layer (SSE + legacy JSON + progress extractor).
#import "../src/macos/ai_stream.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
static NSData *utf8Data(NSString *s) {
    return [s dataUsingEncoding:NSUTF8StringEncoding];
}

static NSDictionary *parseJSON(NSData *d) {
    if (!d) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static NSString *envelopeContent(NSData *d) {
    NSDictionary *dict = parseJSON(d);
    if (!dict) return nil;
    NSArray *choices = dict[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] || choices.count == 0) return nil;
    NSDictionary *msg = choices[0][@"message"];
    if (![msg isKindOfClass:[NSDictionary class]]) return nil;
    return [msg[@"content"] isKindOfClass:[NSString class]] ? msg[@"content"] : nil;
}

static void assertNoJSONLeak(NSString *p) {
    assert(![p containsString:@"{\"answer\""]);
    assert(![p containsString:@"\"refs\""]);
    assert(![p containsString:@"\"suggestions\""]);
    assert(![p containsString:@"\"children\""]);
    assert(![p containsString:@"\"reasoning\""]);
    assert(![p containsString:@"\\u"]);
}

static void testDiscussionByteByByteSplitUTF8AndCRLF(void) {
    NSString *innerJSON = @"{\"answer\":\"已有打包与更新说明，\\n建议补充\\\"回滚演练\\\"\\\\\\u4e2d\\u6587\\uD83D\\uDE00\",\"refs\":[1,2],\"suggestions\":[{\"title\":\"回滚演练\",\"children\":[]}]}";
    // Break innerJSON across multiple SSE frames with CRLF, keep-alive comment, and [DONE].
    NSMutableString *wire = [NSMutableString stringWithString:@": keep-alive\r\n\r\n"];
    NSUInteger step = 7;
    for (NSUInteger pos = 0; pos < innerJSON.length; pos += step) {
        NSUInteger len = MIN(step, innerJSON.length - pos);
        NSString *piece = [innerJSON substringWithRange:NSMakeRange(pos, len)];
        NSData *ev = [NSJSONSerialization dataWithJSONObject:@{
            @"choices": @[@{@"delta": @{@"content": piece}, @"finish_reason": [NSNull null]}]
        } options:0 error:NULL];
        NSString *evStr = [[NSString alloc] initWithData:ev encoding:NSUTF8StringEncoding];
        [wire appendFormat:@"data: %@\r\n\r\n", evStr];
    }
    [wire appendString:@"data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\r\n\r\n"];
    [wire appendString:@"data: [DONE]\r\n\r\n"];

    NSData *raw = utf8Data(wire);
    LBAIStreamParser *parser = [LBAIStreamParser new];
    [parser configureWithContentType:@"text/event-stream; charset=utf-8"];

    // Feed 1 byte at a time to stress split UTF-8, split \r|\n, and split JSON escapes / surrogates!
    BOOL sawPartialAnswer = NO;
    int progressUpdates = 0;
    NSString *lastProgress = @"";
    const uint8_t *bytes = raw.bytes;
    for (size_t i = 0; i < raw.length; i++) {
        NSData *one = [NSData dataWithBytes:bytes + i length:1];
        assert([parser appendData:one]);
        if (parser.progressDirty) {
            progressUpdates++;
            assertNoJSONLeak(parser.progressText);
            // Must never leak suggestion title into discussion answer progress.
            assert(![parser.progressText hasSuffix:@"回滚演练"]);
            if ([parser.progressText isEqualToString:@"已有打"]) sawPartialAnswer = YES;
            // Monotonic growth (never regresses to shorter or raw escape text).
            assert(parser.progressText.length >= lastProgress.length);
            lastProgress = parser.progressText;
        }
    }
    assert(sawPartialAnswer && progressUpdates >= 4);
    NSString *expectedAnswer = @"已有打包与更新说明，\n建议补充\"回滚演练\"\\中文😀";
    assert([parser.progressText isEqualToString:expectedAnswer]);

    // Direct partial-escape & split-UTF8 safety checks on lb_ai_extract_progress:
    const char *rawPartialEsc = "{\"answer\":\"你好\\u4e";
    assert([lb_ai_extract_progress((const uint8_t *)rawPartialEsc, strlen(rawPartialEsc)) isEqualToString:@"你好"]);
    const char *rawPartialSurr = "{\"answer\":\"笑\\uD83D\\uDE";
    assert([lb_ai_extract_progress((const uint8_t *)rawPartialSurr, strlen(rawPartialSurr)) isEqualToString:@"笑"]);
    const char *rawTrailingSlash = "{\"answer\":\"行\\";
    assert([lb_ai_extract_progress((const uint8_t *)rawTrailingSlash, strlen(rawTrailingSlash)) isEqualToString:@"行"]);
    const uint8_t splitUTF8[] = {'{','"','a','n','s','w','e','r','"',':','"','A',0xE4,0xB8}; // First 2 bytes of '中'
    assert([lb_ai_extract_progress(splitUTF8, sizeof(splitUTF8)) isEqualToString:@"A"]);
    const char *notJSON = "plain text not json";
    assert([lb_ai_extract_progress((const uint8_t *)notJSON, strlen(notJSON)) isEqualToString:@""]);

    NSData *finalData = [parser finish];
    assert(finalData != nil);
    NSString *content = envelopeContent(finalData);
    assert([content isEqualToString:innerJSON]);
}

static void testDiscussionReorderedKeysNeverFlashSuggestions(void) {
    LBAIStreamParser *parser = [LBAIStreamParser new];
    [parser configureWithContentType:@"text/event-stream"];
    NSArray<NSString *> *deltas = @[
        @"{\"refs\":[1],\"suggestions\":[{\"title\":\"不应泄露的建议\",\"children\":[]}],",
        @"\"answer\":\"后置回答",
        @"完成\"}"
    ];
    for (NSUInteger i = 0; i < deltas.count; i++) {
        NSData *ev = [NSJSONSerialization dataWithJSONObject:@{@"choices": @[@{@"delta": @{@"content": deltas[i]}}]} options:0 error:NULL];
        NSString *line = [NSString stringWithFormat:@"data: %@\n\n", [[NSString alloc] initWithData:ev encoding:NSUTF8StringEncoding]];
        assert([parser appendData:utf8Data(line)]);
        if (i == 0) {
            assert(parser.progressText.length == 0);
        } else if (i == 1) {
            assert([parser.progressText isEqualToString:@"后置回答"]);
        } else {
            assert([parser.progressText isEqualToString:@"后置回答完成"]);
        }
    }
    assert([parser appendData:utf8Data(@"data: [DONE]\n\n")]);
    assert([parser finish] != nil);
}

static void testExpandTitlesMultilineSSEAndCompactFrames(void) {
    LBAIStreamParser *parser = [LBAIStreamParser new];
    [parser configureWithContentType:@"text/plain"]; // Tests Auto-detection of SSE.

    // Multi-line data: event (JSON object split across two data: lines).
    NSString *part1 = @"data: {\"choices\":[{\"delta\":\n"
                      @"data: {\"content\":\"{\\\"title\\\":\\\"发布计划\\\",\\\"children\\\":[{\\\"title\\\":\\\"阶段一：\\\\\\\"打包\\\\\\\"\\\"\"}}]}\n\n";
    assert([parser appendData:utf8Data(part1)]);
    assert([parser.progressText isEqualToString:@"发布计划\n阶段一：\"打包\""]);
    assertNoJSONLeak(parser.progressText);

    // Compact proxy SSE without blank lines between events, plus normal finish_reason:"stop" (no [DONE]).
    NSString *part2 = @"data: {\"choices\":[{\"delta\":{\"content\":\",\\\"children\\\":[{\\\"title\\\":\\\"签名校验\\\",\\\"children\\\":[]}]},{\\\"title\\\":\\\"阶段\"}}]}\n"
                      @"data: {\"choices\":[{\"delta\":{\"content\":\"二\\\",\\\"children\\\":[]}]}\"},\"finish_reason\":\"stop\"}]}\n";
    assert([parser appendData:utf8Data(part2)]);
    assert([parser.progressText isEqualToString:@"发布计划\n阶段一：\"打包\"\n签名校验\n阶段二"]);

    NSData *finalData = [parser finish];
    assert(finalData != nil);
    NSString *content = envelopeContent(finalData);
    NSDictionary *tree = parseJSON(utf8Data(content));
    assert([tree[@"title"] isEqualToString:@"发布计划"]);
    assert([tree[@"children"] count] == 2);
}

static void testIgnoreReasoningInSSEAndLegacyJSON(void) {
    // 1. SSE with reasoning_content, reasoning, thinking fields.
    LBAIStreamParser *sse = [LBAIStreamParser new];
    [sse configureWithContentType:@"text/event-stream"];
    NSString *wire =
        @"data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"SECRET_CHAIN_OF_THOUGHT\",\"reasoning\":\"SECRET_2\",\"thinking\":\"SECRET_3\"}}]}\n\n"
        @"data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"MORE_SECRET\",\"content\":\"{\\\"answer\\\":\\\"可见回答\\\"}\"}}]}\n\n"
        @"data: [DONE]\n\n";
    assert([sse appendData:utf8Data(wire)]);
    assert([sse.progressText isEqualToString:@"可见回答"]);
    assert(![sse.progressText containsString:@"SECRET"]);
    NSData *finalSSE = [sse finish];
    assert(finalSSE != nil);
    NSString *sseStr = [[NSString alloc] initWithData:finalSSE encoding:NSUTF8StringEncoding];
    assert(![sseStr containsString:@"SECRET"]);
    assert([envelopeContent(finalSSE) isEqualToString:@"{\"answer\":\"可见回答\"}"]);

    // 2. Legacy full JSON with reasoning_content, fed in 3-byte split chunks.
    LBAIStreamParser *legacy = [LBAIStreamParser new];
    [legacy configureWithContentType:@"application/json"];
    NSString *jsonBody = @"{\"choices\":[{\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"HIDDEN_REASON\",\"content\":\"{\\\"title\\\":\\\"旧接口导图\\\",\\\"children\\\":[]}\"},\"finish_reason\":\"stop\"}]}";
    NSData *raw = utf8Data(jsonBody);
    for (size_t i = 0; i < raw.length; i += 3) {
        size_t n = MIN((size_t)3, raw.length - i);
        assert([legacy appendData:[NSData dataWithBytes:(const uint8_t *)raw.bytes + i length:n]]);
    }
    NSData *finalLegacy = [legacy finish];
    assert(finalLegacy != nil);
    NSString *legacyStr = [[NSString alloc] initWithData:finalLegacy encoding:NSUTF8StringEncoding];
    assert(![legacyStr containsString:@"HIDDEN_REASON"]);
    assert([envelopeContent(finalLegacy) isEqualToString:@"{\"title\":\"旧接口导图\",\"children\":[]}"]);
}

static void testTruncationErrorsAndLimitsRejected(void) {
    // 1. Mid-stream EOF without [DONE] and without finish_reason:"stop".
    LBAIStreamParser *trunc = [LBAIStreamParser new];
    [trunc configureWithContentType:@"text/event-stream"];
    assert([trunc appendData:utf8Data(@"data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"answer\\\":\\\"半截\"}}]}\n\n")]);
    assert([trunc.progressText isEqualToString:@"半截"]);
    assert([trunc finish] == nil && trunc.failure==LBAIIncomplete);

    // 2. finish_reason:"length" followed by [DONE] must be rejected!
    LBAIStreamParser *lenCut = [LBAIStreamParser new];
    [lenCut configureWithContentType:@"text/event-stream"];
    assert(![lenCut appendData:utf8Data(
        @"data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"answer\\\":\\\"被截断\\\"}\"},\"finish_reason\":\"length\"}]}\n\n"
        @"data: [DONE]\n\n")]);
    assert(lenCut.failure==LBAILength);
    assert([lenCut finish] == nil);

    // 3. finish_reason:"content_filter" rejected.
    LBAIStreamParser *filtered = [LBAIStreamParser new];
    [filtered configureWithContentType:@"text/event-stream"];
    assert(![filtered appendData:utf8Data(@"data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n\n")]);
    assert([filtered finish] == nil && filtered.failure==LBAIFiltered);

    // 4. SSE error event / JSON error field rejected.
    LBAIStreamParser *errEv = [LBAIStreamParser new];
    [errEv configureWithContentType:@"text/event-stream"];
    assert(![errEv appendData:utf8Data(@"event: error\ndata: {\"error\":{\"message\":\"rate_limit\"}}\n\n")]);
    assert([errEv finish] == nil && errEv.failure==LBAIProvider);

    LBAIStreamParser *afterEnd=[LBAIStreamParser new];
    assert(![afterEnd appendData:utf8Data(@"data: [DONE]\n\ndata: {\"choices\":[]}\n\n")]);
    assert([afterEnd finish]==nil);

    // 5. Legacy JSON with finish_reason:"length" rejected.
    LBAIStreamParser *legacyTrunc = [LBAIStreamParser new];
    [legacyTrunc configureWithContentType:@"application/json"];
    assert([legacyTrunc appendData:utf8Data(@"{\"choices\":[{\"message\":{\"content\":\"{\\\"answer\\\":\\\"cut\\\"}\"},\"finish_reason\":\"length\"}]}")]);
    assert([legacyTrunc finish] == nil && legacyTrunc.failure==LBAILength);

    // 6. Malformed SSE JSON event rejected.
    LBAIStreamParser *badJSON = [LBAIStreamParser new];
    [badJSON configureWithContentType:@"text/event-stream"];
    assert(![badJSON appendData:utf8Data(@"data: {not valid json\n\n")]);
    assert([badJSON finish] == nil && badJSON.failure==LBAIInvalid);

    // 7. Content buffer overflow (> 65536 bytes) rejected.
    LBAIStreamParser *over = [LBAIStreamParser new];
    [over configureWithContentType:@"text/event-stream"];
    NSMutableString *chunkStr = [NSMutableString stringWithCapacity:4096];
    for (int i = 0; i < 4096; i++) [chunkStr appendString:@"a"];
    NSData *ev = [NSJSONSerialization dataWithJSONObject:@{@"choices": @[@{@"delta": @{@"content": chunkStr}}]} options:0 error:NULL];
    NSData *frame = utf8Data([NSString stringWithFormat:@"data: %@\n\n", [[NSString alloc] initWithData:ev encoding:NSUTF8StringEncoding]]);
    BOOL failedOnLimit = NO;
    for (int i = 0; i < 20; i++) {
        if (![over appendData:frame]) { failedOnLimit = YES; break; }
    }
    assert(failedOnLimit && over.failure==LBAIOverflow && [over finish] == nil);

    // 8. More than 1 MiB of reasoning frames can precede a tiny valid reply.
    LBAIStreamParser *wireOver = [LBAIStreamParser new];
    [wireOver configureWithContentType:@"text/event-stream"];
    NSData *rEv = [NSJSONSerialization dataWithJSONObject:@{@"choices": @[@{@"delta": @{@"reasoning_content": chunkStr}}]} options:0 error:NULL];
    NSData *rFrame = utf8Data([NSString stringWithFormat:@"data: %@\n\n", [[NSString alloc] initWithData:rEv encoding:NSUTF8StringEncoding]]);
    LBAIStreamParser *slow=[LBAIStreamParser new];
    [slow configureWithContentType:@"text/event-stream"];
    for (int i=0; i<300; i++) assert([slow appendData:rFrame]);
    assert(!slow.progressText.length && !slow.contentLength);
    assert([slow appendData:utf8Data(@"data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n")]);
    assert([envelopeContent([slow finish]) isEqualToString:@"ok"]);

    // 9. Still reject a flood at the wire limit, even with no visible text.
    for (size_t i=0; i<LB_AI_MAX_SSE_WIRE_BYTES/rFrame.length; i++) assert([wireOver appendData:rFrame]);
    assert(![wireOver appendData:rFrame]);
    assert(wireOver.failure==LBAIOverflow && !wireOver.progressText.length && [wireOver finish]==nil);
}

// Feed NSURLSession's real delegate directly. A TCP socket can coalesce all
// the writes, so it cannot reliably test time-based throttling in CI.
static NSData *frame(NSString *piece) {
    NSDictionary *obj=@{@"choices": @[@{@"delta": @{@"content": piece}}]};
    NSData *json=[NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL];
    NSMutableData *wire=[utf8Data(@"data: ") mutableCopy];
    [wire appendData:json];
    [wire appendData:utf8Data(@"\n\n")];
    return wire;
}

static void testDelegate(void) {
    NSURL *url=[NSURL URLWithString:@"http://127.0.0.1/"];
    NSURLSession *session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    NSURLSessionDataTask *task=[session dataTaskWithURL:url]; // Never resumed.
    NSHTTPURLResponse *ok=[[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1"
                                                  headerFields:@{@"Content-Type":@"text/event-stream"}];
    LBAIResponse *delegate=[LBAIResponse new];
    __block BOOL active=YES, rejected=NO, accepted=NO;
    __block NSUInteger starts=0;
    NSMutableArray *changes=[NSMutableArray array];
    delegate.current=^BOOL{ return active; };
    delegate.firstData=^{starts++;};
    delegate.progress=^(NSString *text){ [changes addObject:text]; };
    delegate.finish=^(NSData *data,NSUInteger code){ assert(false); }; // Cancelled before completion.
    [delegate URLSession:session task:task willPerformHTTPRedirection:ok newRequest:[NSURLRequest requestWithURL:url]
                    completionHandler:^(NSURLRequest *request){ rejected=(request==nil); }];
    [delegate URLSession:session dataTask:task didReceiveResponse:ok completionHandler:^(NSURLSessionResponseDisposition result){
        accepted=(result==NSURLSessionResponseAllow);
    }];
    assert(accepted && rejected);
    [delegate URLSession:session dataTask:task didReceiveData:[NSData data]];
    assert(starts==0);
    [delegate URLSession:session dataTask:task didReceiveData:utf8Data(@"data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"PRIVATE\"}}]}\n\n")];
    assert(starts==1 && changes.count==0);
    [delegate URLSession:session dataTask:task didReceiveData:frame(@"{\"answer\":\"第")];
    assert(changes.count==1 && [changes.firstObject isEqualToString:@"第"]);
    NSArray *burst=@[frame(@"一"),frame(@"批"),frame(@"内容")];
    delegate.lastNotify=NSProcessInfo.processInfo.systemUptime;
    for (NSData *chunk in burst) [delegate URLSession:session dataTask:task didReceiveData:chunk];
    assert(changes.count==1 && delegate.scheduled);
    NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:2.0];
    while (delegate.scheduled && deadline.timeIntervalSinceNow>0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    assert(changes.count==2 && [changes.lastObject isEqualToString:@"第一批内容"]);
    delegate.lastNotify=NSProcessInfo.processInfo.systemUptime;
    [delegate URLSession:session dataTask:task didReceiveData:frame(@"迟到")];
    assert(delegate.scheduled);
    active=NO;
    [delegate URLSession:session dataTask:task didReceiveData:frame(@"\"}")];
    [delegate URLSession:session dataTask:task didReceiveData:utf8Data(@"data: [DONE]\n\n")];
    [delegate URLSession:session task:task didCompleteWithError:nil];
    [delegate emitProgress];
    assert(delegate.completed && changes.count==2 && starts==1);
    [task cancel];
}

// The parser and HTTP response delegate cancel the task on rejection.
// A resulting NSURLErrorCancelled must not mask the original cause.
static void testCompletion(NSInteger status, NSString *body, NSInteger transport, NSUInteger expected) {
    NSURL *url=[NSURL URLWithString:@"http://127.0.0.1/"];
    NSURLSession *session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    NSURLSessionDataTask *task=[session dataTaskWithURL:url]; // Never resumed.
    LBAIResponse *delegate=[LBAIResponse new];
    __block NSUInteger calls=0;
    delegate.current=^BOOL{ return YES; };
    delegate.progress=^(NSString *text){};
    delegate.finish=^(NSData *data,NSUInteger code){
        calls++;
        assert(code==expected);
        if (expected) assert(data==nil);
        else assert([envelopeContent(data) isEqualToString:@"ok"]);
    };
    if (status) {
        NSHTTPURLResponse *response=[[NSHTTPURLResponse alloc] initWithURL:url
            statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type":@"text/event-stream"}];
        [delegate URLSession:session dataTask:task didReceiveResponse:response completionHandler:^(NSURLSessionResponseDisposition disposition){
            assert(disposition==(status==200 ? NSURLSessionResponseAllow : NSURLSessionResponseCancel));
        }];
    }
    if (body) [delegate URLSession:session dataTask:task didReceiveData:utf8Data(body)];
    NSError *error=transport ? [NSError errorWithDomain:NSURLErrorDomain code:transport userInfo:nil] : nil;
    [delegate URLSession:session task:task didCompleteWithError:error];
    [task cancel];
    assert(calls==1);
}

int main(void) {
    @autoreleasepool {
        testDiscussionByteByByteSplitUTF8AndCRLF();
        testDiscussionReorderedKeysNeverFlashSuggestions();
        testExpandTitlesMultilineSSEAndCompactFrames();
        testIgnoreReasoningInSSEAndLegacyJSON();
        testTruncationErrorsAndLimitsRejected();
        testDelegate();
        testCompletion(0,nil,NSURLErrorCannotConnectToHost,LBAIConnection);
        testCompletion(0,nil,NSURLErrorNotConnectedToInternet,LBAINetwork);
        testCompletion(429,nil,NSURLErrorCancelled,429);
        testCompletion(503,nil,NSURLErrorCancelled,503);
        testCompletion(200,@"data: {\"error\":{\"message\":\"PRIVATE\"}}\n\n",NSURLErrorCancelled,LBAIProvider);
        testCompletion(200,@"data: [DONE]\n\n",0,LBAIEmpty);
        NSString *text=@"data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n";
        testCompletion(200,text,NSURLErrorTimedOut,LBAITimeout);
        testCompletion(200,text,NSURLErrorNetworkConnectionLost,LBAIIncomplete);
        testCompletion(200,text,0,LBAIIncomplete);
        testCompletion(200,[text stringByAppendingString:@"data: [DONE]\n\n"],0,LBAIOK);
        puts("OK  AI streaming SSE, legacy JSON, UTF-8/escape progress, limits, throttle, redirect, cancellation and failure reasons");
    }
    return 0;
}
