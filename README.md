# AGL Extensions

Two independent plugins for AGL:

- **[MCP](plugins/mcp)** connects MCP servers over stdio or HTTP. Use `/mcp` to inspect tools, reconnect or sign in with OAuth.
- **[Bash Codemode](plugins/codemode)** lets the model compose agent tools in Bash and filter results before returning them. It works without MCP and runs with full shell access.

## Build

Run `make` with a built AGL checkout at `../agl`, or use `make AGL=/path/to/agl`. The build uses AGL's plugin builder and Zig SDK, plus `zip`.

The output is `agl-extensions.bundle`, a ZIP containing [bundle.json](bundle.json) and the two unsigned, precompiled `.plugin` files. The bundle format is a preview; AGL does not yet install it directly. Both plugins also ship with AGL today.
