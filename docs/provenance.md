# Extraction provenance

Nightr's initial CLI is derived from
[AgentHangar t](https://github.com/agenthangar/t) at immutable upstream commit
[`b6a0f24b383980595a92694276b6cd6a8ae8365e`](https://github.com/agenthangar/t/tree/b6a0f24b383980595a92694276b6cd6a8ae8365e).
Upstream copyright: Copyright (c) 2026 Chris O'Brien. The MIT license is retained
in the repository's [LICENSE](../LICENSE).

The agent list and managed launcher names follow
[`t` at `4c28c5a`](https://github.com/agenthangar/t/tree/4c28c5a72c64eba778edb28e7e47b6fc4ffa2431)
in `libexec/t_workflow.py` and `zsh/agent.zsh`.

The optional catalog from [t issue #702](https://github.com/agenthangar/t/issues/702)
is `$XDG_STATE_HOME/t/runtime/agents.tsv` (default `~/.local/state/t/runtime/agents.tsv`).
The first line is `t-agents-v1`. Each subsequent line contains a unique executable
basename, a tab and the agent ID, followed by a newline. Both names start with an
ASCII letter or digit and may include dots, underscores and hyphens, up to 64
characters each. Nightr accepts a user-owned regular file with mode 0600 and
a maximum size of 16 KiB. Each probe uses a single snapshot for PID selection
and activity detection.

Copied runtime sources: `zsh/nosleep.zsh`, `zsh/nosleep-fallback.zsh`,
`libexec/nosleep_config.py`, `libexec/nosleep_hotspot.py`,
`libexec/nosleep_wifi.py`, and `libexec/nosleep_wifi.swift`.
`bin/nosleep` derives from the upstream launcher; `bin/nightr` uses the same
standalone launch contract. The upstream `t_dev.py` source selector and runtime
`_t_reload_if_moved` delegation were removed. Both launchers resolve their own
repository only.

`libexec/nightr_terminal.py` contains the needed `Style`, `_RailUI` and terminal
row/window helpers from upstream `bin/t`, Unicode display helpers from
`libexec/t_session_details.py`, and `key_labels` from `libexec/t_picker_theme.py`.
It omits t's unrelated model-table renderer and loads no t modules. Config loads
this local module lazily instead of executing `bin/t`.

Tests derive from upstream `tests/test_nosleep_{runtime,standalone,config,hotspot,wifi}.py`
and `tests/pty_helpers.py`. Standalone assertions now cover both launchers and
repository independence. The CLI guide derives from upstream `docs/nosleep.md`.
Test configuration preserves upstream exclusions for terminal rendering and CLI
entry dispatch while gating deterministic Python logic at 97% coverage.

Compatibility identifiers deliberately remain unchanged:
`$XDG_CONFIG_HOME/nosleep/config.json` (or `~/.config/nosleep/config.json`),
Keychain service `agenthangar.nosleep.hotspot`, and the Wi-Fi helper's per-source
`~/Library/Application Support/t/nosleep/<scope>` storage and bundle identity.
The latter is a compatibility path, not a dependency on t. Helpers remain bounded;
this extraction retains the existing single hotspot attempt per outage.

This extraction adds no shared controller, background service, login installation,
new recovery policy, app, installer or automatic updater. Those remain planned.
