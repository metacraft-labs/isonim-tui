## Fixture for `tests/test_threads_off_umbrella.nim`: a program that uses
## the umbrella module and none of its drivers, as a renderer's or a test
## harness's user does. It must compile with and without `--threads`.

import isonim_tui

let harness = newTerminalTestHarness(20, 4)
harness.flush()
