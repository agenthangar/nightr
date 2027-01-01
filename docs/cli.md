# Nightr CLI

The installed `nightr` and `nosleep` commands use the same native controller as
the menu bar app. They share saved defaults, enabled intent and recovery state;
a second invocation cannot create a parallel monitor. Nightr runs independently
of `t`. Release signing and distribution remain separate acceptance gates; see
[distribution](distribution.md) for the current delivery requirements.

## Start, stop and inspect

```sh
nightr                         # foreground protection; Ctrl-C stops it
nightr start                   # start or attach to the background controller
nightr stop                    # persist Off and release owned protection
nightr status                  # current observed state
nightr status --json            # versioned JSON; never starts the controller
```

Foreground Ctrl-C stops shared protection, including when another app or CLI
started it. The menu bar app's Stop and Stop and Quit actions persist the same
Off intent. Normal wake, path changes and login cannot override an explicit Stop.
The foreground view refreshes observed status without changing the controller.
Interactive terminals update in place; redirected output and `NO_COLOR` use plain
snapshots only when visible state changes, including unavailable and recovered
status. Ctrl-C and termination stop the current controller even after an update
replaces it. A controller handoff has bounded retries; a failed durable Stop is
reported as an error so it cannot be mistaken for confirmed Off.
Status is read-only and does not open setup, a picker or an authorization prompt.
Conflicting run settings are rejected while a monitor is already enabled.
If a CLI or MCP client uses a different `XDG_CONFIG_HOME` from the running
controller, Start can’t safely choose between the two battery policies. Use
the same configuration file in both sessions, or choose **Stop and Quit**
before starting from the intended environment. A symlink to the same file
works. Stop remains available from either environment.

If Start or Save reports an unreadable private Settings receipt, check the
hidden file ending in `.nightr-battery` beside the actual configuration file
(normally `.config.json.nightr-battery`). It must be a regular file owned by
your account, with read and write permission for you alone (`0600`). Restore
those permissions on the original file and retry. The receipt records which
desktop changes took effect, so keep it with the configuration.

If the running controller predates the updated app, Start is refused until
you choose **Stop and Quit** and reopen the installed Nightr. You can still
use `nightr status` and `nightr stop` with the older controller.

If the controller keeps exiting unexpectedly, Nightr allows three automatic
protection restarts. This includes failures during the initial checks.
An orderly logout preserves your choice. Opening an idle controller while
Off does not use a protection restart. If you see the restart limit,
choose **Start protection** or run `nightr start` again.

If the helper didn’t confirm a protection request, run `nightr stop`, wait
for the controller to exit, then run `nightr start`. In the menu, choose
**Stop and Quit**, reopen Nightr and choose **Start protection**. The new
controller must confirm that power settings were restored before it can
keep your Mac awake. A successful `setup --check` alone can’t confirm this.
While the old controller needs to exit, JSON status includes
`controllerRestartRequired: true` and MCP Start reports
`controller_restart_required`.

JSON uses a versioned controller-response envelope. A successful reply has
`version: 1` and a `status` object; the hold is `status.holding` and enabled intent
is `status.state.desiredEnabled`. An Off controller still returns that object.
If status cannot be read, `status` is absent and `error` explains the failure:

```json
{"version":1,"error":"Nightr status unavailable: private controller socket is unavailable or unsafe"}
```

Treat an error or missing status as unavailable. It does not prove that persisted
intent is Off or that no process exists. Do not expect a top-level `holding`
field or infer protection from process availability alone.

Start needs the signed power helper to be ready. A requested hold can fail;
status reports setup, ownership, safety and recovery errors instead of treating
intent alone as successful protection. If battery charge drops below the enabled
cutoff during active protection, Nightr releases its hold and requests system
sleep after confirming the Mac is still running on low battery.

## Local model activity

The menu and `nightr status` show observed CPU and GPU utilization and local
models. GPU utilization is unavailable on drivers without a supported reading.
Read-only status uses cached data and never sends a model request. JSON includes
available readings and runtime observations under the optional
`status.sample.activity` field. Model inventory, confirmed residency and active
inference are separate observations. Agent activity shows Checking until the
agent detector has a sample. Idle terminals do not count as agent activity.

| Runtime | Read-only local observations |
| --- | --- |
| Ollama | Loaded models, reported GPU memory, context and version when supplied. [Ollama API](https://docs.ollama.com/api/ps) |
| LM Studio | Loaded instances and context from the local REST API. The signed vendor CLI can report activity for a local loaded instance when its server is already running on port 1234. [LM Studio API](https://lmstudio.ai/docs/developer/rest/list), [LM Studio CLI](https://github.com/lmstudio-ai/lms/blob/main/src/subcommands/list.ts) |
| llama.cpp | Advertised models and residency when explicitly reported by the server. [llama.cpp server API](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md) |
| MLX LM | Advertised models when the local MLX server can be identified. [MLX LM HTTP server](https://github.com/ml-explore/mlx-lm/blob/main/mlx_lm/SERVER.md#list-models) |

Discovery uses known loopback endpoints. Custom ports, authenticated endpoints
and unrecognized server processes can be unavailable. Activity remains unknown
until a runtime or integration reports it. The local model list omits inventory
entries that have neither loaded status nor active inference.

In **Settings → Protection**, **When a local model is generating**
lets fresh model observations satisfy Automatic protection independently,
including offline. It starts off and can be the only selected condition. In
that configuration, protection resumes on fresh inference and releases after
it ends. Stop, sleep, the inactivity wake latch for agent-based protection,
battery cutoff and ownership checks still take priority. With authorized
protection already enabled, a local inference client can run this metadata
producer as a child while its model is working:

```sh
nightr inference --runtime ollama --model qwen2.5-coder:14b
```

Use `--processing` when the integration can establish processing but cannot
distinguish generation. Stop the producer with SIGTERM when the request ends.
The producer exits if its original parent exits.
The same-user controller socket accepts only runtime and model identifiers and
the activity kind. A live producer renews every five seconds and its observation
expires within fifteen seconds of the last accepted renewal. The producer does
not start the controller or send prompts, responses or credentials.

## Setup, preferences and updates

```sh
nightr setup                   # open native setup/settings
nightr setup --check           # report helper readiness without installing it
nightr setup --cli-only        # explicit helper authorization without login setup
nightr setup --direct-updates  # claim direct updates for an eligible manual PKG install
nightr config                 # staged terminal editor: review, save or cancel
nightr config --show           # display saved defaults without writing
nightr config --edit           # edit JSON with VISUAL/EDITOR
nightr update --check          # inspect the recorded owner's update route
nightr update                 # request an owner-preserving package update
nightr reinstall              # repair the installed version without upgrading
nightr uninstall              # remove the app and services, keeping preferences
```

Setup handles machine readiness and explicit macOS authorization. It does not
reset preferences or start protection merely because setup was opened. CLI-only
setup registers the shared power helper without adding a login agent or starting
a monitor. Desktop setup manages its supported login services. Authorization may
remain pending in System Settings; a failed or incomplete setup needs attention
before protection can start. `nightr setup` and `nightr setup --cli-only`
report success only after verifying that the registered helper answers
with the installed build’s identity, a valid signature and no blocked restoration. `nightr setup --check`
and MCP check the same requirements without changing registration.

If the helper needs an update or still doesn’t respond after retrying, choose
**Stop and Quit** or run `nightr stop`. Then run `nightr setup` in Terminal
(`nightr setup --cli-only` for a helper-only installation). If setup cannot
verify an unloaded helper, run `sudo -v` and repeat the same setup command
in that Terminal. This lets the signed installer guard check for a running
service or an outstanding power change. A failed check blocks replacement.
If setup reports that the stopped controller has closed, repeat the command.
If it reports that the helper was updated but power restoration is pending,
open Nightr, choose **Stop and Quit**, then repeat setup. The controller
checks the earlier power change before finishing recovery.
After setup succeeds, use `nightr start` when you want protection again.

The graphical Installer and a visible Settings update can start helper setup
automatically. If macOS asks for approval, choose **Open System Settings** or
**Later**. Return to **Finish setup** in the menu bar. Neither login nor a
headless controller launch requests registration. If the menu says protection
was interrupted, choose **Start protection** to restore it or **Stop protection**
to stay off. Force becomes available again after recovery.

For a manually installed signed package that has no recorded update owner,
`nightr setup --direct-updates` explicitly requests direct-update ownership.
It verifies the canonical installation and package receipt, and refuses an
existing Homebrew owner. If you use more than one Homebrew installation,
put the one that installed Nightr first on `PATH`. Resolve conflicting cask
receipts before trying again. This action does not install a helper, register
login, open the app or start protection. Ordinary update checks never claim ownership.

Opening setup or hotspot settings reuses the canonical app and its existing
Settings draft. A fresh Settings launch only presents the app; it does not start
protection. A headless controller can show its menu without restarting.
If the app does not acknowledge the selected tab within three seconds, the
command reports a failure so you can retry or open the app manually.
Location permission remains an explicit control in the network chooser.

Config edits everyday preferences. Defaults remain in
`${XDG_CONFIG_HOME:-~/.config}/nosleep/config.json`; existing configuration keys
and the `agenthangar.nosleep.hotspot` Keychain service are retained. The terminal
editor uses arrow keys or j/k, staged review and save/cancel. CLI edits apply to
the next run, including changes to the battery cutoff. After Stop or login
opt-out, choosing Start or Force mode in the desktop app reloads saved defaults.
Force mode during a live run keeps that run’s options. Options such as `--forever`
apply only to the CLI run that requested them.
CLI, foreground and MCP Start validate settings before launching a controller.
The accepting controller reads saved defaults again and reapplies only explicit
run options. If you save a cutoff in the app during launch, the controller
checks it before the first hold, including when resuming an enabled run.
A delayed notification for a Save already included at Start cannot overwrite
the new run’s settings or command-line options.

Native app Settings share the schema and apply validated changes at a
controller loop boundary. If Nightr is already
releasing a hold for low battery, the final sleep check uses the latest cutoff
saved in the app. Turning off the cutoff in the app cancels that pending request.
Saving preferences does not silently install a privileged helper. Imported requirement policies
and any stored `inactivity` value survive unrelated app edits; the app has no
separate inactivity timer.

Updates follow the Homebrew or direct-install owner. When a manually installed
AgentHangar cask has no Nightr ownership record, `nightr update` verifies the
approved cask and the installed signed package before recording Homebrew as its
owner. Updates preserve configuration, credentials and enabled intent, and refuse
concurrent active controllers that cannot be safely quiesced. An incomplete
installation transaction blocks new protection until a trusted installation
repair succeeds. A regular update does not acquire a previously absent app.

Run `nightr reinstall` or `nightr uninstall` in an interactive Terminal as your
own user. Check the owner and version shown before approving. A Homebrew repair
requires a matching local cask and published image; a newer cask is an update,
not a repair. A direct repair also requires the matching published manifest.
Conflicting receipts stop the command. If Homebrew is unavailable and no
owner was recorded, confirm a direct installation only if you used Nightr.pkg.
If a manual upgrade left your account’s record on an older version, follow
the owner-specific message. For a direct installation, `nightr setup
--direct-updates` verifies and records the installed release. For Homebrew,
`nightr update` checks the receipt and may also upgrade Nightr. Check the
version again before retrying.

Repair and removal check that Terminal can reuse administrator approval
before stopping protection. If that check fails, ask your administrator
whether the Mac’s `sudo` policy permits repeated commands in one session.
Ctrl-Z at a package approval prompt cancels the command and returns Terminal
to the caller after cleanup.

Removal asks for confirmation before administrator approval. Return cancels.
Once confirmed and authorized, it stops protection and checks restoration before
unregistering services. Quit other users’ running copies before retrying a
blocked removal. The command keeps your configuration, saved hotspot passwords
and Stop intent. To install again, use the signed package or the Homebrew cask.
For a Homebrew installation, run `nightr uninstall` with the same Homebrew on
`PATH`. The command removes the cask receipt after system cleanup. Running
`brew uninstall --cask` first can leave the app installed without its receipt.

If removal stops because Nightr can’t confirm power restoration or a clean
shutdown, leave protection Off. Open Nightr so it can verify that power
settings were restored. If the helper needs attention, run `nightr setup`
and finish approval. Once the
restoration warning clears, run `nightr uninstall` again.

If interrupted after staging, follow [interrupted removal](distribution.md#interrupted-removal)
to finish both system and account cleanup before a fresh install.

## MCP server

`nightr mcp` runs the native local stdio server. It accepts no options or extra
arguments and reserves stdout for newline-delimited JSON-RPC; diagnostics use
stderr. Installed plugins invoke the canonical prebuilt native binary directly.
The source-only zsh monitor does not implement MCP. See [plugin setup](plugins.md).

The server supports modern MCP `2026-07-28`, with per-request protocol version
and client capabilities in `params._meta` and `server/discover`, plus legacy MCP
`2025-11-25` using `initialize` and `notifications/initialized`. Only the tools
capability is advertised. Every tool accepts an empty object, with no arbitrary
commands, paths, configuration edits, credentials or privileged setup operations.

| Tool | Effect |
| --- | --- |
| `nightr_status` | Read shared observed protection, pause, internet, battery and captured hotspot budget. Unavailable means unknown, not Off. |
| `nightr_config` | Read saved next-run policy and a separate active policy when available. Network names and credentials are omitted. |
| `nightr_setup_status` | Bounded signed-helper readiness query; no authorization, installation, power lease, app launch or activity scan. |
| `nightr_start` | Explicit Start with saved defaults; may bootstrap the signed canonical controller. Existing conflicts and safety checks apply. |
| `nightr_stop` | Durable shared Off, including offline recovery without valid preferences. Unsafe endpoints still fail closed. |
| `nightr_hotspot_retry_now` | Advance a remaining attempt in the current captured budget when eligible. |
| `nightr_hotspot_try_again` | Explicit new bounded cycle after exhaustion, using running settings. |
| `nightr_hotspot_skip` | Skip the current fallback cycle; eligible independent internet checks continue. |

The app, CLI and every MCP client share one per-user controller. Start and Stop
require explicit intent; task completion, cancellation, EOF and disconnect never
change enabled intent. Start is not idempotent: it refreshes recovery state. A
timed-out or cancelled mutation may have occurred. Read status before deciding
what to do next; never automatically repeat Start or hotspot actions. Stop
confirms durable Off or reports failure, rather than assuming process absence is
success. Hotspot association never proves internet recovery, and retry actions
cannot bypass sleep, battery, setup, policy or captured-budget guards.

Input and output frames have a 64 KiB cap and four backend requests may be
in flight per connection. Cancelled requests retain their slot until their work
ends, even if the backend cannot cancel it. Notifications receive no response.
Malformed frames, IDs, arguments and unsupported versions are rejected before
tool dispatch. A failed or blocked stdout closes the connection; the server
exits promptly on EOF without waiting for or undoing a dispatched mutation.

Protocol references: [modern stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio),
[discovery](https://modelcontextprotocol.io/specification/2026-07-28/server/discover),
[request and result schema](https://modelcontextprotocol.io/specification/2026-07-28/schema),
and [legacy lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle).

## Foreground options and compatibility

Options override saved defaults for that run:

```sh
nosleep --display dim --lock off --checks agent
nosleep --checks internet --grace 900 --retries 3 --backoff 30
nosleep --require 1             # retain protection while busy OR online
nosleep --checks none           # keep awake until stopped, without checks
nosleep --hotspot off           # disable saved fallback for this run
nosleep --hotspot=on            # enable configured fallback for this run
```

| Setting | Options and values |
| --- | --- |
| Display on lid close | `-d`, `--display` with `off`, `on` or `dim` |
| Lock on lid close | `-l`, `--lock` with `on` or `off` |
| Automatic conditions | `-c`, `--checks` with `all`, `agent`, `internet` or `none` |
| Passing conditions | `--require all`, `--require none` or a positive count |
| Check interval | `-e`, `--every` seconds; default 30 |
| Grace | `-g`, `--grace` seconds; default 900 |
| Extra condition retries | `-r`, `--retries` from 0–10; default 3 |
| First condition retry delay | `-b`, `--backoff` from 1–300 seconds; default 30 |
| Saved hotspot fallback | `--hotspot on` or `--hotspot off` |

Mode values accept a separate argument or `=`. Display mode replaces the whole
display choice; locking remains independent. Bare `-d` retains saved dimming,
while `-d on` clears it. Bare `-l` enables locking; bare `-c` selects both checks.
Existing switches and groups remain supported: `-mLI`, `-dML`, `-AI`,
`-mLIe10`, `-mLIe 10`, `-Ld=dim`, `-Ld dim`, and the legacy `-dim` spelling.
The individual agent/internet toggles, forever and no-forever choices, and legacy
display/lock switches remain compatible; use `nosleep --help` for their spellings.

The default `--require all` requires every selected condition. A numeric policy
requires that many passing conditions; a running CLI validates the count against
the selected checks. `--require none` and forever mode retain saved condition
choices while disabling automatic checks. The requirement policy remains a CLI
compatibility control; the app preserves imported custom policies.

## Protection and recovery

In the native app and CLI, automatic protection allows sleep once the selected
conditions fail for their grace periods and the configured retries run out.
This applies with the lid open or closed. Activity needs initial samples before
an idle decision. Each retry doubles the delay, up to five minutes. Internet
recovery refreshes activity sampling and grace. Lid-close settings control the
display and lock.

With `--display dim`, docking can take the built-in screen offline. If
protection pauses or stops before Nightr can restore brightness, open the
lid. Nightr retries automatically, even while Off. Protection can resume
only after brightness is restored and the usual conditions are met. If you
chose Stop, use `nightr start` when you want protection again.

Automatic internet verification and saved-hotspot joins run only when automatic
monitoring and its internet condition are enabled. Forever, require-none and
checks-none modes, or disabling the internet condition, suppress them; explicit
Retry now cannot bypass those choices. Disabling those checks at a loop boundary
cancels active operations, and late results cannot rearm them. If a deliberate
policy change makes internet unnecessary, its connectivity pause can clear; Stop,
battery, inactivity, sleep and setup pauses retain their separate rules. A retained
hotspot outage does not keep an agent-only run awake after inactivity retries end.

Path availability and Wi-Fi association are not proof of internet access.
A safety pause or controller replacement makes the previous result historical.
Only a fresh check can establish current connectivity. Pausing preserves the
check interval and the outage's remaining hotspot attempts. Eligible verification has one active operation,
a ten-second cap and a configurable start interval (30 seconds by default).
Normal wake refreshes condition samples and requests fresh verification. Even
if the controller missed the sleep notification, a check or join started before
wake cannot clear an outage or reset its attempt budget.
Maintenance wakes and sleep do not run probes or joins. A connectivity-only pause
can recover while awake after verification; an inactivity release waits for a
normal wake. Nightr restores its own protection; coding agents handle their own
session reconnections.

Battery protection defaults to on with a saved threshold of 20%. Existing
configurations retain their saved choice. When a measured charge below that
threshold interrupts active protection, Nightr releases its hold, confirms the
Mac is still running on low battery, and requests system sleep once.
The safety check applies in both awake modes and takes priority
over grace, retries and hotspot recovery. AC power does not trigger the cutoff.
Unsafe or unavailable battery safety data can pause protection. Plugging in or
recharging can clear a battery pause, while preserving any underlying inactivity
or connectivity pause. If macOS cannot report the power source, the foreground
display shows `Power: unknown` and MCP reports `battery.onBattery: null`.
In `status --json`, check `status.sample.powerSourceUnavailable` before interpreting
the legacy `onBattery` Boolean. A missing reading cannot confirm external
power or authorize a sleep request. While paused for battery safety, Nightr
cancels internet checks and ignores their late replies.

Repeated unclean controller restarts have a bounded recovery allowance.
Once exhausted, choose Start before using Force, even after Stop or an update.

## Saved hotspot and native network chooser

Use Connectivity in app Settings, `nightr hotspot setup`, or the hotspot fields
in `nightr config` to configure a trusted fallback. It is disabled by default.
The native chooser offers Saved, Nearby and Manual sources. Saved/configured
names remain selectable when discovery fails; a saved network is not necessarily
nearby or connected. Only a complete fresh scan can report a network as not seen.
Nearby shows the current connection first, then signal strength, with exact-SSID
deduplication. Manual entry preserves meaningful spaces and Unicode spelling and
accepts 1–32 UTF-8 bytes without control characters.

A chooser selection stages the exact name; it does not join a network. Saved
selections reuse available credentials without displaying them. Nearby or Manual
can stage a password when needed, and unknown security requires an explicit
choice. The parent Save commits the staged selection and credential operation;
Cancel discards pending changes. Credential failures leave the configuration
unchanged. Existing inaccessible credentials may need explicit access repair.
The hotspot authenticates a newly entered password on the first connection
attempt.
The installed app and worker use native Keychain access; the bundled rail editor
invokes the signed CLI for a private terminal password prompt. Raw passwords do
not enter command arguments, configuration, status JSON, IPC or logs.

Installed discovery uses the prebuilt worker and explicit native Location
permission setup. It does not require Xcode or compile a helper on the customer's
Mac. Unknown, denied, stale, Wi-Fi-off and unavailable observations remain distinct
from a verified nearby network. macOS may still deny a join or credential access.

The default outage delay is 300 seconds. Hotspot attempts are a separate setting:
three **total** joins per outage by default, configurable from 1–10. The active
outage captures its limit; editing the preference does not refill that budget.
Each attempt is capped at thirty seconds, with waits of 30, 60, 120, 240 and then
at most 300 seconds. The ledger survives sleep, battery pauses and crashes.

Retry now advances only a remaining attempt and never starts a parallel join.
After repairing credentials or permissions, an explicit Retry now can retry
within that same remaining budget. Skip fallback suppresses automatic attempts.
After exhaustion, only explicit Try again starts a new bounded cycle using the
running settings. Eligible internet checks continue after exhaustion; successful
association alone does not clear the outage. Verified internet recovery clears it.

Ordinary saved-SSID fallback needs an available broadcasting network and usable
credentials when the network requires them. For an iPhone this may require
turning on Personal Hotspot and Allow Others to Join. Nightr cannot switch on the
phone remotely. Apple Instant Hotspot is a separate macOS feature with device,
Apple Account or Family Sharing, radio and carrier prerequisites. Automatic
Auto-Join requires macOS 26 or later; earlier systems use their supported flow.
Nightr reports observed readiness or unknown status and leaves those settings to
System Settings. It does not configure network-wake preferences.

## Source compatibility

The checkout retains the extracted zsh/Python implementation and its tests for
compatibility and provenance. Without an installed native app, `./bin/nightr`
and `./bin/nosleep` can use that legacy source monitor, including its sudo-based
power route, single directed fallback attempt and locally built discovery helper.
Those source-only behaviors are not the installed native controller described
above. When the canonical signed app is installed, source aliases route to its
native CLI and fail closed during an incomplete installation. Tests isolate all
user state and disable that canonical-app routing; they never authorize real
power, Wi-Fi, credentials or desktop mutations.
