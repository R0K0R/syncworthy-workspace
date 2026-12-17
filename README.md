# syncworthy-workspace

A generic [Syncworthy](https://github.com/R0K0R/syncworthy) client for Emacs, on
[emacs-collab](https://github.com/R0K0R/emacs-collab.el). The `syncworthy_bridge`
program mirrors a project of a Syncworthy server into a local directory and keeps
open buffers in sync with the server's live documents. This package starts it,
asks where the mirror lives, finds the access token, and builds a window layout
around the mirror. GPL-3.0-or-later.

Layers for particular kinds of project (Typst, LaTeX, ...) sit on top; see
[Extending](#extending).

## Commands

| Command | What |
|---|---|
| `syncworthy-connect SERVER [TOKEN] [FORCE-SELECT] [PDF]` | Open the server's project. `SERVER` is a URL or `host:port`. With a prefix argument (`FORCE-SELECT`) choose the mirror directory again. `PDF` (or any file) gets a pane of its own. |
| `syncworthy-status` | Connection state, documents, peers. |
| `syncworthy-quit` | Save offer, language server, bridge, buffers, PDF, terminal, tree; then the quit hooks. |

Everything else is prefixed `syncworthy-workspace-`.

## Setup

```elisp
(require 'syncworthy-workspace)
```

`syncworthy_bridge` must be on `PATH` (or set `syncworthy-workspace-bridge-command`).
If the server wants a token, put a line in auth-source whose host is the server's
(and its port, when the URL has one; the user is ignored):

```
machine sync.example.org port 8011 login token password SECRET
```

If none is found, or the server rejects it, Emacs asks (up to
`syncworthy-workspace-max-auth-attempts` times) and offers to save it in
auth-source.

### Where the mirror lives

The first time a server is opened Emacs asks for a directory
(`emacs-collab-read-mirror-dir`). It is created if missing and remembered per
server, so later opens go there without a prompt. `C-u` asks again, starting
from the remembered directory, and `M-x emacs-collab-forget-mirror` drops a
remembered choice. The prompt starts at `syncworthy-workspace-mirror-directory`/HOST-PORT/
if you set that option (a suggestion only, no default), else at
`emacs-collab-mirror-root`, else the current directory. A `.emacs-collab`
marker in the directory names the project it mirrors; a directory marked as
another project is refused, a non-empty unmarked one only draws a warning.
The mirror directory should be on a persisted path.

## Layout

Built by `emacs-collab-layout-build` once the bridge reports `ready`: file tree,
editor (a README, else the first text file), terminal below the editor, and the
optional PDF pane. There is no preview pane. Windows carry the parameter
`emacs-collab-role`; pane sizes are remembered per project in
`emacs-collab-layout-state-file`.

Files matching `syncworthy-workspace-unsynced-regexp` (dot directories, `logs/`,
`output/`, `build/`, images, PDFs, archives) are mirrored but not attached for
live editing.

## Options

`syncworthy-workspace-bridge-command`, `-mirror-directory`, `-display-name`,
`-poll-secs`, `-max-auth-attempts`, `-unsynced-regexp`, `-terminal-shell`
(string, argv list or nil for `$SHELL`), `-layout-args` (extra
`emacs-collab-layout-build` arguments, a key given here wins).

## Writing files

`syncworthy-workspace-write-file FILE TEXT [PLAIN-WRITE]` writes a file of the
mirror the way the server wants: a file the server has goes through its
attached buffer (a live edit), a new one is written and announced with a
`file create`. Outside a server project it calls `PLAIN-WRITE` (default
`syncworthy-workspace-plain-write`).

## Extending

`syncworthy-workspace-connect SERVER &key token force-select pdf service kind extras`
is what `syncworthy-connect` calls. A layer calls it with

- `:service`, the key the chosen mirror is remembered under (default
  `"syncworthy"`; a layer keeps its own key so existing choices stay valid),
- `:kind`, a symbol naming the layer, and `:extras`, a plist for its own use,
  both stored in the session (`syncworthy-workspace-session-kind`, `-extras`).

Hooks, all called with the session (a layer checks `kind` and ignores the others):

| Variable | Called | Result |
|---|---|---|
| `syncworthy-workspace-main-file-functions` | to choose the editor's file | first non-nil wins |
| `syncworthy-workspace-before-build-functions` | before the layout is built | |
| `syncworthy-workspace-layout-args-functions` | while building | a plist of `emacs-collab-layout-build` arguments, e.g. `(:preview FN)`; later keys win |
| `syncworthy-workspace-after-build-functions` | after it (also gets the editor window) | |
| `syncworthy-workspace-quit-functions` | at the end of a quit, the session already forgotten | |

`syncworthy-workspace-attach-function` (CONN PATH) decides which files sync
live; `syncworthy-workspace-quit-session` closes one session, and
`syncworthy-workspace-session-for-file` finds the session of a file.

## Tests

```
emacs --batch -L ../emacs-collab.el -L . -l test/syncworthy-workspace-test.el \
      -f ert-run-tests-batch-and-exit
```

`test/syncworthy-workspace-live.el` needs a server on a scratch copy and the
built bridge; see its header.

## Mirror sync

New and changed files of the local copy that are not live buffers are uploaded, merged with the server's version if it changed meanwhile (text), or kept as `NAME.conflict.EXT` (binary); a file you delete locally is deleted on the server only after Emacs asks once, when idle (`M-x emacs-collab-restore-file` brings one back). See emacs-collab. Plain sessions skip dotfiles (so `.git`), lock and backup files and conflict copies. A layer adds its own rule per session: `syncworthy-workspace-connect` takes `:ignore FN`, called as `(CONN PATH)`, set on that connection only.
