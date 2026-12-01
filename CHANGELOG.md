# Revision history for redis-client

## 0.6.0.0 -- Unreleased

*   **Authentication goes through the library**
    *   Standalone, cluster and benchmark connections authenticate with
        hask-redis-mux's own implementation, under one connect deadline. The
        `default` user now sends `AUTH password` and a named user sends
        `HELLO 2 AUTH user password`; both are followed by `CLIENT SETINFO`
        as before.
    *   A rejected password on a benchmark cluster run with more than one
        multiplexer per node now fails at once with
        `ClusterAuthenticationFailed` and aborts the connection, instead of
        being retried as a transport error and leaking the connection.
*   **Tunnels decode RESP with the library's shared decoder**
    *   Smart and pinned proxy modes keep a decoder across socket reads
        instead of re-parsing retained bytes on every read.
    *   Pinned mode no longer stalls on an array that holds a RESP3 value
        such as a boolean, and it now closes the connection on any malformed
        RESP frame rather than only on a malformed streamed value. A line that
        does not start with a RESP type is still forwarded up to its newline.
    *   The pinned 512 MiB limit now applies to the whole frame plus the
        largest bulk header, so an oversized bulk reply is rejected once its
        bytes exceed that bound rather than as soon as its header arrives.
*   **Cluster flush reports every master**
    *   Flushing a cluster sends `FLUSHALL` to every master at once. A master
        that fails no longer stops the others: each master's result is
        printed, and the command then fails if any master did.
*   **Tunnel replies are no longer mangled**
    *   Smart proxy mode forwards Redis error replies byte-for-byte, so
        `WRONGTYPE …` no longer arrives as `-ERR Redis server error: …`, and a
        local cross-slot rejection is returned as `-CROSSSLOT …`.
    *   Pinned proxy mode rewrites only replies to `CLUSTER SLOTS`, `NODES`
        and `SHARDS`, plus MOVED/ASK errors. Values such as `v1.2`, IP
        addresses or text containing a space and a colon pass through
        unchanged. After Pub/Sub, `MONITOR`, `CLIENT REPLY` or an inline
        command, a connection stops rewriting topology replies.
    *   CLI mode prints Redis error replies as Redis sent them.
*   **Release pipeline now follows package-specific versioning**
    *   `redis-client` and `hask-redis-mux` now keep separate changelogs, tag
        namespaces, and release rules.
    *   CI validates Cabal versions, changelog headings, and release tags before
        a tagged release can publish artifacts.
    *   Both package tag families create namespaced GitHub Releases with
        package-specific notes and source distributions.
    *   CLI releases publish immutable Docker tags for the package version and
        source commit SHA from the locked flake; `latest` advances only from a
        stable CLI release tag.
    *   Redis client metadata now reports the Cabal-generated
        `hask-redis-mux` version instead of the placeholder `0.0.0`.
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
        `RespData`. `ClusterError` remains as a deprecated migration alias.
    *   This API is released as `redis-client-0.6.0.0` and
        `hask-redis-mux-0.3.0.0`.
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
        `closePool` instead. This intentional source-incompatible change is released
        as `hask-redis-mux-0.3.0.0` under the Haskell PVP.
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
        methods. Downstream `RedisCommands` instances must also implement them;
        this source-incompatible typeclass expansion is included in the same
        unpublished `hask-redis-mux-0.3.0.0` release as the pool representation
        change rather than introducing another breaking version.
    *   Cluster dispatch validates the new command grammar and all participating
        keys before sending. `ZCOUNT` score ranges match the pinned Redis 7.2
        `zslParseRange` boundary, including exclusive finite and infinite bounds.
*   **Breaking credential handling**
    *   Removed `-a/--password`; use `REDIS_CLIENT_PASSWORD_FILE` (preferred) or `REDIS_CLIENT_PASSWORD`.
    *   Credential files take precedence over direct environment values.
    *   Parallel fill children and the Azure helper no longer carry live credentials in argv.
    *   Saved Azure command files contain no live credential and are created with owner-only permissions.
    *   Subprocess failures no longer format credential-bearing command arguments.
*   **Secure transport defaults**
    *   Credentialed plaintext connections are rejected unless `--allow-insecure-plaintext-auth` is supplied.
    *   The plaintext-auth override emits a warning naming the target and stating that credentials are unencrypted.
    *   `REDIS_CLIENT_TLS_INSECURE` disables certificate verification only when set to exactly `1`; false values preserve verification and invalid values fail.
*   **Bounded connection setup**
    *   `PoolConfig.connectionTimeout` now uses a supervised wall-clock deadline for DNS, TCP connect, and TLS context/handshake setup.
    *   The executable applies the same deadline through AUTH and across cluster, standalone, benchmark, fill, flush, and pinned-tunnel paths.
    *   Timeout cleanup aborts failed TLS setup instead of waiting for graceful `bye`, with exactly-once registered transport cleanup.
    *   Setup timeouts preserve the transport phase and endpoint in `ConnectionSetupTimeout` and participate in bounded cluster retries.
    *   Added timeout-aware direct helpers; legacy raw connector helpers remain intentionally unbounded for API compatibility.
    *   Plaintext and TLS setup failures close partially allocated sockets; the separate 300-second post-connect receive timeout is unchanged.
*   **Per-connection cluster authentication**
    *   Added `ClusterPassword` and `ClusterACL` construction policies that authenticate seed, pooled, multiplexed, redirected, and replacement connections before use.
    *   Password authentication uses `AUTH password`; named ACL authentication uses `HELLO 2 AUTH username password` and never negotiates RESP3.
    *   Cluster runtime `auth` now rejects its misleading one-socket behavior; standalone `auth` remains connection-scoped.
*   **Authoritative MOVED recovery**
    *   MOVED commands retry directly at the advertised target without sending `ASKING`, and patch the affected slot before the retry.
    *   Full topology refresh uses a bounded candidate list of the redirect target, known masters, and the original seed.
    *   Concurrent MOVED patches survive stale in-flight refreshes, while connector and refresh failures remain in the typed retry result.
*   **Central cluster error classification**
    *   MOVED, ASK, TRYAGAIN, CLUSTERDOWN, CROSSSLOT, and ordinary Redis errors now share one strict reply classifier across keyed, keyless, and redirected paths.
    *   TRYAGAIN retries the current route with bounded saturating exponential backoff; CLUSTERDOWN performs a best-effort refresh before bounded backoff without replacing the Redis cause when refresh validation or I/O fails.
    *   CROSSSLOT and ordinary server errors return immediately as typed `ClusterError` values, preserving the complete server error payload.

## 0.5.0.0 -- 2026-02-05

*   **Major Feature: Redis Cluster Support**
    *   Implemented full cluster support including topology management, connection pooling, and slot routing.
    *   Added smart routing with automatic `MOVED` and `ASK` redirection handling.
    *   Updated `fill`, `cli`, and `tunnel` modes to work seamlessly with Redis Cluster.
    *   Added "Pinned Proxy" mode to support specific cluster proxy configurations.
    *   Fixed hostname rewriting for cluster nodes in tunnel mode.
*   **Infrastructure & Testing**
    *   Added comprehensive End-to-End (E2E) tests for Cluster scenarios (Basic, Fill, Tunnel, CLI).
    *   Updated build system to prefer `nix-build` and `make test`.
    *   Added GitHub Actions workflows for automated testing and bootstrapping.
*   **Fill Operation Enhancements**
    *   Added configurable `--key-size` and `--value-size` support for realistic workload simulation.
    *   Added `--pipeline` configuration for explicit batch size control.
    *   Removed `REDIS_CLIENT_FILL_CHUNK_KB` environment variable in favor of explicit flags.
    *   Fixed fill calculation logic to ensure exact data generation matching requested sizes.
*   **Improvements**
    *   Fixed various race conditions and unsafe head usage.
    *   Improved error handling for `CROSSSLOT` operations.
    *   Refactored codebase for better maintainability (Cluster separation).

## 0.4.0.0 -- 2026-02-02

*   **Azure Integration**
    *   Added `azure-redis-connect` python script for Azure Redis Cache discovery and connectivity.
    *   Added support for Entra authentication (username/OID retrieval from JWT).
*   **Performance Optimization**
    *   Optimized data filling with parallel noise generation strategies.
    *   Optimized connection handling (parallel connections adjustment).
*   **DevOps**
    *   Added agent testing infrastructure.

## 0.3.0.0 -- 2025-10-15

*   **Command Expansion**
    *   Added support for Geo commands.
    *   Expanded standard Redis command set support.
*   **Build System**
    *   Added `flake.nix` for modern Nix support.
    *   Fixed inefficient store usage in build.
*   **Testing**
    *   Added tunneling tests.

## 0.2.0.0 -- 2025-03-28

*   **New Architectures**
    *   Added "Tunnel mode" for proxying Redis connections.
    *   Added TLS client support.
    *   Added Pipelining support for improved throughput.
*   **CLI & Usability**
    *   Added argument parsing for the CLI application.
    *   Added support for arrow key navigation in CLI.
    *   Added DNS resolution support.
*   **Core Improvements**
    *   Refactored RESP parsing logic.
    *   Improved Incremental network reading (State monad refactor).
    *   Added basic E2E testing framework.

## 0.1.0.0 -- 2025-02-11

*   First version.
*   Basic RESP data types.
*   Simple plaintext client implementation.
