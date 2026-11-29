## Fixture for `tests/test_threads_off_umbrella.nim`: a program that uses
## the POSIX and packet drivers through the umbrella module. It compiles
## with `--threads:on`, where the umbrella exports them.

import isonim_tui

proc names(p: PosixDriver; w: WebDriver): string = $typeof(p) & $typeof(w)

echo names(nil, nil)
