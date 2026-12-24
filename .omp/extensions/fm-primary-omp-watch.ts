// Firstmate primary watcher bridge for omp (Oh My Pi).
//
// A port of .pi/extensions/fm-primary-pi-watch.ts for the omp fork. The arm,
// successor, retry, and replacement-handoff logic follows the Pi contract;
// the omp-specific differences are stated once here:
//   - omp auto-discovers this file from <cwd>/.omp/extensions with no trust
//     gate, so an omp primary or secondmate started inside its home loads it
//     without -e (naming it both ways loads it twice - verified, omp 18.1.11).
//   - pi.sendUserMessage returns synchronously (no promise) in omp, so "Pi
//     accepted the follow-up" collapses to "the call returned"; consumption is
//     still tracked at before_agent_start / message_start exactly as on Pi.
//   - omp reports no session_shutdown reason, so EVERY shutdown with a pending
//     actionable close persists the replacement handoff and the next owning
//     session_start, in this process or a later one, or an explicit repair in
//     the same process, replays it.
//     Replaying a wake main has already drained is harmless (the queue is
//     durable and the drain is idempotent); losing one across /new is not.
//   - Replacement shutdown retires the established predecessor arm before the
//     successor arms; unlike Pi, it is not retained until a distinct active
//     successor generation commits its own arm, so omp keeps the plain
//     teardown-and-rearm replacement shape.
//   - Continuity is also self-healing while idle: one unref'd reconcile tick
//     (FM_OMP_WATCH_RECONCILE_SECS, default 60) runs the ordinary delivery
//     path for an actionable wake a dead-but-unclosed arm left undelivered;
//     otherwise, while the live generation owns the lock, no restoration is
//     in flight, no live child or retry is owned, and no away/quiet daemon
//     owns supervision, it asks bin/fm-watcher-beat-check.sh whether
//     supervision is needed and the beacon is stale, and starts one ordinary
//     arm only on its alarm exit.
//   - Delivery is bounded so a persistent or rotating set of alerts cannot take
//     a supervisor turn per watcher cycle: a per-event count inside a rolling
//     window (FM_OMP_WAKE_FOLLOWUP_CEILING, default 6) and a global count of
//     deliveries of any event inside its own rolling window
//     (FM_OMP_WAKE_GLOBAL_CEILING, default 12 per 6h) each emit one plain
//     ceiling notice and then suppress delivery, so interleaved events cannot
//     reset each other and a bounded session resumes automatically once the
//     window rolls. A replayed replacement-handoff batch is coalesced into one
//     session-start summary. Every suppressed row stays durable in the wake
//     queue for bin/fm-wake-drain.sh, and a captain turn clears both bounds.
//   - Each delivery journals its close-to-delivery wait as a `delivered` event
//     in the handoff journal, so bin/fm-handoff-latency.sh can report a flood.
//   - On session_start a recorded lock owner the shared
//     fm_session_lock_pid_blocks_reclaim verdict proves stale is reclaimed
//     through bin/fm-lock.sh before arming, so a resumed process re-arms with
//     no model turn; a live or unreadable owner is left untouched.
//   - An arm child whose process is gone but whose close has not fired is an
//     empty slot at every single-flight gate, and is retired so its late close
//     cannot deliver a stale wake.
//   - The Pi supervision branch is out of scope for omp: every actionable wake
//     is delivered to main, so no branch offer is made and no calm presentation
//     hooks exist.
//   - The arming tool is fm_watch_arm_omp and its human fallback
//     /fm-watch-arm-omp; the loaded-build marker is state/.omp-watch-extension-loaded.
//   - Supervision host: a home opted in with config/supervision-host
//     (docs/configuration.md "Supervision host" owns the gate, which
//     bin/fm-supervision-engine-lib.sh enabled answers; config/supervision-host-off opts out) spawns
//     bin/fm-supervision-host.sh park --restart in the arm's place, which
//     takes away-posture wakes itself and closes only when main is needed; its
//     header owns the output read here. A "supervision-host:" line is
//     actionable like a wake line, and the message delivered at the host's
//     close carries every such line in order while wake lines keep an
//     eight-line cap. The host
//     prints the first cycle's status line as soon as it is verified, so
//     readiness and the handling handoff work as they do for the arm, with a
//     longer readiness budget for the host's own startup. On a home that does
//     not run the host nothing below changes.
//
// Session-generation ownership (stated once here):
// omp emits session_shutdown for ordinary same-process replacements (/new,
// /resume, /fork) as well as terminal quit. Each session activation binds one
// generation, and an explicit repair binds a fresh one when a shutdown left the
// bound generation stopped without a later session_start in the same process.
// Only the active live generation may start, stop, rearm, or clear the arm
// child. An owning replacement session_start (or fresh factory bind) arms its
// new generation without a model turn; so do the fm_watch_arm_omp tool and its
// /fm-watch-arm-omp fallback when they revive a stopped generation. A stopped
// generation still never arms from a timer, retry, or late callback. A
// replacement handoff carries actionable closes that were still pending
// delivery; its durable state lives at
// state/extensions/omp-primary-watch/session-replacement-actionable.json.
// Stale callbacks from a prior generation are no-ops against the active replacement.
//
// Delivery versus consumption (stated once here):
// A main follow-up is delivered once omp accepts it (sendUserMessage returns).
// The successor pipeline never waits for the model to read it: a follow-up
// queued while main is streaming joins the running run without ever raising
// before_agent_start, so waiting on that event stalls every later close.
// Consumption is tracked only so a replacement can replay a follow-up omp had
// not consumed. An idle main consumes at before_agent_start; a streaming main
// consumes at the user message_start carrying the exact wake text, and several
// wakes omp merged into one message each count; either event finishes the
// pending record, and a still-unconsumed record rides the replacement handoff.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { accessSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
// typebox resolves inside omp's extension loader (verified, omp 18.1.11); the
// injected TypeBox compatibility shim keeps it available for tool parameters.
import { Type } from "typebox";
// The operational-input encoder is shared with the omp extensions; its owner
// resolves bin/fm-operational-input.sh relative to its own location, which is
// the same repository root this file lives in.
import { encodeFirstmateOperationalInput } from "../../.pi/extensions/lib/fm-operational-input.ts";

// The omp extension API surface this file uses. omp is a Pi fork and ships no
// separately installable type package, so the contract is declared locally
// rather than imported from the Pi package name.
type ExtensionAPI = {
  on?: (event: string, handler: (event: any, ctx: any) => unknown) => void;
  sendUserMessage: (content: string, options?: { deliverAs?: string }) => unknown;
  registerCommand?: (name: string, command: { description: string; handler: (args: string, ctx: any) => Promise<void> | void }) => void;
  registerTool?: (tool: Record<string, unknown>) => void;
};

type ArmResult = {
  ok: boolean;
  message: string;
};

type LockOwnership = "owned" | "missing" | "other";

type CloseClassification = {
  kind: "actionable" | "failure";
  message: string;
};

type PendingActionableClose = {
  version: 1;
  token: string;
  message: string;
  predecessorArmPid: string;
  delivered?: true;
  // Epoch ms at which the watcher close that produced this wake was observed.
  // The delivery path logs close-to-delivery latency from it; a record loaded
  // from an older handoff without the field simply has no latency to log.
  observedAt?: number;
};

type ReplacementActionableHandoff = {
  version: 2;
  pending: PendingActionableClose[];
};

type UnconsumedWake = {
  content: string;
  pending: PendingActionableClose;
};

type SessionGeneration = {
  id: number;
  stopping: boolean;
  replacement: boolean;
  child: ChildProcess | null;
  retryTimer: ReturnType<typeof setTimeout> | null;
  cleanupTimer: ReturnType<typeof setTimeout> | null;
  retryFailures: number;
  restoring: boolean;
  seq: number;
  pendingActionables: PendingActionableClose[];
  cleanupFailure: string;
  // Main follow-ups omp has accepted but not yet consumed, by pending token.
  // Never cleared at shutdown: a delivery continuation that runs after the
  // replacement began reads it to tell a main-queued wake (replayed) from a
  // branch-handled one (finished).
  unconsumedWakes: Map<string, UnconsumedWake>;
  // A verified successor's failure close that arrived while the pipeline was
  // still delivering the wake it was started for; its bounded retry runs once
  // that delivery settles instead of being skipped by the single-flight guard.
  deferredClose: { message: string; predecessorArmPid: string } | null;
  // Follow-up delivery times inside the rolling window, per actionable event.
  // A key that recurs past FM_OMP_WAKE_FOLLOWUP_CEILING times in the window
  // gets one plain ceiling notice and is then suppressed until the window
  // rolls, so interleaved recurring events cannot each reset the other's
  // count. A separate rolling window of deliveries of ANY event caps rotation
  // the same way, and lets delivery resume on its own once it rolls. The
  // durable queue keeps every suppressed row.
  wakeKeyDeliveries: Map<string, number[]>;
  wakeKeyCeilingNotified: Set<string>;
  wakeDeliveryTimes: number[];
  wakeGlobalCeilingNotified: boolean;
  // Wake text this generation already consumed. An idle main raises
  // before_agent_start and then message_start for the same follow-up, so the
  // second event must not be mistaken for a captain steer.
  consumedWakeTexts: Set<string>;
};

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const config = process.env.FM_CONFIG_OVERRIDE || `${fmHome}/config`;
const armScript = `${fmRoot}/bin/fm-watch-arm.sh`;
const hostScript = `${fmRoot}/bin/fm-supervision-host.sh`;
const marker = `${state}/.omp-watch-extension-loaded`;
const handoffDir = `${state}/extensions/omp-primary-watch`;
const actionableHandoff = `${handoffDir}/session-replacement-actionable.json`;
const extensionLog = `${state}/.watch-extension.log`;
const extensionLogMaxLines = extensionLogKeepLines();
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;
const retryBaseMs = positiveInteger("FM_WATCH_REARM_RETRY_BASE_MS", 250);
const retryMaxMs = positiveInteger("FM_WATCH_REARM_RETRY_MAX_MS", 4000);
const retryLimit = positiveInteger("FM_WATCH_REARM_RETRY_LIMIT", 5);
// 35s on Windows so the budget stays above arm's MSYS confirm default (30s in
// bin/fm-watch-arm.sh): a slow but successful Git Bash cold start must not be
// SIGTERMed mid-confirmation. Conditioned on win32 so other platforms keep 12s.
const armReadyTimeoutMs = positiveInteger(
  "FM_OMP_ARM_READY_TIMEOUT_MS",
  process.platform === "win32" ? 35000 : 12000,
);
const hostReadyTimeoutMs = Math.max(armReadyTimeoutMs, 30000);
const armRetireTimeoutMs = positiveInteger("FM_WATCH_ARM_RETIRE_TIMEOUT_MS", 1000);
// Idle liveness recheck. A successor can die after its verification, or a wake
// can arrive while no model turn consumes it; nothing else in this process
// re-checks the watcher beacon while it sits idle. One unref'd tick asks
// bin/fm-watcher-beat-check.sh whether supervision is needed and the beacon is
// stale, and only then starts one arm.
const reconcileMs = positiveInteger("FM_OMP_WATCH_RECONCILE_SECS", 60) * 1000;
const beatCheckScript = `${fmRoot}/bin/fm-watcher-beat-check.sh`;
const afkRecord = `${state}/.afk`;
const repairOnlyHint = "call fm_watch_arm_omp again only after a later notification says the cycle is missing, failed, or unhealthy";
const shuttingDownMessage = "watcher: not armed - omp session is shutting down";
// Deliveries of one event allowed inside the rolling window before automatic
// delivery of it stops, and the window length that forgets those deliveries.
// The watcher keeps appending to the durable queue; only the follow-up turn is
// bounded, so a persistent alert costs one notice plus a bounded number of
// turns per window.
const followUpCeiling = positiveInteger("FM_OMP_WAKE_FOLLOWUP_CEILING", 6);
const followUpWindowMs = positiveInteger("FM_OMP_WAKE_FOLLOWUP_WINDOW_SECS", 300) * 1000;
// Deliveries of any event, across keys, allowed inside the global rolling
// window before one notice replaces the next and delivery stops until that
// window rolls. Independent of the per-event bound so a rotation of distinct
// events is caught without permanently disabling delivery for the session.
const globalFollowUpCeiling = positiveInteger("FM_OMP_WAKE_GLOBAL_CEILING", 12);
const globalFollowUpWindowMs = positiveInteger("FM_OMP_WAKE_GLOBAL_WINDOW_SECS", 21600) * 1000;
const wakeQueueFile = `${state}/.wake-queue`;

let nextGenerationId = 0;
let nextHandoffId = 0;
let activeGeneration: SessionGeneration | null = null;
let replacementHandoff: PendingActionableClose[] | null = null;
type ReplacementActionableReceiver = (pending: PendingActionableClose) => void;
type ActionableDeliveryClaim = {
  owner: SessionGeneration;
  settlement: Promise<"delivered" | "failed">;
};
type ReplacementCoordinator = {
  receiver: ReplacementActionableReceiver | null;
  pending: PendingActionableClose[];
  nextTokenId: number;
  deliveries: Map<string, ActionableDeliveryClaim>;
};
type ReplacementCoordinatorGlobal = typeof globalThis & {
  __firstmateOmpWatchReplacements?: Map<string, ReplacementCoordinator>;
};
const replacementCoordinatorGlobal = globalThis as ReplacementCoordinatorGlobal;
const replacementCoordinators = replacementCoordinatorGlobal.__firstmateOmpWatchReplacements ??= new Map<string, ReplacementCoordinator>();
function replacementCoordinatorFor(handoff: string): ReplacementCoordinator {
  const existing = replacementCoordinators.get(handoff);
  if (existing) return existing;
  const created: ReplacementCoordinator = {
    receiver: null,
    pending: [],
    nextTokenId: 0,
    deliveries: new Map(),
  };
  replacementCoordinators.set(handoff, created);
  return created;
}
const replacementCoordinator = replacementCoordinatorFor(actionableHandoff);
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();
// Children the extension itself asked to exit; their close is not a failure
// of the successor and never earns a deferred retry.
const armRetired = new WeakSet<ChildProcess>();
const armRecovery = new WeakMap<ChildProcess, { generation: string; watcherPid: string }>();
const armPendingActionable = new WeakMap<ChildProcess, PendingActionableClose>();
const armHostMode = new WeakMap<ChildProcess, boolean>();

function positiveInteger(name: string, fallback: number): number {
  const value = Number(process.env[name]);
  if (!Number.isFinite(value) || value <= 0) return fallback;
  return Math.floor(value);
}

// FM_WATCH_EXTENSION_LOG_KEEP_LINES enables logging, so the default run
// writes nothing. Unset, empty, non-numeric, zero, and negative values
// disable the log entirely instead of falling back to a silent default.
function extensionLogKeepLines(): number {
  const raw = process.env.FM_WATCH_EXTENSION_LOG_KEEP_LINES;
  if (raw === undefined || raw.trim() === "") return 0;
  const value = Math.floor(Number(raw));
  if (!Number.isFinite(value) || value <= 0) return 0;
  return value;
}

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

// An arm child whose process is gone but whose close event has not fired yet
// (stdio pipes still held) must not keep the single-flight slot: neither a
// repair call nor a scheduled retry would start anything until that close
// finally fires. Every gate that asks "is a cycle already owned" uses this
// instead of owner.child so both paths can always recover.
function liveArmChild(owner: SessionGeneration): ChildProcess | null {
  const child = owner.child;
  if (!child) return null;
  if (child.exitCode !== null || child.signalCode !== null) return null;
  const pid = child.pid;
  if (pid === undefined || !pidAlive(String(pid))) return null;
  return child;
}

function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === lockPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

function bashWithHomeEnv(): NodeJS.ProcessEnv {
  return {
    ...process.env,
    FM_HOME: fmHome,
    FM_STATE_OVERRIDE: state,
    FM_ROOT_OVERRIDE: fmRoot,
    FM_CONFIG_OVERRIDE: config,
  };
}

// True when away or quiet mode's daemon is the live, identity-matched
// supervision owner. The extension then stands down its idle reconcile and
// leaves triage and arming to that daemon (bin/fm-wake-lib.sh owns the test).
function awayDaemonOwnsSupervision(): boolean {
  try {
    accessSync(afkRecord);
  } catch (error) {
    return nodeErrorCode(error) !== "ENOENT";
  }
  const result = spawnSync(
    "bash",
    ["-c", '. "$1"; fm_afk_daemon_owns_supervision "$2"', "fm-afk-check", `${fmRoot}/bin/fm-wake-lib.sh`, state],
    { cwd: fmRoot, encoding: "utf8", timeout: 15000, env: bashWithHomeEnv() },
  );
  return result.status === 0;
}

// A resumed omp process starts under a .lock that still names the previous,
// dead harness pid, so lockOwnership() reads it as missing and the extension
// never arms before the first model turn. Only a lock the shared session-lock
// contract proves reclaimable is taken over, through bin/fm-lock.sh; a live
// owner, another harness, or an unreadable record is left exactly as it is.
function reclaimProvablyStaleLock(): boolean {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return false;
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1" || lockPid === String(process.pid)) return false;
  const env = bashWithHomeEnv();
  const verdict = spawnSync(
    "bash",
    ["-c", '. "$1"; fm_session_lock_pid_blocks_reclaim "$2"', "fm-lock-check", `${fmRoot}/bin/fm-session-lock-lib.sh`, lockPid],
    { cwd: fmRoot, encoding: "utf8", timeout: 15000, env },
  );
  // Exit 0 means the recorded owner still blocks reclaim; only 1 is provably
  // stale and safe to hand to the shared acquire path below.
  if (verdict.status !== 1) return false;
  const acquired = spawnSync("bash", [`${fmRoot}/bin/fm-lock.sh`], {
    cwd: fmRoot,
    encoding: "utf8",
    timeout: 30000,
    env,
  });
  if (acquired.status !== 0) {
    appendExtensionLog(`lock reclaim refused status=${acquired.status ?? "none"}`);
    return false;
  }
  return lockOwnership() === "owned";
}

function markLoaded(): void {
  if (lockOwnership() === "other") return;
  mkdirSync(state, { recursive: true });
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

function actionableLine(output: string): string {
  const lines = output.split(/\r?\n/);
  return lines.find((line) => /^(signal:|stale:|check:|heartbeat($|:))/.test(line)) || "";
}

function completedActionableLine(output: string): string {
  const newline = output.lastIndexOf("\n");
  return newline < 0 ? "" : actionableLine(output.slice(0, newline + 1));
}

// The stable identity of an actionable line: its kind plus the subject that
// persists across repeats of one alert. Volatile detail (a stale timer's idle
// seconds, a check's changing output) is dropped, so one recurring alert counts
// as the same event instead of as a new one on every cycle.
type WakeIdentity = {
  kind: "signal" | "stale" | "check" | "heartbeat" | "wake";
  subject: string;
  line: string;
  task: string;
};

function wakeIdentity(message: string): WakeIdentity {
  const lines = message.split(/\r?\n/);
  const line =
    lines.find((candidate) => /^(signal:|stale:|check:|heartbeat($|:))/.test(candidate)) ||
    lines[0] ||
    message;
  if (/^heartbeat($|:)/.test(line)) return { kind: "heartbeat", subject: "heartbeat", line, task: "" };
  const stale = line.match(/^stale:\s*(\S+)/);
  if (stale) return { kind: "stale", subject: stale[1], line, task: "" };
  const signal = line.match(/^signal:?\s*(.*)$/);
  if (signal) {
    const files = signal[1].trim().split(/\s+/).filter(Boolean).sort();
    return { kind: "signal", subject: files.join(" ") || "-", line, task: "" };
  }
  const check = line.match(/^check:?\s*(.*)$/);
  if (check) {
    const rest = check[1].trim();
    const colon = rest.indexOf(":");
    const name = (colon >= 0 ? rest.slice(0, colon) : rest.split(/\s+/)[0] || rest).trim();
    const detail = colon >= 0 ? rest.slice(colon + 1).trim() : "";
    const subject = detail.split(/\s+/).find(Boolean) || "";
    if (name === "gate-parked" && subject) {
      return { kind: "check", subject: `${name}: ${subject}`, line, task: subject };
    }
    return { kind: "check", subject: subject ? `${name}: ${subject}` : name || "check", line, task: "" };
  }
  return { kind: "wake", subject: line, line, task: "" };
}

// The identity the follow-up ceiling counts, stable across repeats of one
// alert so a stale timer, a parked-gate check, and a turn-ended signal are
// three different events rather than one bucket, and a timer's changing idle
// seconds do not read as a new event each cycle.
function wakeEventKey(message: string): string {
  const identity = wakeIdentity(message);
  return identity.kind === "wake" ? identity.line : `${identity.kind}: ${identity.subject}`;
}

// The journal identity of a delivered wake: its kind word plus the stable
// subject, and the task when the line names one directly. fm-handoff-journal-lib.sh
// resolves a stale window key to its task, so only this pair is needed for a
// latency record.
function wakeJournalIdentity(message: string): { kind: string; key: string; task: string } {
  const identity = wakeIdentity(message);
  switch (identity.kind) {
    case "heartbeat":
      return { kind: "heartbeat", key: "heartbeat", task: "" };
    case "signal":
      return { kind: "signal", key: identity.subject.split(/\s+/)[0] || "-", task: "" };
    case "stale":
      return { kind: "stale", key: identity.subject, task: "" };
    case "check":
      return { kind: "check", key: identity.subject.replace(/: /g, ":"), task: identity.task };
    default:
      return { kind: "wake", key: "-", task: "" };
  }
}

// Record how long a wake waited between the watcher close and this delivery in
// the home's handoff journal, so a future flood is measurable rather than
// anecdotal. Diagnostic only: a failure never changes supervision behavior.
function recordDeliveryLatency(pending: PendingActionableClose, message: string): void {
  if (pending.observedAt === undefined) return;
  const identity = wakeJournalIdentity(message);
  try {
    const child = spawn(
      "bash",
      [
        "-c",
        '. "$1"; . "$2"; STATE="$3"; task="$7"; [ -n "$task" ] || task=$(fm_hj_task_of_key "$4" "$5"); [ -n "$task" ] || task="-"; fm_hj_record delivered 0 "$4" "$5" "$6" "$task"',
        "fm-hj-delivered",
        `${fmRoot}/bin/fm-handoff-journal-lib.sh`,
        `${fmRoot}/bin/fm-classify-lib.sh`,
        state,
        identity.kind,
        identity.key,
        String(Math.floor(pending.observedAt / 1000)),
        identity.task,
      ],
      { cwd: fmRoot, detached: true, stdio: "ignore", env: bashWithHomeEnv() },
    );
    child.on("error", () => {
      // Diagnostic only.
    });
    child.unref();
  } catch {
    // Diagnostic only.
  }
}

// The one notice that replaces the raw event at a per-event ceiling: it says
// plainly that automatic delivery of this event stopped inside the window,
// keeps the drain command and its WAKE_ACK_REQUIRED obligation visible, and
// names how supervision resumes.
function wakeKeyCeilingNotice(count: number, event: string): string {
  return [
    `FIRSTMATE SUPERVISION FOLLOW-UP CEILING REACHED - this session has taken ${count} follow-up wakes for the same event (${event}) inside the delivery window, so automatic delivery of that event stops here to bound the loop. Queued wakes stay durable: run bin/fm-wake-drain.sh, handle them, and run its exact WAKE_ACK_REQUIRED command. Supervision resumes after the captain's next message or once the window rolls over.`,
  ].join("\n");
}

// The notice for the global bound that catches a rotation of distinct events:
// one plain notice, then every automatic delivery stops until the rolling
// window resumes it or the captain speaks. The durable drain obligation stays
// visible.
function wakeGlobalCeilingNotice(count: number): string {
  return [
    `FIRSTMATE SUPERVISION FOLLOW-UP CEILING REACHED - this session has taken ${count} follow-up wakes inside the delivery window, so automatic delivery of every wake stops here to bound the loop. Queued wakes stay durable: run bin/fm-wake-drain.sh, handle them, and run its exact WAKE_ACK_REQUIRED command. Supervision resumes after the captain's next message or once the window rolls over.`,
  ].join("\n");
}

// The durable queue's highest unacknowledged sequence and row count. A
// session-start summary names the sequence so the supervisor's ack-through
// clears every row it coalesced; an unreadable queue simply reports none.
function queuedWakeSummary(): { count: number; ackThrough: number } {
  let rows: string[] = [];
  try {
    rows = readFileSync(wakeQueueFile, "utf8").split(/\r?\n/);
  } catch {
    return { count: 0, ackThrough: 0 };
  }
  let count = 0;
  let ackThrough = 0;
  for (const row of rows) {
    const fields = row.split("\t");
    if (fields.length < 5 || !/^[0-9]+$/.test(fields[1])) continue;
    count += 1;
    ackThrough = Math.max(ackThrough, Number(fields[1]));
  }
  return { count, ackThrough };
}

// At session start the replacement handoff can hold one record per watcher
// close that fired while main was away. Replaying them one at a time gives main
// one turn per row, which is the wake-delivery flood after a session outage.
// Coalesce them into one summary wake: the distinct reasons are listed in the
// message up to a bounded count (the rest are reported only as omitted, and the
// durable queue still holds every row), and the summary names the ack-through
// sequence that clears them. The coalesced record replaces the originals in the
// handoff so a later shutdown replays the summary, never the whole batch.
function coalesceSessionStartPending(pending: PendingActionableClose[]): PendingActionableClose[] {
  if (pending.length <= 1) return pending;
  const reasons: string[] = [];
  const seen = new Set<string>();
  for (const item of pending) {
    const key = wakeEventKey(item.message);
    if (seen.has(key)) continue;
    seen.add(key);
    reasons.push(wakeIdentity(item.message).line);
  }
  const shown = reasons.slice(0, 25);
  const omitted = reasons.length - shown.length;
  const queue = queuedWakeSummary();
  const ackLine = queue.ackThrough > 0
    ? `The durable queue's highest unacknowledged sequence is ${queue.ackThrough}, so run bin/fm-wake-drain.sh and then its exact WAKE_ACK_REQUIRED command at that sequence (a newer wake raises it; use the number the drain prints).`
    : "The durable queue still holds whatever this session has not acknowledged; run bin/fm-wake-drain.sh and its exact WAKE_ACK_REQUIRED command.";
  const summary: PendingActionableClose = {
    version: 1,
    token: `${process.pid}-${Date.now()}-${++replacementCoordinator.nextTokenId}`,
    // The reason lines stay verbatim and unindented: an actionable line at the
    // start of a line is also what validatePendingActionable accepts, so a
    // summary reloaded after a replacement still validates.
    message: [
      `FIRSTMATE SESSION-START WAKE SUMMARY: ${pending.length} watcher wakes were pending when this session started; they are coalesced into this one turn instead of one turn per wake.`,
      "",
      ...shown,
      ...(omitted > 0 ? [`${omitted} further wake reason(s) are not listed; bin/fm-wake-drain.sh presents every queued row.`] : []),
      "",
      ackLine,
    ].join("\n"),
    predecessorArmPid: pending[0].predecessorArmPid,
    observedAt: Math.min(...pending.map((item) => item.observedAt ?? Date.now())),
  };
  try {
    writeReplacementHandoff([summary]);
  } catch {
    // The in-memory summary still bounds this session's deliveries; a failed
    // persistence is retried through the ordinary replacement handoff path.
  }
  return [summary];
}

// An away record, never quiet mode's (bin/fm-afk-contract.sh mode owns that
// reading): a record whose mode cannot be read as quiet reads as away.
function awayRecordPresent(): boolean {
  if (!existsSync(`${state}/.afk-contract`)) return false;
  const result = spawnSync("bash", [`${fmRoot}/bin/fm-afk-contract.sh`, "mode"], {
    encoding: "utf8",
    env: { ...process.env, FM_STATE_OVERRIDE: state },
  });
  return String(result.stdout || "").trim() !== "quiet";
}

// Whether this home runs the supervision host for an omp primary; the gate's
// owner answers, and a query that cannot run reads as no host.
function hostModeEnabled(): boolean {
  const result = spawnSync("bash", [`${fmRoot}/bin/fm-supervision-engine-lib.sh`, "enabled", config, "omp"], {
    stdio: "ignore",
  });
  return result.status === 0;
}

// The host-mode wake message: every "supervision-host:" line in order, wake
// lines capped at eight, and the away note while an away record exists.
function hostWakeMessage(output: string): string {
  let shown = 0;
  const lines = output.split(/\r?\n/).filter((line) => {
    if (/^supervision-host:/.test(line)) return true;
    if (/^(signal:|stale:|check:|heartbeat($|:))/.test(line) && shown < 8) {
      shown += 1;
      return true;
    }
    return false;
  });
  if (lines.length === 0) return "";
  if (awayRecordPresent()) {
    lines.push("This wake comes from automatic supervision under the away-posture record, not from the captain: it is not a return, so handle it under the away posture.");
  }
  return lines.join("\n");
}

// The text omp carries in a user message_start: sendUserMessage wraps a string
// as one text part, so the joined text parts equal the sent content.
function userMessageText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const part of content) {
    if (
      typeof part === "object" && part !== null &&
      (part as { type?: unknown }).type === "text" &&
      typeof (part as { text?: unknown }).text === "string"
    ) {
      parts.push((part as { text: string }).text);
    }
  }
  return parts.join("\n");
}

function nodeErrorCode(error: unknown): string {
  return typeof error === "object" && error !== null && "code" in error
    ? String((error as { code?: unknown }).code ?? "")
    : "";
}

// Purely observational: a logging failure never changes supervision
// behavior. docs/watcher-continuity.md owns what the arm layer already
// records; this file is the extension side.
function appendExtensionLog(detail: string): void {
  if (extensionLogMaxLines <= 0) return;
  try {
    mkdirSync(state, { recursive: true });
    const cleaned = detail.replace(/[\r\n\t]+/g, " ").slice(0, 512);
    const line = `${new Date().toISOString()} pid=${process.pid} ${cleaned}`;
    let previous = "";
    try {
      previous = readFileSync(extensionLog, "utf8");
    } catch (error) {
      if (nodeErrorCode(error) !== "ENOENT") return;
    }
    const joined = `${previous}${previous === "" || previous.endsWith("\n") ? "" : "\n"}${line}\n`;
    const kept = joined.split("\n").slice(-(extensionLogMaxLines + 1)).join("\n");
    const temporary = `${extensionLog}.tmp-${process.pid}`;
    writeFileSync(temporary, kept, { mode: 0o600 });
    renameSync(temporary, extensionLog);
  } catch {
    // Diagnostic only: never fail supervision for observability.
  }
}

function createPendingActionable(message: string, predecessorArmPid: string): PendingActionableClose {
  return {
    version: 1,
    token: `${process.pid}-${Date.now()}-${++replacementCoordinator.nextTokenId}`,
    message,
    predecessorArmPid,
    observedAt: Date.now(),
  };
}

function validatePendingActionable(value: unknown): PendingActionableClose {
  if (
    typeof value !== "object" || value === null ||
    (value as { version?: unknown }).version !== 1 ||
    typeof (value as { token?: unknown }).token !== "string" ||
    !/^[0-9]+-[0-9]+-[0-9]+$/.test((value as { token: string }).token) ||
    typeof (value as { message?: unknown }).message !== "string" ||
    (!actionableLine((value as { message: string }).message) &&
      !/^supervision-host:/m.test((value as { message: string }).message)) ||
    typeof (value as { predecessorArmPid?: unknown }).predecessorArmPid !== "string" ||
    !/^[0-9]*$/.test((value as { predecessorArmPid: string }).predecessorArmPid) ||
    ((value as { delivered?: unknown }).delivered !== undefined &&
      (value as { delivered?: unknown }).delivered !== true) ||
    ((value as { observedAt?: unknown }).observedAt !== undefined &&
      (typeof (value as { observedAt?: unknown }).observedAt !== "number" ||
        !Number.isFinite((value as { observedAt: number }).observedAt)))
  ) {
    throw new Error(`invalid omp replacement actionable handoff at ${actionableHandoff}`);
  }
  return value as PendingActionableClose;
}

function validateReplacementHandoff(value: unknown): PendingActionableClose[] {
  if (
    typeof value !== "object" || value === null ||
    (value as { version?: unknown }).version !== 2 ||
    !Array.isArray((value as { pending?: unknown }).pending) ||
    (value as { pending: unknown[] }).pending.length === 0
  ) {
    throw new Error(`invalid omp replacement actionable handoff at ${actionableHandoff}`);
  }
  const pending = (value as { pending: unknown[] }).pending.map(validatePendingActionable);
  if (new Set(pending.map((item) => item.token)).size !== pending.length) {
    throw new Error(`invalid omp replacement actionable handoff at ${actionableHandoff}`);
  }
  return pending;
}

function writeReplacementHandoff(pending: PendingActionableClose[]): void {
  replacementHandoff = [...pending];
  mkdirSync(handoffDir, { recursive: true });
  const temporary = `${actionableHandoff}.tmp-${process.pid}-${++nextHandoffId}`;
  const handoff: ReplacementActionableHandoff = { version: 2, pending };
  try {
    writeFileSync(temporary, `${JSON.stringify(handoff)}\n`, { mode: 0o600 });
    renameSync(temporary, actionableHandoff);
  } catch (error) {
    try {
      unlinkSync(temporary);
    } catch {
      // Preserve the original handoff publication error.
    }
    throw error;
  }
}

function persistReplacementHandoff(pending: PendingActionableClose[]): void {
  if (pending.length === 0) return;
  writeReplacementHandoff(pending);
}

function loadReplacementHandoff(): PendingActionableClose[] {
  try {
    const pending = validateReplacementHandoff(JSON.parse(readFileSync(actionableHandoff, "utf8")));
    replacementHandoff = pending;
    return [...pending];
  } catch (error) {
    if (nodeErrorCode(error) === "ENOENT") {
      replacementHandoff = null;
      return [];
    }
    throw error;
  }
}

function mergeReplacementHandoff(pending: PendingActionableClose): void {
  let stored: PendingActionableClose[] = [];
  try {
    stored = validateReplacementHandoff(JSON.parse(readFileSync(actionableHandoff, "utf8")));
  } catch (error) {
    if (nodeErrorCode(error) !== "ENOENT") throw error;
  }
  if (!stored.some((item) => item.token === pending.token)) stored.push(pending);
  writeReplacementHandoff(stored);
}

function clearReplacementHandoff(pending: PendingActionableClose): void {
  try {
    const stored = validateReplacementHandoff(JSON.parse(readFileSync(actionableHandoff, "utf8")));
    const remaining = stored.filter((item) => item.token !== pending.token);
    if (remaining.length === stored.length) return;
    if (remaining.length > 0) {
      writeReplacementHandoff(remaining);
    } else {
      replacementHandoff = null;
      unlinkSync(actionableHandoff);
    }
  } catch (error) {
    if (nodeErrorCode(error) !== "ENOENT") throw error;
  }
}

function classifyClose(
  hostMode: boolean,
  stdout: string,
  stderr: string,
  code: number | null,
  signal: NodeJS.Signals | null,
): CloseClassification {
  const combined = `${stdout}\n${stderr}`.trim();
  if (hostMode) {
    const message = hostWakeMessage(combined);
    if (message) return { kind: "actionable", message };
    const stoodDown = combined.split(/\r?\n/).find((line) => /^supervision-host stood down:/.test(line));
    if (stoodDown) return { kind: "failure", message: `watcher: FAILED - ${stoodDown}` };
  }
  const reason = actionableLine(combined);
  if (reason) return { kind: "actionable", message: reason };
  const healthy = combined.split(/\r?\n/).find((line) => /^watcher: healthy\b/.test(line));
  if (healthy) {
    return {
      kind: "failure",
      message: `watcher: FAILED - omp extension arm child found an external healthy watcher instead of owning wake delivery\n${healthy}`,
    };
  }
  const failed = combined.split(/\r?\n/).find((line) => /^watcher: FAILED/.test(line));
  if (failed) return { kind: "failure", message: failed };
  if (signal) {
    return {
      kind: "failure",
      message: `watcher: FAILED - omp extension arm child ended from ${signal}${combined ? `\n${combined}` : ""}`,
    };
  }
  if (code && code !== 0) {
    const script = hostMode ? "fm-supervision-host.sh" : "fm-watch-arm.sh";
    return {
      kind: "failure",
      message: `watcher: FAILED - ${script} exited ${code}${combined ? `\n${combined}` : ""}`,
    };
  }
  return {
    kind: "failure",
    message: "watcher: FAILED - omp extension arm cycle ended without an actionable reason",
  };
}

function createGeneration(): SessionGeneration {
  return {
    id: ++nextGenerationId,
    stopping: false,
    replacement: false,
    child: null,
    retryTimer: null,
    cleanupTimer: null,
    retryFailures: 0,
    restoring: false,
    seq: 0,
    pendingActionables: [],
    cleanupFailure: "",
    unconsumedWakes: new Map(),
    deferredClose: null,
    wakeKeyDeliveries: new Map(),
    wakeKeyCeilingNotified: new Set(),
    wakeDeliveryTimes: [],
    wakeGlobalCeilingNotified: false,
    consumedWakeTexts: new Set(),
  };
}

function activateGeneration(generation: SessionGeneration): void {
  activeGeneration = generation;
}

function generationIsLive(generation: SessionGeneration): boolean {
  return activeGeneration === generation && !generation.stopping;
}

function stopGeneration(generation: SessionGeneration): ChildProcess | null {
  generation.stopping = true;
  if (generation.retryTimer) clearTimeout(generation.retryTimer);
  if (generation.cleanupTimer) clearTimeout(generation.cleanupTimer);
  generation.retryTimer = null;
  generation.cleanupTimer = null;
  const child = generation.child;
  if (child) child.kill("SIGTERM");
  generation.child = null;
  return child;
}

async function waitForGenerationChildClose(armChild: ChildProcess | null): Promise<void> {
  if (!armChild) return;
  const closed = armClose.get(armChild);
  if (!closed) return;
  await new Promise<void>((resolveWait) => {
    const timer = setTimeout(resolveWait, armRetireTimeoutMs);
    void closed.then(() => {
      clearTimeout(timer);
      resolveWait();
    });
  });
}

async function stopSessionGeneration(generation: SessionGeneration, replacement: boolean): Promise<void> {
  generation.replacement = replacement;
  let persistedTokens = "";
  try {
    if (replacement && generation.pendingActionables.length > 0) {
      persistReplacementHandoff(generation.pendingActionables);
      persistedTokens = generation.pendingActionables.map((pending) => pending.token).join("\n");
    }
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    for (const pending of generation.pendingActionables) {
      if (replacementCoordinator.pending.some((item) => item.token === pending.token)) continue;
      replacementCoordinator.pending.push({
        ...pending,
        message: `${pending.message}\n\nwatcher: FAILED - omp extension could not persist a replacement-session actionable wake\n${detail}`,
      });
    }
    throw error;
  } finally {
    const child = stopGeneration(generation);
    await waitForGenerationChildClose(child);
  }
  const currentTokens = generation.pendingActionables.map((pending) => pending.token).join("\n");
  if (replacement && currentTokens && currentTokens !== persistedTokens) {
    persistReplacementHandoff(generation.pendingActionables);
  }
}

const cleanupOnProcessExit = () => {
  if (activeGeneration) stopGeneration(activeGeneration);
};
process.once("exit", cleanupOnProcessExit);

export default function (pi: ExtensionAPI) {
  if (process.env.FM_TASK_ID) return;
  let generation = createGeneration();
  activateGeneration(generation);

  // omp emits session_shutdown for ordinary replacement and terminal quit alike.
  // A shutdown that no later session_start follows in the same process leaves
  // the bound generation stopped with no successor bind, so the repair tool and
  // its command must be able to revive it. Only an explicit session_start, the
  // repair tool, or its command binds a fresh generation; a stopped one still
  // never arms from a timer or a late callback.
  function reviveStoppedGeneration(): SessionGeneration {
    if (generation.stopping) generation = createGeneration();
    activateGeneration(generation);
    return generation;
  }

  // Idle self-healing: only when the bound generation is live, no restoration
  // is in flight, and no live arm child or scheduled retry exists. An
  // undelivered actionable left by a dead-but-unclosed arm goes through the
  // ordinary delivery path; otherwise, when this session owns the lock and no
  // away/quiet daemon owns supervision, a stale beacon with supervision needed
  // starts exactly one ordinary arm. Healthy, idle, or unowned homes change
  // nothing. This never runs in a stopped generation and never arms from a
  // session that does not hold the lock, so it cannot resurrect a shut-down or
  // superseded session.
  function reconcileSupervision(): void {
    const owner = activeGeneration;
    if (!owner || !generationIsLive(owner)) return;
    if (owner.restoring) return;
    if (liveArmChild(owner) || owner.retryTimer) return;
    // A dead-but-unclosed arm child that already printed an actionable line
    // leaves that wake stranded: no close event will ever run the delivery
    // path. Recover it here through the same delivery path, which retires the
    // dead slot and restores a verified successor; only when nothing is left
    // undelivered may the beacon check below start its own arm.
    if (owner.pendingActionables.some((pending) => !pending.delivered && !owner.unconsumedWakes.has(pending.token))) {
      void processPendingActionables(owner);
      return;
    }
    if (lockOwnership() !== "owned") return;
    if (awayDaemonOwnsSupervision()) return;
    const check = spawnSync("bash", [beatCheckScript], {
      cwd: fmRoot,
      encoding: "utf8",
      // Short: this blocks the omp event loop, and the check only reads state.
      timeout: 10000,
      env: bashWithHomeEnv(),
    });
    // 1 is the alarm: supervision is needed and the beacon is stale. 0 means
    // healthy or nothing needs a watcher; 2 is a usage error. Neither warrants
    // an arm.
    if (check.status !== 1) return;
    const result = startArm(owner);
    appendExtensionLog(`reconcile arm ok=${result.ok} ${result.message}`);
  }

  const reconcileTimer = setInterval(reconcileSupervision, reconcileMs);
  reconcileTimer.unref();

  async function sendWake(
    owner: SessionGeneration,
    message: string,
    pending?: PendingActionableClose,
  ): Promise<boolean> {
    if (!generationIsLive(owner)) return false;
    const content = encodeFirstmateOperationalInput(
      "watcher",
      `FIRSTMATE WATCHER WAKE: ${message}\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.`,
    );
    if (pending) owner.unconsumedWakes.set(pending.token, { content, pending });
    try {
      await pi.sendUserMessage(content, { deliverAs: "followUp" });
    } catch (error) {
      if (pending) owner.unconsumedWakes.delete(pending.token);
      throw error;
    }
    // Accepted by omp (sendUserMessage returns synchronously there; awaiting a
    // non-promise resolves at once). A generation replaced while omp was
    // accepting it may have lost the follow-up with the old session, so report
    // it undelivered and let the replacement replay the still-pending record.
    return generationIsLive(owner);
  }

  // omp consumed main follow-ups: an idle main at before_agent_start, a
  // streaming main at the user message_start that joins the running run. omp
  // can merge several queued follow-ups into one prompt or one text part
  // (joined by a blank line), so every pending wake whose full content the
  // text carries is consumed, once per occurrence. Longest content first keeps
  // a wake from claiming text that belongs to a longer one; each matched
  // occurrence is cut out so identical wakes need as many occurrences.
  function consumeWake(owner: SessionGeneration, text: string): void {
    let remaining = text;
    let matched = false;
    const byLength = [...owner.unconsumedWakes].sort((a, b) => b[1].content.length - a[1].content.length);
    for (const [token, wake] of byLength) {
      const at = remaining.indexOf(wake.content);
      if (at < 0) continue;
      matched = true;
      remaining = `${remaining.slice(0, at)}\n\n${remaining.slice(at + wake.content.length)}`;
      owner.unconsumedWakes.delete(token);
      if (text) {
        owner.consumedWakeTexts.add(text);
        if (owner.consumedWakeTexts.size > 8) {
          const oldest = owner.consumedWakeTexts.values().next().value;
          if (oldest !== undefined) owner.consumedWakeTexts.delete(oldest);
        }
      }
      wake.pending.delivered = true;
      try {
        finishPendingActionable(owner, wake.pending);
      } catch (error) {
        surfaceCleanupFailure(owner, error);
        schedulePendingCleanup(owner);
      }
    }
    // An idle main consumes a follow-up at before_agent_start and then raises
    // message_start with the same text. That second event is the same
    // consumption, not a captain steer, so it must not clear the delivery
    // bound the first event's follower is enforcing.
    if (matched ? !remaining.trim() : owner.consumedWakeTexts.has(text)) return;
    // Text beyond this extension's follow-ups, so the captain just steered: the
    // bound counts deliveries since then, so delivery restarts from zero.
    owner.wakeKeyDeliveries.clear();
    owner.wakeKeyCeilingNotified.clear();
    owner.wakeDeliveryTimes = [];
    owner.wakeGlobalCeilingNotified = false;
  }

  function confirmHandlingDelivery(recovery: { generation: string; watcherPid: string }): {
    ok: boolean;
    detail: string;
    superseded?: boolean;
  } {
    try {
      const result = spawnSync(
        "bash",
        [armScript, "--handling-delivered", recovery.generation, "--watcher-pid", recovery.watcherPid],
        {
          cwd: fmRoot,
          encoding: "utf8",
          env: { ...process.env, FM_HOME: fmHome, FM_STATE_OVERRIDE: state, FM_ROOT_OVERRIDE: fmRoot },
        },
      );
      if (result.status === 0) return { ok: true, detail: "" };
      if (result.status === 3) {
        // The marker advanced past this restoration's generation mid-restore,
        // so a newer pipeline owns the episode now: superseded, not rejected.
        return { ok: false, detail: "", superseded: true };
      }
      const stderr = (result.stderr || "").trim();
      return {
        ok: false,
        detail: `watcher: FAILED - handling delivery confirmation was rejected (status=${result.status ?? "none"} generation=${recovery.generation} watcherPid=${recovery.watcherPid})${stderr ? `\n${stderr}` : ""}`,
      };
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      return {
        ok: false,
        detail: `watcher: FAILED - handling delivery confirmation could not be executed (generation=${recovery.generation} watcherPid=${recovery.watcherPid})\n${message}`,
      };
    }
  }

  function confirmHandlingDeliveryWithRetry(
    owner: SessionGeneration,
    recovery: { generation: string; watcherPid: string },
  ): { ok: boolean; detail: string; superseded?: boolean } {
    const snapshot = (): { generation: string; watcherPid: string } => {
      const current = owner.child ? armRecovery.get(owner.child) : undefined;
      return current ?? recovery;
    };
    const first = confirmHandlingDelivery(snapshot());
    if (first.ok || first.superseded) return first;
    return confirmHandlingDelivery(snapshot());
  }

  async function deliverActionableWake(
    owner: SessionGeneration,
    message: string,
    pending: PendingActionableClose,
    recovery?: { generation: string; watcherPid: string },
  ): Promise<boolean> {
    if (!generationIsLive(owner)) return false;
    if (recovery) {
      const confirmed = confirmHandlingDeliveryWithRetry(owner, recovery);
      appendExtensionLog(
        `confirm generation=${recovery.generation} watcherPid=${recovery.watcherPid} result=${confirmed.ok ? "confirmed" : confirmed.superseded ? "superseded" : "rejected"}`,
      );
      // A superseded result means a newer pipeline owns this episode now: it
      // routes like a confirmed delivery below, with no failure appended, and
      // retires nothing.
      if (!confirmed.ok && !confirmed.superseded) {
        const failedPid = recovery.watcherPid;
        const current = owner.child;
        const currentRecovery = current ? armRecovery.get(current) : undefined;
        if (
          current &&
          currentRecovery?.watcherPid === failedPid &&
          currentRecovery?.generation === recovery.generation &&
          !pidAlive(failedPid)
        ) {
          appendExtensionLog(`retire pid=${failedPid} reason=confirm-failure`);
          await retireArm(current);
        }
        return await sendWake(owner, `${message}\n\n${confirmed.detail}`, pending);
      }
    }
    // No supervision branch on omp: every actionable wake goes to main.
    return await sendWake(owner, message, pending);
  }

  function surfaceFailure(owner: SessionGeneration, message: string): void {
    void sendWake(owner, message).catch(() => {
      // omp owns delivery errors; continuity restoration never waits on prompting.
    });
  }

  function enqueuePendingActionable(
    owner: SessionGeneration,
    pending: PendingActionableClose,
  ): void {
    if (owner.pendingActionables.some((item) => item.token === pending.token)) return;
    owner.pendingActionables.push(pending);
    if (owner.stopping && owner.replacement) {
      let replacementPending = pending;
      try {
        mergeReplacementHandoff(pending);
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        replacementPending = {
          ...pending,
          message: `${pending.message}\n\nwatcher: FAILED - omp extension could not persist a late replacement-session actionable wake\n${detail}`,
        };
      }
      if (replacementCoordinator.receiver) {
        replacementCoordinator.receiver(replacementPending);
      } else if (replacementPending !== pending) {
        replacementCoordinator.pending.push(replacementPending);
      }
    }
  }

  function finishPendingActionable(owner: SessionGeneration, pending: PendingActionableClose): void {
    clearReplacementHandoff(pending);
    const index = owner.pendingActionables.findIndex((item) => item.token === pending.token);
    if (index >= 0) owner.pendingActionables.splice(index, 1);
    owner.cleanupFailure = "";
  }

  function surfaceCleanupFailure(
    owner: SessionGeneration,
    error: unknown,
  ): void {
    const detail = error instanceof Error ? error.message : String(error);
    if (owner.cleanupFailure === detail) return;
    owner.cleanupFailure = detail;
    surfaceFailure(owner, `watcher: FAILED - omp extension could not clear a delivered replacement-session actionable wake\n${detail}`);
  }

  function schedulePendingCleanup(owner: SessionGeneration): void {
    if (!generationIsLive(owner) || owner.cleanupTimer) return;
    const timer = setTimeout(() => {
      if (owner.cleanupTimer === timer) owner.cleanupTimer = null;
      void processPendingActionables(owner);
    }, retryDelay(1));
    timer.unref();
    owner.cleanupTimer = timer;
  }

  async function processPendingActionables(owner: SessionGeneration): Promise<void> {
    if (!generationIsLive(owner) || owner.restoring || owner.pendingActionables.length === 0) return;
    owner.restoring = true;
    const attemptedCleanup = new Set<string>();
    try {
      while (generationIsLive(owner) && owner.pendingActionables.length > 0) {
        for (const delivered of owner.pendingActionables.filter((item) => item.delivered && !attemptedCleanup.has(item.token))) {
          attemptedCleanup.add(delivered.token);
          try {
            finishPendingActionable(owner, delivered);
          } catch (error) {
            surfaceCleanupFailure(owner, error);
          }
        }
        // A record omp has accepted but not consumed is neither redelivered
        // nor finished here: consumption finishes it, replacement replays it.
        const pending = owner.pendingActionables.find(
          (item) => !item.delivered && !owner.unconsumedWakes.has(item.token),
        );
        if (!pending) break;
        const existingClaim = replacementCoordinator.deliveries.get(pending.token);
        if (existingClaim && existingClaim.owner !== owner) {
          const settlement = await existingClaim.settlement;
          if (!generationIsLive(owner)) return;
          if (settlement === "delivered") {
            pending.delivered = true;
            continue;
          }
          if (replacementCoordinator.deliveries.get(pending.token) === existingClaim) {
            replacementCoordinator.deliveries.delete(pending.token);
          }
        }
        let settleClaim: (settlement: "delivered" | "failed") => void = () => {};
        const settlement = new Promise<"delivered" | "failed">((resolveSettlement) => {
          settleClaim = resolveSettlement;
        });
        const deliveryClaim = { owner, settlement };
        replacementCoordinator.deliveries.set(pending.token, deliveryClaim);
        const releaseClaim = (): void => {
          if (replacementCoordinator.deliveries.get(pending.token) === deliveryClaim) {
            replacementCoordinator.deliveries.delete(pending.token);
          }
        };
        try {
          // A new restoration supersedes whatever became of the previous
          // successor; only a failure during this delivery is retried after it.
          owner.deferredClose = null;
          const restoration = await restoreAfterActionableClose(owner, pending.predecessorArmPid);
          if (!generationIsLive(owner)) {
            settleClaim("failed");
            releaseClaim();
            return;
          }
          const message = restoration.failure ? `${pending.message}\n\n${restoration.failure}` : pending.message;
          // Bound delivery so a persistent or rotating set of recurring alerts
          // cannot take one supervisor turn per watcher cycle. Each event and
          // the whole session are counted inside their own rolling windows, so
          // interleaving distinct events cannot reset one another and delivery
          // resumes on its own once a window rolls. A suppressed record is
          // settled here, but its durable queue row is untouched, so the drain
          // still presents it and its acknowledgement still clears it.
          const eventKey = wakeEventKey(pending.message);
          const now = Date.now();
          const recent = (owner.wakeKeyDeliveries.get(eventKey) ?? []).filter(
            (at) => now - at < followUpWindowMs,
          );
          const globalRecent = owner.wakeDeliveryTimes.filter(
            (at) => now - at < globalFollowUpWindowMs,
          );
          if (owner.wakeGlobalCeilingNotified && globalRecent.length < globalFollowUpCeiling) {
            owner.wakeGlobalCeilingNotified = false;
          }
          let notice = "";
          let globalNotice = false;
          let suppress = false;
          if (globalRecent.length >= globalFollowUpCeiling) {
            if (owner.wakeGlobalCeilingNotified) {
              suppress = true;
            } else {
              globalNotice = true;
              notice = wakeGlobalCeilingNotice(globalRecent.length + 1);
            }
          } else if (recent.length >= followUpCeiling) {
            if (owner.wakeKeyCeilingNotified.has(eventKey)) {
              suppress = true;
            } else {
              notice = wakeKeyCeilingNotice(recent.length + 1, eventKey);
            }
          } else {
            owner.wakeKeyCeilingNotified.delete(eventKey);
            recent.push(now);
          }
          owner.wakeKeyDeliveries.set(eventKey, recent);
          owner.wakeDeliveryTimes = globalRecent;
          if (suppress) {
            settleClaim("delivered");
            pending.delivered = true;
            try {
              finishPendingActionable(owner, pending);
            } catch (error) {
              surfaceCleanupFailure(owner, error);
            }
            releaseClaim();
            continue;
          }
          const delivered = await deliverActionableWake(
            owner,
            notice || message,
            pending,
            restoration.recovery,
          );
          if (!delivered) {
            settleClaim("failed");
            releaseClaim();
            return;
          }
          // Only a delivered notice closes the event: a failed one is retried
          // by the next identical close instead of suppressing silently.
          owner.wakeDeliveryTimes.push(now);
          if (globalNotice) {
            owner.wakeGlobalCeilingNotified = true;
          } else if (notice) {
            owner.wakeKeyCeilingNotified.add(eventKey);
          }
          recordDeliveryLatency(pending, message);
          const awaitingConsumption = owner.unconsumedWakes.has(pending.token);
          if (awaitingConsumption && !generationIsLive(owner)) {
            // omp accepted the follow-up, then the session was replaced before
            // this continuation ran: the shutdown persisted the still-pending
            // record, so a replacement waiting on this claim must replay it.
            settleClaim("failed");
            releaseClaim();
            return;
          }
          settleClaim("delivered");
          if (!awaitingConsumption) {
            // omp consumed it before this ran.
            pending.delivered = true;
            try {
              finishPendingActionable(owner, pending);
            } catch (error) {
              surfaceCleanupFailure(owner, error);
            }
          }
          releaseClaim();
        } catch (error) {
          settleClaim("failed");
          releaseClaim();
          throw error;
        }
      }
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      surfaceFailure(owner, `watcher: FAILED - omp extension could not deliver an actionable wake\n${detail}`);
    } finally {
      if (generationIsLive(owner)) {
        owner.restoring = false;
        if (owner.pendingActionables.some((pending) => pending.delivered)) schedulePendingCleanup(owner);
        // No bare arm is launched here. A generation without a child at this
        // point has either delivered a typed restoration failure after its
        // bounded retries, which hands repair to main through fm_watch_arm_omp
        // (one more silent launch past the bound could hold a hung child that
        // the repair call would then report as "unchanged"), or lost a
        // verified successor during the delivery, which takes the ordinary
        // bounded, lock-checked retry it would have taken had the pipeline
        // been idle.
        const deferred = owner.deferredClose;
        owner.deferredClose = null;
        if (deferred && !liveArmChild(owner) && !owner.retryTimer) {
          scheduleRetry(owner, deferred.message, deferred.predecessorArmPid);
        }
      }
    }
  }

  const receiveReplacementActionable: ReplacementActionableReceiver = (pending) => {
    if (!generationIsLive(generation)) return;
    enqueuePendingActionable(generation, pending);
    void processPendingActionables(generation);
  };

  function retryDelay(attempt: number): number {
    return Math.min(retryMaxMs, retryBaseMs * 2 ** Math.max(0, attempt - 1));
  }

  function waitForRetry(attempt: number): Promise<void> {
    return new Promise((resolveRetry) => {
      const timer = setTimeout(resolveRetry, retryDelay(attempt));
      timer.unref();
    });
  }

  function waitForReadiness(armChild: ChildProcess): Promise<boolean> {
    const readiness = armReadiness.get(armChild);
    if (!readiness) return Promise.resolve(false);
    const timeout = armHostMode.get(armChild) ? hostReadyTimeoutMs : armReadyTimeoutMs;
    return new Promise((resolveReady) => {
      const timer = setTimeout(() => resolveReady(false), timeout);
      timer.unref();
      void readiness.then((ready) => {
        clearTimeout(timer);
        resolveReady(ready);
      });
    });
  }

  async function retireArm(armChild: ChildProcess | null): Promise<boolean> {
    if (!armChild) return true;
    armRetired.add(armChild);
    armChild.kill("SIGTERM");
    const closed = armClose.get(armChild);
    if (!closed) return false;
    return new Promise((resolveRetired) => {
      const timer = setTimeout(() => resolveRetired(false), armRetireTimeoutMs);
      timer.unref();
      void closed.then(() => {
        clearTimeout(timer);
        resolveRetired(true);
      });
    });
  }

  async function restoreAfterActionableClose(owner: SessionGeneration, predecessorArmPid: string): Promise<{
    failure: string;
    recovery?: { generation: string; watcherPid: string };
  }> {
    let failure = "";
    for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
      if (!generationIsLive(owner)) return { failure: "" };
      const replacement = startArm(owner, predecessorArmPid);
      const successorChild = owner.child;
      if (replacement.ok && successorChild && await waitForReadiness(successorChild)) {
        return { failure: "", recovery: armRecovery.get(successorChild) };
      }
      if (replacement.ok) {
        failure = "watcher: FAILED - omp extension could not verify a ready successor watcher";
        if (!(await retireArm(successorChild))) {
          return {
            failure: `${failure}\nwatcher: FAILED - omp extension could not restore watcher continuity because the unready successor arm did not exit within ${armRetireTimeoutMs}ms`,
          };
        }
      } else {
        failure = /(?:read-only|no live session)/.test(replacement.message)
          ? `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${replacement.message}`
          : `watcher: FAILED - omp extension could not start the successor watcher cycle\n${replacement.message}`;
        if (/(?:read-only|no live session)/.test(replacement.message)) break;
      }
      if (attempt === retryLimit) break;
      await waitForRetry(attempt + 1);
    }
    return { failure: `${failure}\nwatcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries` };
  }

  function scheduleRetry(owner: SessionGeneration, message: string, predecessorArmPid: string): void {
    if (!generationIsLive(owner) || liveArmChild(owner) || owner.retryTimer) return;
    const ownership = lockOwnership();
    if (ownership !== "owned") {
      surfaceFailure(owner, `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${message}`);
      return;
    }
    owner.retryFailures += 1;
    if (owner.retryFailures > retryLimit) {
      surfaceFailure(owner, `watcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries\n${message}`);
      return;
    }
    const timer = setTimeout(() => {
      if (owner.retryTimer === timer) owner.retryTimer = null;
      if (!generationIsLive(owner)) return;
      const result = startArm(owner, predecessorArmPid);
      if (!result.ok) {
        surfaceFailure(owner, `watcher: FAILED - omp extension could not launch a continuity retry\n${result.message}`);
      }
    }, retryDelay(owner.retryFailures));
    timer.unref();
    owner.retryTimer = timer;
  }

  function startArm(owner: SessionGeneration, predecessorArmPid = ""): ArmResult {
    if (!generationIsLive(owner)) return { ok: false, message: shuttingDownMessage };
    const ownership = lockOwnership();
    if (ownership === "other") return { ok: false, message: "watcher: read-only - session lock is held by another firstmate session" };
    if (ownership === "missing") {
      return {
        ok: false,
        message: "watcher: not armed - no live session holds the lock; run bin/fm-session-start.sh to reclaim it, then call fm_watch_arm_omp to re-arm",
      };
    }
    markLoaded();
    const stale = owner.child;
    if (stale && !liveArmChild(owner)) {
      // A dead-but-unclosed child is an empty slot. Retire it before the new
      // arm takes the field so its late close cannot deliver a stale wake, and
      // its release cannot clobber the successor below.
      armRetired.add(stale);
      owner.child = null;
    }
    if (liveArmChild(owner)) {
      return {
        ok: true,
        message: `watcher: unchanged - omp extension already owns an arm child; no manual re-arm needed; ${repairOnlyHint}`,
      };
    }
    if (owner.retryTimer) {
      return {
        ok: true,
        message: `watcher: unchanged - omp extension already owns a scheduled continuity retry; no manual re-arm needed; ${repairOnlyHint}`,
      };
    }
    const id = ++owner.seq;
    const hostMode = hostModeEnabled();
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      FM_HOME: fmHome,
      FM_ROOT_OVERRIDE: fmRoot,
      FM_CONFIG_OVERRIDE: config,
      FM_WATCH_ARM_SCRIPT: hostMode ? hostScript : armScript,
      FM_WATCH_PREDECESSOR_ARM_PID: predecessorArmPid,
    };
    if (hostMode) env.FM_SUPERVISION_HOST_PRIMARY = "omp";
    const command = hostMode ? "exec \"$FM_WATCH_ARM_SCRIPT\" park --restart" : "exec \"$FM_WATCH_ARM_SCRIPT\" --restart";
    const armChild = spawn("bash", ["-lc", `config_dir="\${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"; [ -f "$config_dir/x-mode.env" ] && . "$config_dir/x-mode.env"; ${command}`], {
      cwd: fmRoot,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    armHostMode.set(armChild, hostMode);
    owner.child = armChild;
    let stdout = "";
    let stderr = "";
    let settled = false;
    let readinessSettled = false;
    let verified = false;
    let resolveReadiness: (ready: boolean) => void = () => {};
    let resolveClosed: () => void = () => {};
    const readiness = new Promise<boolean>((resolveReady) => {
      resolveReadiness = resolveReady;
    });
    armReadiness.set(armChild, readiness);
    const closed = new Promise<void>((resolveClosedChild) => {
      resolveClosed = resolveClosedChild;
    });
    armClose.set(armChild, closed);
    const settleReadiness = (ready: boolean): void => {
      if (readinessSettled) return;
      readinessSettled = true;
      verified = ready;
      resolveReadiness(ready);
    };
    const observeEstablishedArm = (): void => {
      const combined = `${stdout}\n${stderr}`;
      const recovery = combined.match(/^watcher: started pid=([0-9]+).* recovery-generation=([A-Za-z0-9._-]+)$/m);
      if (recovery) armRecovery.set(armChild, { watcherPid: recovery[1], generation: recovery[2] });
      if (/^watcher: (?:started|attached)\b/m.test(combined)) {
        settleReadiness(true);
      }
      if (hostMode) return;
      const reason = completedActionableLine(stdout) || completedActionableLine(stderr);
      if (reason && !armPendingActionable.has(armChild)) {
        const pending = createPendingActionable(reason, String(armChild.pid ?? ""));
        armPendingActionable.set(armChild, pending);
        enqueuePendingActionable(owner, pending);
      }
    };
    const releaseChild = (): void => {
      if (owner.child === armChild) owner.child = null;
    };
    armChild.stdout.on("data", (chunk: Buffer) => {
      stdout += chunk.toString();
      observeEstablishedArm();
    });
    armChild.stderr.on("data", (chunk: Buffer) => {
      stderr += chunk.toString();
      observeEstablishedArm();
    });
    armChild.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      releaseChild();
      // A retired child - one the extension stopped, or a dead-but-unclosed
      // slot replaced by a newer arm - has no wake or retry left to contribute.
      if (armRetired.has(armChild)) return;
      const classification = classifyClose(hostMode, stdout, stderr, code, signal);
      const predecessor = String(armChild.pid ?? "");
      if (classification.kind === "actionable") {
        const pending = armPendingActionable.get(armChild) ?? createPendingActionable(classification.message, predecessor);
        enqueuePendingActionable(owner, pending);
        if (!generationIsLive(owner)) return;
        owner.retryFailures = 0;
        void processPendingActionables(owner);
        return;
      }
      if (!generationIsLive(owner)) return;
      if (owner.restoring) {
        // The pipeline is still delivering the wake this successor was
        // started for. A verified successor that failed on its own keeps its
        // bounded retry for the end of that delivery; an unready child closing
        // here was retired by the restoration itself.
        if (verified && !armRetired.has(armChild)) {
          owner.deferredClose = { message: classification.message, predecessorArmPid: predecessor };
        }
        return;
      }
      scheduleRetry(owner, classification.message, predecessor);
    });
    armChild.on("error", (error: Error) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      releaseChild();
      if (armRetired.has(armChild)) return;
      if (!generationIsLive(owner)) return;
      if (owner.restoring) return;
      scheduleRetry(owner, `watcher: FAILED - omp extension arm child ${id} failed: ${error.message}`, String(armChild.pid ?? ""));
    });
    return {
      ok: true,
      message: `watcher: started omp extension arm child ${id}; future ordinary re-arms are automatic; ${repairOnlyHint}`,
    };
  }

  function activateOwnedWatch(owner: SessionGeneration): ArmResult {
    if (!generationIsLive(owner)) return { ok: false, message: shuttingDownMessage };
    if (lockOwnership() !== "owned") return startArm(owner);
    replacementCoordinator.receiver = receiveReplacementActionable;
    let pending: PendingActionableClose[] = [];
    let loadFailure = "";
    try {
      pending = loadReplacementHandoff();
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      loadFailure = `watcher: FAILED - omp extension could not load a replacement-session actionable wake\n${detail}`;
    }
    const inProcessPending = replacementCoordinator.pending.splice(0);
    // One summary wake for a whole replayed batch, never one turn per row.
    for (const actionable of coalesceSessionStartPending([...pending, ...inProcessPending])) {
      enqueuePendingActionable(owner, actionable);
    }
    if (owner.pendingActionables.length > 0) {
      if (loadFailure) surfaceFailure(owner, loadFailure);
      const armResult = startArm(owner, owner.pendingActionables[0].predecessorArmPid);
      if (!armResult.ok) {
        surfaceFailure(owner, `watcher: FAILED - omp extension could not arm before replacement wake delivery\n${armResult.message}`);
      }
      void processPendingActionables(owner);
      return armResult;
    }
    const result = startArm(owner);
    if (loadFailure) surfaceFailure(owner, `${loadFailure}\n${result.message}`);
    return result;
  }

  pi.on?.("before_agent_start", (event) => {
    consumeWake(generation, String((event as { prompt?: unknown })?.prompt ?? ""));
  });
  pi.on?.("message_start", (event) => {
    const message = (event as { message?: { role?: unknown; content?: unknown } })?.message;
    if (!message || message.role !== "user") return;
    consumeWake(generation, userMessageText(message.content));
  });

  pi.on?.("session_start", async () => {
    reviveStoppedGeneration();
    markLoaded();
    if (lockOwnership() !== "owned" && !reclaimProvablyStaleLock()) return;
    markLoaded();
    activateOwnedWatch(generation);
  });
  pi.on?.("session_shutdown", async () => {
    // omp carries no shutdown reason (verified: `reason` is undefined), so the
    // replacement handoff is always persisted when anything is pending; a
    // terminal quit then merely replays an already-drained wake next start.
    if (replacementCoordinator.receiver === receiveReplacementActionable) replacementCoordinator.receiver = null;
    await stopSessionGeneration(generation, true);
  });

  pi.registerCommand?.("fm-watch-arm-omp", {
    description: "Arm firstmate watcher supervision through the omp extension instead of foreground bash.",
    handler: async (_args, ctx) => {
      const result = activateOwnedWatch(reviveStoppedGeneration());
      ctx?.ui?.notify?.(result.message, result.ok ? "info" : "warning");
    },
  });

  pi.registerTool?.({
    name: "fm_watch_arm_omp",
    label: "Arm firstmate watcher",
    description: "Start the first required omp watcher cycle, or repair one only after a notification says the cycle is missing, failed, or unhealthy. Do not call after ordinary work or ordinary notifications; the omp extension re-arms automatically. Never run bin/fm-watch-arm.sh through bash.",
    promptSnippet: "Start the first required omp watcher cycle or repair a cycle reported missing, failed, or unhealthy; ordinary re-arming is automatic.",
    promptGuidelines: [
      "Call fm_watch_arm_omp only for the first required cycle or after a notification says the cycle is missing, failed, or unhealthy. Do not call it after ordinary work, turn completion, or ordinary signal, stale, check, or heartbeat handling because the omp extension owns re-arming. Never run bin/fm-watch-arm.sh through bash.",
    ],
    parameters: Type.Object({}),
    execute: async () => {
      const result = activateOwnedWatch(reviveStoppedGeneration());
      return {
        content: [{ type: "text", text: result.message }],
        details: result,
      };
    },
  });

  markLoaded();
}
