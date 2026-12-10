#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <chrono>
#include <iostream>
#include <vector>
#include <string>
#include <iomanip>
#include <sstream>
#include <atomic>
#include <charconv>

@interface LabDelegate : NSObject <NSURLSessionTaskDelegate>
@end
@implementation LabDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
    for (NSURLSessionTaskTransactionMetrics *m in metrics.transactionMetrics) {
        NSLog(@"task=%lu negotiated=%@ reused=%d sent=%lld received=%lld remote=%@",
              (unsigned long)task.taskIdentifier, m.networkProtocolName,
              m.isReusedConnection, m.countOfRequestBodyBytesSent,
              m.countOfResponseBodyBytesReceived, m.remoteAddress);
    }
}
@end

static NSString *digest(NSData *data) {
    unsigned char result[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, static_cast<CC_LONG>(data.length), result);
    NSMutableString *value = [NSMutableString string];
    for (unsigned char byte : result) [value appendFormat:@"%02x", byte];
    return value;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            std::cerr << "Usage: LabRunner <url> [--h3|--h2] [--size N] [--rounds N] [--seq]\n";
            return 2;
        }
        NSURL *endpoint = [NSURL URLWithString:[NSString stringWithUTF8String:argv[1]]];
        if (![endpoint.scheme isEqualToString:@"https"] || !endpoint.host.length) {
            std::cerr << "An HTTPS lab endpoint is required.\n";
            return 2;
        }
        bool preferH3 = false;
        size_t testSize = 13396;
        int rounds = 3;
        bool sequential = false;

        for (int i = 2; i < argc; ++i) {
            std::string arg = argv[i];
            if (arg == "--h3") {
                preferH3 = true;
            } else if (arg == "--h2") {
                preferH3 = false;
            } else if (arg == "--seq") {
                sequential = true;
            } else if (arg == "--size" && i + 1 < argc) {
                testSize = std::stoull(argv[++i]);
            } else if (arg == "--rounds" && i + 1 < argc) {
                rounds = std::stoi(argv[++i]);
            } else {
                std::cerr << "Unknown arg: " << arg << "\n";
                return 2;
            }
        }

        LabDelegate *delegate = [LabDelegate new];
        std::atomic<int> failures{0};
        std::atomic<int> completed{0};
        for (int round = 0; round < rounds; ++round) {
            NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
            config.timeoutIntervalForRequest = 15;
            config.timeoutIntervalForResource = 25;
            config.URLCache = nil;
            NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
            auto batch = [&](const std::vector<size_t>& sizes) {
                dispatch_group_t group = dispatch_group_create();
                for (size_t size : sizes) {
                    NSMutableData *body = [NSMutableData dataWithLength:size];
                    memset(body.mutableBytes, 'A', size);
                    NSString *expected = digest(body);
                    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint];
                    request.HTTPMethod = @"POST";
                    request.assumesHTTP3Capable = preferH3;
                    [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
                    dispatch_group_enter(group);
                    const auto start = std::chrono::steady_clock::now();
                    auto *failureCount = &failures;
                    auto *completedCount = &completed;
                    NSURLSessionUploadTask *task = [session uploadTaskWithRequest:request fromData:body
                        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                            NSDictionary *reply = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                            bool ok = !error && http.statusCode == 200 && [reply[@"bytes"] unsignedLongLongValue] == size
                                      && [reply[@"sha256"] isEqualToString:expected];
                            auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                std::chrono::steady_clock::now() - start).count();
                            NSLog(@"round=%d bytes=%zu verified=%d status=%ld server=%@ elapsed_ms=%lld error=%@/%ld",
                                  round + 1, size, ok, (long)http.statusCode,
                                  [http valueForHTTPHeaderField:@"X-Lab-Protocol"],
                                  (long long)ms, error.domain, (long)error.code);
                            if (!ok) ++*failureCount;
                            ++*completedCount;
                            dispatch_group_leave(group);
                        }];
                    [task resume];
                }
                dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            };
            if (sequential) {
                batch({1454});
                batch({testSize});
                batch({1470});
            } else {
                batch({1454});
                batch({512, 1470, 4096, testSize});
                batch({1470});
            }
            [session finishTasksAndInvalidate];
        }
        std::cout << "completed=" << completed.load() << " failures=" << failures.load() << std::endl;
        return failures.load() ? 1 : 0;
    }
}
