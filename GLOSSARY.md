# Glossary

Terms this project uses with one fixed meaning. Use them as defined here in code, tests, issues and docs.

## Hash slot

One of the 16,384 buckets (0–16383) a Redis Cluster key hashes to. The cluster topology maps each hash slot to the node that serves it. In this codebase, **"slot" on its own always means a hash slot.**

## Response channel

Where a multiplexer's reader thread delivers the response to one submitted command (`ResponseChannel` in `Database.Redis.Internal.Multiplexer`). The submitter waits on it with `awaitResponse`. Each multiplexer owns a pool of reusable channels; its retention cap is `multiplexerChannelRetention` in `MultiplexerConfig` (256 by default, ADR-0001).

_Avoid:_ "slot", "response slot" or "slot pool" for this concept; those names collide with hash slots. Also avoid "mailbox", its former name. A response channel carries exactly one response; it is not a `Control.Concurrent.Chan` or a Pub/Sub channel.
