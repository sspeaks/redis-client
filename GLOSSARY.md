# Glossary

Terms this project uses with one fixed meaning. Use them as defined here in code, tests, issues and docs.

## Hash slot

One of the 16,384 buckets (0–16383) a Redis Cluster key hashes to. The cluster topology maps each hash slot to the node that serves it. In this codebase, **"slot" on its own always means a hash slot.**

## Response channel

Where a multiplexer's reader thread delivers the response to one submitted command (`ResponseChannel` in `Database.Redis.Internal.Multiplexer`). The submitter waits on it with `awaitResponse`. Each multiplexer owns a pool of reusable channels; its retention cap is `multiplexerChannelRetention` in `MultiplexerConfig` (256 by default, ADR-0001).

_Avoid:_ "slot", "response slot" or "slot pool" for this concept; those names collide with hash slots. Also avoid "mailbox", its former name. A response channel carries exactly one response; it is not a `Control.Concurrent.Chan` or a Pub/Sub channel.

## Node connection

A long-lived connection from a client to one Redis node. It outlives any single multiplexer: when its transport fails, a new multiplexer can take the old one's place (`NodeConnection` in `Database.Redis.Internal.NodeConnection`). A standalone client has one node connection, and the cluster pool has one or more per node.

_Avoid:_ "replaceable multiplexer", "reconnector". Don't use "connection" on its own for this: a connector opens a transport, and the transport is what fails, not the node connection.

## Unknown outcome

The state of a command that failed after some or all of its bytes may have been written to Redis. Redis may or may not have run it. Such a command is never resubmitted by the client (ADR-0012). Its opposite is a command that was **never sent**, which is safe to resubmit.

_Avoid:_ "in-flight" for this: a command whose bytes were fully written, and which is no longer in flight, can still have an unknown outcome.
