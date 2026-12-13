# `lib/mcp_registry/documents`

Keeps a copy of each server's llms.txt and AGENTS.md, and fetches them again on
a timer.

- `document.ex`: One fetched file, stored by its URL.
- `scheduler.ex`: Checks the files on a timer, and once a day works out again
  which listing points at which file.

## See it live

- [llms.txt](https://ai.mcpharbor.dev/llms.txt): how an agent uses the registry
- [an example server page](https://ai.mcpharbor.dev/servers/io.github.upstash/context7): one listing, as visitors see it
