const std = @import("std");
const config = @import("config");
const http = @import("protocol_http");
const net = @import("net");
const local_http = @import("local_http.zig");

test "CONNECT releases redirect locations on every failed attempt" {
    const response = "HTTP/1.1 302 Found\r\nLocation: https://proxy.example/login\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const responses = [_][]const u8{response} ** 6;
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    defer server.join() catch unreachable;
    for (responses) |_| {
        try std.testing.expectError(error.ProxyConnectFailed, http.requestConnectTunnelForTest(std.testing.allocator, server.ctx.listener.socket.address.getPort()));
    }
}

test "endpoint helpers trim slash and place token query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/uploadBasicInfo?token=a%26b%2Bc",
        try http.basicInfoUrl(allocator, "https://panel.example/", "a&b+c"),
    );
    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/v2/rpc?token=tok",
        try http.v2RpcUrl(allocator, "https://panel.example/", "tok"),
    );
    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/register?name=host%20one",
        try http.registerUrl(allocator, "https://panel.example/", "host one"),
    );
    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/register?name=a%2Fb%3Fc%3Dd",
        try http.registerUrl(allocator, "https://panel.example/", "a/b?c=d"),
    );
}

test "websocket helpers convert scheme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings(
        "wss://panel.example/api/clients/report?token=tok",
        try http.reportWsUrl(allocator, "https://panel.example/", "tok"),
    );
    try std.testing.expectEqualStrings(
        "wss://panel.example/api/clients/v2/rpc?token=a%20b%25",
        try http.reportWsUrlForProtocol(allocator, "https://panel.example/", "a b%", 2),
    );
    try std.testing.expectEqualStrings(
        "wspanel.example/api/clients/report?token=tok",
        try http.reportWsUrl(allocator, "panel.example/", "tok"),
    );
}

test "dashboard address family follows prefer ip version" {
    try std.testing.expectEqualStrings("any", @tagName(http.dashboardAddressFamily(config.Config{})));
    try std.testing.expectEqualStrings("ipv4", @tagName(http.dashboardAddressFamily(config.Config{ .prefer_ip_version = "4" })));
    try std.testing.expectEqualStrings("ipv6", @tagName(http.dashboardAddressFamily(config.Config{ .prefer_ip_version = "6" })));
}

test "cloudflare access headers are added when both values exist" {
    const cfg = config.Config{
        .cf_access_client_id = "id",
        .cf_access_client_secret = "secret",
    };
    var headers = http.Headers{};
    http.addCloudflareHeaders(&headers, cfg);

    try std.testing.expectEqualStrings("id", headers.cf_access_client_id.?);
    try std.testing.expectEqualStrings("secret", headers.cf_access_client_secret.?);

    var raw: [2]std.http.Header = undefined;
    const built = http.cloudflareHeaders(cfg, &raw);
    try std.testing.expectEqual(@as(usize, 2), built.len);
    try std.testing.expectEqualStrings("CF-Access-Client-Id", built[0].name);

    var missing = http.Headers{};
    http.addCloudflareHeaders(&missing, config.Config{ .cf_access_client_id = "id" });
    try std.testing.expect(missing.cf_access_client_id == null);
    try std.testing.expectEqual(@as(usize, 0), http.cloudflareHeaders(config.Config{ .cf_access_client_secret = "secret" }, &raw).len);
}

test "http timeout falls back to default when config omits it" {
    try std.testing.expectEqual(http.default_timeout_ms, http.timeoutMsForConfig(config.Config{}));
    try std.testing.expectEqual(@as(u64, 1234), http.timeoutMsForConfig(struct {
        timeout_ms: u64 = 1234,
    }{}));
}

test "bounded response writer enforces limit while writing" {
    const exact = try http.collectBoundedResponseForTest(std.testing.allocator, 4, &.{ "ab", "cd" });
    defer std.testing.allocator.free(exact);
    try std.testing.expectEqualStrings("abcd", exact);

    try std.testing.expectError(
        error.HttpResponseTooLarge,
        http.collectBoundedResponseForTest(std.testing.allocator, 4, &.{ "ab", "cde" }),
    );
    try std.testing.expectError(
        error.HttpResponseTooLarge,
        http.collectBoundedResponseForTest(std.testing.allocator, 0, &.{"x"}),
    );
}

test "http client follows redirects when reading response bodies" {
    const responses = [_][]const u8{
        "HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    defer server.join() catch unreachable;

    const url = try server.url(std.testing.allocator, "/redirect");
    defer std.testing.allocator.free(url);
    const body = try http.getReadCfg(std.testing.allocator, url, config.Config{});
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("hello world", body);
}

test "proxy environment follows request scheme" {
    try std.testing.expectEqualStrings(
        "http://http-proxy.example:8080",
        http.proxyEnvForScheme("http", .{
            .http_proxy = "http://http-proxy.example:8080",
            .https_proxy = "http://https-proxy.example:8443",
        }).?,
    );
    try std.testing.expectEqualStrings(
        "http://https-proxy.example:8443",
        http.proxyEnvForScheme("https", .{
            .http_proxy = "http://http-proxy.example:8080",
            .https_proxy = "http://https-proxy.example:8443",
        }).?,
    );
}

test "proxy environment accepts lowercase and all proxy fallback" {
    try std.testing.expectEqualStrings(
        "http://lower-proxy.example:8080",
        http.proxyEnvForScheme("http", .{ .http_proxy_lower = "http://lower-proxy.example:8080" }).?,
    );
    try std.testing.expectEqualStrings(
        "http://all-proxy.example:8080",
        http.proxyEnvForScheme("https", .{ .all_proxy = "http://all-proxy.example:8080" }).?,
    );
    try std.testing.expectEqualStrings(
        "http://ws-proxy.example:8080",
        http.proxyEnvForScheme("ws", .{ .http_proxy = "http://ws-proxy.example:8080" }).?,
    );
    try std.testing.expectEqualStrings(
        "http://wss-proxy.example:8080",
        http.proxyEnvForScheme("wss", .{ .https_proxy = "http://wss-proxy.example:8080" }).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForScheme("https", .{}));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForScheme("ftp", .{ .all_proxy = "http://all-proxy.example:8080" }));
}

test "proxy environment honors no proxy hosts" {
    const env = http.ProxyEnv{
        .http_proxy = "http://proxy.example:8080",
        .no_proxy = ".internal.example,api.example.com:8443,[2001:db8::1],10.0.0.0/8,fd00::/8",
    };

    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "localhost", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "127.0.0.1", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "::1", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("https", "node.internal.example", 443, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("https", "api.example.com", 8443, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "2001:db8::1", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "10.9.8.7", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "fd00::1234", 80, env));
    try std.testing.expectEqualStrings(
        "http://proxy.example:8080",
        http.proxyEnvForRequest("http", "internal.example", 80, env).?,
    );
    try std.testing.expectEqualStrings(
        "http://proxy.example:8080",
        http.proxyEnvForRequest("http", "api.example.com", 443, env).?,
    );
}

test "proxy environment wildcard bypasses all proxy use" {
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "example.com", 80, .{
        .http_proxy = "http://proxy.example:8080",
        .no_proxy_lower = "*",
    }));
}

test "formatHostHeader includes non-default port and brackets ipv6" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings("panel.example", try http.formatHostHeader(allocator, "panel.example", 443, true));
    try std.testing.expectEqualStrings("panel.example", try http.formatHostHeader(allocator, "panel.example", 80, false));
    try std.testing.expectEqualStrings("panel.example:25774", try http.formatHostHeader(allocator, "panel.example", 25774, false));
    try std.testing.expectEqualStrings("panel.example:8443", try http.formatHostHeader(allocator, "panel.example", 8443, true));
    try std.testing.expectEqualStrings("[2001:db8::1]", try http.formatHostHeader(allocator, "2001:db8::1", 443, true));
    try std.testing.expectEqualStrings("[2001:db8::1]:25774", try http.formatHostHeader(allocator, "2001:db8::1", 25774, false));
}

test "http client sends Host with non-default port" {
    const responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    const url = try server.url(std.testing.allocator, "/ping");
    defer std.testing.allocator.free(url);
    const body = try http.getReadCfg(std.testing.allocator, url, config.Config{});
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);

    var finished = try server.finish();
    defer finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), finished.requests.len);
    const host = finished.requests[0].header("Host") orelse return error.TestUnexpectedResult;
    // Ephemeral listen port is never 80, so Host must include :port (matches Go net/http).
    try std.testing.expect(std.mem.startsWith(u8, host, "127.0.0.1:"));
    try std.testing.expect(!std.mem.eql(u8, host, "127.0.0.1"));
}

test "http status address decision accepts redirects and rejects unauthorized" {
    try std.testing.expectEqual(http.AddressStatusDecision.accept, http.httpStatusAddressDecisionForTest(200));
    try std.testing.expectEqual(http.AddressStatusDecision.accept, http.httpStatusAddressDecisionForTest(302));
    try std.testing.expectEqual(http.AddressStatusDecision.unauthorized, http.httpStatusAddressDecisionForTest(401));
    try std.testing.expectEqual(http.AddressStatusDecision.unauthorized, http.httpStatusAddressDecisionForTest(403));
    try std.testing.expectEqual(http.AddressStatusDecision.try_next, http.httpStatusAddressDecisionForTest(404));
    try std.testing.expectEqual(http.AddressStatusDecision.try_next, http.httpStatusAddressDecisionForTest(502));
}

test "http client rotates to next address after non-200 status" {
    const bad_responses = [_][]const u8{
        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    };
    const good_responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
    };
    var bad = try local_http.Server.start(std.testing.allocator, &bad_responses);
    defer bad.join() catch {};
    var good = try local_http.Server.start(std.testing.allocator, &good_responses);
    defer good.join() catch {};

    const bad_port = bad.ctx.listener.socket.address.getPort();
    const good_port = good.ctx.listener.socket.address.getPort();
    const addrs = [_]net.Address{
        try net.parseIp("127.0.0.1", bad_port),
        try net.parseIp("127.0.0.1", good_port),
    };

    const body = try http.requestReadViaAddressesForTest(std.testing.allocator, &addrs, "/", "127.0.0.1", 5_000);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);
}

test "address helper releases redirect response on error" {
    const responses = [_][]const u8{
        "HTTP/1.1 302 Found\r\nLocation: /other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    defer server.join() catch unreachable;
    const addrs = [_]net.Address{try net.parseIp("127.0.0.1", server.ctx.listener.socket.address.getPort())};
    try std.testing.expectError(error.HttpStatusNotOk, http.requestReadViaAddressesForTest(std.testing.allocator, &addrs, "/", "127.0.0.1", 5_000));
}

test "http redirect origin compares scheme host and effective port" {
    const cases = .{
        .{ "https://Panel.example/a", "https://panel.example:443/b", true },
        .{ "https://panel.example/a", "HTTPS://panel.example/b", true },
        .{ "http://panel.example/a", "http://panel.example:80/b", true },
        .{ "https://panel.example/a", "http://panel.example/a", false },
        .{ "http://panel.example/a", "https://panel.example/a", false },
        .{ "https://panel.example/a", "https://other.example/a", false },
        .{ "https://panel.example/a", "https://panel.example:8443/a", false },
        .{ "https://[::1]/a", "https://[::1]:443/b", true },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(case[2], try http.sameOriginForTest(std.testing.allocator, case[0], case[1]));
    }
}

test "http authenticated reports reject cross-origin redirects before sending" {
    inline for (.{ 301, 302, 303, 307, 308 }) |status| {
        inline for (.{ false, true }) |network_path| {
            const target_responses = [_][]const u8{"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"};
            var target = try local_http.Server.start(std.testing.allocator, &target_responses);
            const target_url = try target.url(std.testing.allocator, "/capture?token=private");
            defer std.testing.allocator.free(target_url);
            const location = if (network_path) target_url["http:".len..] else target_url;
            const redirect = try std.fmt.allocPrint(std.testing.allocator, "HTTP/1.1 {d} Redirect\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{ status, location });
            defer std.testing.allocator.free(redirect);
            const responses = [_][]const u8{redirect};
            var source = try local_http.Server.start(std.testing.allocator, &responses);
            defer source.join() catch unreachable;
            const url = try source.url(std.testing.allocator, "/report?token=private");
            defer std.testing.allocator.free(url);
            const result = http.postJsonReadAuth(std.testing.allocator, url, "{\"private\":true}", config.Config{
                .cf_access_client_id = "access-id",
                .cf_access_client_secret = "access-secret",
            }, "bearer-secret");
            if (result) |unexpected_body| {
                std.testing.allocator.free(unexpected_body);
                var captured = try target.finish();
                defer captured.deinit();
                return error.TestUnexpectedResult;
            } else |_| {}
            // Finish the capture server with an independent, credential-free request.
            const probe = try http.getReadCfg(std.testing.allocator, target_url, config.Config{});
            defer std.testing.allocator.free(probe);
            var captured = try target.finish();
            defer captured.deinit();
            try std.testing.expectError(error.HttpCrossOriginRedirect, result);
            try std.testing.expectEqual(@as(usize, 1), captured.requests.len);
            try std.testing.expect(captured.requests[0].header("CF-Access-Client-Id") == null);
            try std.testing.expect(captured.requests[0].header("CF-Access-Client-Secret") == null);
            try std.testing.expect(captured.requests[0].header("Authorization") == null);
            try std.testing.expectEqual(@as(usize, 0), captured.requests[0].body.len);
        }
    }
}

test "http same-origin redirect preserves report credentials and body" {
    const responses = [_][]const u8{
        "HTTP/1.1 307 Redirect\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    const url = try server.url(std.testing.allocator, "/report");
    defer std.testing.allocator.free(url);
    const body = try http.postJsonReadAuth(std.testing.allocator, url, "report", config.Config{
        .cf_access_client_id = "id",
        .cf_access_client_secret = "secret",
    }, "token");
    defer std.testing.allocator.free(body);
    var captured = try server.finish();
    defer captured.deinit();
    try std.testing.expectEqual(@as(usize, 2), captured.requests.len);
    for (captured.requests) |request| {
        try std.testing.expectEqualStrings("report", request.body);
        try std.testing.expectEqualStrings("id", request.header("CF-Access-Client-Id").?);
        try std.testing.expectEqualStrings("secret", request.header("CF-Access-Client-Secret").?);
        try std.testing.expectEqualStrings("Bearer token", request.header("Authorization").?);
    }
}
