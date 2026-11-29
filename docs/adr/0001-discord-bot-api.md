# Use the official Discord bot API

**Status:** Superseded. dcbuf now uses a personal Discord account for all reads and posts. See the [README](../../README.md) for authentication and account risks. The decision below is historical.

## Context

The editor interaction should feel like SlackBuf: navigate a hierarchy in the current window, compose in the same buffer, and send with a write. The authentication model does not carry over. Discord forbids automating ordinary accounts as [self-bots](https://support.discord.com/hc/en-us/articles/115002192352-Automated-User-Accounts-Self-Bots). Standard OAuth2 identity scopes do not turn the editor into a full personal Discord client.

## Decision

Use documented Discord REST endpoints with a server-installed bot. Go owns HTTP, permission checks and the bot token. Lua owns navigation, draft and rendering and talks to a small CLI over stdio. Neovim's `vim.system` provides asynchronous requests without a plugin dependency. Do not inspect browser sessions, store tokens, require an administrator grant, or cache messages on disk. A write is confirmed by Discord before it appears in history. Ambiguous writes keep the draft and require explicit reconciliation before retry.

## Consequences

The editor can only see what the bot can see, and posts are visibly from the bot. Message Content Intent is required for general guild history. The first release uses explicit refresh rather than a Gateway connection or background polling. This scopes credentials, network traffic and failure handling independently of future live updates.
