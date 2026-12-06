# gitea-monitor

Monitor [Gitea](https://about.gitea.com/) Actions from Emacs: browse
workflow runs of a repository, drill down into jobs and steps, and
watch running builds update live.

```
Gitea Actions · foo/flagrant
https://gitea.example.com/foo/flagrant/actions
updated 16:52:34  g: refresh · RET: expand · o: open in browser

▾ ✓ Merge branch 'release/v0.0.44'
    a863f05a90 pushed by foo [v0.0.44]
    dockerize #129 · success · finished 2026-11-11 22:20 · 9m 07s
      ▾ ✓ test · success · 7m 13s
          ✓ Checkout · 0s
          ✓ Cache cargo registry and build artifacts · 1s
          ✓ Run tests · 5m 24s
      ▸ ✓ build-docker-image-amd64 · success · 30m 47s
      ▸ ✓ build-docker-image-arm64 · success · 30m 43s

▸ ✕ Merge branch 'release/v0.0.42'
    aaf6ae1122 pushed by foo [v0.0.42]
    dockerize #123 · failure · finished 2026-10-20 18:16 · 26m 19s
```

Each run shows the commit message, the commit SHA and author, the tag
when the run was triggered by a tag push, the workflow name with its
run number, the finish time, the final status and the duration.
Expanding a run lists its jobs; expanding a job lists the steps it
went through - including the ones that have not run yet.

While anything is still running, the buffer polls the server
automatically. Polling stops on its own once everything has finished.

## Requirements

- Emacs 27.1 or newer.
- A Gitea API token with at least the `read:repository` scope
  (created under *Settings → Applications → API tokens*).

## Setup

Credentials are read from authinfo (see `auth-sources`). Add an entry
whose login ends with `^gitea-monitor` to your `~/.authinfo` or
`~/.authinfo.gpg`:

```
machine gitea.example.com login foo^gitea-monitor password <your-api-token>
```

The host, the login (with the `^gitea-monitor` suffix stripped) and
the token are all taken from that single line. If several entries
match, the first one wins.

## Usage

`M-x gitea-monitor` lists all repositories known to your Gitea
instance (repositories with Actions enabled sort first) and asks which
one to monitor. A monitor buffer opens with the workflow runs of that
repository, most recent first.

| Key           | Action                                        |
|---------------|-----------------------------------------------|
| `RET` / `TAB` / `mouse-1` | Expand or collapse the run or job at point |
| `g`           | Refresh runs and the jobs of expanded runs    |
| `o`           | Open the run or job at point in a browser     |
| `q`           | Quit the window                               |

The command also accepts a repository argument directly, skipping the
prompt:

```elisp
(gitea-monitor "foo/flagrant")
```

## How it works

The package talks to the Gitea REST API (`/api/v1`) using only
built-in Emacs libraries (`url`, `json`, `auth-source`):

- `GET /repos/search` — the repository list,
- `GET /repos/{owner}/{repo}/actions/runs` — workflow runs,
- `GET /repos/{owner}/{repo}/actions/runs/{id}/jobs` — jobs of a run,
  including their steps,
- `GET /repos/{owner}/{repo}/actions/workflows` — workflow names.

All requests are asynchronous, so Emacs never blocks on the network.
