# AGL Extensions

Optional first-party plugins for AGL, distributed as one bundle:

- **[MCP](plugins/mcp)** connects MCP servers over stdio or HTTP. Use `/mcp` to inspect tools, reconnect or sign in with OAuth.
- **[Bash Codemode](plugins/codemode)** lets the model compose agent tools in Bash and filter results before returning them. It works without MCP and runs with full shell access.

## Install

```sh
agent install github:jainambhavasar/agl-extensions
```

`/plugins` shows the bundle as a folder. Enable, disable or remove the whole bundle or any plugin in it. `agent update` installs the latest release and keeps individually removed plugins removed. `agent install` again restores them.

While this repository is private, set `GH_TOKEN` (for example `GH_TOKEN=$(gh auth token)`).

## Build

Run `make` with a built AGL checkout at `../agl`, or `make AGL=/path/to/agl`. It builds every plugin under `plugins/` and packs `agl-extensions.bundle` from [bundle](bundle) with `agent plugin bundle`. Publish it as a release asset:

```sh
gh release create v0.1.0 agl-extensions.bundle
```
