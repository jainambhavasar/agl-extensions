const std = @import("std");
const agent = @import("agent");
const json = agent.json;
const oauth = agent.oauth;
const F = agent.F;
const Str = []const u8;
const gpa = std.heap.wasm_allocator;

const AUTHORIZE = "https://claude.ai/oauth/authorize";
const TOKEN = "https://platform.claude.com/v1/oauth/token";
const CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
const PORT = "53692";
const REDIRECT = "http://localhost:" ++ PORT ++ "/callback";
const SCOPE = "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload";
pub const DEFAULT_MODEL = "claude:claude-sonnet-4-6";
const PROVIDER =
    \\{"api": "anthropic", "baseUrl": "https://api.anthropic.com/v1", "auth": "claude", "authHeader": "bearer", "claudeCode": true,
    \\ "headers": {"anthropic-beta": "claude-code-20250219, oauth-2025-04-20, interleaved-thinking-2025-05-14, fine-grained-tool-streaming-2025-05-14", "user-agent": "claude-cli/2.1.322", "x-app": "cli", "anthropic-dangerous-direct-browser-access": "true"},
    \\ "models": [
    \\{"id": "claude-sonnet-4-6", "reasoning": true}, {"id": "claude-opus-5-5", "reasoning": true},
    \\{"id": "claude-opus-4-6", "reasoning": true}, {"id": "claude-haiku-4-5", "reasoning": true}]}
;
const DONE_HTML = "<!doctype html><meta charset=utf-8><title>agent</title><body style=\"font:16px system-ui;padding:3em\"><h2>Signed in to Claude</h2>You can close this tab and return to your terminal.";

pub const Status = @import("status.zig").Status;
pub var report: *const fn (status: Status, msg: Str) void = undefined;

const Step = enum { idle, random, waiting, token, auth, provider, default, model };
var step: Step = .idle;
var req: u64 = 0;
var listen_req: u64 = 0;
var home: Str = "";
var verifier: Str = "";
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
    link = "";
    report(.failed, msg);
}

pub fn start() void {
    if (step == .waiting and link.len > 0) return openBrowser();
    if (step != .idle) return;
    if (home.len == 0) return fail("sign-in needs a newer agent (no home directory)");
    step = .random;
    report(.working, "Starting Claude subscription sign-in…");
    req = agent.random(48);
}

fn openBrowser() void {
    _ = agent.spawn(cat(&.{ "open '", link, "' 2>/dev/null || xdg-open '", link, "' >/dev/null 2>&1" }));
    report(.working, cat(&.{ "Waiting for sign-in in your browser · ", link }));
}

fn authorize(rnd: []const u8) void {
    if (rnd.len < 32) return fail("sign-in failed: no random bytes");
    verifier = oauth.b64url(gpa, rnd[0..32]);
    const digest = oauth.sha256(verifier);
    link = cat(&.{ AUTHORIZE, "?", oauth.form(gpa, &.{
        .{ "code", "true" },
        .{ "client_id", CLIENT_ID },
        .{ "response_type", "code" },
        .{ "redirect_uri", REDIRECT },
        .{ "scope", SCOPE },
        .{ "state", verifier },
        .{ "code_challenge", oauth.b64url(gpa, &digest) },
        .{ "code_challenge_method", "S256" },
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
    if (!std.mem.startsWith(u8, target, "/callback")) return fail("sign-in failed: unexpected callback");
    const err = oauth.query(gpa, target, "error");
    if (err.len > 0) {
        const desc = oauth.query(gpa, target, "error_description");
        return fail(cat(&.{ "sign-in failed: ", if (desc.len > 0) desc else err }));
    }
    const state = oauth.query(gpa, target, "state");
    if (state.len == 0 or !std.mem.eql(u8, state, verifier)) return fail("sign-in failed: state mismatch");
    const code = oauth.query(gpa, target, "code");
    if (code.len == 0) return fail("sign-in failed: the callback had no code");
    step = .token;
    report(.working, "Exchanging the sign-in code…");
    var body: std.ArrayList(u8) = .empty;
    body.appendSlice(gpa, "{\"grant_type\": \"authorization_code\", \"client_id\": \"") catch {};
    body.appendSlice(gpa, CLIENT_ID) catch {};
    body.appendSlice(gpa, "\", \"code\": ") catch {};
    json.quote(gpa, &body, code);
    body.appendSlice(gpa, ", \"state\": ") catch {};
    json.quote(gpa, &body, state);
    body.appendSlice(gpa, ", \"redirect_uri\": ") catch {};
    json.quote(gpa, &body, REDIRECT);
    body.appendSlice(gpa, ", \"code_verifier\": ") catch {};
    json.quote(gpa, &body, verifier);
    body.append(gpa, '}') catch {};
    req = agent.fetch("POST", TOKEN, &.{ "Content-Type: application/json", "Accept: application/json" }, body.items, 30);
}

fn saveTokens(body: Str) void {
    const access = json.str(gpa, json.get(body, "access_token"));
    const refresh = json.str(gpa, json.get(body, "refresh_token"));
    const expires = json.int(json.get(body, "expires_in")) orelse 3600;
    if (access.len == 0 or refresh.len == 0) return fail("sign-in failed: no tokens in the response");
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "{\"type\": \"anthropic\", \"access\": ") catch {};
    json.quote(gpa, &out, access);
    out.appendSlice(gpa, ", \"refresh\": ") catch {};
    json.quote(gpa, &out, refresh);
    var nb: [24]u8 = undefined;
    out.appendSlice(gpa, ", \"expiresIn\": ") catch {};
    out.appendSlice(gpa, json.itoa(&nb, @intCast(@max(expires, 60)))) catch {};
    out.appendSlice(gpa, ", \"tokenUrl\": \"") catch {};
    out.appendSlice(gpa, TOKEN) catch {};
    out.appendSlice(gpa, "\", \"clientId\": \"") catch {};
    out.appendSlice(gpa, CLIENT_ID) catch {};
    out.appendSlice(gpa, "\", \"params\": {\"json\": true}}") catch {};
    step = .auth;
    req = agent.request("auth.set").str(F.title, "claude").str(F.data, out.items).send();
}

pub fn signOut() u64 {
    _ = agent.request("auth.remove").str(F.title, "claude").send();
    return agent.request("providers.remove").str(F.title, "claude").send();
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
            req = agent.request("providers.set").str(F.title, "claude").str(F.data, PROVIDER).send();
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
            report(.done, "Signed in to Claude · default model is now " ++ DEFAULT_MODEL ++ " (change with /model)");
        },
        else => {},
    }
    return true;
}
