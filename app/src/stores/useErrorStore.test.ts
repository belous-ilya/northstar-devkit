import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  countUnseen,
  isKnownHarmless,
  isSeen,
  markSeen,
  mergeSeenMarks,
  parseSeenMarks,
  useErrorStore,
  type ErrorEntry,
  type ErrorInput,
} from "./useErrorStore";

/**
 * What the badge counts and what the list shows. The two complaints these
 * pin: known-harmless boot/shutdown events lit the badge on every boot, and
 * a restart (or "Clear all") made the whole last 24 hours "new" again.
 */

function entry(over: Partial<ErrorEntry> = {}): ErrorEntry {
  return {
    id: "e-1",
    source: "system",
    severity: "error",
    timestamp: "2026-12-15T16:21:12.000Z",
    title: "The OpenSSH SSH Server service terminated unexpectedly.",
    detail: "",
    origin: "Service Control Manager",
    count: 1,
    dedupeKey: "k",
    ...over,
  };
}

const ms = (iso: string) => Date.parse(iso);
const harmless = { knownTransient: true };

describe("isKnownHarmless", () => {
  it("is true only for the sidecar's knownTransient flag", () => {
    expect(isKnownHarmless(entry({ meta: harmless }))).toBe(true);
    expect(isKnownHarmless(entry({ meta: { knownTransient: false } }))).toBe(false);
    expect(isKnownHarmless(entry({ meta: { knownTransient: "true" } }))).toBe(false);
    expect(isKnownHarmless(entry({ meta: undefined }))).toBe(false);
  });
});

describe("isSeen / countUnseen", () => {
  const seen = { k: ms("2026-12-15T16:00:00.000Z") };

  it("counts a fault that happened again after it was looked at", () => {
    expect(isSeen(entry({ timestamp: "2026-12-15T16:21:12.000Z" }), seen)).toBe(false);
    expect(countUnseen([entry({ timestamp: "2026-12-15T16:21:12.000Z" })], seen)).toBe(1);
  });

  it("does not count a fault whose newest occurrence was looked at", () => {
    expect(isSeen(entry({ timestamp: "2026-12-15T16:00:00.000Z" }), seen)).toBe(true);
    expect(isSeen(entry({ timestamp: "2026-12-15T09:55:00.000Z" }), seen)).toBe(true);
  });

  it("counts a different fault however old it is - seen is per fault, not per source", () => {
    // The out-of-order case: a log line older than what was looked at, but
    // never looked at itself.
    expect(isSeen(entry({ dedupeKey: "other", timestamp: "2026-12-15T09:00:00.000Z" }), seen)).toBe(false);
  });

  it("never counts a known-harmless event, however new", () => {
    expect(countUnseen([entry({ timestamp: "2026-12-15T16:21:12.000Z", meta: harmless })], seen)).toBe(0);
    expect(countUnseen([entry({ meta: harmless })], {})).toBe(0);
  });

  it("counts everything when nothing was ever looked at", () => {
    expect(countUnseen([entry(), entry({ id: "e-2", dedupeKey: "k2" })], {})).toBe(2);
  });

  it("goes by having looked at the fault recently when its time is not when it happened", () => {
    // Re-stamped "now" on every poll, or stamped on arrival: comparing times
    // would re-light the badge every poll.
    const later = "2026-12-15T23:59:00.000Z";
    const hourAfter = seen.k + 60 * 60 * 1000;
    expect(isSeen(entry({ timestamp: later, meta: { collectorFailure: true } }), seen, hourAfter)).toBe(true);
    expect(isSeen(entry({ timestamp: later, timeIsArrival: true }), seen, hourAfter)).toBe(true);
    expect(isSeen(entry({ timestamp: "not a date" }), seen, hourAfter)).toBe(true);
    expect(isSeen(entry({ timestamp: later, timeIsArrival: true }), {}, hourAfter)).toBe(false);
  });

  it("lets a fault with no occurrence time light the badge again a day after it was looked at", () => {
    // A collector failure that persists, or comes back next week under the
    // same title, must not stay silent for good.
    const dayAfter = seen.k + 24 * 60 * 60 * 1000;
    expect(isSeen(entry({ meta: { collectorFailure: true } }), seen, dayAfter)).toBe(false);
    expect(countUnseen([entry({ meta: { collectorFailure: true } })], seen, dayAfter)).toBe(1);
  });
});

describe("markSeen", () => {
  it("moves each fault's mark to its newest occurrence", () => {
    const next = markSeen(
      [
        entry({ dedupeKey: "a", timestamp: "2026-12-15T09:55:00.000Z" }),
        entry({ dedupeKey: "b", source: "app", timestamp: "2026-12-15T12:00:00.000Z" }),
      ],
      {},
    );
    expect(next).toEqual({ a: ms("2026-12-15T09:55:00.000Z"), b: ms("2026-12-15T12:00:00.000Z") });
  });

  it("never moves a mark backwards", () => {
    const prev = { k: ms("2026-12-15T17:00:00.000Z") };
    expect(markSeen([entry({ timestamp: "2026-12-15T16:21:12.000Z" })], prev)).toEqual(prev);
  });

  it("marks a fault with no occurrence time at `now`", () => {
    expect(markSeen([entry({ timestamp: "garbage" })], {}, 1234)).toEqual({ k: 1234 });
  });

  it("keeps the newest 1000 marks", () => {
    const many = Array.from({ length: 1005 }, (_, i) => entry({ dedupeKey: `k${i}`, timestamp: new Date(i * 1000).toISOString() }));
    const next = markSeen(many, {});
    expect(Object.keys(next)).toHaveLength(1000);
    expect(next.k0).toBeUndefined();
    expect(next.k1004).toBe(1004 * 1000);
  });
});

describe("parseSeenMarks", () => {
  it("reads what markAllSeen writes", () => {
    const value = { a: ms("2026-12-15T16:21:12.000Z"), "app|error||x": 5 };
    expect(parseSeenMarks(JSON.stringify(value))).toEqual(value);
  });

  it("treats anything else as nothing seen, without throwing", () => {
    expect(parseSeenMarks(null)).toEqual({});
    expect(parseSeenMarks("")).toEqual({});
    expect(parseSeenMarks("{not json")).toEqual({});
    expect(parseSeenMarks("[1,2]")).toEqual({});
    expect(parseSeenMarks('"2026-12-15"')).toEqual({});
    expect(parseSeenMarks(JSON.stringify({ a: "2026-12-15T00:00:00Z", b: null, c: true }))).toEqual({});
  });
});

describe("mergeSeenMarks", () => {
  it("keeps, per fault, whichever mark is later", () => {
    expect(mergeSeenMarks({ a: 2, b: 5 }, { a: 3, b: 4, c: 1 })).toEqual({ a: 3, b: 5, c: 1 });
  });
});

describe("the store", () => {
  const firewall = (timestamp: string, detail: string): ErrorInput => ({
    source: "system",
    severity: "warning",
    timestamp,
    title: "Config Read Failed",
    detail,
    origin: "Microsoft-Windows-Windows Firewall With Advanced Security",
    meta: { knownTransient: true },
  });
  const crash = (timestamp: string, title = "Faulting application name: example.exe"): ErrorInput => ({
    source: "system",
    severity: "error",
    timestamp,
    title,
    detail: timestamp,
    origin: "Application Error",
  });
  const appFault = (timestamp: string, title: string): ErrorInput => ({
    source: "app",
    severity: "error",
    timestamp,
    title,
    detail: title,
    origin: "rpc",
  });

  beforeEach(() => {
    useErrorStore.setState({ entries: [], seen: {}, fetchError: null });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("keeps the newest occurrence when a batch arrives newest-first, as errors.system sends it", () => {
    // The bug: the older occurrence came second and overwrote the newer, so
    // an event logged minutes ago read "6h ago".
    useErrorStore.getState().recordMany([
      firewall("2026-12-15T21:22:00.000Z", "newest"),
      firewall("2026-12-15T19:59:00.000Z", "middle"),
      firewall("2026-12-15T14:55:00.000Z", "oldest"),
    ]);
    const [only] = useErrorStore.getState().entries;
    expect(useErrorStore.getState().entries).toHaveLength(1);
    expect(only.count).toBe(3);
    expect(only.timestamp).toBe("2026-12-15T21:22:00.000Z");
    expect(only.detail).toBe("newest");
  });

  it("still takes a newer occurrence that arrives later", () => {
    useErrorStore.getState().record(crash("2026-12-15T10:00:00.000Z"));
    useErrorStore.getState().record(crash("2026-12-15T11:00:00.000Z"));
    expect(useErrorStore.getState().entries[0].timestamp).toBe("2026-12-15T11:00:00.000Z");
  });

  it("lights the badge for a real fault, never for a known-harmless one", () => {
    useErrorStore.getState().recordMany([firewall("2026-12-15T21:22:00.000Z", "x"), crash("2026-12-15T21:30:00.000Z")]);
    expect(useErrorStore.getState().unseenCount()).toBe(1);
  });

  it("clears the badge once looked at, and lights it again for a new occurrence", () => {
    useErrorStore.getState().record(crash("2026-12-15T10:00:00.000Z"));
    useErrorStore.getState().markAllSeen();
    expect(useErrorStore.getState().unseenCount()).toBe(0);
    useErrorStore.getState().record(crash("2026-12-15T11:00:00.000Z"));
    expect(useErrorStore.getState().unseenCount()).toBe(1);
  });

  it("does not make already-seen entries new again after Clear all brings them back", () => {
    useErrorStore.getState().record(crash("2026-12-15T10:00:00.000Z"));
    useErrorStore.getState().markAllSeen();
    useErrorStore.getState().clearAll();
    // The next poll re-delivers the same event.
    useErrorStore.getState().record(crash("2026-12-15T10:00:00.000Z"));
    expect(useErrorStore.getState().unseenCount()).toBe(0);
  });

  it("lights the badge for a log line that arrives after a newer live capture was looked at", () => {
    // 10:01 a live rpc failure is captured and looked at; 10:02 the log poll
    // delivers a different fault logged at 10:00.
    useErrorStore.getState().record(appFault("2026-12-15T10:01:00.000Z", "rpc failed"));
    useErrorStore.getState().markAllSeen();
    useErrorStore.getState().record(appFault("2026-12-15T10:00:00.000Z", "lane died"));
    expect(useErrorStore.getState().unseenCount()).toBe(1);
  });

  it("does not re-light the badge for a collector failure re-stamped on every poll", () => {
    const failure = (timestamp: string): ErrorInput => ({
      ...appFault(timestamp, "Could not read the Windows Event Log"),
      meta: { collectorFailure: true },
    });
    useErrorStore.getState().record(failure("2026-12-15T10:00:00.000Z"));
    useErrorStore.getState().markAllSeen();
    useErrorStore.getState().record(failure("2026-12-15T10:05:00.000Z"));
    expect(useErrorStore.getState().unseenCount()).toBe(0);
  });

  it("never writes a mark older than one another window already saved", () => {
    const saved = new Map<string, string>();
    vi.stubGlobal("window", {
      localStorage: {
        getItem: (key: string) => saved.get(key) ?? null,
        setItem: (key: string, value: string) => void saved.set(key, value),
      },
    });
    useErrorStore.getState().record(crash("2026-12-15T16:00:00.000Z"));
    const key = useErrorStore.getState().entries[0].dedupeKey;
    // The other window looked later, at 17:00, and saved it.
    saved.set("devkit.errorCenter.seen.v1", JSON.stringify({ [key]: ms("2026-12-15T17:00:00.000Z") }));

    useErrorStore.getState().markAllSeen();

    expect(parseSeenMarks(saved.get("devkit.errorCenter.seen.v1") ?? null)[key]).toBe(ms("2026-12-15T17:00:00.000Z"));
    expect(useErrorStore.getState().seen[key]).toBe(ms("2026-12-15T17:00:00.000Z"));
  });
});
