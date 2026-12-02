# Throw from environment commands, return typed errors at the boundary

Amends [0002](0002-return-typed-errors.md).

The commands in `Database.Redis.Env` run inside an application's own monad stack (`ReaderT Env (StateT AppState IO)` and the like), reached through `HasRedis` and `RedisBackend`. There a failed command throws `RedisClientError` in the caller's monad instead of returning `Either`: wrapping every command in `Either` would force the application to thread results through its own stack, which is what the environment API exists to avoid.

The typed boundary moves rather than disappears. `tryRedis` catches only `RedisClientError` and returns it as `Left`; any other exception propagates. The runners (`runRedis`, `runStandaloneClient`, `runClusterCommandClient`, `runRedisCommandClient`) still return `Either RedisClientError a`. Every failure a backend throws is already classified with the same classifier the runners use, so the same failure is the same `RedisClientError` whichever boundary observes it.

ADR-0002's rule on asynchronous exceptions is unchanged: `tryRedis` never catches them, and cancellation is never a `Left`.

## Considered Options

- **`tryRedis` over `MonadUnliftIO`**, as RIO does: rejected because `StateT` has no `MonadUnliftIO` instance, so it would not work in the `StateT` stacks this API is for. `tryRedis` uses `MonadCatch` instead; in a `StateT` stack, state changes made inside a failed `tryRedis` block are discarded.
- **Returning `Either` from every environment command:** rejected, see above.

## Consequences

- Application code chooses where failures become values, with `tryRedis` or a runner.
- `StandaloneCommandClient` and `ClusterCommandClient` gain `MonadCatch`, so `tryRedis` also works inside the existing runners.
