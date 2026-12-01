# Glossary

Terms this project uses with one fixed meaning. Use them as defined here in code, tests, issues and docs.

## Hash slot

One of the 16,384 buckets (0–16383) a Redis Cluster key hashes to. The cluster topology maps each hash slot to the node that serves it. In this codebase, **"slot" on its own always means a hash slot.**

## Response mailbox

Where a multiplexer's reader thread delivers the response to one submitted command (`ResponseMailbox` in `Database.Redis.Internal.Multiplexer`). The submitter waits on it with `awaitResponse`. Each multiplexer owns a pool of reusable mailboxes; its retention cap is `multiplexerMailboxRetention` in `MultiplexerConfig` (256 by default, ADR-0001).

_Avoid:_ "slot", "response slot" or "slot pool" for this concept; those names collide with hash slots.
