# LUXANALYTI-189: tell consumers how queued events now behave

In the change log's **Fixed** and **Changed** sections, say:

- **Fixed: events lost when the app quits mid-send.** A batch stays in the saved queue until the server answers. If the app is terminated, or its background time runs out, while a batch is on its way, the next launch sends that batch again, and the server drops any event it already has by its `id`. Before, the batch left the saved queue as the send began, so it was lost.
- **Fixed: a launch before the device's first unlock** (a background launch after a reboot) no longer writes over the saved queue. Until the device unlocks, tracked events wait in memory and nothing is sent. `clearQueue()` before the unlock deletes the saved queue.
- **Fixed: a Keychain that fails for good** (a missing entitlement, for example) no longer stops sending. Events are sent from memory and nothing is saved for that run. The saved queue is left as it was.
- **Changed: `QueueStats` counts a batch on its way.** `totalEvents`, the ages and `totalSizeBytes` cover pending events and any batch in flight, as the hard limit does. The ages are now those of the oldest and newest event.
- **Changed: `eventQueued` is sent only for an event the queue kept.** An event the hard limit drops (`.dropNewest`) is reported in `eventsDropped` only.
- **Changed: an event leaves the queue once, and is reported once.** An event dropped by the overflow strategy, or by `clearQueue()`, while its batch is on its way isn't reported again as failed or abandoned. If that send succeeds, it is still reported in `eventsSent`.
- **Changed: a lowered `maxQueueSizeHard` applies to the saved queue.** A queue saved under a higher limit is brought under the new limit by the overflow strategy when the SDK is configured.

There is no setting to change and no script to run.
