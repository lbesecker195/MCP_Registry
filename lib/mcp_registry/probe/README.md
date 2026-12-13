# `lib/mcp_registry/probe`

Asks remote servers which tools they have, so listings can show them.

- `runner.ex`: Walks the remote listings a batch at a time and asks each for its
  tools.
- `scheduler.ex`: Runs a batch on a timer.

## See it live

- [all MCP servers](https://ai.mcpharbor.dev/servers): every listing
- [Filesystem MCP server](https://ai.mcpharbor.dev/servers/io.github.modelcontextprotocol/server-filesystem): one listing, as visitors see it
