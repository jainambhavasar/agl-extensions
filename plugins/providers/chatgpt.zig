const std = @import("std");
const agent = @import("agent");
const json = agent.json;
const oauth = agent.oauth;
const F = agent.F;
const Str = []const u8;
const gpa = std.heap.wasm_allocator;

const AUTHORIZE = "https://auth.openai.com/api/accounts/authorize";
const TOKEN = "https://auth.openai.com/api/accounts/oauth/token";
const RESOURCE = "https://api.openai.com/v1";
const PORT = "1455";
const REDIRECT = "http://127.0.0.1:" ++ PORT ++ "/auth/callback";
const SCOPE = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
pub const DEFAULT_MODEL = "chatgpt:gpt-6.3-astra";
const PROVIDER =
    \\{"api": "openai-responses", "baseUrl": "https://api.openai.com/v1", "auth": "chatgpt", "models": [
    \\{"id": "gpt-6.3-astra", "reasoning": true}, {"id": "gpt-6.2-sol", "reasoning": true}, {"id": "gpt-6.2-astra", "reasoning": true},
    \\{"id": "gpt-6.1-terra", "reasoning": true}, {"id": "gpt-6.1-sol", "reasoning": true}, {"id": "gpt-6-luna", "reasoning": true},
    \\{"id": "gpt-5.5", "reasoning": true}, {"id": "gpt-5.4-mini", "reasoning": true}, {"id": "gpt-5.3-codex", "reasoning": true}]}
;
const DONE_HTML = "<!doctype html><meta charset=utf-8><title>agent</title><body style=\"font:16px system-ui;padding:3em\"><h2>Signed in to ChatGPT</h2>You can close this tab and return to your terminal.";

pub const Status = enum { working, done, failed };
pub var report: *const fn (status: Status, msg: Str) void = undefined;

const Step = enum { idle, device, random, waiting, token, auth, provider, default, model };
var step: Step = .idle;
var req: u64 = 0;
var listen_req: u64 = 0;
var home: Str = "";
var device: Str = "";
var verifier: Str = "";
var state: Str = "";
var link: Str = "";

pub fn busy() bool {
    return step != .idle;
}

pub fn init(h: Str) void {
    home = gpa.dupe(u8, h) catch "";
}

fn cat(parts: []const Str) Str {
    return std.mem.concat(gpa, u8, parts) catch "";
}

fn fail(msg: Str) void {
    step = .idle;
    report(.failed, msg);
}

pub fn start() void {
    if (step == .waiting and link.len > 0) return openBrowser();
    if (step != .idle) return;
    if (home.len == 0) return fail("sign-in needs a newer agent (no home directory)");
    step = .device;
    report(.working, "Starting ChatGPT sign-in…");
    req = agent.readFile(cat(&.{ home, "/device-id" }));
}

fn uuid(b: []const u8) Str {
    const hex = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var j: usize = 0;
    for (0..16) |i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[j] = '-';
            j += 1;
        }
        var v = b[i];
        if (i == 6) v = (v & 0x0f) | 0x40;
        if (i == 8) v = (v & 0x3f) | 0x80;
        out[j] = hex[v >> 4];
        out[j + 1] = hex[v & 15];
        j += 2;
    }
    return gpa.dupe(u8, &out) catch "";
}

fn openBrowser() void {
    _ = agent.spawn(cat(&.{ "open '", link, "' 2>/dev/null || xdg-open '", link, "' >/dev/null 2>&1" }));
    report(.working, cat(&.{ "Waiting for sign-in in your browser · ", link }));
}

fn authorize(rnd: []const u8) void {
    if (rnd.len < 80) return fail("sign-in failed: no random bytes");
    if (device.len != 36) {
        device = uuid(rnd[64..80]);
        _ = agent.writeFile(cat(&.{ home, "/device-id" }), device);
    }
    verifier = oauth.b64url(gpa, rnd[0..32]);
    state = oauth.b64url(gpa, rnd[32..48]);
    const digest = oauth.sha256(verifier);
    link = cat(&.{ AUTHORIZE, "?", oauth.form(gpa, &.{
        .{ "client_id", "dynamic_agent_client" },
        .{ "agent_name_hint", "AGL" },
        .{ "ext_agent_host_id", cat(&.{ "urn:uuid:", device }) },
        .{ "response_type", "code" },
        .{ "redirect_uri", REDIRECT },
        .{ "resource", RESOURCE },
        .{ "scope", SCOPE },
        .{ "state", state },
        .{ "code_challenge", oauth.b64url(gpa, &digest) },
        .{ "code_challenge_method", "S256" },
        .{ "nonce", oauth.b64url(gpa, rnd[48..64]) },
    }) });
    step = .waiting;
    listen_req = agent.listenOnce(PORT, DONE_HTML, 300);
    openBrowser();
}

pub fn readHandle(ev: agent.Event) Str {
    const h = ev.uint(F.handle);
    const size: usize = @intCast(@min(ev.uint(F.size), 16 << 20));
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

fn callback(target: Str) void {
    if (!std.mem.startsWith(u8, target, "/auth/callback")) return fail("sign-in failed: unexpected callback");
    const err = oauth.query(gpa, target, "error");
    if (err.len > 0) {
        const desc = oauth.query(gpa, target, "error_description");
        return fail(cat(&.{ "sign-in failed: ", if (desc.len > 0) desc else err }));
    }
    if (!std.mem.eql(u8, oauth.query(gpa, target, "state"), state)) return fail("sign-in failed: state mismatch");
    const code = oauth.query(gpa, target, "code");
    const client = oauth.query(gpa, target, "client_id");
    if (code.len == 0 or client.len == 0) return fail("sign-in failed: the callback had no code or client ID");
    client_id = gpa.dupe(u8, client) catch "";
    step = .token;
    report(.working, "Exchanging the sign-in code…");
    req = agent.fetch("POST", TOKEN, &.{ "Content-Type: application/x-www-form-urlencoded", "Accept: application/json" }, oauth.form(gpa, &.{
        .{ "grant_type", "authorization_code" },
        .{ "client_id", client_id },
        .{ "code", code },
        .{ "code_verifier", verifier },
        .{ "redirect_uri", REDIRECT },
        .{ "resource", RESOURCE },
    }), 30);
}

var client_id: Str = "";

fn saveTokens(body: Str) void {
    const access = json.str(gpa, json.get(body, "access_token"));
    const refresh = json.str(gpa, json.get(body, "refresh_token"));
    const scope = json.str(gpa, json.get(body, "scope"));
    const expires = json.int(json.get(body, "expires_in")) orelse 3600;
    if (access.len == 0 or refresh.len == 0) return fail("sign-in failed: no tokens in the response");
    if (std.mem.indexOf(u8, scope, "chatgpt.tokens.use.direct") == null) return fail("sign-in failed: this account did not grant ChatGPT plan usage");
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "{\"type\": \"oauth\", \"access\": ") catch {};
    json.quote(gpa, &out, access);
    out.appendSlice(gpa, ", \"refresh\": ") catch {};
    json.quote(gpa, &out, refresh);
    var nb: [24]u8 = undefined;
    out.appendSlice(gpa, ", \"expiresIn\": ") catch {};
    out.appendSlice(gpa, json.itoa(&nb, @intCast(@max(expires, 60)))) catch {};
    out.appendSlice(gpa, ", \"tokenUrl\": \"" ++ TOKEN ++ "\", \"clientId\": ") catch {};
    json.quote(gpa, &out, client_id);
    out.appendSlice(gpa, ", \"params\": {\"resource\": \"" ++ RESOURCE ++ "\"}}") catch {};
    step = .auth;
    req = agent.request("auth.set").str(F.title, "chatgpt").str(F.data, out.items).send();
}

pub fn signOut() u64 {
    _ = agent.request("auth.remove").str(F.title, "chatgpt").send();
    return agent.request("providers.remove").str(F.title, "chatgpt").send();
}

pub fn onResult(ev: agent.Event) bool {
    const id = ev.uint(F.id);
    if (id == 0) return false;
    const status = ev.uint(F.status);
    if (id == listen_req) {
        listen_req = 0;
        const target = readHandle(ev);
        if (step != .waiting) return true;
        if (status != 0) {
            fail(cat(&.{ "sign-in failed: ", ev.str(F.text) }));
            return true;
        }
        callback(target);
        return true;
    }
    if (id != req) return false;
    req = 0;
    switch (step) {
        .device => {
            const text = readHandle(ev);
            if (status == 0 and text.len >= 36) device = gpa.dupe(u8, std.mem.trim(u8, text, " \n")[0..36]) catch "";
            step = .random;
            req = agent.random(80);
        },
        .random => authorize(readHandle(ev)),
        .token => {
            const body = readHandle(ev);
            if (status < 200 or status >= 300 or ev.str(F.text).len > 0) {
                const d = json.str(gpa, json.get(body, "error_description"));
                const m = json.str(gpa, json.get(body, "error"));
                fail(cat(&.{ "sign-in failed: ", if (d.len > 0) d else if (m.len > 0) m else "the token exchange was rejected" }));
                return true;
            }
            saveTokens(body);
        },
        .auth => {
            if (status != 0) {
                fail(cat(&.{ "could not save the sign-in: ", ev.str(F.text) }));
                return true;
            }
            step = .provider;
            req = agent.request("providers.set").str(F.title, "chatgpt").str(F.data, PROVIDER).send();
        },
        .provider => {
            if (status != 0) {
                fail(cat(&.{ "could not save the provider: ", ev.str(F.text) }));
                return true;
            }
            step = .default;
            req = agent.request("providers.default").str(F.model, DEFAULT_MODEL).send();
        },
        .default => {
            step = .model;
            req = agent.request("model.set").str(F.model, DEFAULT_MODEL).uint(F.value, 1).send();
        },
        .model => {
            step = .idle;
            link = "";
            report(.done, "Signed in to ChatGPT · default model is now " ++ DEFAULT_MODEL ++ " (change with /model)");
        },
        else => {},
    }
    return true;
}
