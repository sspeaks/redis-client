# Let a standalone client opt in to reconnecting between commands

ADR-0007 keeps a standalone client dead after a transport failure. That stays the default. A long-running application that keeps one client for its whole life can now opt in, with `standaloneReconnect` in `StandaloneConfig`, to having the client replace a dead connection itself. It is `Nothing` by default.

The opt-in client reconnects only between commands. The command that saw the failure still returns `RedisTransportError` and is never retried, so the caller still learns that a write may or may not have run: the reason ADR-0007 gave against an implicit reconnect. The next command that finds the connection dead reconnects before it runs; concurrent callers wait on one lock, so there is one reconnect and the dead transport is closed exactly once. Cancellation never reconnects (ADR-0002): a reconnect is triggered only by finding the multiplexer dead, and a caller cancelled while reconnecting releases the lock to the next caller. Closing stays terminal and later commands return `RedisClientClosed`.

The first attempt is immediate. Later attempts back off exponentially from `reconnectBaseDelay`, doubling up to `reconnectMaxDelay`, for at most `reconnectMaxAttempts` attempts per outage. `defaultStandaloneReconnect` uses a 100 ms base delay, a 5 s maximum delay and 10 attempts, about 21 seconds of retrying: enough to ride out a Redis restart or failover without retrying forever. Once the attempts run out, the reconnecting command returns the last connection failure and the client stays dead, as a non-reconnecting client does, until it is closed.

We chose a config option over a separate client type so the opt-in client keeps the standalone API, and reconnecting lazily on the next command over a background reconnect thread so the client owns no extra thread and an idle client makes no connection attempts.

Amended by ADR-0011: a reconnect authenticates the new connection with the configured credentials.

Amended by ADR-0012: the rule that the command which saw the failure is never retried now covers the cluster client as well. Reconnecting moves into the node connection, which the standalone client and the cluster pool share.
