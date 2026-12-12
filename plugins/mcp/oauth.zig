const std = @import("std");
const agent = @import("agent");
const json = agent.json;
const F = agent.F;
const Str = []const u8;
const gpa = std.heap.wasm_allocator;

pub const PORT = "19876";
const REDIRECT = "http://127.0.0.1:" ++ PORT ++ "/callback";
const DONE_HTML = "<!doctype html><meta charset=utf-8><title>agent</title><body style=\"font:16px system-ui;padding:3em\"><h2>Signed in</h2>You can close this tab and return to your terminal.";

pub const Outcome = enum { waiting, ok, failed };
pub var notify: *const fn (ctx: *anyopaque, outcome: Outcome, msg: Str) void = undefined;

const Step = enum { idle, resource, metadata, register, random, browser, token, refresh };

pub const Auth = struct {
    key: Str,
    url: Str = "",
    client_id: Str = "",
    client_secret: Str = "",
    authorize: Str = "",
    token_url: Str = "",
    register_url: Str = "",
    resource: Str = "",
    scope: Str = "",
    access: Str = "",
    refresh: Str = "",
    hint: Str = "",
    verifier: Str = "",
    state: Str = "",
    link: Str = "",
    step: Step = .idle,
    req: u64 = 0,
    listen_req: u64 = 0,
    candidates: std.ArrayList(Str) = .empty,
    ctx: ?*anyopaque = null,
};

var entries: std.ArrayList(*Auth) = .empty;
var store_path: Str = "";
var load_req: u64 = 0;
pub var loaded = false;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn dup(s: Str) Str {
    return gpa.dupe(u8, s) catch "";
}

fn cat(parts: []const Str) Str {
    return std.mem.concat(gpa, u8, parts) catch "";
}

pub fn readHandle(ev: agent.Event) Str {
    const h = ev.uint(F.handle);
    const size: usize = @intCast(@min(ev.uint(F.size), 64 << 20));
    if (h == 0) return "";
    defer agent.release(h);
    const buf = gpa.alloc(u8, size) catch return "";
    var off: usize = 0;
    while (off < size) {
        const n = agent.read_handle(h, off, buf[off..]);
        if (n <= 0) break;
        off += @intCast(n);
    }
    return buf[0..off];
}

pub fn header(ev: agent.Event, name: Str) Str {
    var cursor: usize = 0;
    while (ev.nextField(F.item, &cursor)) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return "";
}

pub fn init(home: Str) void {
    store_path = cat(&.{ home, "/mcp-auth.json" });
    load_req = agent.readFile(store_path);
}

fn find(name: Str, url: Str) *Auth {
    const key = cat(&.{ name, "|", url });
    for (entries.items) |a| if (eq(a.key, key)) return a;
    const a = gpa.create(Auth) catch unreachable;
    a.* = .{ .key = key, .url = dup(url) };
    entries.append(gpa, a) catch {};
    return a;
}

pub fn token(name: Str, url: Str) Str {
    const key = cat(&.{ name, "|", url });
    defer gpa.free(key);
    for (entries.items) |a| if (eq(a.key, key)) return a.access;
    return "";
}

fn load(text: Str) void {
    var f = json.Fields.init(text);
    while (f.next()) |p| {
        const a = gpa.create(Auth) catch return;
        const v = p.value;
        a.* = .{
            .key = dup(p.key),
            .url = json.str(gpa, json.get(v, "url")),
            .client_id = json.str(gpa, json.get(v, "client_id")),
            .client_secret = json.str(gpa, json.get(v, "client_secret")),
            .token_url = json.str(gpa, json.get(v, "token_endpoint")),
            .resource = json.str(gpa, json.get(v, "resource")),
            .access = json.str(gpa, json.get(v, "access_token")),
            .refresh = json.str(gpa, json.get(v, "refresh_token")),
        };
        entries.append(gpa, a) catch {};
    }
}

fn save() void {
    var b: std.ArrayList(u8) = .empty;
    b.append(gpa, '{') catch {};
    var first = true;
    for (entries.items) |a| {
        if (a.client_id.len == 0 and a.access.len == 0) continue;
        if (!first) b.append(gpa, ',') catch {};
        first = false;
        b.appendSlice(gpa, "\n  ") catch {};
        json.quote(gpa, &b, a.key);
        b.appendSlice(gpa, ": {") catch {};
        const fields = [_][2]Str{ .{ "url", a.url }, .{ "client_id", a.client_id }, .{ "client_secret", a.client_secret }, .{ "token_endpoint", a.token_url }, .{ "resource", a.resource }, .{ "access_token", a.access }, .{ "refresh_token", a.refresh } };
        var n: usize = 0;
        for (fields) |kv| {
            if (kv[1].len == 0) continue;
            if (n > 0) b.append(gpa, ',') catch {};
            n += 1;
            json.quote(gpa, &b, kv[0]);
            b.append(gpa, ':') catch {};
            json.quote(gpa, &b, kv[1]);
        }
        b.append(gpa, '}') catch {};
    }
    b.appendSlice(gpa, "\n}\n") catch {};
    _ = agent.writeFile(store_path, b.items);
}

fn origin(url: Str) Str {
    const s = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
    const e = std.mem.indexOfAnyPos(u8, url, s, "/?#") orelse url.len;
    return url[0..e];
}

fn path(url: Str) Str {
    const o = origin(url);
    var p = url[o.len..];
    if (std.mem.indexOfAny(u8, p, "?#")) |q| p = p[0..q];
    return std.mem.trimRight(u8, p, "/");
}

fn param(s: Str, name: Str) Str {
    const key = cat(&.{ name, "=\"" });
    const i = (std.mem.indexOf(u8, s, key) orelse return "") + key.len;
    const e = std.mem.indexOfScalarPos(u8, s, i, '"') orelse return "";
    return s[i..e];
}

fn enc(out: *std.ArrayList(u8), s: Str) void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            out.append(gpa, c) catch {};
        } else out.appendSlice(gpa, &.{ '%', hex[c >> 4], hex[c & 15] }) catch {};
    }
}

fn form(pairs: []const [2]Str) Str {
    var out: std.ArrayList(u8) = .empty;
    for (pairs) |kv| {
        if (kv[1].len == 0) continue;
        if (out.items.len > 0) out.append(gpa, '&') catch {};
        out.appendSlice(gpa, kv[0]) catch {};
        out.append(gpa, '=') catch {};
        enc(&out, kv[1]);
    }
    return out.items;
}

fn hexVal(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

fn query(target: Str, name: Str) Str {
    const q = (std.mem.indexOfScalar(u8, target, '?') orelse return "") + 1;
    var it = std.mem.splitScalar(u8, target[q..], '&');
    while (it.next()) |kv| {
        const e = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (!eq(kv[0..e], name)) continue;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = e + 1;
        while (i < kv.len) : (i += 1) {
            if (kv[i] == '%' and i + 2 < kv.len) {
                out.append(gpa, (hexVal(kv[i + 1]) << 4) | hexVal(kv[i + 2])) catch {};
                i += 2;
            } else out.append(gpa, if (kv[i] == '+') ' ' else kv[i]) catch {};
        }
        return out.items;
    }
    return "";
}

fn b64(src: []const u8) Str {
    const abc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < src.len) : (i += 3) {
        const n: usize = @min(src.len - i, 3);
        var v: u32 = 0;
        for (0..3) |k| v = (v << 8) | (if (k < n) src[i + k] else 0);
        for (0..n + 1) |k| out.append(gpa, abc[(v >> @intCast(18 - 6 * k)) & 63]) catch {};
    }
    return out.items;
}

fn sha256(msg: Str) [32]u8 {
    const K = [64]u32{ 0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2 };
    var h = [8]u32{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
    const total = (msg.len + 9 + 63) / 64 * 64;
    var block: [64]u8 = undefined;
    var off: usize = 0;
    while (off < total) : (off += 64) {
        for (0..64) |j| {
            const p = off + j;
            block[j] = if (p < msg.len) msg[p] else if (p == msg.len) 0x80 else if (p >= total - 8) @truncate((@as(u64, msg.len) * 8) >> @intCast(8 * (total - 1 - p))) else 0;
        }
        var w: [64]u32 = undefined;
        for (0..64) |t| {
            if (t < 16) {
                w[t] = std.mem.readInt(u32, block[t * 4 ..][0..4], .big);
            } else {
                const s0 = std.math.rotr(u32, w[t - 15], 7) ^ std.math.rotr(u32, w[t - 15], 18) ^ (w[t - 15] >> 3);
                const s1 = std.math.rotr(u32, w[t - 2], 17) ^ std.math.rotr(u32, w[t - 2], 19) ^ (w[t - 2] >> 10);
                w[t] = w[t - 16] +% s0 +% w[t - 7] +% s1;
            }
        }
        var v = h;
        for (0..64) |t| {
            const t1 = v[7] +% (std.math.rotr(u32, v[4], 6) ^ std.math.rotr(u32, v[4], 11) ^ std.math.rotr(u32, v[4], 25)) +% ((v[4] & v[5]) ^ (~v[4] & v[6])) +% K[t] +% w[t];
            const t2 = (std.math.rotr(u32, v[0], 2) ^ std.math.rotr(u32, v[0], 13) ^ std.math.rotr(u32, v[0], 22)) +% ((v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]));
            var k: usize = 7;
            while (k > 0) : (k -= 1) v[k] = v[k - 1];
            v[4] +%= t1;
            v[0] = t1 +% t2;
        }
        for (0..8) |k| h[k] +%= v[k];
    }
    var out: [32]u8 = undefined;
    for (0..8) |k| std.mem.writeInt(u32, out[k * 4 ..][0..4], h[k], .big);
    return out;
}

fn get(a: *Auth, url: Str) void {
    a.req = agent.fetch("GET", url, &.{"Accept: application/json"}, "", 15);
}

fn post(a: *Auth, url: Str, body: Str, kind: Str) void {
    a.req = agent.fetch("POST", url, &.{ cat(&.{ "Content-Type: ", kind }), "Accept: application/json" }, body, 30);
}

fn finish(a: *Auth, outcome: Outcome, msg: Str) void {
    if (outcome != .waiting) a.step = .idle;
    if (a.ctx) |c| notify(c, outcome, msg);
}

pub fn unauthorized(name: Str, url: Str, www: Str, ctx: *anyopaque) bool {
    const a = find(name, url);
    a.ctx = ctx;
    const meta = param(www, "resource_metadata");
    if (meta.len > 0) a.hint = dup(meta);
    const scope = param(www, "scope");
    if (scope.len > 0) a.scope = dup(scope);
    if (a.step != .idle) return true;
    if (a.refresh.len == 0 or a.token_url.len == 0 or a.client_id.len == 0) {
        a.access = "";
        return false;
    }
    a.step = .refresh;
    post(a, a.token_url, form(&.{ .{ "grant_type", "refresh_token" }, .{ "refresh_token", a.refresh }, .{ "client_id", a.client_id }, .{ "client_secret", a.client_secret }, .{ "resource", a.resource } }), "application/x-www-form-urlencoded");
    return true;
}

pub fn login(name: Str, url: Str, ctx: *anyopaque) void {
    const a = find(name, url);
    a.ctx = ctx;
    if (a.step == .browser and a.link.len > 0) return openBrowser(a);
    if (a.step != .idle) return;
    a.candidates.clearRetainingCapacity();
    if (a.hint.len > 0) a.candidates.append(gpa, a.hint) catch {};
    const p = path(url);
    if (p.len > 0) a.candidates.append(gpa, cat(&.{ origin(url), "/.well-known/oauth-protected-resource", p })) catch {};
    a.candidates.append(gpa, cat(&.{ origin(url), "/.well-known/oauth-protected-resource" })) catch {};
    a.step = .resource;
    finish(a, .waiting, "Discovering sign-in…");
    nextCandidate(a);
}

fn nextCandidate(a: *Auth) void {
    if (a.candidates.items.len == 0) {
        if (a.step == .resource) return metadataFor(a, origin(a.url));
        if (a.authorize.len == 0) {
            const o = origin(a.url);
            a.authorize = cat(&.{ o, "/authorize" });
            a.token_url = cat(&.{ o, "/token" });
            a.register_url = cat(&.{ o, "/register" });
        }
        return register(a);
    }
    get(a, a.candidates.orderedRemove(0));
}

fn metadataFor(a: *Auth, issuer: Str) void {
    a.step = .metadata;
    a.candidates.clearRetainingCapacity();
    const o = origin(issuer);
    const p = path(issuer);
    a.candidates.append(gpa, cat(&.{ o, "/.well-known/oauth-authorization-server", p })) catch {};
    a.candidates.append(gpa, cat(&.{ o, "/.well-known/openid-configuration", p })) catch {};
    if (p.len > 0) a.candidates.append(gpa, cat(&.{ o, p, "/.well-known/openid-configuration" })) catch {};
    nextCandidate(a);
}

fn register(a: *Auth) void {
    if (a.client_id.len > 0) return randomize(a);
    if (a.register_url.len == 0) return finish(a, .failed, "sign-in failed: the server has no client registration; set a client in mcp.json headers");
    a.step = .register;
    post(a, a.register_url, "{\"client_name\":\"agent\",\"redirect_uris\":[\"" ++ REDIRECT ++ "\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}", "application/json");
}

fn randomize(a: *Auth) void {
    a.step = .random;
    a.req = agent.random(48);
}

fn openBrowser(a: *Auth) void {
    _ = agent.procStart(&.{ "/bin/sh", "-c", "open \"$1\" 2>/dev/null || xdg-open \"$1\" 2>/dev/null", "sh", a.link }, &.{}, "");
    finish(a, .waiting, cat(&.{ "Waiting for sign-in in your browser · ", a.link }));
}

fn authorize(a: *Auth, rnd: Str) void {
    if (rnd.len < 48) return finish(a, .failed, "sign-in failed: no random bytes");
    a.verifier = b64(rnd[0..32]);
    a.state = b64(rnd[32..48]);
    const digest = sha256(a.verifier);
    const sep: Str = if (std.mem.indexOfScalar(u8, a.authorize, '?') != null) "&" else "?";
    a.link = cat(&.{ a.authorize, sep, form(&.{ .{ "response_type", "code" }, .{ "client_id", a.client_id }, .{ "redirect_uri", REDIRECT }, .{ "code_challenge", b64(&digest) }, .{ "code_challenge_method", "S256" }, .{ "state", a.state }, .{ "resource", a.resource }, .{ "scope", a.scope } }) });
    a.step = .browser;
    a.listen_req = agent.listenOnce(PORT, DONE_HTML, 300);
    openBrowser(a);
}

fn tokens(a: *Auth, body: Str) bool {
    const access = json.str(gpa, json.get(body, "access_token"));
    if (access.len == 0) return false;
    a.access = access;
    const r = json.str(gpa, json.get(body, "refresh_token"));
    if (r.len > 0) a.refresh = r;
    save();
    return true;
}

pub fn onResult(ev: agent.Event) bool {
    const id = ev.uint(F.id);
    if (id == 0) return false;
    const status = ev.uint(F.status);
    if (id == load_req) {
        load_req = 0;
        const text = readHandle(ev);
        if (status == 0) load(text);
        loaded = true;
        return true;
    }
    for (entries.items) |a| {
        if (id == a.listen_req) {
            a.listen_req = 0;
            const target = readHandle(ev);
            if (a.step != .browser) return true;
            if (status != 0) {
                finish(a, .failed, cat(&.{ "sign-in failed: ", ev.str(F.text) }));
                return true;
            }
            const err = query(target, "error");
            if (err.len > 0) {
                const desc = query(target, "error_description");
                finish(a, .failed, cat(&.{ "sign-in failed: ", if (desc.len > 0) desc else err }));
                return true;
            }
            if (!eq(query(target, "state"), a.state)) {
                finish(a, .failed, "sign-in failed: state mismatch");
                return true;
            }
            a.step = .token;
            post(a, a.token_url, form(&.{ .{ "grant_type", "authorization_code" }, .{ "code", query(target, "code") }, .{ "redirect_uri", REDIRECT }, .{ "client_id", a.client_id }, .{ "client_secret", a.client_secret }, .{ "code_verifier", a.verifier }, .{ "resource", a.resource } }), "application/x-www-form-urlencoded");
            return true;
        }
        if (id != a.req) continue;
        a.req = 0;
        const body = readHandle(ev);
        const ok = status >= 200 and status < 300 and ev.str(F.text).len == 0;
        switch (a.step) {
            .resource => {
                if (!ok) {
                    nextCandidate(a);
                    return true;
                }
                const r = json.str(gpa, json.get(body, "resource"));
                a.resource = if (r.len > 0) r else a.url;
                if (a.scope.len == 0) {
                    var s: std.ArrayList(u8) = .empty;
                    var it = json.Items.init(json.get(body, "scopes_supported") orelse "[]");
                    while (it.next()) |x| {
                        if (s.items.len > 0) s.append(gpa, ' ') catch {};
                        s.appendSlice(gpa, json.str(gpa, x)) catch {};
                    }
                    a.scope = s.items;
                }
                var servers = json.Items.init(json.get(body, "authorization_servers") orelse "[]");
                const issuer = if (servers.next()) |x| json.str(gpa, x) else origin(a.url);
                metadataFor(a, issuer);
            },
            .metadata => {
                if (!ok or json.get(body, "token_endpoint") == null) {
                    nextCandidate(a);
                    return true;
                }
                a.authorize = json.str(gpa, json.get(body, "authorization_endpoint"));
                a.token_url = json.str(gpa, json.get(body, "token_endpoint"));
                a.register_url = json.str(gpa, json.get(body, "registration_endpoint"));
                if (a.resource.len == 0) a.resource = a.url;
                register(a);
            },
            .register => {
                const cid = json.str(gpa, json.get(body, "client_id"));
                if (!ok or cid.len == 0) {
                    var nb: [24]u8 = undefined;
                    finish(a, .failed, cat(&.{ "sign-in failed: client registration returned HTTP ", json.itoa(&nb, status) }));
                    return true;
                }
                a.client_id = cid;
                a.client_secret = json.str(gpa, json.get(body, "client_secret"));
                randomize(a);
            },
            .random => authorize(a, body),
            .token => {
                if (!ok or !tokens(a, body)) {
                    const d = json.str(gpa, json.get(body, "error_description"));
                    finish(a, .failed, cat(&.{ "sign-in failed: ", if (d.len > 0) d else "token exchange was rejected" }));
                    return true;
                }
                finish(a, .ok, "");
            },
            .refresh => {
                if (!ok or !tokens(a, body)) {
                    a.access = "";
                    a.refresh = "";
                    save();
                    finish(a, .failed, "");
                    return true;
                }
                finish(a, .ok, "");
            },
            else => {},
        }
        return true;
    }
    return false;
}
