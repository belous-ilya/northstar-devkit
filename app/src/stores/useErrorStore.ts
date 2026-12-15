import { create } from "zustand";

/**
 * Central error/diagnostics store.
 *
 * Two distinct streams share one shape so a single UI can render both:
 * - "system": Windows Event Log Critical/Error entries, fetched from the
 *   sidecar's errors.system RPC (a Get-WinEvent query - see
 *   core/DevKit-Errors.ps1).
 * - "app": DevKit's own failures - Rust/sidecar lines parsed out of
 *   %LOCALAPPDATA%\NorthstarDevKit\logs\devkit.log via errors.app, PLUS
 *   frontend faults captured live in-process (window.onerror, unhandled
 *   promise rejections, React render crashes via ErrorBoundary, and
 *   failed rpcCall round-trips).
 *
 * Entries are deduplicated by `dedupeKey`: an identical fault seen N
 * times becomes ONE entry with count=N and the newest occurrence's
 * `timestamp`, rather than N rows burying everything else. That matters
 * because a broken poll can fire every 2 seconds indefinitely.
 *
 * "Unseen" (the badge) means: not a known-harmless Windows event, and a
 * fault the user has not looked at since it last happened. What they looked
 * at is kept per fault (dedupeKey -> newest occurrence seen) in
 * localStorage, so it survives a restart and a "Clear all" - before, both
 * made the whole last 24 hours "new" again.
 */

export type ErrorSource = "system" | "app";
export type ErrorSeverity = "critical" | "error" | "warning";

export interface ErrorEntry {
  /** Stable id for React keys and dismissal. */
  id: string;
  source: ErrorSource;
  severity: ErrorSeverity;
  /** ISO 8601. For deduped entries this is the MOST RECENT occurrence. */
  timestamp: string;
  /** One-line summary shown in the list. */
  title: string;
  /** Full text: event message, stack trace, sidecar detail, etc. */
  detail: string;
  /** Where it came from: an event provider, a component name, an RPC method. */
  origin?: string;
  /** Occurrences collapsed into this entry (>=1). */
  count: number;
  /** Identical faults share this key - see the dedupe note above. */
  dedupeKey: string;
  /** Anything source-specific worth showing in the detail view. */
  meta?: Record<string, unknown>;
  /**
   * The producer had no time for this occurrence, so `timestamp` is when
   * DevKit received it, not when it happened.
   */
  timeIsArrival?: boolean;
}

/** An entry as reported by a producer - the store fills in id/count/dedupeKey. */
export type ErrorInput = Omit<ErrorEntry, "id" | "count" | "dedupeKey"> & {
  dedupeKey?: string;
};

/** Per fault (dedupeKey), the newest occurrence time the user has looked at, in ms since the epoch. */
export type SeenMarks = Record<string, number>;

interface ErrorState {
  entries: ErrorEntry[];
  /** What the user has already looked at - drives the unseen badge. Persisted. */
  seen: SeenMarks;
  /** Most recent errors.system / errors.app fetch failure, if any. */
  fetchError: string | null;

  record: (input: ErrorInput) => void;
  recordMany: (inputs: ErrorInput[]) => void;
  dismiss: (id: string) => void;
  clearSource: (source: ErrorSource) => void;
  clearAll: () => void;
  markAllSeen: () => void;
  setFetchError: (message: string | null) => void;
  unseenCount: () => number;
}

/** Hard ceiling so a runaway producer can never grow this unbounded. */
const MAX_ENTRIES = 500;

function defaultDedupeKey(input: ErrorInput): string {
  // Title + origin + severity is a good identity for "the same fault
  // happening again"; detail is deliberately excluded because stack
  // traces and event messages often carry per-occurrence noise
  // (timestamps, pids, addresses) that would defeat deduplication.
  return `${input.source}|${input.severity}|${input.origin ?? ""}|${input.title}`;
}

function makeId(): string {
  try {
    return crypto.randomUUID();
  } catch {
    return `err-${Math.random().toString(36).slice(2)}`;
  }
}

/** Milliseconds since the epoch, or null for a timestamp that doesn't parse. */
function timeOf(iso: string | undefined): number | null {
  if (!iso) return null;
  const t = Date.parse(iso);
  return Number.isNaN(t) ? null : t;
}

/**
 * A Windows event core/DevKit-Errors.ps1 classified as known-harmless
 * (boot-time firewall/BitLocker noise, a service "crashing" as Windows shut
 * down). The Error Center hides these by default and the badge never counts
 * them; the sidecar still sends them, demoted to warning, with a note.
 */
export function isKnownHarmless(entry: Pick<ErrorEntry, "meta">): boolean {
  return entry.meta?.knownTransient === true;
}

/**
 * When the entry's fault last HAPPENED, or null when its timestamp says
 * nothing about that: a collector-failure row is re-stamped "now" on every
 * poll, and a wire entry without a usable time gets the time it arrived.
 * For those, having looked at the fault recently is what counts - comparing
 * their times would re-light the badge on every poll (see SEEN_WITHOUT_TIME_MS).
 */
function occurrenceTime(entry: Pick<ErrorEntry, "timestamp" | "meta" | "timeIsArrival">): number | null {
  if (entry.timeIsArrival === true || entry.meta?.collectorFailure === true) return null;
  return timeOf(entry.timestamp);
}

/**
 * True when the user has already looked at this fault's newest occurrence.
 * Tracked per fault (dedupeKey), not per source: DevKit errors arrive from
 * two producers out of time order (live captures now, log lines up to two
 * minutes later), and one "seen up to" time per source let a late log line
 * land already marked seen.
 */
export function isSeen(
  entry: Pick<ErrorEntry, "dedupeKey" | "timestamp" | "meta" | "timeIsArrival">,
  seen: SeenMarks,
  now: number = Date.now(),
): boolean {
  const mark = seen[entry.dedupeKey];
  if (mark === undefined) return false;
  const t = occurrenceTime(entry);
  if (t === null) return now - mark < SEEN_WITHOUT_TIME_MS;
  return t <= mark;
}

/**
 * How long looking at a fault with no occurrence time keeps it seen. Its
 * time cannot say whether it happened again, so a failure that persists, or
 * comes back next week under the same title, lights the badge again once
 * this has passed since it was last looked at - at most once a day.
 */
const SEEN_WITHOUT_TIME_MS = 24 * 60 * 60 * 1000;

/** The badge number: entries that are neither known-harmless nor already seen. */
export function countUnseen(entries: ErrorEntry[], seen: SeenMarks, now: number = Date.now()): number {
  return entries.reduce((n, e) => (isKnownHarmless(e) || isSeen(e, seen, now) ? n : n + 1), 0);
}

/** Faults remembered as seen, at most - the oldest marks go first. */
const MAX_SEEN_MARKS = 1000;

/** Keeps the newest MAX_SEEN_MARKS marks, so the persisted map cannot grow without bound. */
function pruneSeenMarks(marks: SeenMarks): SeenMarks {
  const keys = Object.keys(marks);
  if (keys.length <= MAX_SEEN_MARKS) return marks;
  const kept = keys.sort((a, b) => marks[b] - marks[a]).slice(0, MAX_SEEN_MARKS);
  const out: SeenMarks = {};
  for (const key of kept) out[key] = marks[key];
  return out;
}

/**
 * The marks after the user has looked at `entries`: each fault's mark moves
 * up to its newest occurrence and never back. A fault with no occurrence
 * time is marked with `now`, which only orders it for pruning.
 */
export function markSeen(entries: ErrorEntry[], prev: SeenMarks, now: number = Date.now()): SeenMarks {
  const next: SeenMarks = { ...prev };
  for (const e of entries) {
    const t = occurrenceTime(e) ?? now;
    const current = next[e.dedupeKey];
    if (current === undefined || t > current) next[e.dedupeKey] = t;
  }
  return pruneSeenMarks(next);
}

/** Per fault, whichever of the two marks is later. */
export function mergeSeenMarks(a: SeenMarks, b: SeenMarks): SeenMarks {
  const out: SeenMarks = { ...a };
  for (const [key, t] of Object.entries(b)) {
    const current = out[key];
    if (current === undefined || t > current) out[key] = t;
  }
  return pruneSeenMarks(out);
}

const SEEN_MARKS_KEY = "devkit.errorCenter.seen.v1";

/** Even reaching for `window.localStorage` throws when site data is blocked (and there is no window in tests). */
function storage(): Storage | null {
  try {
    return window.localStorage ?? null;
  } catch {
    return null;
  }
}

/** The persisted marks, keeping only finite numbers. Never throws: a bad value means "nothing seen". */
export function parseSeenMarks(raw: string | null): SeenMarks {
  if (!raw) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const out: SeenMarks = {};
    for (const [key, value] of Object.entries(parsed as Record<string, unknown>)) {
      if (typeof value === "number" && Number.isFinite(value)) out[key] = value;
    }
    return pruneSeenMarks(out);
  } catch {
    return {};
  }
}

function loadSeenMarks(): SeenMarks {
  try {
    return parseSeenMarks(storage()?.getItem(SEEN_MARKS_KEY) ?? null);
  } catch {
    return {};
  }
}

/**
 * Writes `value` merged with what is already stored - another window may
 * have marked more since this one last read it, and a plain write would
 * move that window's marks back - and returns what was written.
 */
function saveSeenMarks(value: SeenMarks): SeenMarks {
  const merged = mergeSeenMarks(loadSeenMarks(), value);
  try {
    storage()?.setItem(SEEN_MARKS_KEY, JSON.stringify(merged));
  } catch {
    // Quota or blocked storage: the badge just forgets across a restart.
  }
  return merged;
}

function merge(entries: ErrorEntry[], input: ErrorInput): ErrorEntry[] {
  const key = input.dedupeKey ?? defaultDedupeKey(input);
  const existing = entries.findIndex((e) => e.dedupeKey === key);
  if (existing >= 0) {
    const prev = entries[existing];
    // Keep the newest occurrence's timestamp and detail - when something is
    // failing repeatedly, the latest instance is the useful one. Compared,
    // not assumed: errors.system answers newest-first, so within one batch
    // the OLDER occurrence arrives second, and taking it blindly made a
    // boot-time event logged minutes ago read "6h ago".
    const inputTime = timeOf(input.timestamp);
    const prevTime = timeOf(prev.timestamp);
    const inputIsNewer = inputTime !== null && (prevTime === null || inputTime >= prevTime);
    const updated: ErrorEntry = {
      ...prev,
      count: prev.count + 1,
      timestamp: inputIsNewer ? input.timestamp : prev.timestamp,
      detail: inputIsNewer ? input.detail : prev.detail,
      meta: inputIsNewer ? (input.meta ?? prev.meta) : prev.meta,
      timeIsArrival: inputIsNewer ? input.timeIsArrival : prev.timeIsArrival,
    };
    const next = entries.slice();
    next.splice(existing, 1);
    return [updated, ...next];
  }
  const entry: ErrorEntry = { ...input, id: makeId(), count: 1, dedupeKey: key };
  return [entry, ...entries].slice(0, MAX_ENTRIES);
}

export const useErrorStore = create<ErrorState>((set, get) => ({
  entries: [],
  seen: loadSeenMarks(),
  fetchError: null,

  record: (input) => set((s) => ({ entries: merge(s.entries, input) })),

  recordMany: (inputs) =>
    set((s) => {
      let next = s.entries;
      for (const input of inputs) next = merge(next, input);
      return { entries: next };
    }),

  dismiss: (id) => set((s) => ({ entries: s.entries.filter((e) => e.id !== id) })),

  clearSource: (source) => set((s) => ({ entries: s.entries.filter((e) => e.source !== source) })),

  // The seen mark stays: what comes back on the next poll was already seen.
  clearAll: () => set({ entries: [] }),

  markAllSeen: () => set((s) => ({ seen: saveSeenMarks(markSeen(s.entries, s.seen)) })),

  setFetchError: (message) => set({ fetchError: message }),

  unseenCount: () => {
    const { entries, seen } = get();
    return countUnseen(entries, seen);
  },
}));

// Each window has its own store but they share localStorage: looking in one
// window clears the badge in the other too.
try {
  window.addEventListener("storage", (e) => {
    if (e.key !== SEEN_MARKS_KEY) return;
    useErrorStore.setState((s) => ({ seen: mergeSeenMarks(s.seen, parseSeenMarks(e.newValue)) }));
  });
} catch {
  // No window (tests) - nothing to sync.
}
