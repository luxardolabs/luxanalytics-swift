# LUXANALYTI-77: tell consumers `is_testflight` now means TestFlight

In the change log's **Fixed** section, say:

- **`is_testflight` was `false` on TestFlight builds**, and `true` on development and ad hoc builds. It is now `true` for TestFlight installs (and App Review, which runs in the same App Store sandbox), and `false` for App Store, development, ad hoc, enterprise and Simulator builds.
  - **Events already stored keep their old value.** A `true` from 1.1.1 or earlier means a development or ad hoc build. A `false` can be TestFlight or the App Store. Filter by `app_version` before comparing across the upgrade.
  - **The SDK now asks StoreKit** (`AppTransaction.shared`), which may contact Apple. `track` can wait up to a second for the answer at the start of a launch; the event's timestamp is taken before the wait. If StoreKit can't answer, the value is `false`.

There is no setting to change. After the release, ship it in a TestFlight build of LuxBox and confirm its events arrive with `is_testflight` = `true`: the TestFlight result can't be tested on the Simulator.
