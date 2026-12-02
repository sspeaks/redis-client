# Report a standalone transport failure distinctly from a close

A standalone client whose connection fails does not reconnect. Its multiplexer stays dead, and every later command returns `RedisTransportError` holding the `MultiplexerDead` cause. `RedisClientClosed` is reserved for a client the caller closed with `closeStandaloneClient` (or that `withStandaloneClient` or `runRedis` closed).

We chose a distinct error over reconnecting because a standalone client owns exactly one connection and its caller decides the lifecycle: an implicit reconnect would hide that queued writes may or may not have run, and ADR-0002 already rules out implicit reconnects on cancellation. Callers that want reconnection create a new client, as `runRedis` does per call. The cluster client keeps replacing dead multiplexers, because there the multiplexer pool owns connections, not the caller.

The failure classification itself is shared: every runner maps a dead multiplexer to `RedisTransportError`. Only the closed flag, which is client state rather than a property of the exception, turns it into `RedisClientClosed`.

Amended by ADR-0009: a client may opt in to reconnecting between commands. This ADR still describes the default.

Amended by ADR-0012: the cluster client no longer resubmits a command whose outcome is unknown either. It replaces dead multiplexers but retries only commands that were never sent.
