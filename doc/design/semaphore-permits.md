# Which work owns a semaphore permit?

The [semaphore API](../std/sync.md#semaphore) separates a reservation from a signal.
A reservation has one owner, an original semaphore and a weight. A task
can pass all three on by moving a `sync.Permit`. A signal can have a
different producer and consumer, so the manual count operations remain
available. Mixing the two to return the same capacity would add it twice.

## Admission and worker lifetime

In [recovery](../../Dogfoods/recovery/src/main/workers.mk), eight producers
share two preparation slots and a three-item queue. A producer must return
its permit **before** waiting on a full queue. A helper with a deferred
release makes that boundary explicit. The surrounding scope joins the
producers and can cancel them together if the writer fails.

In [relay](../../Dogfoods/relay/src/main/budget.mk), the admission lasts
through the final response flush. The handler tracks the request and each
response copy. One deferred call subtracts the retained bytes before it
returns the slot, so the next handler can never charge that same slot at
the same time. The [saturation test](../../Dogfoods/relay/src/main/tests_budget.mk)
holds all 16 slots, checks the 2 MiB maximum, times out another request
and cancels the group. It checks the byte totals and takes all 16 slots
again after the join.

Moving recovery's scope into a worker-group helper required a shared
context record, a worker adapter and a callback for the writer. The
writer still had to run while producers could block on the queue, and
its error still had to cancel them. The helper preserved the task and
I/O counts but added those three interfaces. Keep the scope in the
caller and put admission where the scarce resource is actually in use.

## What to count

[SpinQueue.Len](../../std/sync/spin_queue.mk) counts buffered items under
the queue lock. Recovery counts successful submissions and checks the
writer's sequence numbers. Relay needs both active forwards and retained
bytes. A semaphore's free count cannot substitute for any of these. During
a partial grant, for example, the free count can be zero before a worker
has been admitted.

The [PostgreSQL pool](../../kits/pg/pool.mk) also distinguishes active and
idle connections from creation and closure. Its [pool test](../../kits/pg/tests_sim_pg.mk)
saturates two slots, refuses a third claim, and checks that releasing a dirty
connection closes it. Keep those counters at the pool, where reuse and
discard are decided. Adding counters to every semaphore operation would
also charge callers that never observe them.

## Duplicate work and retries

The [HTTP client](../../std/http/mux_pool.mk) lets callers for the same
origin share a dial. Each waiter retains its own connection deadline and
can cancel independently. The [cold start test](../../std/http/tests_mux_pool.mk)
checks that 16 simultaneous requests still reach the server separately on
one connection.

A [Raft node](../../Dogfoods/raft/src/raft/node.mk) uses a client and
sequence number to recognize a retry. Before commitment it suppresses
duplicate log entries. After commitment it replies again from the session.
The [client](../../Dogfoods/raft/src/cluster/client.mk) retries the same
operation on a timer or immediately on a leader hint. A single-flight
function that forgets the answer as soon as the first call returns would
miss that second case.

Relay's [shutdown wait](../../Dogfoods/relay/src/main/load.mk) retries a
local observation with a cancellable sleep. Repeating a forwarded POST
would have a different effect. Keep the retry decision and the operation's
identity with the caller. The permit only controls when capacity is held.
