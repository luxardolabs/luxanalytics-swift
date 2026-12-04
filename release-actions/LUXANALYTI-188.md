# LUXANALYTI-188: tell consumers when the queue is saved

In the change log's **Changed** section, say:

- **The event queue is saved in batches while the app is active.** Tracking used to re-encrypt and rewrite the whole saved queue on every event, and on every send and server answer, a cost that grew with the queue (up to 10,000 events at the default hard limit).
  - **While the app is active:** changes are saved together, about once a second. They are also saved right away when the app resigns active, enters the background, gets a memory warning or terminates.
  - **While it isn't active** (in the background, or launched into it): every change is saved at once, as before.
  - **The trade-off:** if the app crashes in the foreground, events tracked in its last second may be lost. A batch whose send or answer wasn't saved yet is sent again at the next launch, and the server drops what it already has.

There is no setting to change and no script to run.
