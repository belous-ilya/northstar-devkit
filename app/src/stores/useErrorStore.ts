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
 * "Unseen" (the badge) means: not a known-harmless Windows event, and newer
 * than what the user last looked at. What they last looked at is a
 * per-source timestamp kept in localStorage, so it survives a restart and a
 * "Clear all" - before, both made the whole last 24 hours "new" again.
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
}

/** An entry as reported by a producer - the store fills in id/count/dedupeKey. */
export type ErrorInput = Omit<ErrorEntry, "id" | "count" | "dedupeKey"> & {
  dedupeKey?: string;
};

/** Per source, the newest entry timestamp (ISO 8601) the user has looked at. */
export type SeenUntil = Partial<Record<ErrorSource, string>>;

interface ErrorState {
  entries: ErrorEntry[];
  /** What the user has already looked at - drives the unseen badge. Persisted. */
  seenUntil: SeenUntil;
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

/** True when the user has already looked at this entry's newest occurrence. */
export function isSeen(entry: Pick<ErrorEntry, "source" | "timestamp">, seenUntil: SeenUntil): boolean {
  const mark = timeOf(seenUntil[entry.source]);
  const t = timeOf(entry.timestamp);
  return mark !== null && t !== null && t <= mark;
}

/** The badge number: entries that are neither known-harmless nor already seen. */
export function countUnseen(entries: ErrorEntry[], seenUntil: SeenUntil): number {
  return entries.reduce((n, e) => (isKnownHarmless(e) || isSeen(e, seenUntil) ? n : n + 1), 0);
}

/** The mark after the user has looked at `entries` - per source, never moving backwards. */
export function advanceSeenUntil(entries: ErrorEntry[], prev: SeenUntil): SeenUntil {
  const next: SeenUntil = { ...prev };
  for (const e of entries) {
    const t = timeOf(e.timestamp);
    if (t === null) continue;
    const current = timeOf(next[e.source]);
    if (current === null || t > current) next[e.source] = new Date(t).toISOString();
  }
  return next;
}

const SEEN_UNTIL_KEY = "devkit.errorCenter.seenUntil.v1";

/** Even reaching for `window.localStorage` throws when site data is blocked (and there is no window in tests). */
function storage(): Storage | null {
  try {
    return window.localStorage ?? null;
  } catch {
    return null;
  }
}

/** The persisted mark, keeping only values that parse. Never throws: a bad value means "nothing seen". */
export function parseSeenUntil(raw: string | null): SeenUntil {
  if (!raw) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const out: SeenUntil = {};
    for (const source of ["system", "app"] as const) {
      const value = (parsed as Record<string, unknown>)[source];
      if (typeof value === "string" && timeOf(value) !== null) out[source] = value;
    }
    return out;
  } catch {
    return {};
  }
}

function loadSeenUntil(): SeenUntil {
  try {
    return parseSeenUntil(storage()?.getItem(SEEN_UNTIL_KEY) ?? null);
  } catch {
    return {};
  }
}

function saveSeenUntil(value: SeenUntil): void {
  try {
    storage()?.setItem(SEEN_UNTIL_KEY, JSON.stringify(value));
  } catch {
    // Quota or blocked storage: the badge just forgets across a restart.
  }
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
  seenUntil: loadSeenUntil(),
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

  markAllSeen: () =>
    set((s) => {
      const seenUntil = advanceSeenUntil(s.entries, s.seenUntil);
      saveSeenUntil(seenUntil);
      return { seenUntil };
    }),

  setFetchError: (message) => set({ fetchError: message }),

  unseenCount: () => {
    const { entries, seenUntil } = get();
    return countUnseen(entries, seenUntil);
  },
}));

/** Per source, whichever of the two marks is later. */
export function laterSeenUntil(a: SeenUntil, b: SeenUntil): SeenUntil {
  const out: SeenUntil = { ...a };
  for (const source of ["system", "app"] as const) {
    const tb = timeOf(b[source]);
    const ta = timeOf(a[source]);
    if (tb !== null && (ta === null || tb > ta)) out[source] = b[source];
  }
  return out;
}

// Each window has its own store but they share localStorage: looking in one
// window clears the badge in the other too.
try {
  window.addEventListener("storage", (e) => {
    if (e.key !== SEEN_UNTIL_KEY) return;
    useErrorStore.setState((s) => ({ seenUntil: laterSeenUntil(s.seenUntil, parseSeenUntil(e.newValue)) }));
  });
} catch {
  // No window (tests) - nothing to sync.
}
