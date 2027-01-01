# Distribution and power-helper boundary

Nightr targets macOS 13 or later on Apple Silicon and Intel. Release artifacts
are not available until genuine Developer ID signing and notarization have
completed. Contributor builds are not installable production releases.

## Installation

The release is `Nightr-VERSION-universal.dmg`. Open its signed **Nightr.pkg** to
install the root-owned `/Applications/Nightr.app` and the owned command link
`/usr/local/bin/nightr`. The package contains the native app, controller, narrow
power helper, network worker and both pinned standalone Python runtimes. No
Xcode, developer tools, separately installed Python or source build is needed.
The DMG also contains an app copy for inspection; dragging that copy does not
complete the required root-owned package installation.

When you open the package in the macOS Installer app, Nightr attempts to open
its menu bar item in your current login session after the signed payload is
verified and the installation guard releases its locks. It restores saved
protection intent and respects the usual safety checks. If the menu bar item
does not appear, open Nightr from Applications.

Homebrew distribution uses a tap cask with the `pkg "Nightr.pkg"` artifact.
After the stable signed release and matching cask are published, add the tap
and then install the cask:

```sh
brew tap agenthangar/tap
brew install --cask agenthangar/tap/nightr
```

Run `t install` and choose **Nightr** under **Desktop Apps** for guided
installation. Confirming the Homebrew installation adds the AgentHangar tap if
needed and audits the cask before starting installation. The signed DMG is
available without Homebrew once the release is published. Both paths use the
signed package's CLI link. CLI-only use of this package does not require the
menu bar or a login agent.

After installation, `nightr setup` opens explicit power-helper authorization.
The helper is a launchd-supervised `SMAppService.daemon` embedded in the signed
app. CLI-only setup authorizes that daemon without registering the login agent;
the app and CLI then use the same helper. Ordinary protection runs do not invoke
sudo or repeat an administrator prompt. This shared supervised route replaces
the extracted monitor's older direct `sudo pmset` approach. There is no
unsupervised privileged stdio engine, privileged worktree execution or silent
helper authorization. Protection starts only with enabled user intent.

The visible `--after-install` launch and the Settings updater’s visible
`--setup-helper-after-update` launch can register the helper once, after checking
the installed app and helper, the machine lock and pending package operations.
Pending approval opens the existing helper step. Deferring it keeps **Finish
setup** in the menu. Ready requires an enabled service and a current unblocked
signed XPC response. Explicit desktop and CLI-only setup, the controller,
`setup --check` and MCP check registration before and after the signed
request; a reachable helper can outlive a disabled registration.
Registration alone never completes the guide, changes
login, alert or Wi-Fi choices, or clears Stop. Background update recovery,
login, CLI and Settings-only launches skip this automatic handoff.

The 0.1.5 Settings updater opens the new app without arguments. The new
`package finish-update` recognizes the isolated, bundled `desktop-update`
parent. Successful managed confirmation offers the same setup handoff to one
visible, non-login open for 15 seconds, including when the login controller
started first. Status checks do not consume the offer. It expires with the
process and is never saved to disk. If resume is refused and the login
controller is still serving that refusal, the updater opens setup attached
to that controller without closing the owner or acknowledging Start.

The app's optional login service is the bundled `ai.nightr.agent.plist` registered
through `SMAppService.agent` for headless controller restoration, paired with
`SMAppService.mainApp` for the visible menu bar app on subsequent logins. The
agent’s `--controller-only` mode remains headless; a visible app connects to an
existing owner instead of creating a second controller. A nonzero crash may restart it after throttling;
the controller's durable crash ledger bounds protection retries. Normal Stop
and Quit exit successfully and preserve disabled intent. CLI-only setup never
registers this service. If you leave the login choice unchanged in Guided
Setup, it honors a newer choice saved in Settings. Both windows reconcile
the latest desktop Save with the controller before removing a login service
that could own that controller. They recheck the preference under the
registration lock. A later enable cancels removal. If delivery or removal
fails, the saved opt-out stays pending even after closing the window.
Reopen Settings and choose **Retry Save**. When only login removal is
unfinished, Settings still saves the automatic-download choice and allows
**Save and Continue** for an update. If Guided Setup warns that removal
couldn't be confirmed, choose **Continue** again to finish setup while keeping
the opt-out pending. An existing disabled default alone does not authorize
service removal.
On first use, macOS can return `notFound` for a login job that was never
registered. Nightr still requests removal. It accepts only a successful
request or ServiceManagement’s specific `kSMErrorJobNotFound` reply, followed
by a fresh `notRegistered` or `notFound` status. Other errors, missing bundle
files and contradictory status remain failures. The same rule applies to rollback.
If macOS cannot confirm removal, review **System Settings → General → Login
Items**. The notice can persist if there is no item to remove. Use `nightr
setup --check` to check the power helper. If it needs setup, `nightr setup
--cli-only` leaves login items alone.

## Package ownership and updates

Settings → General shows the running version and signed build revision. The
menu-bar app checks for a stable release at most once per day and stages a
verified download when automatic downloads are enabled. **Check for Updates**
can check and download on demand. The pending image is separate from the rollback
cache. Homebrew-owned copies use the reviewed local cask and Homebrew’s cache.
If the installed tap is behind, refresh it through Homebrew and check again.

**Install Update…** opens the guarded installer in Terminal for administrator
authorization. The updater checks the pending package against the current release
again, keeps the existing owner and resumes the controller using saved intent.
For both direct and Homebrew updates, the CLI gives the bundled installer its
own foreground terminal group and checks administrator authorization before asking
the controller to stop. Cancelling that prompt leaves protection and the staged
download in place. The launcher forwards interrupts sent to its PID to that
group. If Ctrl-Z suspends the installer, the launcher queues cancellation
and resumes that group for cleanup. After the first interrupt, the installer
and its recovery subprocesses
ignore further Ctrl-C signals. The launcher bounds the installer to one
hour plus two minutes for cancellation cleanup and terminates remaining workers
in its group. This does not cancel a transaction already running in PackageKit.
These limits do not apply to the interactive configuration editor.

A managed restart uses the headless controller, independently
of the login preference. It honors a saved Stop or safety pause and requires a
successful controller status response. If an ordinary controller starts first,
verified handoff can lift only the login pause imposed by that startup. It
preserves a login pause already saved by the previous owner and rechecks the
battery, wake and automatic conditions. If the replacement cannot verify an
available, unblocked helper for an enabled run, the update reports that
protection could not resume, even after a clean shutdown. Finish setup and
choose **Start protection**. A clean, stopped controller can reopen without
the helper and remains Off. Settings additionally reopens the menu-bar app
after the signed package commits.
If the 0.1.5 updater cannot confirm power restoration, Terminal reports that
protection did not resume. When the failed owner has retired and the journal
confirms recovery is pending, the new CLI tries to reopen the menu bar app for
helper setup. If necessary, open Nightr from Applications. Finish setup and
choose **Start protection** to resume. Approval alone cannot restart a paused
run. When already Off, Nightr retries the inherited restoration check as the
helper becomes available and stays Off.

The new terminal handling takes effect after the first upgrade. If the
0.1.5 authorization prompt stalls before installing, cancel the update, choose
**Stop and Quit**, and install the signed package. Check the installed version
and protection status before starting again.

Direct installs still require a verifiable rollback release. When ownership is unknown, follow
the explicit direct-adoption instructions below if they apply.

The stdlib installer is `scripts/nightr_install.py`. Its internal API is
`main(["install" | "update" | "check", "--json"])`. `t` vendors its own revision;
check compatibility with that revision before changing the cask or package protocol.
`install --homebrew-only` is the internal option for an explicitly selected
fresh Homebrew installation. It requires a published release manifest before
adding the fixed AgentHangar tap and stops if it cannot verify the matching cask.
`check` creates no persistent state, prompt, install or service registration.
It returns `installed`, `owner`, `version`, `availableVersion` and
`updateAvailable`. Failure returns a JSON `error` and nonzero exit status.
`adopt-homebrew` verifies the approved cask contract, matching AgentHangar cask
and package receipts, and the canonical signed app. The first `nightr update`
for an unrecorded Homebrew install performs these same checks before recording
its owner. `adopt-direct` verifies the package receipt, canonical app and
published release, then obtains a verified rollback artifact. Adoption preserves
an existing package owner.

Before claiming an existing installation or staging an update, Nightr checks
the Caskroom reported by `brew` on `PATH` and both standard Caskrooms under
`/opt/homebrew` and `/usr/local`. Even an incomplete `nightr` entry in another
prefix blocks adoption. Use the Homebrew installation that owns the cask and
resolve any conflicting or unreadable receipts before retrying.

For a manually installed signed package without an ownership record,
`nightr setup --direct-updates` explicitly claims direct update ownership. When
Homebrew is unavailable, this requires both standard Nightr cask receipt
locations to be authoritatively absent. It also asserts that a custom-prefix
Homebrew does not own this copy; Nightr cannot prove absence in an unknown
custom prefix. The app's signatures, root ownership, team, version, package
receipt and rollback artifact still have to verify. A known Homebrew owner,
any Nightr cask receipt, or a failed receipt query blocks the direct claim.
When update cannot establish ownership, it reports the appropriate repair or
explicit setup route.

The authoritative per-user package record is
`~/Library/Application Support/Nightr/installation.json` (schema version 1):
`owner` (`direct` or `homebrew`), `appPath`, `version`, `teamID`, and direct-copy
`artifactSHA256`. Integration opt-in maintained by `t` is separate. Neither
enabling that integration nor uninstalling `t` transfers package ownership.
An update never installs a missing app. Stale user records are checked against
the actual signed installation and package receipt before replacement.

Direct updates fetch the GitHub release manifest over HTTPS and enforce its
exact repository asset URL, version, protocol, architectures and SHA-256. The
DMG is mounted read-only beneath the root-protected `/Volumes` namespace. App
and nested executable identifiers and Developer ID team must match; strict
signature validation and Gatekeeper assessment must pass. The package also
needs a matching Developer ID Installer signature. Apple's fixed system
Installer reads that verified immutable package. Unattended callers without
existing root authorization receive an actionable error.

A per-user lock excludes competing user operations. The signed package creates
stable root-owned machine locks beneath `/Library/Application Support/Nightr`:
`update.lock` uses a whole-file POSIX record lock and `controller.lock` uses
`flock`. The managed updater holds the exclusive update gate, quiesces its
controller while preserving enabled intent, then requires exclusive controller
access. Another user's live controller makes replacement fail. Controller
startup checks the root transaction marker both before and after taking its
shared guards.

After replacement and before controller startup, the installed CLI requests
`--refresh-installed-services` in a dedicated app process. A visible graphical
installation also requests it. The published 0.1.5 updater gives `finish-update`
30 seconds, so the new CLI limits this maintenance attempt to eight seconds.
The new updater allows 90 seconds overall and 28 seconds for maintenance.
The worker and CLI share one monotonic deadline. Before unregistering a
service, the worker checks that enough time remains to confirm exit and
attempt registration. This may defer the login agent on the first update
from 0.1.5. A deferred service keeps its existing registration. A failed
attempt still proceeds to independent controller verification; a timeout
never proves that macOS removed a job or that a new helper is ready.

An enabled but outdated power daemon or login agent needs re-registration.
Maintenance checks the signed payload on disk and holds the exclusive update
and controller locks and the user's private controller lock through service
exit and registration. It checks for a clean controller handoff and an idle,
unblocked signed helper. It requires the exit callback and a fresh
`notRegistered` status before registering again. Each new helper must answer
with the installed build. Missing jobs and pending approvals stay with setup.
If Service Management cannot find the optional login agent (`notFound`),
maintenance skips it and can still refresh the approved power helper. This
also covers `nightr setup --cli-only` with the default login preference.
The agent's private `login-service-build.json` receipt records only a confirmed
new registration. The saved login choice is checked again under the Settings
lock. Disabling login during service exit prevents re-registration.

Explicit setup can ask an Off controller to retire. Only explicit setup can
use existing Terminal authorization to run the signed installer guard's
read-only `uninstall-check-inactive-helper` check. It must find the job unloaded
twice, acquire the power journal lock if present and find no outstanding lease.
A timeout, a running but unreachable helper or an unverified journal blocks
replacement. If legacy recovery is still pending, this repair also requires
the same durable Stop throughout and no outstanding display restoration.
It replaces only the unloaded helper, leaves every controller marker intact
and asks the user to reopen Nightr and choose **Stop and Quit** before retrying
setup. The controller must confirm restoration itself.

Before helper recovery or the first sample, the controller creates a private
`controller.pending` file and commits the restart count to `state.json`.
An unclean restart with protection enabled or restoration pending spends one
attempt, even if that process dies during sampling. An idle Off restart
cannot exhaust the allowance or clear an existing lockout.
After three automatic restarts, the next owner requires a fresh
Start. Neither a delayed Start nor Force can acknowledge a new exhaustion.
The controller removes the file only after power restoration, network and sampling
work, and the final journal write all finish successfully. If the controller
exits during cleanup, a 0.1.5 offline Stop can rewrite the journal but cannot
clear this marker. A normal controller restart and clean shutdown can recover.

For AppKit termination and the login agent’s `SIGTERM`, the app waits for
startup and pending Stop commands, then drains only its own controller. An
observer can exit without stopping a different owner. Logout preserves saved
intent, unlike **Stop and Quit**. A forced exit before the drain completes
leaves the journal dirty; a new boot by itself is not a cleanup receipt.

A failed or timed-out release leaves the shutdown journal dirty and blocks
replacement. A separate `power.pending` file is written before acquisition.
Offline Stop also creates it when it inherits an unresolved restoration from
an older controller. The file survives a 0.1.5 Stop that rewrites the state. A
subsequent controller must confirm the prior restoration before it can acquire
protection or certify a clean handoff.

After an acquisition times out, a successful status check on another
connection cannot rule out a late acquisition. The affected owner rejects
Start, Force and managed resume. Stop saves Off and retires that owner,
including when a separate foreground CLI or headless process owns the
controller. Restoration stays pending for the next owner to verify.

The 0.1.5 controller marked shutdown clean before releasing protection.
Its enabled journal can therefore look clean after an interrupted release.
An offline 0.1.5 Stop also cleared the shutdown flag after a crash. Without
separate restoration evidence, offline preparation and lost-reply recovery
reject both journals. An updated controller must confirm helper restoration
before reporting a successful managed reopen or resuming protection. Stop
remains Off. A failed confirmation leaves recovery pending. The old controller
kept its brightness value only in memory; a replacement cannot reconstruct it.

The controller records the built-in display identity and brightness before
dimming. If automatic brightness changes during that step, it uses the latest
nonzero reading. If the level reaches zero on its own, it leaves it alone.
Switching from Dim to On or Off restores brightness even if the lid stays
closed. Docking can take the panel offline before or after Dim. During a
live hold the controller retries the pending display action on eligible
samples, even without another lid change. It restores only the same panel
and preserves a manual brightness change.

If protection pauses or stops while the dimmed panel is offline, the owner
releases the power lease and awake assertions. After confirming both, it can
wait for just the display. This preserves the original pause and allows
eligible internet checks to continue. Opening the lid lets the owner restore
brightness before a new hold. Stop stays Off. A failed read, identity check,
write, verification or assertion release still requires strict recovery.

Release still requires confirmed restoration. A replacement retries local
recovery even when protection is Off. An outstanding display record blocks
a new acquisition and handoff regardless of helper status. If the helper
already revoked the lease, a fresh status must confirm that it is inactive
and restoration is unblocked. Release waits for any outstanding lease renewal.
If the helper revoked a confirmed hold at a known low charge before the next
sample, both ordinary release and managed retirement check that observation.
A successful renewal can arrive after a newer power reading. It updates the
lease without erasing that reading. A low charge seen before the renewal
began can still matter for sleep, but cannot explain why a legacy helper
later lost the successfully renewed token. A return to external power ends the
current low-charge episode. Its old reading cannot explain a later stale
lease on a legacy helper. If protection continues, a new measurement can
trigger a cutoff under a raised threshold even before the helper receives
the edit. A low charge can also be confirmed during release. External power
observed during cleanup cancels the pending sleep request even if the
controller has already stopped sampling.
Ending local inference can reuse a cached power reading, and a periodic
reading can be delayed while collecting activity. Neither can overrule a
newer low charge. A second Settings edit or a retired helper connection
does not erase the reason the same lease ended. Cancelling a sleep request
still waits for the original restoration result; a failed restoration
blocks handoff.

The helper checks the installed cutoff before accepting a new one. A
rejection can therefore reflect either threshold. The controller records
the low charge before release and uses the result of that release once.
After confirmed restoration, only the latest enabled cutoff applies to the
fresh reading. For example, lowering the cutoff from 10% to 9% can still
trigger release at 9%, but sleep then requires a fresh reading below 9%.

The controller checks for a desktop Save before the first hold and before
authorizing sleep, even if the Settings notification has not arrived. A private
receipt next to the resolved configuration records the desktop settings and
their identifier. A subsequent CLI edit can replace the shared defaults
without replacing this live policy. Passwords remain in Keychain.
Stop, battery opt-out or a confirmed
return to external power cancels pending sleep. An unreadable power source
pauses protection without erasing an earlier low reading. Sleep still requires
a fresh measurement on battery after restoration. Ending Force restores the prior mode,
but does not cancel a low-battery decision for the hold that just ended.
On external power, a new hold waits for any
release in progress. It records its own restoration obligation before
acquisition, even when the controller is also cancelling network work.

The signed compiled installer guard is included in the package's Scripts and
installed in the root-owned privileged-tools directory. Before any payload
write, it publishes a durable pending root marker. Managed transactions bind
the marker to the kernel's update-lock owner PID, UID, process birth and boot
UUID, plus that user's private bounded request, exact package path and random
transaction UUID. The guard rechecks ownership and controller exclusion after
marker publication. Manual package installation uses the same marker barrier,
so ending preinstall does not reopen controller startup during payload writes.
Unrelated entries at the package's public command path are rejected.

Preinstall and postinstall must use the same root-owned extracted Scripts guard
vnode and directory. Verify this continuity with the actual signed packages.
Each stage must also
come through the pinned Apple PackageKit service. A mismatch fails closed and
retains the marker. Verify the complete signed install and upgrade flow in an
authorized disposable macOS environment before public release.

Direct updates retain the prior checksummed DMG for rollback. Automatic
rollback is allowed only after the root guard has recorded verified completion
of the new payload. A pending operation may still be running in PackageKit
after its client fails or times out, so it cannot start a second installation
or clear the marker. Such an interrupted or orphaned transaction requires a
reboot before repair. After reboot, reinstalling the recorded original or new
signed package preserves the marker and root generation, binds the new trusted
Scripts invocation, and clears the barrier only after verified completion.
A complete signed app with its matching receipt can also be verified by the
fixed guard's explicit repair operation after reboot. Recorded original and
new versions remain available even if a rollback attempt failed.

Configuration, Keychain entries and runtime state remain in place. All fallible
cache and ownership-record work completes before the managed guard finishes
and locks are released. Only then may `package finish-update` resume the prior
owned intent, subject to a fresh durable Stop check. A resume failure reports
the committed version and never rolls back an already resumed controller.
Apple's Installer and receipts are not an atomic filesystem swap.

If preparation fails before an installer runs, the coordinator checks the
original signatures, package receipt, owner and absence of a transaction marker
again under the update lock. A missing shutdown reply also requires proof that
the previous owner released its lock and wrote a valid clean journal. An
offline controller with no journal can be updated, but missing state cannot
prove recovery after a lost reply. Dirty or malformed state blocks managed
preparation and restoration. Offline Stop can revoke intent without certifying
cleanup. The update still fails; only a verified original may resume after
unlock. A retiring controller retains ownership until cancelled network workers,
the last periodic sample and its background activity probes return. If it
retires before answering Stop, the client retries against the current owner.
For a 0.1.5 client that cannot retry, the retiring app finishes reading the
accepted frame and delivers Stop to the replacement or takes the offline
lock. It confirms Off only after a successful write. The replacement accepts Stop while taking its first sample,
before it can acquire protection or report readiness. A foreground owner
also records Ctrl-C or termination during that sample before it can resume
saved protection or start network recovery. The readiness wait
allows 15 seconds for launch, helper status and sampling.

Before launching or reconnecting, Start and Force clients capture the last
Stop, ownership reset and crash-limit identifiers from the private runtime
directory. A request made before a new reset or crash limit cannot acknowledge it, even
after a controller replacement. The private `ownership.json` record retains
the observation and whether it needs acknowledgement even if an offline
0.1.5 Stop rewrites `state.json`. The new owner promotes a 0.1.5 ownership
pause to a durable observation before Stop can replace the pause. A failed
acquisition advances the consent identifier even if a later sample still
reports the previous helper token. Only a fresh Start can acknowledge the reset.
The recovery message and menu action remain until the controller confirms a
new hold, including for resets first observed in a sample or by another owner.
Enabled managed startup and confirmation check that registration is enabled
before and after a fresh signed helper call. A cached sample or a previously
confirmed lease cannot establish readiness. If an ordinary login controller
sampled the helper before approval, a successful managed check updates the
idle cache. The controller checks registration and power again before using
that result. A newer failure, ownership reset or Stop takes precedence.
A failed check on a live owner retires its hold. A paused or stopped owner
must finish any outstanding restoration before confirming the handoff.
When managed resume fails because setup is unavailable, the owner records
the required Start generation in `update-resume-refused.json`. A repeated
`finish-update` cannot turn this refusal into success just because the
helper was approved. This also applies when login wins the race to start
the controller after installation. Ordinary status checks are read-only.
Force reports that Start is required, even if Stop has since turned protection
Off. Exhausting the crash restart allowance also requires an explicit Start,
including after Stop and a clean replacement. Stop commits its new identifier
and the Off state together. This identifier takes precedence if the process exits before
updating `stop.json`. When no journal exists, offline Stop writes only
`stop.json`, which cannot prove clean shutdown. A delayed request with an
older identifier is rejected; a fresh Start can enable protection again.
An older stopped journal is identified by its file identity and change time
before the new owner replaces it. Reopen older clients that cannot send a
Start observation. They can still request Stop. In the opposite direction,
Start, Force, tagged Settings saves, setup’s Off-only retirement request
and managed confirmation use a guarded
request version that a surviving 0.1.5 controller rejects before dispatch.
The client does not retry with weaker checks. Status and Stop keep their
original wire format. A 0.1.5 Settings window
cannot identify its Save to the new controller. Reopen the updated app and
save again to apply those preferences to the current run. The controller
rejects superseded saves and ignores deliveries already consumed at Start
so they cannot replace newer defaults or explicit command-line options.
CLI, foreground and MCP Start requests identify the configuration file used
by the client. The controller reads its own saved settings at dispatch and
rejects a different configuration source, even if the current values match.
This avoids accepting the wrong battery policy when two clients share one
runtime directory but use different `XDG_CONFIG_HOME` directories.
An unreadable private Settings receipt blocks startup or a new Save. The
diagnostic identifies the `.nightr-battery` suffix and required permissions
without sending the private path to the caller. See [CLI recovery](cli.md).

The retiring controller records sleep and wake notifications through the
end of handoff without starting protection or another network check.
Desktop and foreground owners register for notifications before their first
machine sample. A sleep received during startup takes precedence over an
earlier display reading and gates both protection and network checks.
Sleep also cancels agent and local runtime probes and discards cached activity.
Power and display sampling continues so a replacement can recognize a missed
wake. New probes wait for the previous workers to finish and the wake gate to clear.
The private `wake.pending` marker preserves this restriction even if a 0.1.5
offline Stop replaces the journal. A fresh Start can enable the saved intent
while the display is dark, but must still wait for normal wake.
An explicit Force request also waits for wake. It temporarily overrides Off
or a login opt-out without replacing that saved intent. Ending Force or
replacing the controller restores any outstanding automatic pause. Inactivity
still requires normal wake or Start. A normal wake notification during startup
counts even if the previous owner missed the sleep notification. An awake
display alone cannot clear inactivity. Stop cancels Force and leaves protection Off.

An internet check must succeed while awake to end an outage. Local inference
can temporarily keep the Mac awake while offline. If it ends or the controller
is replaced, the network pause still applies, even during a new grace period.
With both checks and `--require 1`, observed agent activity can independently
satisfy the policy; a pending activity check cannot. If the saved settings
disable internet checks, the replacement drops only the obsolete network pause.

If a replacement missed the normal wake notification, an active, awake
display on its initial or subsequent periodic sample can reconcile a saved
sleep pause. A dark or unknown display provides no such evidence. The live
owner still waits for a normal wake notification after a new sleep event;
wake does not override Stop or a hard safety pause.

Homebrew uses only the reviewed PKG-only cask template. The exact qualified
cask, version, URL, checksum and absence of extra hooks are checked before the
same resolved Homebrew executable runs with automatic updating and API
installation disabled. Homebrew's qualified install applies its normal cask
trust rules. The audit checks the local cask source before execution;
concurrent changes by the account managing Homebrew or its tap are outside the
guarantee. The guided Homebrew choice and updates for Homebrew-owned copies
stop if the contract is unavailable or has changed. The signed direct package is
a separate installation choice.

Running `brew upgrade` directly bypasses Nightr's controller handoff. A
`liveController` refusal in the package's preinstall log means the controller
lock was held. Use `nightr update` for a coordinated upgrade. Stop turns off
protection but does not by itself ensure the controller process has exited.
Do not add lifecycle hooks to this cask without first migrating the exact
template checks in both installed Nightr versions and `t`.

Nightr releases its update gate while Homebrew invokes the guarded package.
On every exit it reacquires the gate and requires an absent marker, valid
actual app/guard/nested signatures, matching package receipt and real Homebrew
receipt before updating ownership metadata or resuming. Only the requested
version or a verified return to the original version is eligible. An unexpected
third version leaves ownership unchanged and protection stopped. Homebrew owns its
rollback policy. Python never rolls back its payload or clears another
transaction's marker. A Homebrew failure remains a failure even when the
original valid version can safely resume. After a timeout or interruption the
coordinator leaves protection stopped and the ownership record untouched:
matching receipts alone cannot rule out an installer still in flight.

## Repair and removal

`nightr reinstall` uses the installed version’s published manifest. Direct
copies can reuse the matching verified cached image. For a Homebrew copy,
Nightr checks the installed recipe, tap, checksum and receipt, then uses
`brew fetch` and the same signed PackageKit transaction as direct repair.
`brew reinstall` can remove the old receipt first and can follow a newer tap.
Repair instead requires unchanged Homebrew receipts and a newer PackageKit
installation timestamp. A matching version string alone cannot prove success.
Only verified recovery, rollback or a completed replacement can resume the
saved intent.

Repair and removal both refuse a stale account record. If only the recorded
version is older, `nightr setup --direct-updates` can refresh a signed direct
installation. A matching Homebrew receipt can be reconciled with `nightr
update`, which may also install a newer release. Neither maintenance command
transfers ownership. Both check `sudo -v` followed by `sudo -n -v` before
controller shutdown. This detects a policy that immediately expires approval.
Each subsequent privileged step still requires noninteractive authorization.

`nightr uninstall` verifies the signed installation, pins the owner and app
identity and requests confirmation before authorization. It records Stop,
requires a clean controller shutdown, closes the installed app and checks for
other users’ processes. The coordinator holds identified whole-file write
locks on `update.lock` and `controller.lock`. On Darwin the latter excludes a
controller’s shared `flock`. The signed guard binds a short-lived service
authorization to the boot, process, payload and both claims. The installed
app checks that authorization before removing login services and then the
helper. A loaded helper must confirm inactivity and restoration over signed
XPC. An absent helper requires independent launchd and power journal checks.
Those checks prove inactivity only. If Service Management reports `notFound`,
the guard can confirm the exact item is inactive or absent using macOS’s
read-only background-item inventory. Removal requires a recognized result
covering the requesting user and system scopes. The guard checks again before
moving the app. An enabled, pending or uncertain Nightr registration that
macOS reports for another account blocks removal; the requesting account
cannot clear it. The inventory has no record count or completeness marker,
so Nightr cannot independently confirm that macOS reported every account.
A disabled record left after unregistration, or a record that only tracks
Nightr's background activity, does not by itself block removal. Uninstall
still requires the normal unregister confirmation for enabled or pending
services and when the inventory cannot confirm a specific service is inactive
or absent. An enabled or pending registration still in the inventory after
that confirmation blocks removal. A permission error alone cannot authorize
deletion. If macOS cannot provide a recognized inventory or confirm cleanup,
the package stays installed and protection stays Off. If retrying still fails,
report the error and the macOS version.

An offline Stop preserves any outstanding power restoration, including an
ambiguous 0.1.5 shutdown. If a live owner cannot verify restoration during
Stop or preparation, or Nightr cannot confirm a clean shutdown, removal
stops before unregistering services. Open Nightr and leave protection Off.
If needed, run `nightr setup` to approve the helper. Once Nightr confirms
restoration, retry `nightr uninstall` and confirm the owner and version again.

The guard checks both claims again after publishing the removal marker.
Only an authorized transaction can move the confirmed app into protected
staging and finish deletion. It verifies the staged identity and signature,
removes only an owned command link in a protected prefix, forgets the matching
PackageKit receipt and removes itself. Machine lock files remain in place for
waiting installers. Preferences, Keychain credentials and Stop are retained.
After payload removal Nightr clears its user package record and asks Homebrew
to remove the matching receipt with autoremove disabled. If this last step
fails, follow the displayed instructions for the remaining Homebrew record.

### Interrupted removal

Keep the version and owner shown in Terminal. Never delete a marker, lock,
ownership file or cask receipt by hand.

1. If removal stopped after staging and the signed guard remains, run
   `sudo /Library/PrivilegedHelperTools/ai.nightr.installguard uninstall`.
   The guard can finish an authorized system removal. If it instead reports a
   rollback with the original app intact, run `nightr uninstall` again and
   confirm. Stop on any other refusal.
   An interruption before staging requires fresh inventory confirmation of
   all services. If macOS cannot confirm that state, removal stops; run
   `nightr uninstall` to confirm the package and check the services again.
2. If the app and guard are gone, the original account's ownership record
   and Homebrew receipt can still block a fresh install. The guard cannot
   remove those as root. To finish cleanup, temporarily restore the installed
   command from the **same version** of the [signed release](https://github.com/agenthangar/nightr/releases).
   Check the DMG's SHA-256 against that release's `nightr-release.json`, mount
   it read-only and use its actual mount path below. The command-line installer
   keeps the app closed, preserves Stop and can retire a final completion
   receipt. The PKG restores the files without transferring cask ownership.

   ```sh
   sudo /usr/sbin/installer -pkg "/Volumes/Nightr/Nightr.pkg" -target /
   ```

3. From the **original macOS account**, with the original Homebrew on `PATH`
   for a cask install, run `/usr/local/bin/nightr uninstall` without `sudo`.
   Confirm only if the version and owner match the interrupted removal. This
   fresh confirmation rechecks the signed installation and receipts, records
   Stop and performs the user-side cleanup. If the receipts disagree, stop
   and resolve ownership with the package owner. After success, a fresh
   installation can proceed normally.

## Privileged power protocol

The helper exports fixed operations for versioned acquisition with an optional
reset acknowledgement, renew, release and read-only status. It rejects the old
acquisition selector. A new client never falls back to that selector. Renew may apply a
validated battery threshold to an existing lease. No operation accepts
executable paths, shell text, environment variables,
file paths or arbitrary power keys. The root helper invokes only fixed
`/usr/bin/pmset -g` and `/usr/bin/pmset -a disablesleep 0|1` operations with a
five-second execution bound and capped output. The controller and helper
use the same IOPowerSources reader. With battery protection enabled, missing
or conflicting source data blocks acquisition and ends an existing lease.
A desktop without a battery needs affirmative external power evidence.
The helper records a sensor failure as a battery revocation for that lease;
it does not require Start when safe readings return.

Every new lease requires a successful `pmset -g`, complete output
through EOF (16 KiB maximum) and a valid live report with system, display
and disk sleep timers. On a busy Mac the [list of assertion holders](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L1217-L1425)
can fill a [255-byte C buffer](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L271).
Only that annotation may lose its closing parenthesis at exactly 254 bytes,
including the leading space. The [graphics suffix](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L1165-L1174)
is printed separately. The report must be valid UTF-8 with one exception:
when `SleepDisabled` is explicit, the final byte(s) at that same boundary
may be a valid prefix of a split UTF-8 character in a process name. Check
the complete report and every other byte before using the explicit value.

On a Mac that has never set `disablesleep`, `pmset -g` can omit `SleepDisabled`
or the entire system-wide section. Only the preflight for a new lease can
interpret this as zero. It requires valid UTF-8 throughout and a nonempty `IOPMrootDomain`
snapshot in which the property is absent or Boolean false. A true, unreadable
or unexpected value blocks acquisition. An explicit one remains a preexisting
hold. After any attempted mutation, missing text never proves a hold, a reset
or successful restoration. The helper verifies explicit one on acquisition
and explicit zero on restoration.

Apple's [pmset printer](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L1184-L1213)
prints global settings conditionally. [IOKit can return no dictionary](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/pwr_mgt.subproj/IOPMEnergyPrefs.c#L1604-L1621)
when no custom settings exist and [defines the three basic timers as always available](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/pwr_mgt.subproj/IOPMEnergyPrefs.c#L1142-L1154).
[The power daemon](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmconfigd/PMSettings.m#L1330-L1347)
defaults a missing key to false. The [root domain](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOPMrootDomain.cpp)
initializes sleep disabling to false and publishes the applied Boolean.

Both XPC directions require Apple's signing anchor, the actual configured
Developer ID team, and the exact app/controller/helper signing identifier.
Unsigned or missing-team builds fail closed. App and controller identifiers are
`ai.nightr.app` and `ai.nightr.controller`; the service and helper identifier is
`ai.nightr.powerhelper`. The helper verifies its own signature and canonical
root-owned bundle contents. The shared `/Applications` directory is normally
admin-writable; ServiceManagement's signed embedded-daemon validation and explicit
OS authorization form that namespace boundary. Nightr never elevates an
executable selected from it through sudo.

Each signed build has one `nightr-v2-` generation with a random UUID suffix.
It is compiled into the app, controller and helper, recorded in the app’s
`NightrServiceBuild` and passed by both launch plists as `NIGHTR_SERVICE_BUILD`.
Release verification checks both app copies and both architectures. The daemon
reports the running binary and launch registration generations separately.
Clients require both to match before reporting Ready. The daemon checks again
on the serial acquisition queue, including after an intervening replacement.
An old signed idle reply can establish restoration, never permission to acquire.
An explicit `busy` rejection occurs before a new lease is created. It leaves
the other account’s hold alone. A missing reply still requires recovery.

One root-held global lock covers all users. A lease binds the authenticated XPC
UID, connection and random generation. A separate one-second helper timer
expires the lease after 30 seconds using `mach_continuous_time`, including time
spent suspended. Battery cutoff, disconnect and release restore the held change.
Launchd restarts a crashed helper. During startup, the helper keeps the same
engine and global lock across transient recovery failures. It waits for
recovery to finish before accepting XPC connections.
The journal directory is fixed at `/var/db/ai.nightr.powerhelper`, root-owned
0700; its 0600 regular file is accessed relative to a verified descriptor with
no symlink following. Pending original-zero state is atomically persisted and
fsynced before mutation. If that first save fails, the helper checks whether
its own pending record became visible. It marks that generation `restored`
or removes it, without touching power or consuming an earlier acknowledgement.
An unreadable or mismatched record blocks acquisition.

Once a power change has been attempted, the helper must verify restoration
even if the change reported an error. Active state follows verified
acquisition. Before its own restoration the helper tries to mark the lease
pending again. After confirming zero, it records `restored` before removing
the journal. A replacement helper can only clean up that record.

If storage fails after an external reset, verified restoration or aborted
initial save, the running helper remembers what happened and retries only
the storage work. Acquisition stays blocked until cleanup succeeds. If the
helper dies before it can persist **any** such evidence or safely remove the
record, a replacement has only the earlier record to go on. It cannot tell
whether a subsequent hold belongs to another utility.

`disablesleep` is a global OS setting with no kernel ownership token. Nightr
requires an **exclusive writer agreement**: other power utilities must not write
it while Nightr holds it. Nightr refuses a preexisting value of one. An observed
external reset to zero during acquisition verification or an active lease
ends that attempt. Nightr never rearms automatically after a reset.
Until disconnect, a client can obtain a recorded battery or reset reason for
its exact lease. A confirmed battery cutoff can recover on AC. Expiry, a
transient power-read failure or helper replacement can leave just a stale
token. Inactive, unblocked status confirms cleanup but cannot explain the
lost token. Without applicable battery evidence, Nightr requires Start even
if cleanup succeeded. Older helpers may have no separate reset record.
For an external reset, the helper attempts two independent writes: a
`resetPending` lease record with the owner's UID and observation ID, and a
private `reset-<uid>.json` with that same ID. Either record tells a replacement
to leave power alone. The helper only removes the lease record once the
per-user write succeeds. Only that user's status returns the observation.
It survives controller and helper restarts and, once cleanup completes, does
not block a different user. A fresh Start must acknowledge the current
observation; only a successful acquisition consumes it. A 0.1.5 helper
rejects `restored` and `resetPending` without changing power, but does not
recognize the per-user file alone.
An external write of the same value is unknowable, so Nightr does not claim
strict OS ownership or interference-free coexistence with other writers. Its
safe original-zero restoration is conditional on that agreement.

## Release manifest and signing

Tags are independently patch-versioned, beginning with `v0.1.0`. Each release
publishes exactly the universal DMG and `nightr-release.json`:

```json
{
  "schemaVersion": 1,
  "version": "0.1.0",
  "platform": "macos",
  "minVersion": "13.0",
  "architectures": ["arm64", "x86_64"],
  "teamID": "ACTUALTEAM",
  "bundleID": "ai.nightr.app",
  "controllerID": "ai.nightr.controller",
  "helperID": "ai.nightr.powerhelper",
  "protocolVersion": 1,
  "asset": {
    "name": "Nightr-0.1.0-universal.dmg",
    "url": "https://github.com/agenthangar/nightr/releases/download/v0.1.0/Nightr-0.1.0-universal.dmg",
    "sha256": "ACTUAL_ARTIFACT_SHA256",
    "size": 123
  }
}
```

The example placeholders are not a usable manifest or an available release.
The GitHub HTTPS release is the acquisition authority; a bare detached signature
without a separately pinned trust root would add no authenticity and is omitted.
Apple Developer ID/notary validation is independently required for execution.

The manual **Signed macOS candidate** workflow is candidate-only: it has no
publication step or contents-write permission. Dispatch `release.yml` on `main`
with a stable patch `version` (for example `0.1.0`). It checks out the exact
dispatch SHA, uses the hosted `macos-15` image with Xcode 26.2 explicitly selected,
and prints the Xcode/Swift versions. A stable tag is not required for a candidate.
The `release` environment requires genuine Developer ID Application **and
Installer** certificates. Configuration names are `NIGHTR_TEAM_ID`,
`NIGHTR_APPLICATION_IDENTITY`, `NIGHTR_INSTALLER_IDENTITY`,
`NIGHTR_SIGNING_CERTIFICATE_P12`, `NIGHTR_SIGNING_CERTIFICATE_PASSWORD`,
`NIGHTR_NOTARY_KEY_P8`, `NIGHTR_NOTARY_KEY_ID`, and `NIGHTR_NOTARY_ISSUER_ID`.
The exported P12 must contain both signing identities and their private keys.
Credentials stay in the existing ephemeral workflow keychain and are removed
before installer acceptance; cleanup runs on failure too. Do not run signing
or acceptance on a contributor's Mac.

Signing uses hardened runtime and secure timestamps; the app, package and DMG
are notarized and stapled. Every notarization must return `Accepted` and a
submission ID. Failures retain bounded compiler/signing diagnostics and attempt
to fetch the notary log. `scripts/verify_release.py` verifies the actual mounted
artifact, signatures, package, architecture slices, bundled runtimes and tickets
without installing, launching UI, changing power or touching credentials.

After safe unit/coverage and Swift checks and the signed build, the candidate
workflow runs `scripts/check_installer.py --disposable-github-runner` against the
actual DMG. The script also requires GitHub-hosted macOS runner markers and
refuses existing Nightr apps, command links, guards, root state or package
receipts; it never removes them. It verifies the DMG read-only, mounts it
read-only, installs its signed PKG through Apple's noninteractive Installer,
and verifies the expected team/version, app and guard signatures, matching
receipt, root-owned canonical command link, payload ownership, exact root lock
modes and absent transaction marker. It repeats installation of the **same
package** and repeats those checks. Both passes are required to establish the
PackageKit Scripts-guard vnode continuity assumption for these paths. A failed
guard remains fail-closed; the script never clears a pending marker.

The same disposable runner then drives the signed `nightr uninstall` in a
pseudo-terminal. Only a fresh nonroot account with passwordless runner sudo is
eligible. The fixture verifies the app, guard and PackageKit receipt are gone,
records whether a writable prefix retained its command link, and installs
the same mounted package again. Both the saved preferences and the durable
Stop must survive. The machine lock inodes must match across all phases.
`guardedUninstall`, `installAfterRemoval`, `retainedPreferences`, `retainedStop`
and `retainedMachineLocks` are required when acquiring new signed candidates.
This does not exercise `nightr reinstall` against an unpublished release.

Fresh GitHub-hosted macOS 26 and 27 runners repeat this lifecycle on the same
signed DMG, with no access to the signing environment. Each job checks its
download against the candidate manifest and original acceptance receipt and
retains the macOS version, artifact ID, DMG digest and its own installer report.

Installed CLI `--version`/`--help` and the native bundled Python's isolated SSL
import run with temporary HOME/XDG paths. On a fresh installation of the current
candidate, `nightr setup --check` must exit 1 with the helper setup guidance.
The command checks registration before contacting the helper. Read-only checks
verify that the helper and login agent remain unloaded and the app stays closed.
The `setupCheckWithoutHelper` receipt covers the missing-helper case. Checking
an authorized helper and the separate version-changing upgrade are outside this job.

### Release checks

Run the following checks on the release revision before publishing.

1. Require the PR checks, Python coverage, native tests and preview regressions.
   Keep native presentation checks on the designated preview runner; signed
   builds repeat the headless tests.
   [Desktop checks](../scripts/check_desktop_tests.py) require explicit passes for
   battery cutoff and restoration ordering, cancellation, AC recovery, wake,
   setup choices, Location requests, delayed or denied responses, update
   authorization, verified rollback and controller handoff. Run the
   [terminal checks](../scripts/check_terminal.py) with a synthetic prompt
   after building `nightr-native`. On macOS these also drive the installer's
   native package commands across processes, using a private journal and a
   headless companion with simulated system operations. They do not install
   anything.
   Review helper and login registration, saved intent and restart recovery against
   the prior release. The registration, cold launch, boot identity and journal
   tests exercise these contracts without changing system services or rebooting.
2. Verify the notarized universal DMG, signed app and package, clean installation,
    same-package reinstall, guarded removal and installation after removal on
    the disposable macOS 15, 26 and 27 runners. Require the newer runners'
    provenance to identify the same candidate artifact and DMG digest.
3. Verify a version-changing managed upgrade from the prior public release on a
   fresh runner. Check the source revision and DMG SHA-256 against the candidate.
   The installed baseline supplies the coordinator. To exercise a changed updater,
   also test a signed baseline containing that code against a newer signed build.
   Record the version pair and coordinator revision for each run. A deferred
   `finish-update` proves scheduling only. Enable `verify_handoff` on the
   disposable Mac to exercise the signed restart, Stop and visible launch.
   Check enabled resume with the synthetic helper and headless handoff tests.
4. Publish the verified DMG and manifest together at the exact tested commit.
   Verify the public downloads and update the cask with the same version and digest.

For current candidates, the verifier checks Location purpose strings and the effective
app entitlement in the mounted DMG and expanded PKG. The installer receipt records
`locationSigning` and `locationPrompt` separately. A live prompt observation is an
[optional diagnostic](desktop-integrations.md#verify-a-location-fix). Leave it
marked untested unless the actual dialog was observed.
Historical upgrade and rollback baselines retain their original signing requirements.

The always-run artifact step retains only `dist`'s DMG, generated manifest/cask
and `installer-acceptance.json`, named with version, dispatch SHA and run ID, for
14 days. An initialized report records `not_started` if build or earlier checks
fail; acceptance records each pass independently and a bounded error on failure.
Review both the report and the job logs. A manifest/cask in this artifact is a
candidate template: its future release URL is not evidence of a published asset.
The signing workflow has read-only repository access. Publish separately after
reviewing the candidate and upgrade receipts.

### Optional physical battery diagnostics

The default workflow skips lab registration and physical sleep testing.
To investigate actual cutoff, sleep, wake and recovery, explicitly select
`run_battery_lab` with an [enrolled fixture](battery-lab.md). Only that
diagnostic run requires lab registration and its own hardware receipt.

### Disposable managed-upgrade acceptance

The separate manual **Signed managed upgrade acceptance** workflow
(`upgrade-acceptance.yml`) takes a successful main signing run as `final_run_id`.
For release verification, set `baseline_run_id` to `published`, enter the previous
and new patch versions, and enable `desktop` and `verify_handoff`. The runner downloads the previous
release by versioned public URL, checks both assets against GitHub's sizes and
digests, and checks the manifest and signing team before installation.

The upgrade runs the updater from the **baseline**. To test an updater change,
also run the upgrade with two retained builds of the corrected source, using
different patch versions. Record the results separately: the published
baseline tests the transition into the change, and the retained baseline
tests an upgrade driven by the new updater.

For two retained builds, supply a successful signing run ID as `baseline_run_id`.
Both retained candidates must come from the **same source SHA**. In either mode
the final candidate's source must be an
ancestor of the acceptance workflow's exact checked-out main commit. This permits
new acceptance tooling to validate older retained products without changing the
notarization checkpoint workflow's stricter same-SHA recovery rule. Keep main
fixed while any pending checkpoint still requires that rule.

Configure the public repository variable `NIGHTR_TEAM_ID` independently of the
candidate files; this job has no release environment or signing secrets. The
fetch step alone receives a read-only GitHub token. It verifies the fixed
repository/workflow, successful manual main runs, exact artifact names and run
ownership, bounded downloads, four flat regular-file ZIP entries, passing fresh
and reinstall reports, manifest identity/team and actual DMG hashes. Downloaded
casks are never executed. The final candidate is a retained artifact until publication.

On a fresh GitHub-hosted `macos-15` runner, `check_upgrade.py` runs under the
real nonroot UID/HOME and PTY. After installing the signed baseline it holds
a synthetic shared controller lock and tries the candidate PKG directly. The
`unmanagedUpgrade` result requires a new `preinstall` refusal specifically for
`liveController`, an unchanged signed baseline and receipt, and no pending
marker. This tests the package boundary used by a PKG-only cask; it does not
run Homebrew or establish the cause of a particular historical failure.

After releasing that lock, the harness performs explicit verified direct
adoption and a real managed version upgrade, and checks the resulting signed payload,
receipt, root marker, private request, owner/cache records and locks. With
`verify_handoff` off, the check stops before running `finish-update`.

The separate handoff option requires desktop staging. It runs the baseline
coordinator’s deferred `finish-update` after releasing the package locks.
The signed controller starts Off with login disabled. On this fresh account
the helper is absent: Start must pause at setup without a hold, then a live
Stop must survive retirement and restart with the same Stop identifier. The
check verifies the socket owner, process arguments, lock exclusion and running
code signatures against the verified installation. A separate argument-free
Launch Services open must present an on-screen window in the signed menu app
without replacing the controller. The observer records no screen contents.
The check holds the shared registration gate until both processes retire
and confirms the helper and login services remain unloaded.

This launch is initiated by the harness. It does not exercise the entire
Settings updater, public HTTPS acquisition of the new build, an enabled hold
with an approved helper, or rollback and reboot. Service authorization is
outside this workflow. See [desktop checks](desktop-integrations.md) for
the synthetic coverage and the separate runtime observations.

The workflow always retains **only** `candidate-provenance.json` and
`upgrade-acceptance.json`, named with acceptance SHA/run ID, for 14 days. Provenance
records candidate source SHA separately from workflow SHA, authenticated run and
artifact IDs, archive/manifest/DMG hashes, available GitHub artifact digests and
the precise input acceptance results. A fetch failure leaves upgrade acceptance
`not_started`; a passing report is limited acceptance, not release approval.

### Resuming slow notarization

Candidate builds retain a separate `nightr-checkpoint-VERSION-SHA-RUN_ID`
Actions artifact on normal failure or timeout. Its explicit file allowlist is
`checkpoint.json`, the exact submitted `Nightr.zip`, the signed universal
`ai.nightr.installguard`, and (once constructed) the exact submitted `Nightr.pkg`
and `submitted.dmg`, plus bounded Apple logs. No source, build cache, credentials,
keychain, HOME or environment dump is retained. Submitted bytes and hashes stay
unchanged; stapling modifies separate working copies. Checkpoints are recovery
inputs, **not verified installable releases**. Abrupt runner loss before the
always-run upload may still lose them.

Submission and waiting are separate. The build atomically records each returned
Apple submission ID before waiting up to 25 minutes. A timeout or `In Progress`
result leaves that submission pending and retains its signed product; it does
not reject it or authorize another submission. `Invalid`/`Rejected` is a failed
notarization with its bounded log. An upload that fails before returning an ID
is recorded as `submission_unknown`; reconcile Apple history before proceeding.
The tool never automatically resubmits an unknown or pending submission.

To resume, dispatch **Signed macOS candidate** (`release.yml`) on `main`, with
the same `version` and `resume_run_id` set to the completed run that uploaded the
checkpoint. Leave `resume_run_id` blank only to start a new build. The workflow
checks the GitHub repository, known workflow identity, main-dispatch event, exact
source SHA, run ID and artifact name before accepting those inputs. The selected
run must be complete, and **its source SHA must equal the new dispatch SHA**:
main must remain at that commit for this initial recovery path. An older
pre-checkpoint run has no recoverable product merely because Apple has its ID.

The trusted checked-out tooling validates the bounded checkpoint, every product
size/hash, safe app ZIP paths/symlinks, actual signing team, bundle/package
version and universal executable slices. It executes no artifact code during
credential import or recovery. It waits on the original app/package/DMG IDs,
requires Apple's `Accepted` result, checks available notary-log artifact binding,
and staples/verifies working copies before continuing. Installer acceptance
still runs only after signing-state cleanup. Candidate-only publication and all
remaining release-acceptance requirements remain in force.

`packaging/runtime-lock.json` pins python-build-standalone release 20261110,
CPython 3.13.18, both architecture URLs and SHA-256 digests verified from that
upstream release. The build bundles and signs all runtime Mach-O files. Release
construction fails when signing or notarization configuration is absent. No
release is published until all acceptance checks pass; local unsigned builds
are not evidence of signed-release readiness.
