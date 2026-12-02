# Separate supported modules from internal modules

Amends [0002](0002-return-typed-errors.md).

From 0.3.0.0, `hask-redis-mux` has two tiers. The main library re-exports only **supported** modules, which follow the PVP: `Database.Redis` and its submodules such as `Cluster.Client`, `Cluster`, `Standalone`, `Env`, `Connector` and `Command`. Everything under an `Internal` name carries no stability promise and can change in any release. A small public sub-library, `hask-redis-mux:internal`, re-exports those modules for the `redis-client` app, the benchmark and the tests. The `cluster` sub-library that holds the implementation is private. Cluster connectivity is fully supported: the line runs between modules, not between sub-libraries.

The supported tier must not require anything from an internal module to be used correctly:
- `RedisCommandClient` is abstract.
- The `ClientState` constructor, the RESP encoding and parsing helpers, and the cluster retry-delay seams move to `Internal` modules.
- Users detect a lost connection with `isConnectionLost :: RedisClientError -> Bool`, not by matching the internal `MultiplexerDead` cause.

Exports, fields and names that only the app, the benchmark or the tests used are removed from the supported tier:
- `ClusterError` and its pattern synonyms are deleted, which ends the migration ADR-0002 allowed.
- The unused `standaloneMultiplexerCount` and `PoolConfig.maxRetries` fields are deleted.
- `PoolConfig.useTLS` is deleted, and the `Client` class supplies the connection-setup phase so the timeout label can't disagree with the connector.

## Considered Options

- **Make the implementation sub-library private and give outside packages no internals:** rejected for 0.3.0.0. The app's fill, tunnel and benchmark, and the outer test suites, need internals. Removing that need is a separate piece of work: benchmarking through the public cluster runner.
- **Keep one public sub-library and only trim export lists:** rejected. A public sub-library full of `Internal` modules is part of the interface whether intended or not, which defeats the PublicApiSpec check that the cluster client's fields stay out of public modules.
- **Re-export `MultiplexerDead`:** rejected in favour of a predicate, so the multiplexer's failure representation stays free to change.
