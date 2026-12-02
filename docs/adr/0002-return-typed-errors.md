# Return typed errors from public runners

Public runners return `Either RedisClientError` rather than throwing. Redis error replies, protocol, transport, cluster and lifecycle failures share one error type, and `ClusterError` survives only as a migration alias.

Broad exception handlers must rethrow asynchronous exceptions: cancellation must never become a `Left` or an implicit reconnect.

Amended by ADR-0010: `ClusterError` and its pattern synonyms are removed in 0.3.0.0.
