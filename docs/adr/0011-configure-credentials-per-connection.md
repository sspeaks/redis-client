# Configure credentials per connection, not at runtime, on multiplexed clients

Amends [0009](0009-opt-in-standalone-reconnect.md).

Redis credentials belong to a connection. A multiplexed client shares each connection among all its callers and replaces connections that die. So a client that multiplexes takes its credentials once, in its config, and authenticates every connection it opens before first use, including each connection an opt-in reconnect (ADR-0009) opens. Configuration is `standaloneAuthentication :: Maybe Authentication` in `StandaloneConfig` and `clusterAuthentication :: Maybe Authentication` in `ClusterConfig`. The separate `*WithAuthentication` construction functions are removed.

Runtime `auth` is rejected on `StandaloneCommandClient`, as it already was on `ClusterCommandClient`. It fails with `RedisUnsupportedOperation` holding `RuntimeAuthenticationUnsupported`. A runtime `AUTH` on a shared connection would switch the user for every concurrent caller, and the next reconnect would silently drop it. `RedisCommandClient` keeps runtime `auth`, because it owns one connection and runs one caller's commands in sequence.

The credentials type is renamed from `ClusterAuthentication` to `Authentication` (`Password`, `ACL`), and its failure from `ClusterAuthenticationException` to `AuthenticationFailed`, because standalone clients use them too.

## Considered Options

- **Keep runtime `auth` on standalone and replay the last `AUTH` after a reconnect:** rejected. The client would carry hidden credential state, and concurrent callers would still race on which user the shared connection runs as.
- **One shared connection-settings record (connector, deadline, credentials) embedded in both configs:** rejected. The standalone config holds its connector, but the cluster client takes its connector as a separate argument so `ClusterConfig` stays unparameterised and showable. That leaves only the deadline and credentials to share, which is too little to justify another type.
