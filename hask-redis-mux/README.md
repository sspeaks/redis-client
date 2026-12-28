# hask-redis-mux

[![Hackage](https://img.shields.io/hackage/v/hask-redis-mux.svg)](https://hackage.haskell.org/package/hask-redis-mux)
[![CI](https://github.com/sspeaks/redis-client/actions/workflows/runTests.yml/badge.svg)](https://github.com/sspeaks/redis-client/actions/workflows/runTests.yml)

A multiplexed Redis client library for Haskell with RESP2-first command
support, Redis Cluster topology discovery, connection pooling, and TLS.

## RESP support

The command client parses and encodes this exact `RespData` subset:

- RESP2 simple strings, errors, integers, bulk strings (including null bulk
  strings), and non-null arrays.
- RESP3-shaped maps and sets as aggregate values.

This is not full RESP3 support. The command parser does not interpret RESP3
pushes, attributes, streamed encodings, booleans, doubles, big numbers, bulk
errors, verbatim strings, or arbitrary module replies. The client also does not
negotiate RESP3 session semantics; authenticated connections explicitly retain
RESP2 with `HELLO 2`.

`Database.Redis.Resp` also owns incremental decoding. `decodeStep` decodes one
frame and a `Decoder` drains every complete frame from a stream of chunks; both
take an explicit `DecodeLimit` (`NoDecodeLimit` or `MaxFrameBytes`), report the
end of input explicitly, and fail with a single `DecodeError` that callers map
into their own errors. One grammar frames every RESP3 type: `respValueGrammar`
decodes the `RespData` subset and rejects everything else, while
`respFrameGrammar` frames any complete RESP3 value, including streamed values,
and returns its original bytes with a `RespData` only when the value is inside
the subset. The pinned cluster tunnel uses it to forward values it does not
rewrite byte-for-byte. Framing is transport compatibility only and does not
make those RESP3 types available to command APIs.

## Features

- **Standalone & Cluster** — works with single-node Redis and Redis Cluster
- **Multiplexed pipelining** — concurrent commands share a single TCP connection
- **Typed returns** via `FromResp` — parse responses as `ByteString`, `Integer`, `Text`, `Bool`, or custom types
- **TLS support** — connect over TLS with `crypton`
- **Host names** — any name the operating system can resolve, or an IPv4
  address; IPv6 is not supported
- **Bracket-style resource management** — `withStandaloneClient` / `withClusterClient` for exception-safe cleanup
- **Connection pooling** — automatic pool management for cluster nodes

`Database.Redis` is the stable convenience facade for the documented
standalone and cluster lifecycle APIs, including `runRedis`,
`defaultStandaloneConfig`, `withStandaloneClient`, `withClusterClient`, and
`runClusterCommandClient`. Advanced connection, pooling, and raw-command APIs
remain available from their named modules. The legacy top-level package
library retains its internal multiplexing re-exports for source compatibility,
but they are intentionally not part of the `Database.Redis` facade.

### Multiplexer backpressure and response-channel retention

Each command submitted to a multiplexer gets a *response channel*, where the
reader thread delivers that command's response. (A response channel has
nothing to do with a cluster hash slot.) Each multiplexer owns its own
channel pool and retains at most **256 idle response channels**, set by
`multiplexerChannelRetention` in `MultiplexerConfig`; callers never create or
pass a pool. Channels are striped by capability and return to the stripe
where they were acquired, preserving local reuse even when cancellation
cleanup runs on another thread. Channels allocated during a traffic burst
above that cap are released to the runtime after their response or failure
is observed; they are never reused before completion.

The retention cap bounds post-burst retention, while the separate admission
cap below bounds total outstanding commands. The cap was selected as 16
channels across each of the 16 capability stripes: sufficient for the normal
low-concurrency path while avoiding a permanently retained channel for every
transient request in large bursts.

Each multiplexer also applies bounded backpressure before queue admission:

- At most **4,096 total submitted-but-not-yet-completed commands** may exist
  across the command queue, the writer-owned active batch, and the pending
  response queue.
- The writer sends at most **512 commands per batch** before returning to the
  shared queue, so a stalled connection cannot accumulate one arbitrarily large
  builder or delay later commands behind an unlimited drain.
- Completion, parser failure, connection close, and cancelled waiters all
  release their admission capacity exactly once.

`SlotPoolBurstBench` exercises 64, 1,024, and 4,096 outstanding commands plus
a 1,024-command cancellation burst with RTS statistics enabled. On the
reference local run, the 4,096-command burst retained 256 channels, allocated
17,814,464 bytes, reached 8,388,608 bytes peak residency, settled at 590,792
bytes live after GC, and
completed at 857k operations/second with 0.24 microseconds p99 wait latency.
The cancellation burst retained the same 256 channels, allocated 3,339,312 bytes,
and settled at 0.21 MiB
after GC. These synthetic transport measurements isolate channel lifecycle costs;
they are not Redis network throughput claims.

`MultiplexerBackpressureBench` drives 8,192 concurrent 4 KiB `SET` commands
against a deliberately stalled synthetic server and reports peak outstanding
commands, peak residency, mutator/GC/total CPU-seconds, throughput, and
p50/p95/p99 latency. Run it with RTS stats enabled (`+RTS -T -s -RTS`) so the
machine-readable line and the RTS summary expose overload CPU costs. The
benchmark accepts two modes:

- `baseline` disables the new bounds for this workload by setting both limits
  to 8,192, approximating the legacy "drain everything / admit everything"
  behavior.
- `bounded` uses the production defaults of 4,096 outstanding commands and 512
  commands per writer batch.

On the reference local run, `baseline` peaked at **8,192** outstanding
commands, **93.0 MiB** peak residency, **10.6k ops/s**, and **623 ms** p99
latency. The bounded run plateaued at **4,096** outstanding commands,
**60.0 MiB** peak residency, **7.1k ops/s**, and **1.04 s** p99 latency while
keeping writer batches capped at **512** commands. This synthetic overload
benchmark intentionally trades some peak throughput and tail latency for a
documented memory ceiling under stalled-server conditions.

## Installation

Add to your `.cabal` file:

```cabal
build-depends:
  hask-redis-mux >= 0.3 && < 0.4,
  mtl >= 2.3 && < 2.4,
  text >= 2.1 && < 2.2
```

`text` and `mtl` are needed only by the examples below that use `Text` and
the `ReaderT`/`StateT` application stack.

## Versioning and releases

`hask-redis-mux` follows the Haskell PVP independently of the `redis-client`
executable. Breaking API changes bump the major component, additive API changes
increment the minor component, and compatible fixes update the patch level. The
package usually advances on its own; it only releases alongside the CLI when a
single commit intentionally ships both packages.

The release tag for this package is `hask-redis-mux-vX.Y.Z.W`. That tag must
match the version in `hask-redis-mux.cabal` and the dated top version heading
in `hask-redis-mux/CHANGELOG.md`. It creates a namespaced GitHub Release with
the package source distribution; Hackage publication remains a manual step.
The repository-wide release checklist lives in
[`../docs/release-process.md`](../docs/release-process.md).

## Quick Start

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Database.Redis ( defaultStandaloneConfig
                      , runRedis )
import qualified Database.Redis as Redis

main :: IO ()
main = do
  -- Connect to localhost:6379, run commands, auto-close
  result <- runRedis defaultStandaloneConfig $ do
    Redis.set "greeting" "hello"
    Redis.get "greeting"
  print result  -- Right (Just "hello")
```

## Importing the library

Import the types and runners you use by name, and import the module a second
time, qualified, for the commands:

- `import Database.Redis (ByteString, defaultStandaloneConfig, runRedis)`
- `import qualified Database.Redis as Redis`

Commands then read as `Redis.get`, `Redis.set` and `Redis.incr`. Command
functions are named after the Redis commands they send, so some of them
clash with common Haskell names: `get` with `get` from `Control.Monad.State`,
and `set` with `set` from lens. The qualified
import keeps the Redis names without the clash, the same way `Data.Map` is
used as `Map.lookup` and `Map.filter`. Every example in this README follows
this convention.

## Result types

Each command returns the type its reply naturally has, so results need no
annotation: `set` returns `()`, `get` returns `Maybe ByteString`, `incr` and
`del` return `Integer`, `expire` returns `Bool`, and `mget` returns
`[Maybe ByteString]`. The type is in each command's signature.

Commands that return stored values also have an `…As` variant that decodes
the reply to any `FromResp` type, such as `Text` or your own type: `getAs`,
`mgetAs`, `getdelAs`, `getexAs`, `hgetAs`, `hmgetAs`, `hvalsAs`, `hgetallAs`,
`lrangeAs`, `lindexAs`, `lpopAs`, `rpopAs`, `smembersAs`, `spopAs`,
`srandmemberAs`, `sdiffAs`, `sinterAs`, `sunionAs` and `zrangeAs`. A reply
that does not decode to the requested type fails with `RedisConversionError`.

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Data.Text (Text)
import Database.Redis ( StandaloneCommandClient
                      , defaultStandaloneConfig
                      , runRedis )
import qualified Database.Redis as Redis

main :: IO ()
main = do
  result <- runRedis defaultStandaloneConfig $ do
    Redis.set "counter" "42"
    n <- Redis.incr "counter"
    value <- Redis.get "counter"
    text <- Redis.getAs "missing" :: StandaloneCommandClient (Maybe Text)
    return (n, value, text)
  print result  -- Right (43,Just "43",Nothing)
```

## Additional Core Commands (since 0.3.0.0)

Version 0.3.0.0 adds typed wrappers for:

- Strings: `append`, `strlen`, `setex`, `incrby`, `decrby`, `incrbyfloat`,
  `getdel`, and `getex`.
- Hashes and lists: `hgetall`, `hlen`, `hsetnx`, `hincrby`, `hincrbyfloat`,
  `linsert`, `lset`, `ltrim`, and `lrem`.
- Sets and HyperLogLog: `srem`, `sdiff`, `sinter`, `sunion`, `spop`,
  `srandmember`, `pfadd`, `pfcount`, and `pfmerge`.
- Sorted sets and keys: `zrem`, `zcard`, `zscore`, `zrank`, `zrevrank`,
  `zcount`, `zincrby`, `zrangestore`, `persist`, `keyType`, `rename`,
  `renamenx`, and `unlink`.

Like every other command, they return their reply's natural type. In a cluster, every key of a multi-key wrapper must share a hash
slot; mismatched keys fail locally with `CROSSSLOT` before a command is sent.
`getex` and `zrangestore` accept their Redis option tokens as `ByteString`
lists and validate them against the bundled Redis 7.2 command metadata.

A custom `RedisCommands` instance implements only
`interpretCommandDescriptor`: every command method has a default that builds
its `CommandDescriptor` and sends it through that method, so new commands need
no changes in downstream instances. Requiring `interpretCommandDescriptor` is
itself a PVP breaking change and is therefore part of the 0.3.0.0 release.

## Bracket Pattern (Recommended)

Use bracket-style functions for exception-safe resource management:

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Database.Redis ( ByteString
                      , ClusterConfig (..)
                      , NodeAddress (..)
                      , PoolConfig (..)
                      , RedisClientError (..)
                      , clusterPlaintextConnector
                      , defaultStandaloneConfig
                      , runClusterCommandClient
                      , runStandaloneClient
                      , withClusterClient
                      , withStandaloneClient )
import qualified Database.Redis as Redis

standaloneExample :: IO (Either RedisClientError (Maybe ByteString))
standaloneExample =
  withStandaloneClient defaultStandaloneConfig $ \client ->
    runStandaloneClient client $ do
      Redis.set "key" "value"
      Redis.get "key"

clusterExample :: IO (Either RedisClientError (Maybe ByteString))
clusterExample =
  withClusterClient exampleClusterConfig clusterPlaintextConnector $ \client ->
    runClusterCommandClient client $ do
      Redis.set "{example}:key" "value"
      Redis.get "{example}:key"

exampleClusterConfig :: ClusterConfig
exampleClusterConfig = ClusterConfig
  { clusterSeedNode = NodeAddress "localhost" 7000
  , clusterPoolConfig = PoolConfig
      { maxConnectionsPerNode = 2
      , connectionTimeout = 5
      , poolAuthentication = Nothing
      }
  , clusterMaxRetries = 3
  , clusterRetryDelay = 100000
  , clusterTopologyRefreshInterval = 600
  , clusterMultiplexerCount = 1
  , clusterAuthentication = Nothing
  }
```

The callback owns the client only for its duration. When it returns or throws,
the library permanently closes every plaintext or TLS transport acquired by
that client. Teardown is idempotent and each transport finalizer runs exactly
once. A client or pool must not be reused after bracket exit or explicit close:
later submissions return a typed closed-client/pool failure and never reconnect.

## Using it in an application

Inside an application stack, such as `ReaderT Env (StateT AppState IO)`, use
the commands from `Database.Redis.Env`. They run in any monad that can read
an environment holding a client, so a Redis call sits next to reads and
updates of the application's own state. Give the environment a `HasRedis`
instance that says where the client lives:

```haskell
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeFamilies #-}

import Control.Monad.Reader (ReaderT, asks, runReaderT)
import Control.Monad.State (StateT, evalStateT, modify)
import Database.Redis ( ByteString
                      , HasRedis (..)
                      , RedisClientError
                      , StandaloneClient
                      , defaultStandaloneConfig
                      , tryRedis
                      , withStandaloneClient )
import qualified Database.Redis.Env as Redis

data Env = Env
  { envPrefix :: ByteString
  , envRedis  :: StandaloneClient
  }

instance HasRedis Env where
  type RedisClientOf Env = StandaloneClient
  redisClient = envRedis

newtype AppState = AppState { lastVisits :: Integer }

type App = ReaderT Env (StateT AppState IO)

recordVisit :: ByteString -> App (Either RedisClientError Integer)
recordVisit page = do
  prefix <- asks envPrefix
  result <- tryRedis (Redis.incr (prefix <> page))
  case result of
    Right visits -> modify (\state -> state { lastVisits = visits })
    Left _       -> pure ()
  pure result

main :: IO ()
main =
  withStandaloneClient defaultStandaloneConfig $ \client -> do
    result <- evalStateT
      (runReaderT (recordVisit "home") (Env "visits:" client))
      (AppState 0)
    print result
```

- **Standalone or cluster.** To use a cluster, hold a `ClusterClient` in the
  environment and change only the instance:
  `type RedisClientOf Env = ClusterClient PlainTextClient`. Code written
  against `(MonadReader env m, HasRedis env, MonadIO m)` runs on either.
- **Errors.** A failed command throws `RedisClientError` in your monad.
  `tryRedis` returns it as `Left` and catches nothing else; asynchronous
  exceptions such as cancellation are always rethrown. In a `StateT` stack,
  state changes made inside the failed `tryRedis` block are discarded. See
  [ADR-0008](../docs/adr/0008-throw-from-environment-commands.md).
- **Existing runners.** Each client is its own environment, so these commands
  also work inside `runStandaloneClient` and `runClusterCommandClient`, which
  still return `Either RedisClientError a`.
- There is no `auth` here: clients authenticate when they are created.

## Unified Error Contract

All public sequential, standalone, cluster, low-level command, and topology
refresh runners return `Either RedisClientError`. Redis error replies are
always `Left`, including commands that return `()` and replies decoded as raw
`RespData`.

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Database.Redis ( RedisClientError (..)
                      , defaultStandaloneConfig
                      , runRedis )
import qualified Database.Redis as Redis

setExample :: IO ()
setExample = do
  result <- runRedis defaultStandaloneConfig (Redis.set "key" "value")
  putStrLn $ classify result

classify :: Either RedisClientError value -> String
classify (Right _) = "success"
classify (Left (RedisServerError _)) = "server"
classify (Left (RedisProtocolError _)) = "protocol"
classify (Left (RedisTransportError _)) = "transport"
classify (Left (RedisClusterError _)) = "cluster"
classify (Left (RedisLifecycleError _)) = "lifecycle"
classify (Left (RedisConversionError _)) = "conversion"
```

Transport, setup, cleanup, and retry failures retain structured
`SomeException` or nested `RedisClientError` causes. Callers can inspect a
transport cause using `fromException`; the library does not replace it with
`displayException`. Asynchronous exceptions such as thread cancellation are
re-thrown and never converted to `Left`.

A standalone client does not reconnect after its connection fails. Every later
command on that client returns a `RedisTransportError` for which
`isConnectionLost` is `True`. Create a new client to reconnect; `runRedis`
does this per call. `RedisLifecycleError RedisClientClosed` is reserved for a
client its owner closed, through `closeStandaloneClient`,
`withStandaloneClient` or `runRedis`; `isConnectionLost` is `False` for it. The cluster client instead replaces dead
multiplexers itself. See
[ADR-0007](../docs/adr/0007-report-standalone-transport-failure-distinctly.md).

Neither client resubmits a command that may have reached Redis. A command
that fails after its bytes may have been written returns `RedisTransportError`
even from the cluster client, because Redis may already have run it; repeat it
yourself only if running it twice is safe. Only a command that was never sent
is retried. See
[ADR-0012](../docs/adr/0012-never-resubmit-a-command-with-an-unknown-outcome.md).

### Opt-in standalone reconnect

A long-running application can instead ask its standalone client to replace a
dead connection by setting `standaloneReconnect` in `StandaloneConfig`. It is
off (`Nothing`) by default. See
[ADR-0009](../docs/adr/0009-opt-in-standalone-reconnect.md).

```haskell
import Database.Redis ( PlainTextClient
                      , StandaloneConfig (..)
                      , defaultStandaloneConfig
                      , defaultStandaloneReconnect )

reconnectingConfig :: StandaloneConfig PlainTextClient
reconnectingConfig =
  defaultStandaloneConfig
    { standaloneReconnect = Just defaultStandaloneReconnect }
```

- The command that saw the failure still returns `RedisTransportError` when
  it may have been sent; it is never retried, so a write in flight may or may
  not have run. A command that failed before it was sent is resubmitted once
  on the new connection.
- The next command that finds the connection dead reconnects before it runs.
  Concurrent callers share that one reconnect, and the dead transport is
  closed exactly once.
- The first attempt is immediate. Later attempts back off exponentially from
  `reconnectBaseDelay` up to `reconnectMaxDelay`, for at most
  `reconnectMaxAttempts` attempts per outage. Callers wait while it retries.
- `defaultStandaloneReconnect` uses a 100 ms base delay, a 5 s maximum delay
  and 10 attempts, about 21 seconds of retrying in all.
- When the attempts run out, the reconnecting command returns the last
  connection failure and the client stays dead: later commands return
  `RedisTransportError` until it is closed.
- Cancellation never reconnects, and closing stays terminal: later commands
  return `RedisLifecycleError RedisClientClosed`.

This is a breaking replacement for the former mix of thrown runner failures,
`Either ClusterError`, and `MonadFail`. Migration consists of matching the
runner result:

```haskell
import Database.Redis

runAction
  :: StandaloneClient
  -> StandaloneCommandClient ByteString
  -> IO ()
runAction client action = do
  result <- runStandaloneClient client action
  case result of
    Left err -> print err
    Right value -> print value
```

`ClusterError` and its pattern synonyms were removed in 0.3.0.0; match
`RedisClientError` instead. Cluster failures retain these semantics:

- Keyed `MOVED` and `ASK` replies preserve their existing direct-target routing
  behavior. Keyless commands return those typed redirects immediately because
  they have no routing key to apply at the target.
- `TRYAGAIN` retries the current keyed or keyless route with saturating
  exponential backoff.
- `CLUSTERDOWN` performs a best-effort bounded topology refresh, then retries
  the keyed or keyless command from the current topology with the same backoff
  schedule. Refresh parsing, validation, and connector failures do not replace
  the Redis error or consume a command attempt; client closure and asynchronous
  cancellation remain terminal.
- `CROSSSLOT` is permanent for the command and returns immediately.
- Other server errors such as `ERR`, `WRONGTYPE`, and `NOSCRIPT` return
  `RedisServerError` with the original server payload.

`clusterMaxRetries` is the total command-attempt budget, including the initial
attempt. Backoff occurs only when another attempt remains, starts at
`clusterRetryDelay`, doubles between attempts, and saturates at `maxBound`
instead of overflowing. The delay remains interruptible, so asynchronous
cancellation is rethrown rather than converted into a cluster error.

## Custom Configuration

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Database.Redis ( NodeAddress (..)
                      , StandaloneConfig (..)
                      , clusterPlaintextConnector
                      , runStandaloneClient
                      , withStandaloneClient )
import qualified Database.Redis as Redis

main :: IO ()
main = do
  let config = StandaloneConfig
        { standaloneNodeAddress     = NodeAddress "redis.example.com" 6379
        , standaloneConnector       = clusterPlaintextConnector
        , standaloneConnectionTimeout = 5 -- seconds to connect
        , standaloneReconnect       = Nothing  -- see "Opt-in standalone reconnect"
        , standaloneAuthentication  = Nothing  -- see "Authentication"
        }
  result <- withStandaloneClient config $ \client ->
    runStandaloneClient client (Redis.set "key" "value")
  print result
```

## Authentication

Redis credentials belong to a connection. Standalone and cluster clients
multiplex every caller over shared connections and replace connections that
die, so they take credentials once, in their config, and authenticate every
connection they open before it is used (ADR-0011). Set
`standaloneAuthentication` in `StandaloneConfig` or `clusterAuthentication` in
`ClusterConfig`; both default to `Nothing`.

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Database.Redis ( ByteString
                      , Authentication (..)
                      , ClusterConfig (..)
                      , NodeAddress (..)
                      , PoolConfig (..)
                      , RedisClientError (..)
                      , StandaloneConfig (..)
                      , clusterTLSConnector
                      , defaultStandaloneConfig
                      , runClusterCommandClient
                      , runRedis
                      , withClusterClient )
import qualified Database.Redis as Redis

authenticatedStandaloneExample :: IO (Either RedisClientError (Maybe ByteString))
authenticatedStandaloneExample =
  runRedis config $ Redis.get "key"
  where
    config = defaultStandaloneConfig
      { standaloneAuthentication = Just (ACL "app-user" "secret") }

authenticatedClusterExample :: IO (Either RedisClientError (Maybe ByteString))
authenticatedClusterExample =
  withClusterClient
      exampleClusterConfig
      (clusterTLSConnector "redis.example.net") $ \client ->
    runClusterCommandClient client $ Redis.get "{example}:key"

exampleClusterConfig :: ClusterConfig
exampleClusterConfig = ClusterConfig
  { clusterSeedNode = NodeAddress "redis.example.net" 6380
  , clusterPoolConfig = PoolConfig
      { maxConnectionsPerNode = 2
      , connectionTimeout = 5
      , poolAuthentication = Nothing
      }
  , clusterMaxRetries = 3
  , clusterRetryDelay = 100000
  , clusterTopologyRefreshInterval = 600
  , clusterMultiplexerCount = 1
  , clusterAuthentication = Just (Password "secret")
  }
```

`Password password` sends `AUTH password`, which authenticates the
default user and remains compatible with legacy password-protected Redis.
`ACL username password` sends
`HELLO 2 AUTH username password`; the explicit protocol version preserves the
library's RESP2 contract and never negotiates RESP3.

The credentials are applied exactly once to every connection before that
connection is exposed: the standalone connection and each connection an
opt-in reconnect opens, and every cluster seed, topology-refresh, pooled,
keyed multiplexer, MOVED/ASK target, replacement, reconnect, and stored
connector connection. A cluster client's `clusterAuthentication` replaces
`poolAuthentication` in its `clusterPoolConfig`; `poolAuthentication` is for a
`ConnectionPool` created on its own with `createPool`.
After a successful
authentication the library names itself with `CLIENT SETINFO LIB-NAME` and
`LIB-VER`; an error reply to those, as from servers older than Redis 7.2, is
ignored. Authentication failure
or timeout abortively closes the transport, and
`AuthenticationFailed` contains only the endpoint, never the
credential or server response. It is classified as a `RedisTransportError`,
both at construction and when a reconnect is refused.

Calling the shared `auth` command through `StandaloneCommandClient` or
`ClusterCommandClient` throws `RedisUnsupportedOperation` holding
`RuntimeAuthenticationUnsupported`. A runtime `AUTH` on a shared connection
would switch the user for every concurrent caller, and the next reconnect would
silently drop it.

`auth` remains meaningful on a sequential `RedisCommandClient`, which owns one
physical connection and runs one caller's commands in order. It uses
`AUTH password` for an empty or `default` username and
`HELLO 2 AUTH username password` for a named ACL user.

## Transport Security

Use a TLS connector whenever credentials must not cross the network in
plaintext. Passing a plaintext connector to an authenticated constructor is an
explicit caller choice; the library does not silently upgrade transport
security.

TLS certificate verification is enabled by default. For controlled testing
only, set `REDIS_CLIENT_TLS_INSECURE=1` to disable verification. The client emits
a warning whenever the bypass is active. Unset, empty, `0`, and `false` preserve
verification; other values are rejected instead of silently weakening TLS.

## Connection Setup Timeouts

`PoolConfig.connectionTimeout` is a per-attempt wall-clock deadline in seconds.
For plaintext connections it covers DNS resolution, socket creation/options,
TCP connect, and configured connection authentication. For TLS connections it
covers those phases plus certificate store loading, TLS context creation, and
the TLS handshake. A timed-out setup throws `ConnectionSetupTimeout`, which
records the endpoint and active phase without including credentials.

Cluster multiplexers and ordinary pooled connections use the same deadline.
The cluster client retains that bounded connector for benchmark, fill, flush,
and pinned-tunnel connections rather than falling back to the raw connector.
Timeout retries are bounded by `clusterMaxRetries`; the total worst-case
connection time is the per-attempt deadline multiplied by the retry count, plus
configured retry backoff. Timeout retries do not start an additional topology
refresh connection.

Each client decides its setup deadline in one place and applies it exactly
once around the connector it is given, with authentication inside the same
deadline. Cluster clients and `createPool` use `PoolConfig.connectionTimeout`;
standalone clients use `standaloneConnectionTimeout` (5 seconds in
`defaultStandaloneConfig`). Pass them an untimed connector such as
`clusterPlaintextConnector` or `clusterTLSConnector`: the library does not
export a connector that already carries a deadline, so deadlines cannot be
nested.

To open a single connection yourself, use `connectNode`, which applies the same
deadline and optional authentication, or the `connectPlaintextWithTimeout` and
`connectTLSWithTimeout` helpers:

```haskell
{-# LANGUAGE DataKinds #-}

import Database.Redis ( ByteString
                      , ConnectionStatus (..)
                      , NodeAddress (..)
                      , PlainTextClient
                      , RedisClientError (..)
                      , StandaloneConfig (..)
                      , TLSClient
                      , clusterPlaintextConnector
                      , connectNode
                      , connectTLSWithTimeout
                      , defaultStandaloneConfig
                      , runStandaloneClient
                      , withStandaloneClient )
import qualified Database.Redis as Redis

tlsConnection :: IO (TLSClient 'Connected)
tlsConnection =
  connectTLSWithTimeout 5 "redis.example.net" 6380

plaintextConnection :: IO (PlainTextClient 'Connected)
plaintextConnection =
  connectNode 5 Nothing clusterPlaintextConnector
    (NodeAddress "redis.example.net" 6379)

standalonePing :: IO (Either RedisClientError ByteString)
standalonePing =
  withStandaloneClient standaloneConfig $ \client ->
    runStandaloneClient client Redis.ping
  where
    standaloneConfig = defaultStandaloneConfig
      { standaloneConnectionTimeout = 10 }
```

The caller-side deadline is independent of asynchronous exception delivery.
The supervisor returns at the configured wall-clock boundary, requests worker
cancellation, and aborts any registered transport. A platform resolver or TLS
FFI call that is genuinely non-interruptible may transiently keep its worker
alive until that call returns; no connection returned after expiry is exposed,
and any owned socket is closed as soon as it is available.

The existing 300-second `receive` timeout applies only after a connection has
been established. It is independent of `connectionTimeout` and is not part of
the setup or retry budget.

## Documentation

- [Haddock API docs](https://hackage.haskell.org/package/hask-redis-mux)
- [GitHub repository](https://github.com/sspeaks/redis-client)

## License

MIT — see [LICENSE](LICENSE) for details.
