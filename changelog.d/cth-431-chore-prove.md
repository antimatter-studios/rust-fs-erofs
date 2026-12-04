### Added

- **`chore prove` runs every Linux task CI runs.** It runs them in order,
  keeps going after a failure, and ends with a verdict naming each task and
  its log. A script test fails when a Linux CI command has no task in it.
