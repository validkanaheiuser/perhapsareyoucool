#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <fcntl.h>
#import <pthread.h>

static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_log_fd = -1;

static void net_log(NSString *kind, NSDictionary *data) {
    if (!kind) return;
    @try {
        NSDictionary *entry = @{
            @"kind": kind,
            @"ts": @((long long)([[NSDate date] timeIntervalSince1970] * 1000.0)),
            @"data": data ?: @{}
        };
        if (![NSJSONSerialization isValidJSONObject:entry]) return;
        NSError *err = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:entry options:0 error:&err];
        if (!json) return;

        pthread_mutex_lock(&g_log_lock);
        if (g_log_fd < 0) {
            NSString *p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wmnetlog.jsonl"];
            g_log_fd = open(p.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0644);
        }
        if (g_log_fd >= 0) {
            write(g_log_fd, json.bytes, json.length);
            write(g_log_fd, "\n", 1);
        }
        pthread_mutex_unlock(&g_log_lock);
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static bool is_static_media_url(NSString *url) {
    if (!url.length) return true;
    NSString *low = url.lowercaseString;
    if ([low containsString:@"walmartimages.com"] &&
        ([low containsString:@".png"] || [low containsString:@".jpg"] ||
         [low containsString:@".jpeg"] || [low containsString:@".webp"] ||
         [low containsString:@".gif"])) {
        return true;
    }
    return false;
}

static NSDictionary *sanitize_headers(NSDictionary *hdrs) {
    if (![hdrs isKindOfClass:[NSDictionary class]]) return @{};
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:hdrs.count];
    [hdrs enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
        NSString *ks = [k isKindOfClass:[NSString class]] ? k : [k description];
        NSString *vs = [v isKindOfClass:[NSString class]] ? v : [v description];
        if (ks && vs) out[ks] = vs;
    }];
    return out;
}

static NSString *cookies_for_url(NSURL *url) {
    if (!url) return @"";
    @try {
        NSArray<NSHTTPCookie *> *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:url];
        if (!cookies.count) return @"";
        NSMutableArray *parts = [NSMutableArray arrayWithCapacity:cookies.count];
        for (NSHTTPCookie *c in cookies) {
            if (c.name.length) {
                [parts addObject:[NSString stringWithFormat:@"%@=%@", c.name, c.value ?: @""]];
            }
        }
        return [parts componentsJoinedByString:@"; "];
    } @catch (NSException *ex) {
        return @"";
    }
}

static NSString *encode_body(NSData *data, NSUInteger maxBytes) {
    if (!data || data.length == 0) return @"";
    NSUInteger cap = data.length > maxBytes ? maxBytes : data.length;
    NSString *s = [[NSString alloc] initWithBytes:data.bytes length:cap encoding:NSUTF8StringEncoding];
    if (s) return s;
    return [NSString stringWithFormat:@"<binary len=%lu>", (unsigned long)data.length];
}

static void log_url_request(NSString *selName, NSURLRequest *req, NSData *extraBody) {
    if (!req || !req.URL) return;
    NSString *url = req.URL.absoluteString ?: @"";
    if (is_static_media_url(url)) return;

    NSData *body = extraBody ?: req.HTTPBody;
    net_log(@"net_req", @{
        @"sel": selName ?: @"",
        @"method": req.HTTPMethod ?: @"GET",
        @"url": url,
        @"headers": sanitize_headers(req.allHTTPHeaderFields),
        @"cookies": cookies_for_url(req.URL),
        @"body_len": @(body.length),
        @"body": encode_body(body, 262144)
    });
}

static void log_url_response(NSString *url, NSURLResponse *resp, NSData *data, NSError *err) {
    if (!url.length || is_static_media_url(url)) return;
    NSInteger status = 0;
    NSDictionary *hdrs = @{};
    if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
        status = hr.statusCode;
        hdrs = sanitize_headers(hr.allHeaderFields);
    }
    net_log(@"net_resp", @{
        @"url": url,
        @"status": @(status),
        @"error": err ? (err.localizedDescription ?: @"err") : @"",
        @"headers": hdrs,
        @"body_len": @(data.length),
        @"body": encode_body(data, 262144)
    });
}

typedef void (^NSDataTaskCH)(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error);
typedef void (^NSDownloadTaskCH)(NSURL * _Nullable location, NSURLResponse * _Nullable response, NSError * _Nullable error);

static id (*orig_dataTask)(id, SEL, NSURLRequest *) = NULL;
static id hook_dataTask(id self, SEL _cmd, NSURLRequest *req) {
    log_url_request(@"dataTaskWithRequest:", req, nil);
    return orig_dataTask(self, _cmd, req);
}

static id (*orig_dataTaskURL)(id, SEL, NSURL *) = NULL;
static id hook_dataTaskURL(id self, SEL _cmd, NSURL *url) {
    if (url) log_url_request(@"dataTaskWithURL:", [NSURLRequest requestWithURL:url], nil);
    return orig_dataTaskURL(self, _cmd, url);
}

static id (*orig_dataTaskCH)(id, SEL, NSURLRequest *, id) = NULL;
static id hook_dataTaskCH(id self, SEL _cmd, NSURLRequest *req, id ch) {
    log_url_request(@"dataTaskWithRequest:completionHandler:", req, nil);
    if (!ch || !req.URL || is_static_media_url(req.URL.absoluteString)) {
        return orig_dataTaskCH(self, _cmd, req, ch);
    }
    NSString *u = [req.URL.absoluteString copy];
    NSDataTaskCH origBlock = [ch copy];
    NSDataTaskCH wrapped = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        log_url_response(u, resp, data, err);
        origBlock(data, resp, err);
    };
    return orig_dataTaskCH(self, _cmd, req, wrapped);
}

static id (*orig_uploadData)(id, SEL, NSURLRequest *, NSData *) = NULL;
static id hook_uploadData(id self, SEL _cmd, NSURLRequest *req, NSData *data) {
    log_url_request(@"uploadTaskWithRequest:fromData:", req, data);
    return orig_uploadData(self, _cmd, req, data);
}

static id (*orig_uploadDataCH)(id, SEL, NSURLRequest *, NSData *, id) = NULL;
static id hook_uploadDataCH(id self, SEL _cmd, NSURLRequest *req, NSData *data, id ch) {
    log_url_request(@"uploadTaskWithRequest:fromData:completionHandler:", req, data);
    if (!ch || !req.URL || is_static_media_url(req.URL.absoluteString)) {
        return orig_uploadDataCH(self, _cmd, req, data, ch);
    }
    NSString *u = [req.URL.absoluteString copy];
    NSDataTaskCH origBlock = [ch copy];
    NSDataTaskCH wrapped = ^(NSData *rdata, NSURLResponse *resp, NSError *err) {
        log_url_response(u, resp, rdata, err);
        origBlock(rdata, resp, err);
    };
    return orig_uploadDataCH(self, _cmd, req, data, wrapped);
}

static id (*orig_dlTask)(id, SEL, NSURLRequest *) = NULL;
static id hook_dlTask(id self, SEL _cmd, NSURLRequest *req) {
    log_url_request(@"downloadTaskWithRequest:", req, nil);
    return orig_dlTask(self, _cmd, req);
}

static id (*orig_dlTaskCH)(id, SEL, NSURLRequest *, id) = NULL;
static id hook_dlTaskCH(id self, SEL _cmd, NSURLRequest *req, id ch) {
    log_url_request(@"downloadTaskWithRequest:completionHandler:", req, nil);
    if (!ch || !req.URL || is_static_media_url(req.URL.absoluteString)) {
        return orig_dlTaskCH(self, _cmd, req, ch);
    }
    NSString *u = [req.URL.absoluteString copy];
    NSDownloadTaskCH origBlock = [ch copy];
    NSDownloadTaskCH wrapped = ^(NSURL *loc, NSURLResponse *resp, NSError *err) {
        log_url_response(u, resp, nil, err);
        origBlock(loc, resp, err);
    };
    return orig_dlTaskCH(self, _cmd, req, wrapped);
}

static id (*orig_wk_load)(id, SEL, NSURLRequest *) = NULL;
static id hook_wk_load(id self, SEL _cmd, NSURLRequest *req) {
    NSString *ua = @"";
    @try { ua = [self valueForKey:@"customUserAgent"] ?: @""; } @catch (NSException *e) {}
    net_log(@"wk_load", @{
        @"url": req.URL.absoluteString ?: @"",
        @"headers": sanitize_headers(req.allHTTPHeaderFields),
        @"customUA": ua
    });
    return orig_wk_load(self, _cmd, req);
}

__attribute__((constructor))
static void wmnetlog_init(void) {
    net_log(@"init", @{@"pid": @(getpid()), @"tmp": NSTemporaryDirectory() ?: @""});

    Class sessCls = objc_getClass("NSURLSession");
    if (sessCls) {
        Method m1 = class_getInstanceMethod(sessCls, @selector(dataTaskWithRequest:));
        if (m1) orig_dataTask = (id (*)(id, SEL, NSURLRequest *))method_setImplementation(m1, (IMP)hook_dataTask);
        Method m1u = class_getInstanceMethod(sessCls, @selector(dataTaskWithURL:));
        if (m1u) orig_dataTaskURL = (id (*)(id, SEL, NSURL *))method_setImplementation(m1u, (IMP)hook_dataTaskURL);
        Method m2 = class_getInstanceMethod(sessCls, @selector(dataTaskWithRequest:completionHandler:));
        if (m2) orig_dataTaskCH = (id (*)(id, SEL, NSURLRequest *, id))method_setImplementation(m2, (IMP)hook_dataTaskCH);
        Method m3 = class_getInstanceMethod(sessCls, @selector(uploadTaskWithRequest:fromData:));
        if (m3) orig_uploadData = (id (*)(id, SEL, NSURLRequest *, NSData *))method_setImplementation(m3, (IMP)hook_uploadData);
        Method m4 = class_getInstanceMethod(sessCls, @selector(uploadTaskWithRequest:fromData:completionHandler:));
        if (m4) orig_uploadDataCH = (id (*)(id, SEL, NSURLRequest *, NSData *, id))method_setImplementation(m4, (IMP)hook_uploadDataCH);
        Method m5 = class_getInstanceMethod(sessCls, @selector(downloadTaskWithRequest:));
        if (m5) orig_dlTask = (id (*)(id, SEL, NSURLRequest *))method_setImplementation(m5, (IMP)hook_dlTask);
        Method m6 = class_getInstanceMethod(sessCls, @selector(downloadTaskWithRequest:completionHandler:));
        if (m6) orig_dlTaskCH = (id (*)(id, SEL, NSURLRequest *, id))method_setImplementation(m6, (IMP)hook_dlTaskCH);
    }

    Class wkCls = objc_getClass("WKWebView");
    if (wkCls) {
        Method mw = class_getInstanceMethod(wkCls, @selector(loadRequest:));
        if (mw) orig_wk_load = (id (*)(id, SEL, NSURLRequest *))method_setImplementation(mw, (IMP)hook_wk_load);
    }
}
