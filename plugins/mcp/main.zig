const std = @import("std");
const agent = @import("agent");
const json = agent.json;
const ui = @import("ui.zig");
const oauth = @import("oauth.zig");
const F = agent.F;
const Str = []const u8;
const gpa = std.heap.wasm_allocator;

const PROTOCOL = "2025-06-18";
const RESULT_LIMIT = 20 * 1024;
const SYSTEM_WAIT_TIMER = 1;

const SEARCH_SCHEMA =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Words describing the task, or a tool or server name. Empty lists every tool."},"server":{"type":"string","description":"Only search this server"}},"required":["query"]}
;
const CALL_SCHEMA =
    \\{"type":"object","properties":{"tool":{"type":"string","description":"Full tool name, mcp__<server>__<tool>"},"arguments":{"type":"object","description":"Arguments matching the tool's input schema"}},"required":["tool"]}
;

pub const Exposure = enum { deferred, direct, hidden };
pub const State = enum { idle, connecting, ready, failed, auth };

const Tool = struct {
    name: Str,
    full: Str,
    description: Str,
    schema: Str,
    exposure: Exposure,
    registered: bool = false,
};

const Kind = enum { init, list, call, notify };

const Pending = struct {
    server: *Server,
    rpc: i64,
    fetch: u64 = 0,
    kind: Kind,
    hook: u64 = 0,
    full: Str = "",
    args: Str = "",
};

const Waiting = struct { full: Str, args: Str, hook: u64 };

pub const Server = struct {
    name: Str,
    scope: Str,
    argv: std.ArrayList(Str) = .empty,
    env: std.ArrayList(Str) = .empty,
    headers: std.ArrayList(Str) = .empty,
    tool_exposure: std.ArrayList([2]Str) = .empty,
    cwd: Str = "",
    url: Str = "",
    description: Str = "",
    exposure: Exposure = .deferred,
    timeout: u64 = 60,
    disabled: bool = false,
    state: State = .idle,
    err: Str = "",
    instructions: Str = "",
    tools: std.ArrayList(Tool) = .empty,
    proc: u64 = 0,
    proc_req: u64 = 0,
    rbuf: std.ArrayList(u8) = .empty,
    next_id: i64 = 0,
    session: Str = "",
    waiting: std.ArrayList(Waiting) = .empty,
};

const SystemWait = struct { hook: u64, cwd: Str };
const ConfigRead = struct { req: u64, scope: Str };

var is_server = false;
var home: Str = "";
pub var servers: std.ArrayList(*Server) = .empty;
var pending: std.ArrayList(Pending) = .empty;
var system_waits: std.ArrayList(SystemWait) = .empty;
var config_reads: std.ArrayList(ConfigRead) = .empty;
var loaded_scopes: std.ArrayList(Str) = .empty;
var deferred_registered = false;
var status_dirty = false;
var env_req: u64 = 0;
var env_ready = false;
var env_got = false;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn dup(s: Str) Str {
    return gpa.dupe(u8, s) catch "";
}

fn cat(parts: []const Str) Str {
    return std.mem.concat(gpa, u8, parts) catch "";
}

fn parseExposure(v: Str) ?Exposure {
    if (eq(v, "direct")) return .direct;
    if (eq(v, "hidden")) return .hidden;
    if (eq(v, "deferred") or eq(v, "codemode") or eq(v, "codemode-deferred")) return .deferred;
    return null;
}

fn expandEnv(v: Str) Str {
    if (std.mem.indexOf(u8, v, "${") == null) return v;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < v.len) {
        if (i + 1 < v.len and v[i] == '$' and v[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, v, i, '}')) |end| {
                out.appendSlice(gpa, envLookup(v[i + 2 .. end])) catch {};
                i = end + 1;
                continue;
            }
        }
        out.append(gpa, v[i]) catch {};
        i += 1;
    }
    return out.items;
}

var env_cache: std.ArrayList([2]Str) = .empty;

fn envLookup(name: Str) Str {
    for (env_cache.items) |kv| if (eq(kv[0], name)) return kv[1];
    return "";
}

fn expandHome(v: Str) Str {
    if (std.mem.startsWith(u8, v, "~/")) return cat(&.{ envLookup("HOME"), v[1..] });
    return v;
}

fn sanitize(out: *std.ArrayList(u8), s: Str) void {
    for (s) |ch| out.append(gpa, if (std.ascii.isAlphanumeric(ch) or ch == '_') ch else '_') catch {};
}

fn fullName(server: Str, tool: Str) Str {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "mcp__") catch {};
    sanitize(&out, server);
    out.appendSlice(gpa, "__") catch {};
    sanitize(&out, tool);
    return out.items;
}

fn globMatch(pattern: Str, s: Str) bool {
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse return eq(pattern, s);
    if (!std.mem.startsWith(u8, s, pattern[0..star])) return false;
    const tail = pattern[star + 1 ..];
    if (tail.len == 0) return true;
    var i: usize = star;
    while (i <= s.len) : (i += 1) if (globMatch(tail, s[i..])) return true;
    return false;
}

fn toolExposure(srv: *Server, name: Str) Exposure {
    for (srv.tool_exposure.items) |kv| if (eq(kv[0], name)) return parseExposure(kv[1]) orelse srv.exposure;
    for (srv.tool_exposure.items) |kv| if (std.mem.indexOfScalar(u8, kv[0], '*') != null and globMatch(kv[0], name)) return parseExposure(kv[1]) orelse srv.exposure;
    return srv.exposure;
}

fn findServer(name: Str, scope: Str) ?*Server {
    for (servers.items) |s| if (eq(s.name, name) and eq(s.scope, scope)) return s;
    return null;
}

fn visible(srv: *Server, cwd: Str) bool {
    if (srv.disabled) return false;
    if (srv.scope.len > 0) return eq(srv.scope, cwd);
    return findServer(srv.name, cwd) == null or cwd.len == 0;
}

fn applyEntry(srv: *Server, raw: Str) void {
    var f = json.Fields.init(raw);
    while (f.next()) |p| {
        const k = p.key;
        if (eq(k, "command")) {
            srv.argv.clearRetainingCapacity();
            srv.argv.append(gpa, expandHome(json.str(gpa, p.value))) catch {};
        } else if (eq(k, "args")) {
            var it = json.Items.init(p.value);
            var extra: std.ArrayList(Str) = .empty;
            while (it.next()) |a| extra.append(gpa, expandHome(expandEnv(json.str(gpa, a)))) catch {};
            const cmd = if (srv.argv.items.len > 0) srv.argv.items[0] else "";
            srv.argv.clearRetainingCapacity();
            srv.argv.append(gpa, cmd) catch {};
            srv.argv.appendSlice(gpa, extra.items) catch {};
        } else if (eq(k, "url")) {
            srv.url = expandEnv(json.str(gpa, p.value));
        } else if (eq(k, "cwd")) {
            const v = expandHome(json.str(gpa, p.value));
            srv.cwd = if (v.len > 0 and v[0] != '/' and srv.scope.len > 0) cat(&.{ srv.scope, "/", v }) else v;
        } else if (eq(k, "description")) {
            srv.description = json.str(gpa, p.value);
        } else if (eq(k, "type")) {
            if (eq(json.str(gpa, p.value), "sse")) {
                srv.state = .failed;
                srv.err = "the SSE transport is not supported; use the streamable HTTP endpoint";
            }
        } else if (eq(k, "env")) {
            var e = json.Fields.init(p.value);
            while (e.next()) |kv| srv.env.append(gpa, cat(&.{ kv.key, "=", expandEnv(json.str(gpa, kv.value)) })) catch {};
        } else if (eq(k, "headers")) {
            var e = json.Fields.init(p.value);
            while (e.next()) |kv| srv.headers.append(gpa, cat(&.{ kv.key, ": ", expandEnv(json.str(gpa, kv.value)) })) catch {};
        } else if (eq(k, "exposure")) {
            srv.exposure = parseExposure(json.str(gpa, p.value)) orelse srv.exposure;
        } else if (eq(k, "toolExposure")) {
            var e = json.Fields.init(p.value);
            while (e.next()) |kv| srv.tool_exposure.append(gpa, .{ dup(kv.key), json.str(gpa, kv.value) }) catch {};
        } else if (eq(k, "timeout")) {
            if (json.int(p.value)) |n| srv.timeout = @intCast(@max(n, 1));
        } else if (eq(k, "enabled")) {
            srv.disabled = eq(p.value, "false");
        }
    }
}

fn loadConfig(text: Str, scope: Str) void {
    const list = json.get(text, "mcpServers") orelse return;
    var f = json.Fields.init(list);
    while (f.next()) |p| {
        const partial = json.get(p.value, "command") == null and json.get(p.value, "url") == null and json.get(p.value, "type") == null;
        const srv = gpa.create(Server) catch return;
        srv.* = .{ .name = dup(p.key), .scope = scope };
        if (partial) {
            const base = findServer(p.key, "") orelse continue;
            srv.argv.appendSlice(gpa, base.argv.items) catch {};
            srv.env.appendSlice(gpa, base.env.items) catch {};
            srv.headers.appendSlice(gpa, base.headers.items) catch {};
            srv.tool_exposure.appendSlice(gpa, base.tool_exposure.items) catch {};
            srv.cwd = base.cwd;
            srv.url = base.url;
            srv.description = base.description;
            srv.exposure = base.exposure;
            srv.timeout = base.timeout;
        }
        applyEntry(srv, p.value);
        if (srv.argv.items.len == 0 and srv.url.len == 0 and srv.state != .failed) {
            srv.state = .failed;
            srv.err = "needs a command or url";
        }
        servers.append(gpa, srv) catch return;
        if (!srv.disabled and srv.exposure == .deferred) registerDeferred();
        for (srv.tool_exposure.items) |kv| if (eq(kv[1], "deferred") or eq(kv[1], "codemode")) registerDeferred();
    }
    status_dirty = true;
}

fn registerDeferred() void {
    if (deferred_registered) return;
    deferred_registered = true;
    agent.tool("mcp_search", "Find tools of the MCP servers listed in the system prompt. Returns matching tool names with descriptions and input schemas. Call a found tool with mcp_call.", SEARCH_SCHEMA);
    agent.tool("mcp_call", "Call an MCP tool found with mcp_search.", CALL_SCHEMA);
}

fn scopeLoaded(scope: Str) bool {
    for (loaded_scopes.items) |s| if (eq(s, scope)) return true;
    for (config_reads.items) |r| if (eq(r.scope, scope)) return true;
    return false;
}

fn readConfig(scope: Str) void {
    if (scopeLoaded(scope)) return;
    const path = if (scope.len == 0) cat(&.{ home, "/mcp.json" }) else cat(&.{ scope, "/.agent/mcp.json" });
    config_reads.append(gpa, .{ .req = agent.readFile(path), .scope = dup(scope) }) catch {};
}

fn sendRpc(srv: *Server, method: Str, params: Str, kind: Kind, hook: u64) void {
    var b: std.ArrayList(u8) = .empty;
    b.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",") catch {};
    var id: i64 = 0;
    if (kind != .notify) {
        srv.next_id += 1;
        id = srv.next_id;
        var nb: [24]u8 = undefined;
        b.appendSlice(gpa, cat(&.{ "\"id\":", json.itoa(&nb, @intCast(id)), "," })) catch {};
    }
    b.appendSlice(gpa, "\"method\":") catch {};
    json.quote(gpa, &b, method);
    if (params.len > 0) {
        b.appendSlice(gpa, ",\"params\":") catch {};
        b.appendSlice(gpa, params) catch {};
    }
    b.append(gpa, '}') catch {};
    var p = Pending{ .server = srv, .rpc = id, .kind = kind, .hook = hook };
    if (srv.url.len > 0) {
        var hs: std.ArrayList(Str) = .empty;
        hs.appendSlice(gpa, &.{ "Content-Type: application/json", "Accept: application/json, text/event-stream", "MCP-Protocol-Version: " ++ PROTOCOL }) catch {};
        if (srv.session.len > 0) hs.append(gpa, cat(&.{ "Mcp-Session-Id: ", srv.session })) catch {};
        const tok = oauth.token(srv.name, srv.url);
        if (tok.len > 0) hs.append(gpa, cat(&.{ "Authorization: Bearer ", tok })) catch {};
        hs.appendSlice(gpa, srv.headers.items) catch {};
        p.fetch = agent.fetch("POST", srv.url, hs.items, b.items, srv.timeout);
    } else {
        b.append(gpa, '\n') catch {};
        if (srv.proc == 0) return failCall(hook, "server is not running");
        agent.procWrite(srv.proc, b.items);
        if (kind == .notify) return;
    }
    pending.append(gpa, p) catch {};
}

fn start(srv: *Server) void {
    if (srv.disabled or srv.state == .connecting or srv.state == .ready or srv.state == .auth) return;
    if (srv.argv.items.len == 0 and srv.url.len == 0) return;
    if (srv.state == .failed and std.mem.startsWith(u8, srv.err, "the SSE")) return;
    srv.state = .connecting;
    srv.err = "";
    srv.session = "";
    srv.rbuf.clearRetainingCapacity();
    unregisterTools(srv);
    srv.tools.clearRetainingCapacity();
    status_dirty = true;
    if (srv.url.len > 0) {
        initialize(srv);
    } else {
        srv.proc_req = agent.procStart(srv.argv.items, srv.env.items, srv.cwd);
    }
}

fn initialize(srv: *Server) void {
    sendRpc(srv, "initialize", "{\"protocolVersion\":\"" ++ PROTOCOL ++ "\",\"capabilities\":{\"roots\":{}},\"clientInfo\":{\"name\":\"agl\",\"version\":\"0.1.0\"}}", .init, 0);
}

fn fail(srv: *Server, msg: Str) void {
    srv.state = .failed;
    srv.err = dup(msg);
    if (srv.proc != 0) agent.procKill(srv.proc);
    srv.proc = 0;
    unregisterTools(srv);
    var i: usize = 0;
    while (i < pending.items.len) {
        const p = pending.items[i];
        if (p.server == srv) {
            if (p.kind == .call) failCall(p.hook, msg);
            _ = pending.swapRemove(i);
            continue;
        }
        i += 1;
    }
    for (srv.waiting.items) |w| failCall(w.hook, msg);
    srv.waiting.clearRetainingCapacity();
    status_dirty = true;
    checkSystemWaits(false);
}

fn failCall(hook: u64, msg: Str) void {
    if (hook == 0) return;
    agent.reply(hook, cat(&.{ "error: ", msg }), 1, "");
}

fn unregisterTools(srv: *Server) void {
    for (srv.tools.items) |*t| if (t.registered) {
        agent.untool(t.full);
        t.registered = false;
    };
}

fn registerTools(srv: *Server) void {
    for (srv.tools.items) |*t| if (t.exposure == .direct and !t.registered) {
        agent.tool(t.full, if (t.description.len > 0) t.description else t.name, t.schema);
        t.registered = true;
    } else if (t.exposure == .deferred) registerDeferred();
}

fn handleMessage(srv: *Server, msg: Str) void {
    const method = json.get(msg, "method");
    const id_raw = json.get(msg, "id");
    if (method) |m| {
        const name = json.str(gpa, m);
        if (id_raw) |rid| {
            if (srv.url.len > 0) return;
            var r: std.ArrayList(u8) = .empty;
            r.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":") catch {};
            r.appendSlice(gpa, rid) catch {};
            if (eq(name, "ping")) {
                r.appendSlice(gpa, ",\"result\":{}}\n") catch {};
            } else if (eq(name, "roots/list")) {
                r.appendSlice(gpa, ",\"result\":{\"roots\":[]}}\n") catch {};
            } else r.appendSlice(gpa, ",\"error\":{\"code\":-32601,\"message\":\"not supported\"}}\n") catch {};
            agent.procWrite(srv.proc, r.items);
        } else if (eq(name, "notifications/tools/list_changed") and srv.state == .ready) {
            unregisterTools(srv);
            srv.tools.clearRetainingCapacity();
            sendRpc(srv, "tools/list", "{}", .list, 0);
        }
        return;
    }
    const id = json.int(id_raw) orelse return;
    var idx: ?usize = null;
    for (pending.items, 0..) |p, i| if (p.server == srv and p.rpc == id) {
        idx = i;
        break;
    };
    const p = pending.swapRemove(idx orelse return);
    if (json.get(msg, "error")) |e| {
        const m = json.str(gpa, json.get(e, "message"));
        const text = if (m.len > 0) m else "server error";
        if (p.kind == .call) return failCall(p.hook, text);
        return fail(srv, text);
    }
    const result = json.get(msg, "result") orelse "{}";
    switch (p.kind) {
        .init => {
            srv.instructions = json.str(gpa, json.get(result, "instructions"));
            sendRpc(srv, "notifications/initialized", "", .notify, 0);
            sendRpc(srv, "tools/list", "{}", .list, 0);
        },
        .list => {
            var it = json.Items.init(json.get(result, "tools") orelse "[]");
            while (it.next()) |t| {
                const name = json.str(gpa, json.get(t, "name"));
                if (name.len == 0) continue;
                srv.tools.append(gpa, .{
                    .name = name,
                    .full = fullName(srv.name, name),
                    .description = std.mem.trim(u8, json.str(gpa, json.get(t, "description")), " \n\t"),
                    .schema = dup(json.get(t, "inputSchema") orelse "{\"type\":\"object\",\"properties\":{}}"),
                    .exposure = toolExposure(srv, name),
                }) catch {};
            }
            if (json.get(result, "nextCursor")) |c| {
                if (c.len > 2 and c[0] == '"') return sendRpc(srv, "tools/list", cat(&.{ "{\"cursor\":", c, "}" }), .list, 0);
            }
            srv.state = .ready;
            registerTools(srv);
            status_dirty = true;
            const waiting = srv.waiting.items;
            srv.waiting = .empty;
            for (waiting) |w| callTool(srv, w.full, w.args, w.hook);
            checkSystemWaits(false);
        },
        .call => agent.reply(p.hook, formatResult(result), @intFromBool(json.isTrue(json.get(result, "isError"))), ""),
        .notify => {},
    }
}

fn formatResult(result: Str) Str {
    var out: std.ArrayList(u8) = .empty;
    var it = json.Items.init(json.get(result, "content") orelse "[]");
    while (it.next()) |c| {
        const kind = json.str(gpa, json.get(c, "type"));
        if (eq(kind, "text")) {
            out.appendSlice(gpa, json.str(gpa, json.get(c, "text"))) catch {};
        } else if (eq(kind, "image")) {
            out.appendSlice(gpa, cat(&.{ "[image ", json.str(gpa, json.get(c, "mimeType")), " omitted]" })) catch {};
        } else if (eq(kind, "resource_link")) {
            out.appendSlice(gpa, cat(&.{ "[resource ", json.str(gpa, json.get(c, "uri")), "]" })) catch {};
        } else if (eq(kind, "resource")) {
            const r = json.get(c, "resource") orelse "{}";
            const t = json.str(gpa, json.get(r, "text"));
            out.appendSlice(gpa, if (t.len > 0) t else r) catch {};
        }
        out.append(gpa, '\n') catch {};
    }
    var text = std.mem.trim(u8, out.items, " \n");
    if (text.len == 0) text = json.get(result, "structuredContent") orelse "(no output)";
    if (text.len > RESULT_LIMIT) {
        var nb: [64]u8 = undefined;
        const half = RESULT_LIMIT / 2;
        text = cat(&.{ text[0..half], "\n…", json.itoa(&nb, text.len - RESULT_LIMIT), " chars truncated…\n", text[text.len - half ..] });
    }
    return text;
}

fn callTool(srv: *Server, full: Str, args: Str, hook: u64) void {
    if (srv.state == .auth) return failCall(hook, cat(&.{ srv.name, " ", SIGN_IN, "; ask the user to sign in" }));
    if (srv.state != .ready) {
        srv.waiting.append(gpa, .{ .full = dup(full), .args = dup(args), .hook = hook }) catch {};
        start(srv);
        return;
    }
    for (srv.tools.items) |t| {
        if (!eq(t.full, full) or t.exposure == .hidden) continue;
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(gpa, "{\"name\":") catch {};
        json.quote(gpa, &b, t.name);
        b.appendSlice(gpa, ",\"arguments\":") catch {};
        const a = std.mem.trim(u8, args, " \n\t");
        b.appendSlice(gpa, if (a.len > 0 and a[0] == '{') a else "{}") catch {};
        b.append(gpa, '}') catch {};
        sendRpc(srv, "tools/call", b.items, .call, hook);
        if (pending.items.len > 0 and pending.items[pending.items.len - 1].hook == hook) {
            pending.items[pending.items.len - 1].full = dup(full);
            pending.items[pending.items.len - 1].args = dup(args);
        }
        return;
    }
    failCall(hook, cat(&.{ "unknown MCP tool ", full, "; use mcp_search to find tools" }));
}

fn routeCall(full: Str, args: Str, hook: u64, cwd: Str) void {
    for (servers.items) |srv| {
        if (!visible(srv, cwd)) continue;
        const prefix = fullName(srv.name, "");
        if (std.mem.startsWith(u8, full, prefix)) return callTool(srv, full, args, hook);
    }
    failCall(hook, cat(&.{ "unknown MCP tool ", full, "; use mcp_search to find tools" }));
}

fn firstLine(s: Str) Str {
    const t = std.mem.trim(u8, s, " \n\t");
    const end = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
    return t[0..@min(end, 200)];
}

fn search(args: Str, hook: u64, cwd: Str) void {
    const query = json.lower(gpa, json.str(gpa, json.get(args, "query")));
    const only = json.str(gpa, json.get(args, "server"));
    const Hit = struct { score: usize, tool: *const Tool };
    var hits: std.ArrayList(Hit) = .empty;
    var out: std.ArrayList(u8) = .empty;
    for (servers.items) |srv| {
        if (!visible(srv, cwd) or (only.len > 0 and !eq(srv.name, only))) continue;
        if (srv.state != .ready) {
            out.appendSlice(gpa, cat(&.{ srv.name, ": ", if (srv.state == .failed) cat(&.{ "failed: ", firstLine(srv.err) }) else if (srv.state == .auth) SIGN_IN ++ "; ask the user to sign in" else "still connecting, search again shortly", "\n" })) catch {};
            start(srv);
            continue;
        }
        for (srv.tools.items) |*t| {
            if (t.exposure == .hidden) continue;
            const hay = json.lower(gpa, cat(&.{ t.full, " ", t.description, " ", srv.description }));
            var score: usize = 0;
            var words = std.mem.tokenizeAny(u8, query, " \t\n");
            var n: usize = 0;
            while (words.next()) |w| {
                n += 1;
                if (std.mem.indexOf(u8, t.full, w) != null) {
                    score += 3;
                } else if (std.mem.indexOf(u8, hay, w) != null) score += 1;
            }
            if (n == 0 or score > 0) hits.append(gpa, .{ .score = score, .tool = t }) catch {};
        }
    }
    var si: usize = 1;
    while (si < hits.items.len) : (si += 1) {
        var j = si;
        while (j > 0 and hits.items[j].score > hits.items[j - 1].score) : (j -= 1) std.mem.swap(Hit, &hits.items[j], &hits.items[j - 1]);
    }
    const brief = query.len == 0 and hits.items.len > 12;
    for (hits.items, 0..) |h, i| {
        if (!brief and i >= 8) break;
        out.appendSlice(gpa, h.tool.full) catch {};
        if (brief) {
            out.appendSlice(gpa, cat(&.{ ": ", firstLine(h.tool.description), "\n" })) catch {};
            continue;
        }
        out.append(gpa, '\n') catch {};
        if (h.tool.description.len > 0) out.appendSlice(gpa, cat(&.{ h.tool.description, "\n" })) catch {};
        out.appendSlice(gpa, cat(&.{ "input: ", h.tool.schema, "\n\n" })) catch {};
    }
    if (hits.items.len == 0) out.appendSlice(gpa, "No matching MCP tools.") catch {};
    agent.reply(hook, std.mem.trim(u8, out.items, " \n"), 0, "");
}

fn section(cwd: Str) Str {
    var out: std.ArrayList(u8) = .empty;
    for (servers.items) |srv| {
        if (!visible(srv, cwd)) continue;
        var deferred = srv.exposure == .deferred;
        for (srv.tools.items) |t| if (t.exposure == .deferred) {
            deferred = true;
        };
        if (!deferred and srv.state != .failed and srv.state != .auth) continue;
        if (out.items.len == 0) out.appendSlice(gpa, "<mcp_servers>\nMCP servers whose tools are not declared to you. Find their tools with mcp_search, then call them with mcp_call.") catch {};
        out.appendSlice(gpa, cat(&.{ "\n- ", srv.name })) catch {};
        const summary = if (srv.description.len > 0) srv.description else firstLine(srv.instructions);
        if (summary.len > 0) out.appendSlice(gpa, cat(&.{ ": ", summary })) catch {};
        switch (srv.state) {
            .connecting, .idle => out.appendSlice(gpa, " (connecting)") catch {},
            .failed => out.appendSlice(gpa, cat(&.{ " (failed: ", firstLine(srv.err), ")" })) catch {},
            .auth => out.appendSlice(gpa, " (" ++ SIGN_IN ++ ")") catch {},
            .ready => {},
        }
    }
    if (out.items.len > 0) out.appendSlice(gpa, "\n</mcp_servers>") catch {};
    return out.items;
}

fn checkSystemWaits(force: bool) void {
    var i: usize = 0;
    while (i < system_waits.items.len) {
        const w = system_waits.items[i];
        var ready = scopeDone(w.cwd) and scopeDone("");
        if (ready) for (servers.items) |srv| {
            if (visible(srv, w.cwd) and srv.exposure == .direct and srv.state == .connecting) ready = false;
        };
        if (ready or force) {
            agent.reply(w.hook, section(w.cwd), 0, "");
            _ = system_waits.swapRemove(i);
            continue;
        }
        i += 1;
    }
}

fn scopeDone(scope: Str) bool {
    if (!env_ready) return false;
    for (config_reads.items) |r| if (eq(r.scope, scope)) return false;
    return true;
}

fn onSystem(ev: agent.Event) void {
    const cwd = dup(ev.str(F.cwd));
    if (env_ready) {
        readConfig("");
        readConfig(cwd);
    }
    for (servers.items) |srv| if (visible(srv, cwd) and srv.state == .idle) start(srv);
    system_waits.append(gpa, .{ .hook = ev.uint(F.id), .cwd = cwd }) catch {};
    agent.timer(SYSTEM_WAIT_TIMER, 2500, false);
    checkSystemWaits(false);
}

const readHandle = oauth.readHandle;
const header = oauth.header;

const SIGN_IN = "needs sign-in · open /mcp and press ctrl+l";

fn needAuth(srv: *Server, msg: Str) void {
    srv.state = .auth;
    srv.err = if (msg.len > 0) dup(msg) else SIGN_IN;
    for (srv.waiting.items) |w| failCall(w.hook, cat(&.{ srv.name, " ", SIGN_IN }));
    srv.waiting.clearRetainingCapacity();
    status_dirty = true;
    checkSystemWaits(false);
}

fn unauthorized(srv: *Server, www: Str) void {
    var i: usize = 0;
    while (i < pending.items.len) {
        const q = pending.items[i];
        if (q.server == srv) {
            if (q.kind == .call) srv.waiting.append(gpa, .{ .full = q.full, .args = q.args, .hook = q.hook }) catch {};
            _ = pending.swapRemove(i);
            continue;
        }
        i += 1;
    }
    unregisterTools(srv);
    if (oauth.unauthorized(srv.name, srv.url, www, srv)) {
        srv.state = .connecting;
        srv.err = "";
        status_dirty = true;
        return;
    }
    needAuth(srv, "");
}

fn onAuth(ctx: *anyopaque, outcome: oauth.Outcome, msg: Str) void {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    switch (outcome) {
        .waiting => {
            srv.state = .auth;
            srv.err = dup(msg);
            status_dirty = true;
        },
        .ok => {
            srv.state = .idle;
            start(srv);
        },
        .failed => needAuth(srv, msg),
    }
}

fn maybeReady() void {
    if (env_ready or !oauth.loaded or !env_got) return;
    env_ready = true;
    readConfig("");
    for (system_waits.items) |w| readConfig(w.cwd);
}

fn onResult(ev: agent.Event) void {
    const id = ev.uint(F.id);
    const status = ev.uint(F.status);
    if (id == env_req and id != 0) {
        env_req = 0;
        env_got = true;
        var cursor: usize = 0;
        while (ev.nextField(F.item, &cursor)) |kv| {
            const i = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            env_cache.append(gpa, .{ dup(kv[0..i]), dup(kv[i + 1 ..]) }) catch {};
        }
        maybeReady();
        return;
    }
    if (oauth.onResult(ev)) return maybeReady();
    for (config_reads.items, 0..) |r, i| if (r.req == id) {
        const text = readHandle(ev);
        _ = config_reads.swapRemove(i);
        loaded_scopes.append(gpa, r.scope) catch {};
        if (status == 0 and text.len > 0) loadConfig(text, r.scope);
        for (servers.items) |srv| {
            for (system_waits.items) |w| if (visible(srv, w.cwd) and srv.state == .idle) start(srv);
        }
        checkSystemWaits(false);
        return;
    };
    for (servers.items) |srv| if (srv.proc_req == id and id != 0) {
        srv.proc_req = 0;
        if (status != 0) return fail(srv, ev.str(F.text));
        srv.proc = ev.uint(F.handle);
        initialize(srv);
        return;
    };
    for (pending.items, 0..) |p, i| if (p.fetch == id and id != 0) {
        const srv = p.server;
        const body = readHandle(ev);
        const sid = header(ev, "Mcp-Session-Id");
        if (sid.len > 0) srv.session = dup(sid);
        if (p.kind == .notify) {
            _ = pending.swapRemove(i);
            return;
        }
        if (ev.str(F.text).len > 0 and status == 0) {
            _ = pending.swapRemove(i);
            return fail(srv, ev.str(F.text));
        }
        if (status == 401) {
            if (p.kind == .call) srv.waiting.append(gpa, .{ .full = p.full, .args = p.args, .hook = p.hook }) catch {};
            _ = pending.swapRemove(i);
            return unauthorized(srv, header(ev, "WWW-Authenticate"));
        }
        if (status < 200 or status >= 300) {
            _ = pending.swapRemove(i);
            var nb: [32]u8 = undefined;
            const msg = cat(&.{ "HTTP ", json.itoa(&nb, status) });
            if (p.kind == .call) return failCall(p.hook, msg);
            return fail(srv, msg);
        }
        if (std.mem.indexOf(u8, header(ev, "Content-Type"), "event-stream") != null) {
            var lines = std.mem.splitScalar(u8, body, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "data:")) handleMessage(srv, std.mem.trim(u8, line[5..], " \r"));
            }
        } else handleMessage(srv, body);
        for (pending.items, 0..) |q, j| if (q.fetch == id) {
            _ = pending.swapRemove(j);
            if (q.kind == .call) failCall(q.hook, "no reply from the server");
            break;
        };
        return;
    };
}

fn onProc(ev: agent.Event) void {
    const h = ev.uint(F.handle);
    for (servers.items) |srv| {
        if (srv.proc != h or h == 0) continue;
        if (eq(ev.str(F.event), "exit")) {
            var nb: [48]u8 = undefined;
            return fail(srv, cat(&.{ "server exited with status ", json.itoa(&nb, ev.uint(F.status)) }));
        }
        srv.rbuf.appendSlice(gpa, ev.str(F.data)) catch {};
        while (std.mem.indexOfScalar(u8, srv.rbuf.items, '\n')) |nl| {
            const line = dup(std.mem.trim(u8, srv.rbuf.items[0..nl], " \r"));
            const rest = srv.rbuf.items.len - nl - 1;
            std.mem.copyForwards(u8, srv.rbuf.items[0..rest], srv.rbuf.items[nl + 1 ..]);
            srv.rbuf.shrinkRetainingCapacity(rest);
            if (line.len > 0 and line[0] == '{') handleMessage(srv, line);
            gpa.free(line);
        }
        return;
    }
}

fn onHook(ev: agent.Event) void {
    const event = ev.str(F.event);
    const id = ev.uint(F.id);
    if (eq(event, "system")) return onSystem(ev);
    if (!eq(event, "tool")) return;
    const name = ev.str(F.name);
    const args = ev.str(F.args);
    const cwd = dup(ev.str(F.cwd));
    if (eq(name, "mcp_search")) return search(args, id, cwd);
    if (eq(name, "mcp_call")) {
        const tool = json.str(gpa, json.get(args, "tool"));
        if (tool.len == 0) return failCall(id, "expected tool, the full MCP tool name from mcp_search");
        return routeCall(tool, json.get(args, "arguments") orelse "{}", id, cwd);
    }
    routeCall(name, args, id, cwd);
}

fn emitStatus() void {
    status_dirty = false;
    var out: std.ArrayList(u8) = .empty;
    for (servers.items) |srv| {
        if (srv.scope.len > 0 and findServer(srv.name, "") != null and srv.disabled) continue;
        const state = if (srv.disabled) "disabled" else @tagName(srv.state);
        var nb: [24]u8 = undefined;
        out.appendSlice(gpa, cat(&.{ srv.name, "\t", state, "\t", json.itoa(&nb, srv.tools.items.len), "\t", @tagName(srv.exposure), "\t", srv.scope, "\t", firstLine(srv.err), "\t" })) catch {};
        for (srv.tools.items, 0..) |t, i| {
            if (out.items.len > 14 * 1024) break;
            if (i > 0) out.append(gpa, ',') catch {};
            out.appendSlice(gpa, t.name) catch {};
            if (t.exposure != srv.exposure) out.appendSlice(gpa, cat(&.{ " [", @tagName(t.exposure), "]" })) catch {};
        }
        out.append(gpa, '\n') catch {};
    }
    if (out.items.len == 0) out.appendSlice(gpa, "-") catch {};
    agent.emit_scoped("agl.mcp:status", out.items[0..@min(out.items.len, 16 * 1024)], true, .global);
}

fn onBus(ev: agent.Event) void {
    const target = ev.str(F.data);
    if (eq(ev.str(F.name), "agl.mcp:login")) {
        for (servers.items) |srv| if (eq(srv.name, target) and srv.url.len > 0) oauth.login(srv.name, srv.url, srv);
        return;
    }
    if (!eq(ev.str(F.name), "agl.mcp:reconnect")) return;
    for (servers.items) |srv| {
        if (target.len > 0 and !eq(srv.name, target)) continue;
        if (srv.proc != 0) agent.procKill(srv.proc);
        srv.proc = 0;
        if (srv.state != .idle) {
            srv.state = .failed;
            srv.err = "reconnecting";
        }
        start(srv);
    }
}

pub fn onEvent(ev: agent.Event) void {
    if (!is_server and ev.kind != .init) return ui.onEvent(ev);
    switch (ev.kind) {
        .init => {
            is_server = agent.is_server(ev);
            if (!is_server) return ui.onEvent(ev);
            home = dup(ev.str(F.cwd));
            env_req = agent.request("env").send();
            oauth.notify = onAuth;
            oauth.init(home);
            agent.hook("system", 50);
            agent.subscribe("agl.mcp:reconnect");
            agent.subscribe("agl.mcp:login");
            status_dirty = true;
        },
        .hook => onHook(ev),
        .result => onResult(ev),
        .proc => onProc(ev),
        .bus => onBus(ev),
        .timer => if (ev.uint(F.id) == SYSTEM_WAIT_TIMER) checkSystemWaits(true),
        else => {},
    }
}

pub fn afterEvents() void {
    if (is_server and status_dirty) emitStatus();
    if (!is_server) ui.afterEvents();
}

comptime {
    _ = agent;
}
