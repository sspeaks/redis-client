# Never resubmit a command whose outcome is unknown

Neither client resubmits a command that might have reached Redis. A command that fails before any of its bytes are written can be resubmitted. A command that fails once its bytes may have been written has an unknown outcome. Redis may have run it, and the reply was lost. The caller gets that failure as a `RedisTransportError` and decides whether to repeat the command, because only the caller knows whether running it twice is safe. This extends to the cluster client the rule that ADR-0007 and ADR-0009 already give standalone clients.

Until now, the cluster client resubmitted such commands twice over. The multiplexer pool replaced a dead multiplexer and resubmitted the command that saw the failure, and the keyed retry policy retried every transport failure after a topology refresh. An `INCR` or `LPUSH` caught by a failover could run twice without the caller knowing. Both paths now retry only commands that were never sent, plus failures to set up a connection, where nothing was sent either.

Telling the cases apart is the multiplexer's job. A dead multiplexer reports, for each command it fails, whether the command was never sent or its outcome is unknown. A command counts as never sent only if it was refused at admission or was still queued when the writer stopped. Once the writer has taken a command into its batch, a failed write may already have sent part of the batch or all of it, so the outcome is unknown. A completed write is no better: the bytes may never have reached Redis, or Redis ran the command and the reply was lost.

Replacing a dead multiplexer lives in one module, the node connection, which both clients use. The standalone client holds one per client. Its policy is the `StandaloneReconnect` backoff from ADR-0009, and it stays dead once its attempts run out. The cluster pool holds as many per node as it keeps multiplexers for that node. Its connections make one attempt with no delay and try again on the next command, because the keyed retry policy already backs off and refreshes the topology. The rule against resubmitting a command with an unknown outcome holds inside this module, so no caller can bypass it.

## Considered options

- **Keep retrying in the cluster and document at-least-once delivery.** This was rejected because a silent duplicate is worse than a visible error, and the library can't tell which commands are safe to repeat: `CommandDescriptor` doesn't record whether a command is read-only or safe to repeat. A per-command opt-in could be added later, once descriptors carry that flag.

## Consequences

Cluster callers will see `RedisTransportError` during a failover for commands that were already written, where the client used to absorb these failures by retrying. Commands that fail while connecting to an unreachable node are still retried, and those make up most failures during a failover. This is a behaviour change for 0.3.0.0 and goes in the changelog.

Amends ADR-0007 and ADR-0009.
