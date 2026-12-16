## fasthtml/ask/handoff.nim — what keeps the web URL stable across restarts.
##
## * `<dir>/.web-token`: the URL token, minted once per state directory and
##   reused by every later start, so a browser tab left open on the URL works
##   again when the app comes back on the same host and port. Mode 0600,
##   written atomically (a temporary file in the same directory, `rename`).
## * `<dir>/url`: the URL being served, for scripts and launchers, written
##   once the server listens and removed on a clean exit — only while it is
##   still this process's file (the same inode), so a successor that has
##   already written its own keeps it.
##
## The port half of the handoff is `newAskServer`'s `bindRetrySecs`
## (server.nim), and the order of the app's shutdown (app.nim).

import std/[os, posix, strutils]
import ./server

const
  TokenFile* = ".web-token"
  UrlFileName* = "url"

var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
proc cRename(src, dst: cstring): cint {.importc: "rename", header: "<stdio.h>".}

type
  UrlFile* = object
    ## The `url` file this process wrote ("" path: none).
    path*: string
    dev: Dev
    ino: Ino

proc writePrivateAtomically(path, content: string) =
  ## `content` into `path` with mode 0600, never readable by others even for
  ## a moment: created 0600 under a unique temporary name, then renamed.
  let tmp = path & ".tmp-" & $getCurrentProcessId()
  discard posix.unlink(tmp.cstring)
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_EXCL or oNoFollow, 0o600)
  if fd < 0: raiseOSError(osLastError(), tmp)
  var ok = false
  try:
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n <= 0: raiseOSError(osLastError(), tmp)
      off += n
    if fsync(fd) != 0: raiseOSError(osLastError(), tmp)
    ok = true
  finally:
    discard posix.close(fd)
    if not ok: discard posix.unlink(tmp.cstring)
  if cRename(tmp.cstring, path.cstring) != 0:
    let err = osLastError()
    discard posix.unlink(tmp.cstring)
    raiseOSError(err, path)

proc isToken(s: string): bool =
  s.len == 32 and s.allCharsInSet({'0'..'9', 'a'..'f'})

proc loadOrCreateToken*(dir: string): string =
  ## The token kept in `<dir>/.web-token`, created when missing or malformed;
  ## a file with looser permissions than 0600 is reset to 0600.
  let path = dir / TokenFile
  var st: Stat
  if lstat(path.cstring, st) == 0 and S_ISREG(st.st_mode):
    var text = ""
    try: text = readFile(path).strip
    except IOError: text = ""
    if isToken(text):
      if (int(st.st_mode) and 0o077) != 0:
        if chmod(path.cstring, 0o600) != 0: raiseOSError(osLastError(), path)
      return text
  result = newToken()
  writePrivateAtomically(path, result & "\n")

proc chooseToken*(dir: string; noToken = false; ephemeral = false): string =
  ## The token for this start: none with `noToken`, a fresh one (the file
  ## untouched) with `ephemeral`, else the directory's kept token.
  if noToken: ""
  elif ephemeral: newToken()
  else: loadOrCreateToken(dir)

proc writeUrlFile*(dir, url: string): UrlFile =
  ## Write `<dir>/url` (0600, atomically) and remember which file it is.
  let path = dir / UrlFileName
  writePrivateAtomically(path, url & "\n")
  var st: Stat
  if stat(path.cstring, st) != 0: raiseOSError(osLastError(), path)
  UrlFile(path: path, dev: st.st_dev, ino: st.st_ino)

proc removeUrlFile*(f: UrlFile) =
  ## Remove the `url` file if it is still the one `writeUrlFile` wrote.
  if f.path.len == 0: return
  var st: Stat
  if stat(f.path.cstring, st) != 0: return
  if st.st_dev == f.dev and st.st_ino == f.ino:
    discard posix.unlink(f.path.cstring)
