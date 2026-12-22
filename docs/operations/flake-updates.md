# Automated flake updates

The [`flake-update.yml`](https://github.com/vpsfreecz/vpsadminos/blob/staging/.github/workflows/flake-update.yml)
workflow updates all root inputs with a separately pinned confctl CI tool.
It checks the ancestry of each root input. Upstream projects can change
their own dependencies. The workflow stops publication on rejection or
unavailable evidence. After hooks and tests, it compares the committed root
inputs with the saved baseline and uses an ordinary non-force push. If the target branch advances, rerun from its
new baseline instead of rebasing the old lock update. The CI tool does not
become a runtime flake input.

The workflow saves confctl's Git mirrors in `~/.cache/confctl` even when an
update is rejected. Every update checks ancestry, whether the cache was
restored or freshly cloned.

See the [shared guard contract](https://github.com/vpsfreecz/confctl/blob/3684ea7746b3d5c930d6c2fad25336230b88be56/docs/flake-inputs.md#guarded-automated-updates) for supported sources and failure behavior.
