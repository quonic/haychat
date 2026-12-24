# pg: Odin bindings for libpq

Odin bindings for libpq (the PostgreSQL client library) version 17, used by the HayChat server.

## Origin

This package is a fork of [odin-postgresql](https://github.com/laytan/odin-postgresql) by
[Laytan](https://github.com/laytan), taken at commit
[`9d82bb8`](https://github.com/laytan/odin-postgresql/commit/9d82bb88e99fd2d47aac57c00e9e6f9aabf48238)
(15 May 2025). Upstream has had no changes since then, so HayChat maintains its own copy here
instead of pinning the upstream repository in `dev/bootstrap-odin.sh` as `shared:pg`.

## Licence

This package stays under the MIT licence of the original, in [`LICENSE`](LICENSE), including
HayChat's changes to it; the rest of HayChat is under its own licence. The licence ships with
the server as `licenses/pg-LICENSE.txt` (see `THIRD_PARTY_NOTICES.md`).

## Changes from upstream

- The package is named `pg` (upstream: `package pq`) to match its directory and import name.
- Upstream's `docs/` (the GitHub Pages generator) and `.github/` are not included.
- `parameter_status` links to `PQparameterStatus` (upstream misspells it, so it never linked).

Record further changes here.

## Use

The server imports it by relative path:

```odin
import "pg"
```

The library to link is `system:pq` (`system:libpq.lib` on Windows); override it with
`-define:POSTGRES_LIB=...`.
