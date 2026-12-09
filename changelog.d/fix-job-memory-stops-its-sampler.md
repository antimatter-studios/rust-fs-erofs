### Fixed

- **The job memory report stops its sampler every time.** The sampler runs
  under `setsid` and waits on its own `sleep`, so a SIGTERM to its shell alone
  was handled only once that sleep returned, and the script guard sometimes
  failed with "the sampler outlived the report". The report now terms the
  sampler's whole process group, and falls back to the process on its own
  where `setsid` made no new group.
