# Revision history for hask-redis-mux

## 0.3.1.0 -- 2026-12-24

*   **Host names without a dot**
    *   Every client and connector can connect to a host name without a dot,
        such as a Docker Compose service called `redis`. The connection used
        to stop with `no address found for: redis`.
    *   Names are now looked up by the operating system's resolver instead of
        the `dns` package, so the hosts file and DNS search domains apply too.
    *   IPv6 is still not supported. An IPv6 address, or a name that has only
        IPv6 addresses, stops at once with `no IPv4 address found for: ...`.
    *   Removed the `dns` dependency.
*   **Host names with several addresses**
    *   When an address refuses the connection or is unreachable, the next one
        is tried. Only the first address used to be tried. All of them share
        the connection deadline, so an address that never answers can still
        use it up.
*   **TLS names and addresses**
    *   A host name may end in a dot, as in `redis.example.com.`. The
        certificate used to be refused.
    *   An IPv4 address is accepted when the certificate lists that address and
        no DNS names. Such a certificate used to be refused.

## 0.3.0.0 -- 2026-12-24

*   **Breaking: credentials are configured per connection (ADR-0011)**
    *   Renamed the credentials types, because standalone clients use them
        too:
        *   `ClusterAuthentication` → `Authentication`
        *   `ClusterPassword` → `Password`
        *   `ClusterACL` → `ACL`
        *   `ClusterAuthenticationException` → `AuthenticationFailed` (the
            exception type; its constructor `ClusterAuthenticationFailed` →
            `AuthenticationFailed`)
        *   `ClusterRuntimeAuthenticationUnsupported` →
            `RuntimeAuthenticationUnsupported`

        `Show` still redacts the credentials. The new names are exported from
        `Database.Redis`, `Database.Redis.Connector`,
        `Database.Redis.Cluster.Client` and `Database.Redis.Standalone`.
    *   Removed the separate authenticated constructors. Set the credentials
        in config and use the plain constructor:
        *   `createClusterClientWithAuthentication config credentials` →
            `createClusterClient config { clusterAuthentication = Just credentials }`
        *   `withClusterClientAuthentication config credentials` →
            `withClusterClient config { clusterAuthentication = Just credentials }`
        *   `createPoolWithAuthentication config credentials` →
            `createPool config { poolAuthentication = Just credentials }`
    *   New config fields, each `Nothing` for no authentication:
        *   `standaloneAuthentication :: Maybe Authentication` in
            `StandaloneConfig` (`Nothing` in `defaultStandaloneConfig`). The
            standalone client authenticates its connection before the first
            command, and authenticates again every connection an opt-in
            reconnect opens. A rejected credential on reconnect is returned
            as `RedisTransportError` holding `AuthenticationFailed`, as at
            construction.
        *   `clusterAuthentication :: Maybe Authentication` in
            `ClusterConfig`. Every pooled, multiplexed and dedicated cluster
            connection uses it; it replaces `poolAuthentication` in
            `clusterPoolConfig`.
        *   `poolAuthentication :: Maybe Authentication` in `PoolConfig`, read
            by `createPool`.
    *   Behaviour change: runtime `auth` on a standalone client
        (`StandaloneCommandClient`) is now rejected with
        `RedisLifecycleError (RedisUnsupportedOperation cause)`, where `cause`
        is `RuntimeAuthenticationUnsupported`, as on a cluster client. A
        runtime `AUTH` on the shared connection switched the user for every
        concurrent caller and was lost on reconnect. Set
        `standaloneAuthentication` instead. `auth` on a sequential
        `RedisCommandClient` is unchanged.

*   **Breaking: supported modules are separated from internal ones (ADR-0010)**
    *   The main library re-exports only supported modules, which follow the
        PVP. Modules with `Internal` in their name carry no stability promise
        and are available only from the new public sub-library
        `hask-redis-mux:internal`. Add `hask-redis-mux:internal` to
        `build-depends` if you need them.
    *   `Database.Redis.Internal.Multiplexer` and
        `Database.Redis.Internal.MultiplexPool` are no longer re-exported by
        the main library; depend on `hask-redis-mux:internal` instead.
    *   The `hask-redis-mux:cluster` sub-library is now private. Replace a
        dependency on it with `hask-redis-mux` for the supported modules and
        `hask-redis-mux:internal` for the `Internal` ones.
    *   `Database.Redis.Cluster.Client`:
        *   Removed `ClusterError` and its pattern synonyms `MovedError`,
            `AskError`, `ClusterDownError`, `TryAgainError`,
            `CrossSlotError`, `RedisCommandError`, `MaxRetriesExceeded`,
            `TopologyError`, `ConnectionError`, `ConnectionTimeoutError`,
            `ClusterAuthenticationError` and `ClusterClientClosed`. Use
            `RedisClientError` and match its constructors directly:
            `RedisClusterError (RedisMoved slot host port)`,
            `RedisClusterError (RedisAsk slot host port)`,
            `RedisClusterError (RedisClusterDown message)`,
            `RedisClusterError (RedisTryAgain message)`,
            `RedisClusterError (RedisCrossSlot message)`,
            `RedisServerError message`,
            `RedisClusterError (RedisRetryExhausted attempts lastError)`,
            `RedisClusterError (RedisTopologyFailure message)`,
            `RedisTransportError cause` (for connection, setup-timeout and
            cluster-authentication failures; recover the cause with
            `fromException`) and
            `RedisLifecycleError RedisClientClosed`.
        *   Moved `executeKeyedClusterCommandUsingDelay` and
            `executeKeylessClusterCommandUsingDelay` to
            `Database.Redis.Cluster.Internal.ClientImplementation`. Use
            `executeKeyedClusterCommand` and `executeKeylessClusterCommand`.
        *   Moved `RedirectionInfo (..)` and `parseRedirectionError` to
            `Database.Redis.Cluster.Internal.ClientImplementation`.
            `forwardClusterFrame` stays supported and handles redirects for
            protocol adapters.
    *   `Database.Redis.Command`:
        *   `RedisCommandClient` is abstract: its constructor and
            `unRedisCommandClient` are no longer exported. Run a program with
            `runRedisCommandClient`. `ClientState` is exported without its
            constructor.
        *   Moved the `ClientState` constructor, the `RedisCommandClient`
            constructor and `unRedisCommandClient`, `wrapInRay`, `showBS`,
            `parseWith`, `parseManyWith`, `encodeSetBuilder` and
            `encodeGetBuilder` to the new module
            `Database.Redis.Command.Internal`. Use `encodeCommand` or
            `encodeCommandBuilder` to encode a command.
        *   Removed `geoRadiusFlagToList`, `geoSearchFromToList`,
            `geoSearchByToList` and `geoSearchOptionToList`. The geo commands
            take the flag types directly.
    *   Configuration:
        *   Removed `standaloneMultiplexerCount` from `StandaloneConfig`. It
            was never read; a standalone client has one multiplexer.
        *   Removed `maxRetries` from `PoolConfig`. It was never read; set
            `clusterMaxRetries` in `ClusterConfig`.
        *   Removed `useTLS` from `PoolConfig`. It only chose the phase a
            setup timeout reported. The new `Client` method
            `connectionSetupPhase` supplies it per transport:
            `TLSConnectionSetup` for `TLSClient`, `PlaintextConnectionSetup`
            for `PlainTextClient`, and `ConnectorSetup` by default.
    *   `Database.Redis` no longer re-exports `reconnectBackoffDelays`; import
        it from `Database.Redis.Standalone`.
    *   New `isConnectionLost :: RedisClientError -> Bool`, exported from
        `Database.Redis.Standalone` and `Database.Redis`, tells a command that
        failed because the connection was lost from one on a client the caller
        closed (`RedisClientClosed`). Use it instead of matching the internal
        `MultiplexerDead` cause.
*   **Breaking: commands return their natural result types**
    *   Every `RedisCommands` method, and every command in
        `Database.Redis.Env`, now returns one fixed type that matches its
        reply instead of any `FromResp a`. Discarded and printed results no
        longer need annotations: `_ <- set "k" "v"`, `void (del ["k"])` and
        `n <- incr "k"; liftIO (print n)` compile as written.
    *   Types: `()` for `auth`, `set`, `psetex`, `bulkSet`, `flushAll`,
        `setex`, `rename`, `pfmerge`, `lset`, `ltrim` and `clientSetInfo`;
        `Integer` for `decr`, `dbsize`, `del`, `exists`, `incr`, `append`,
        `strlen`, `incrby`, `decrby`, `hset`, `lpush`, `ttl`, `unlink`,
        `pfcount`, `rpush`, `sadd`, `scard`, `srem`, `hdel`, `hlen`,
        `hincrby`, `llen`, `linsert`, `lrem`, `zadd`, `zrem`, `zcard`,
        `zcount`, `zrangestore`, `geoadd` and `geosearchstore`; `Bool` for `setnx`, `hexists`,
        `expire`, `persist`, `renamenx`, `pfadd`, `sismember` and `hsetnx`;
        `ByteString` for `ping` and `keyType`; `Maybe ByteString` for `get`,
        `getdel`, `getex`, `hget`, `lindex`, `lpop`, `rpop`, `spop` and
        `srandmember`; `[ByteString]` for `lrange`, `smembers`, `sdiff`,
        `sinter`, `sunion`, `hkeys`, `hvals` and `zrange`;
        `[Maybe ByteString]` for `mget`, `hmget` and `geohash`;
        `[(ByteString, ByteString)]` for `hgetall`; `Double` for
        `incrbyfloat`, `hincrbyfloat` and `zincrby`; `Maybe Double` for
        `zscore` and `geodist`; `Maybe Integer` for `zrank` and `zrevrank`;
        `[Maybe (Double, Double)]` for `geopos`; and raw `RespData` for
        `clusterSlots` and the `georadius*`/`geosearch` queries, whose reply
        shape depends on their flags.
    *   Commands that return stored values gain an `…As` variant that decodes
        the reply to any `FromResp` type: `getAs`, `mgetAs`, `getdelAs`,
        `getexAs`, `hgetAs`, `hmgetAs`, `hvalsAs`, `hgetallAs`, `lrangeAs`,
        `lindexAs`, `lpopAs`, `rpopAs`, `smembersAs`, `spopAs`,
        `srandmemberAs`, `sdiffAs`, `sinterAs`, `sunionAs` and `zrangeAs`.
        A reply that does not match the requested type still fails with
        `RedisConversionError`.
    *   New `FromResp` instances for `Double`, `Maybe Double`,
        `Maybe Integer`, `[Maybe ByteString]`, `[(ByteString, ByteString)]`
        and `[Maybe (Double, Double)]`.
    *   `CommandDescriptor` and the single interpreter are unchanged
        (ADR-0003); standalone, cluster, sequential and environment backends
        all get the new types.
    *   Migration: remove the result annotation. If you decoded a stored value
        to another type (say `Maybe Text`), call the `…As` variant, e.g.
        `Redis.getAs "k" :: m (Maybe Text)`. If you decoded a count, flag or
        status to another type, decode the natural result instead, e.g.
        compare `del`'s `Integer` with `0` rather than reading it as `Bool`.
*   **Commands in an application's own monad stack**
    *   New module `Database.Redis.Env`: every Redis command as a plain
        function constrained by `(MonadReader env m, HasRedis env, MonadIO m)`,
        so commands run directly in `ReaderT`/`StateT` application stacks.
        Import it qualified. There is no `auth`; clients authenticate when they
        are created.
    *   New `HasRedis` class says where an environment holds its client;
        switching between standalone and cluster changes only its
        `RedisClientOf` instance. New `RedisBackend` class, with instances for
        `StandaloneClient` and `ClusterClient`, is the single way commands
        reach a client, including the `RedisCommands` instances of
        `StandaloneCommandClient` and `ClusterCommandClient`.
    *   Environment commands throw `RedisClientError`. New `tryRedis` (over
        `MonadCatch`) returns it as `Left` and never catches asynchronous
        exceptions. The runners still return `Either RedisClientError a`
        (ADR-0008).
    *   `StandaloneClient` and `ClusterClient` are their own `HasRedis`
        environments, and `StandaloneCommandClient` and `ClusterCommandClient`
        gain `MonadReader` and `MonadCatch` instances, so the new commands and
        `tryRedis` also work inside `runStandaloneClient` and
        `runClusterCommandClient`. The existing API is unchanged; no migration
        is needed.
    *   `Database.Redis` re-exports `HasRedis`, `RedisBackend` and `tryRedis`.
    *   New dependency: `exceptions`.
*   **Breaking: clients own their connection deadline and authentication**
    *   Each client applies its setup deadline exactly once, with
        authentication inside it. Pass cluster and standalone constructors an
        untimed connector such as `clusterPlaintextConnector`.
    *   Removed `clusterPlaintextConnectorWithTimeout`,
        `clusterTLSConnectorWithTimeout`, `withConnectionTimeout`,
        `withConnectionTimeoutPhased`, `withConnectionTimeoutSupervised` and
        `ConnectionSupervisor` from `Database.Redis.Connector` and
        `Database.Redis`, so a connector that already carries a deadline can no
        longer reach a client. They live on in
        `Database.Redis.Internal.Connector`.
    *   Removed `createClusterClientWithBoundedConnector` and the
        failure-injection seam `createClusterClientWithFactories` from
        `Database.Redis.Cluster.Client`.
    *   `ClusterConfig` gains `clusterMultiplexerCount`, the multiplexers per
        node for keyed commands (previously fixed at 1).
    *   `StandaloneConfig` gains `standaloneConnectionTimeout`, a connect
        deadline in seconds (5 in `defaultStandaloneConfig`). Standalone
        clients had no connect deadline before.
    *   The connection pool owns its connector: `createPool` takes the
        connector, and `withConnection` no longer does.
    *   New `connectNode` opens one connection with a deadline and optional
        `Authentication`.
    *   After authenticating a connection the library sends
        `CLIENT SETINFO LIB-NAME hask-redis-mux` and `LIB-VER`. Error replies
        to those, as from Redis older than 7.2, are ignored.
    *   `ConnectionPhase` gains `ConnectorSetup`, reported when a connector
        with an unknown transport is still running at the deadline.
*   **Opt-in standalone reconnect**
    *   `StandaloneConfig` gains `standaloneReconnect :: Maybe
        StandaloneReconnect`, `Nothing` by default, so existing clients still
        never reconnect (ADR-0007). Code that builds `StandaloneConfig` with
        record syntax must set the new field; updating
        `defaultStandaloneConfig` needs no change.
    *   With `Just defaultStandaloneReconnect` (or a custom policy), the
        command that saw a transport failure still returns
        `RedisTransportError`, and the next command reconnects before it
        runs, once for all concurrent callers, with exponential backoff and an
        attempt limit. Once the attempts run out the client stays dead until
        closed. Cancellation never reconnects and close stays terminal. See
        ADR-0009.
    *   New exports: `StandaloneReconnect (..)`, `defaultStandaloneReconnect`
        and `reconnectBackoffDelays`.
*   **No resubmitting a command whose outcome is unknown (ADR-0012)**
    *   Cluster: a command that fails after it may have reached Redis is no
        longer resubmitted. It returns `RedisTransportError`, and the caller
        decides whether to repeat it (ADR-0012). The keyed retry policy still
        retries a command that was never sent, including one that failed
        because the node refused the connection, and a connection setup
        timeout. Such a connection failure now carries the never-sent
        delivery, so its cause no longer matches `fromException` for the
        underlying `IOException`.
    *   Standalone with `standaloneReconnect`: a command that failed before it
        was sent is resubmitted once on the new connection. A command that may
        have been sent is still returned as `RedisTransportError` and never
        resubmitted.
    *   Replacing a dead multiplexer now lives in one internal module,
        `Database.Redis.Internal.NodeConnection`, shared by the standalone
        client and the cluster multiplexer pool.
*   **One failure classifier for every runner**
    *   `Database.Redis.RedisError` adds `classifyRedisFailure`, used by
        `runRedis`, `runStandaloneClient`, `runRedisCommandClient` and the
        cluster attempt loop. The same exception now becomes the same
        `RedisClientError` whichever runner observed it.
    *   Library exceptions declare their classification with the new
        `RedisFailure` class and sit under `SomeRedisFailure` in the exception
        hierarchy. Catching the concrete types (`MultiplexerException`,
        `ConnectionPoolException`, `MultiplexPoolException`,
        `ConnectionSetupException`, `AuthenticationFailed`,
        `ClientReplyModeUnsupported`, `ClientReplyUncertainWrite`) is unchanged.
    *   `runRedis` and the sequential runner now return a multiplexer parse
        failure as `RedisProtocolError (RedisParseFailure _)` and a closed
        connection as `RedisProtocolError RedisConnectionClosed`, as the
        standalone and cluster runners already did.
    *   **Behaviour change:** after a transport failure a standalone client
        reports `RedisTransportError` (with the `MultiplexerDead` cause) instead
        of `RedisClientClosed`. `RedisClientClosed` now means the client was
        closed by its owner. The client still does not reconnect; see ADR-0007.
*   **Commands are derived from one descriptor interpreter**
    *   `RedisCommands` gains `interpretCommandDescriptor`, its only required
        method. Every command method has a default that builds its
        `CommandDescriptor`, so a backend implements one method instead of
        about ninety, and adding a command touches only its class method and
        the generated metadata, not the sequential, standalone and cluster
        backends.
    *   The unreleased `RedisCommandDefinitions` record and
        `redisCommandDefinitions` are removed from `Database.Redis.Command`;
        each descriptor is defined in its `RedisCommands` method default.
    *   **Breaking for custom backends:** an instance of `RedisCommands` must
        define `interpretCommandDescriptor`.

*   **Breaking: `ClusterTopology` is abstract**
    *   `Database.Redis` and `Database.Redis.Cluster` export `ClusterTopology`
        with no constructor or fields. `topologySlots` and `topologyAddresses`
        are gone; `topologyNodes` and `topologyUpdateTime` are now functions
        with the same types.
    *   Added `fromSlotRanges`, which builds a topology from node addresses
        and slot ranges, `ownerOf` (the address that serves a slot; same as
        `findNodeAddressForSlot`) and `masters`.
    *   A MOVED reply now records a provisional route for its slot instead
        of a node with a synthetic `__redis_client_moved__:` ID, and no
        longer copies two 16384-entry vectors. `topologyNodes` shows the
        slot on the known node at the new address, or on no node when the
        address is unknown; `findNodeForSlot` returns that node's ID or
        `Nothing`.
    *   Topology refresh asks provisional route targets first, then masters
        that serve slots, then the seed.
    *   Nodes that leave the topology are not evicted from the multiplexer
        pool; the reason is recorded in
        `Database.Redis.Cluster.Internal.Topology`.
*   **Shared incremental RESP decoder**
    *   `Database.Redis.Resp` adds incremental decoding: `decodeStep` decodes
        one frame, and `Decoder` (`newDecoder`, `feedDecoder`,
        `finishDecoder`) drains every complete frame from a stream of chunks.
        Each takes an explicit `DecodeLimit` and fails with one `DecodeError`
        (`DecodeMalformed`, `DecodeUnknownType`, `DecodeLimitExceeded`,
        `DecodeEndOfInput`).
    *   `respValueGrammar` decodes `RespData`; `respFrameGrammar` frames every
        RESP3 value and returns its original bytes as a `RespFrame`, with a
        `RespData` when the value is inside the subset.
    *   `parseManyWith` and the multiplexer reader use the shared decoder.
        Protocol, parse and connection-closed errors are unchanged in kind;
        parse failure messages now come from `renderDecodeError`.
    *   `parseRespData` now fails immediately on an unknown type byte instead
        of waiting for the rest of the input.
*   **Breaking: `ClusterClient` is abstract**
    *   `Database.Redis` and `Database.Redis.Cluster.Client` export
        `ClusterClient` with no constructor or fields. Code that read
        `clusterTopology`, `clusterConnectionPool`, `clusterConfig`,
        `clusterConnector`, `clusterRefreshLock` or `clusterMultiplexPool`
        uses the operations below instead.
    *   Added `clusterTopologySnapshot`, a read-only snapshot of the client's
        current topology. It replaces `readTVarIO (clusterTopology client)`.
    *   Added `forEachMaster`, which runs one command on every master in the
        current topology concurrently and returns each master's result,
        sorted by address. It does not refresh the topology first, fail fast,
        retry or follow redirects.
    *   `connectClusterNode` replaces `clusterConnector`. For a standalone
        pool, use `Database.Redis.Cluster.ConnectionPool` directly.
*   **Breaking: cluster test seams removed from `Database.Redis.Cluster.Client`**
    *   Removed `RetryRoute`, `classifyClusterReply`, `detectRedirection` and
        `withRetryAndRefreshUsing`, which existed only for tests; there is no
        replacement.
*   **Breaking: RESP frame forwarding replaces command classification**
    *   Added `forwardClusterFrame`, which validates, routes and sends one
        client RESP frame through a `ClusterClient` and returns the reply a
        single Redis server would send. Redis error replies, such as
        `WRONGTYPE`, are returned verbatim; a cross-slot request gets
        `-CROSSSLOT …`; grammar, transport and topology failures become
        `-ERR` replies.
    *   Added `clusterMasterAddresses` and `connectClusterNode` so protocol
        adapters no longer read `ClusterClient` record fields.
    *   Removed `Database.Redis.Cluster.Commands` (`classifyCommand`,
        `CommandRouting`, `keylessCommands`, `requiresKeyCommands`) and the
        internal `Database.Redis.Cluster.Internal.RawCommand` module.
*   **Breaking unified public error model**
    *   Sequential, standalone, cluster, low-level command, and topology-refresh
        runners now return `Either RedisClientError`; the previous mixture of
        thrown exceptions, `MonadFail`, and `Either ClusterError` is removed.
    *   `RedisClientError` layers server, conversion, protocol, transport,
        cluster, and lifecycle failures. Retry, setup, action, and cleanup
        failures retain structured nested causes rather than display strings.
    *   Public exception boundaries rethrow asynchronous cancellation instead
        of converting it to `Left`.
    *   Redis error replies can no longer decode successfully as `()` or raw
        `RespData`.

*   **Qualified RESP support**
    *   Command parsing and encoding are RESP2-first, with RESP3-shaped map
        and set aggregates only. RESP3 session and scalar types remain
        unsupported by command APIs; pinned tunnel opaque forwarding is
        documented separately.
*   **Bounded multiplexer backpressure**
    *   Each multiplexer now admits at most 4,096 submitted-but-not-yet-completed
        commands across queued, writer-owned, and reader-owned states.
    *   Writer drains are capped at 512 commands per batch instead of draining
        the entire ready queue unconditionally.
    *   Completion, parser failure, connection close, destroy, and cancelled
        waiters all release admission capacity exactly once.
    *   `MultiplexerBackpressureBench` documents the synthetic stalled-server
        tradeoff: lower peak residency from 93.0 MiB to 60.0 MiB in exchange
        for lower overload throughput and higher p99 latency, while
        `MultiplexerSpec` covers admission closure, parser failure, and
        cancellation release paths.
*   **Connection-pool synchronization API change**
    *   `ConnectionPool(..)` now exposes per-node synchronization state rather than
        the former single pool-wide `MVar`; code that constructed or inspected this
        record must use `createPool`, `withConnection`, `getConnectionPoolStats`, and
        `closePool` instead.
    *   Pool closure is terminal at checkout linearization: idle checkouts,
        queued direct handoffs, reservations, and newly connecting checkouts
        reject once `closePool` has marked the pool closed. Leases acquired
        before that point remain valid and are closed when returned.
*   **Expanded public Redis command API**
    *   Added 39 previously missing `RedisCommands` methods: `append`, `strlen`,
        `setex`, `incrby`, `decrby`, `incrbyfloat`, `getdel`, `getex`, `persist`,
        `keyType`, `rename`, `renamenx`, `unlink`, `pfadd`, `pfcount`, `pfmerge`,
        `srem`, `sdiff`, `sinter`, `sunion`, `spop`, `srandmember`, `hgetall`,
        `hlen`, `hsetnx`, `hincrby`, `hincrbyfloat`, `linsert`, `lset`, `ltrim`,
        `lrem`, `zrem`, `zcard`, `zscore`, `zrank`, `zrevrank`, `zcount`,
        `zincrby`, and `zrangestore`.
    *   Direct, standalone multiplexed, and cluster clients implement the new
        methods. A downstream `RedisCommands` instance gets them from their
        defaults once it defines `interpretCommandDescriptor`.
    *   Cluster dispatch validates the new command grammar and all participating
        keys before sending. `ZCOUNT` score ranges match the pinned Redis 7.2
        `zslParseRange` boundary, including exclusive finite and infinite bounds.
*   **Bounded connection setup**
    *   `PoolConfig.connectionTimeout` now uses a supervised wall-clock deadline for DNS, TCP connect, and TLS context/handshake setup.
    *   Timeout cleanup aborts failed TLS setup instead of waiting for graceful `bye`, with exactly-once registered transport cleanup.
    *   Setup timeouts preserve the transport phase and endpoint in `ConnectionSetupTimeout` and participate in bounded cluster retries.
    *   Added timeout-aware direct helpers; legacy raw connector helpers remain intentionally unbounded for API compatibility.
    *   Plaintext and TLS setup failures close partially allocated sockets; the separate 300-second post-connect receive timeout is unchanged.
*   **Per-connection cluster authentication**
    *   Added `Password` and `ACL` credentials that authenticate seed, pooled, multiplexed, redirected, and replacement connections before use.
    *   Password authentication uses `AUTH password`; named ACL authentication uses `HELLO 2 AUTH username password` and never negotiates RESP3.
    *   Cluster runtime `auth` now rejects its misleading one-socket behavior.
*   **Authoritative MOVED recovery**
    *   MOVED commands retry directly at the advertised target without sending `ASKING`, and patch the affected slot before the retry.
    *   Full topology refresh uses a bounded candidate list of the redirect target, known masters, and the original seed.
    *   Concurrent MOVED patches survive stale in-flight refreshes, while connector and refresh failures remain in the typed retry result.
*   **Central cluster error classification**
    *   MOVED, ASK, TRYAGAIN, CLUSTERDOWN, CROSSSLOT, and ordinary Redis errors now share one strict reply classifier across keyed, keyless, and redirected paths.
    *   TRYAGAIN retries the current route with bounded saturating exponential backoff; CLUSTERDOWN performs a best-effort refresh before bounded backoff without replacing the Redis cause when refresh validation or I/O fails.
    *   CROSSSLOT and ordinary server errors return immediately as typed `RedisClientError` values, preserving the complete server error payload.
*   **Strict smart routing**
    *   Smart cluster routing now validates commands, subcommands, and argument counts against the pinned Redis 7.2 metadata before dispatch.
    *   Unknown or malformed commands and cross-slot multi-key requests are rejected instead of falling through to first-argument routing.
*   **`CLIENT REPLY OFF` and `SKIP` are rejected on shared connections**
    *   Standalone and cluster clients fail `clientReply OFF` and
        `clientReply SKIP` with `ClientReplyModeUnsupported` before sending
        anything, because both would change replies for every caller sharing
        the connection.
    *   On a sequential connection, use the new `sendCommandWithoutReply`
        while replies are off, and `sendClientReplySkipAndCommand` in place of
        `clientReply SKIP`.
*   **Stricter TLS verification switch**
    *   `REDIS_CLIENT_TLS_INSECURE` disables certificate verification only
        when set to exactly `1`. Unset, empty, `0` and `false` keep it on, and
        any other value fails. Before, any non-empty value, even `0`,
        disabled it.
*   **Fixes**
    *   Hash tags are honoured anywhere in a key, as in Redis:
        `prefix{user}:profile` now hashes `user`. Before, only a tag at the
        start of the key counted, so such keys were routed to the wrong slot.
    *   `RespMap` is encoded with the RESP3 `%` marker instead of `*`.
    *   RESP lines must end in exactly CRLF, and `parseStrict` rejects
        trailing bytes after the first value.
    *   A malformed, incomplete or overlapping `CLUSTER SLOTS` reply is
        rejected instead of producing a partial topology.
    *   Closing a client or destroying a multiplexer wakes the commands still
        in flight with an error instead of leaving them blocked, and later
        commands fail instead of reopening connections.
    *   Cancelling a caller during connection-pool checkout no longer leaks
        its slot or connection.
*   **Wider dependency bounds**
    *   Allows `base` 4.22 (GHC 9.14), `containers` 0.8,
        `crypton-x509-system` up to 1.10, `iproute` 1.8, `time` up to 1.16 and
        `tls` up to 2.7.

## 0.1.0.1 -- 2026-02-16

*   First version.
*   RESP2-first parser, encoder, and direct client basics.
*   Initial TLS, routing, and typed response conversion APIs.
