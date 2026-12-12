const std = @import("std");
const a = @import("agent");
comptime {
    _ = a;
}
const F = a.F;
const Str = []const u8;
const mem = std.mem;
const alloc = std.heap.wasm_allocator;
const limit = 40000;
const script =
    \\umask 077
    \\__agl_dir=$(mktemp -d /tmp/agl-code.XXXXXXXX) || exit 1
    \\readonly __agl_dir
    \\trap 'rm -rf -- "$__agl_dir"' EXIT
    \\trap 'exit 130' TERM INT
    \\exec 3>&1
    \\printf '%s\n' "$__agl_dir"
    \\tool() {
    \\  local f status
    \\  f=$(mktemp "$__agl_dir/q.XXXXXXXX") || return 1
    \\  local args='{}'
    \\  printf '%s\n%s' "$1" "${2-$args}" >"$f" || return 1
    \\  printf '%s\n' "${f##*/}" >&3
    \\  while [[ ! -f $f.out ]]; do sleep 0.01; done
    \\  { IFS= read -r status; cat; } <"$f.out"
    \\  return "$status"
    \\}
    \\api() { tool @api "${1-}"; }
    \\( set -o pipefail; eval "$1" ) </dev/null 2>&1 | head -c 40001 >"$__agl_dir/output"
    \\rc=${PIPESTATUS[0]}
    \\printf '.\n'
    \\cat "$__agl_dir/output"
    \\exit "$rc"
;

const Request = struct {
    id: u64,
    file: Str,
    phase: enum { read, call, write } = .read,
};
const Run = struct {
    hook: u64 = 0,
    start: u64 = 0,
    proc: u64 = 0,
    dir: Str = "",
    output: bool = false,
    buf: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(Request) = .empty,

    fn finish(self: *Run, msg: Str, status: u64) void {
        if (self.proc != 0) a.procKill(self.proc);
        _ = a.request("timer.clear").uint(F.index, self.hook).send();
        a.reply(self.hook, msg, status, "");
        for (self.pending.items) |q| alloc.free(q.file);
        self.pending.deinit(alloc);
        self.buf.deinit(alloc);
        alloc.free(self.dir);
        self.* = .{};
    }

    fn chunk(self: *Run, data: Str) void {
        for (data, 0..) |c, i| {
            if (self.output) {
                self.buf.appendSlice(alloc, data[i..][0..@min(data.len - i, limit + 1 - self.buf.items.len)]) catch return self.finish("out of memory", 1);
                return;
            }
            if (c != '\n') {
                if (self.buf.items.len >= 128) return self.finish("invalid tool frame", 1);
                self.buf.append(alloc, c) catch return self.finish("out of memory", 1);
                continue;
            }
            const line = self.buf.items;
            defer self.buf.clearRetainingCapacity();
            if (self.dir.len == 0) {
                if (!mem.startsWith(u8, line, "/tmp/agl-code.") or mem.indexOfScalar(u8, line[5..], '/') != null) return self.finish("invalid tool directory", 1);
                self.dir = alloc.dupe(u8, line) catch return self.finish("out of memory", 1);
            } else if (mem.eql(u8, line, ".")) {
                self.output = true;
            } else {
                if (!mem.startsWith(u8, line, "q.") or mem.indexOfScalar(u8, line, '/') != null or self.pending.items.len >= 16) return self.finish("invalid or excessive tool requests", 1);
                const file = mem.concat(alloc, u8, &.{ self.dir, "/", line, ".out" }) catch return self.finish("out of memory", 1);
                self.pending.append(alloc, .{ .file = file, .id = a.readFile(file[0 .. file.len - 4]) }) catch return self.finish("out of memory", 1);
            }
        }
    }

    fn result(self: *Run, ev: a.Event) void {
        const id = ev.uint(F.id);
        const failed = ev.uint(F.status) != 0;
        if (self.start == id) {
            if (failed) return self.finish(ev.str(F.text), 1);
            self.proc = ev.uint(F.handle);
            self.start = 0;
            return;
        }
        for (self.pending.items, 0..) |*q, i| {
            if (q.id != id) continue;
            switch (q.phase) {
                .read => {
                    const size = ev.uint(F.size);
                    if (failed or size > 53000) return self.finish("cannot read tool request or arguments too large", 1);
                    const data = alloc.alloc(u8, @intCast(size)) catch return self.finish("out of memory", 1);
                    defer alloc.free(data);
                    if (a.read_handle(ev.uint(F.handle), 0, data) != data.len) return self.finish("incomplete tool request", 1);
                    const sep = mem.indexOfScalar(u8, data, '\n') orelse return self.finish("invalid tool request", 1);
                    const name = data[0..sep];
                    const args = data[sep + 1 ..];
                    q.phase = .call;
                    q.id = if (mem.eql(u8, name, "@api")) a.listTools(self.hook, args) else a.callTool(self.hook, name, args);
                },
                .call => {
                    const body = mem.concat(alloc, u8, &.{ if (failed) "1\n" else "0\n", ev.str(F.text), "\n" }) catch return self.finish("out of memory", 1);
                    defer alloc.free(body);
                    q.phase = .write;
                    q.id = a.writeFile(q.file, body);
                },
                .write => {
                    if (failed) return self.finish("could not deliver tool result", 1);
                    alloc.free(q.file);
                    _ = self.pending.swapRemove(i);
                },
            }
            return;
        }
    }
};

var runs = [_]Run{.{}} ** 8;

pub fn onEvent(ev: a.Event) void {
    const id = ev.uint(F.id);
    switch (ev.kind) {
        .init => a.tool("codemode", "Run a Bash script in the working directory. Use api to list tools, api NAME for JSON schema, tool NAME 'JSON' for text (nonzero on error). For MCP use tool mcp-search and tool mcp-call. Combine calls with pipes, command substitution, & and wait (up to 8 parallel). Only final stdout/stderr is returned, up to 40 KB. Full shell access, 120s deadline.",
            \\{"type":"object","properties":{"code":{"type":"string","description":"Bash script"}},"required":["code"]}
        ),
        .hook => {
            if (mem.eql(u8, ev.str(F.event), "cancel")) {
                for (&runs) |*r| if (r.hook == id) return r.finish("cancelled", 1);
                return;
            }
            if (!ev.is("codemode")) return;
            const code = a.json.str(alloc, a.json.get(ev.str(F.args), "code"));
            defer alloc.free(code);
            if (code.len == 0 or mem.indexOfScalar(u8, code, 0) != null) return a.reply(id, "expected Bash code", 1, "");
            for (&runs) |*r| {
                if (r.hook != 0) continue;
                r.hook = id;
                r.start = a.procStartClean(&.{ "/bin/bash", "--noprofile", "--norc", "-c", script, "codemode", code }, &.{}, ev.str(F.cwd));
                a.timer(id, 120000, false);
                return;
            }
            a.reply(id, "all codemode slots are busy", 1, "");
        },
        .result => {
            defer if (ev.uint(F.handle) != 0 and ev.field(F.size) != null) a.release(ev.uint(F.handle));
            for (&runs) |*r| if (r.hook != 0) r.result(ev);
        },
        .timer => for (&runs) |*r| {
            if (r.hook == id) return r.finish("codemode timed out", 1);
        },
        .proc => for (&runs) |*r| {
            if (r.proc != ev.uint(F.handle)) continue;
            if (!mem.eql(u8, ev.str(F.event), "exit")) return r.chunk(ev.str(F.data));
            r.proc = 0;
            if (!r.output) return r.finish("Bash stopped before producing output", 1);
            if (r.buf.items.len > limit) {
                r.buf.shrinkRetainingCapacity(limit);
                r.buf.appendSlice(alloc, "\n[truncated]") catch {};
            }
            const status = ev.uint(F.status);
            if (status != 0) {
                var num: [24]u8 = undefined;
                r.buf.appendSlice(alloc, "\n[exit code ") catch {};
                r.buf.appendSlice(alloc, a.json.itoa(&num, status)) catch {};
                r.buf.append(alloc, ']') catch {};
            }
            return r.finish(r.buf.items, status);
        },
        else => {},
    }
}
