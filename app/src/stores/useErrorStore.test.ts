import { beforeEach, describe, expect, it } from "vitest";
import {
  advanceSeenUntil,
  countUnseen,
  isKnownHarmless,
  isSeen,
  laterSeenUntil,
  parseSeenUntil,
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
  const mark = { system: "2026-12-15T16:00:00.000Z" };

  it("counts an entry newer than what was looked at", () => {
    expect(isSeen(entry({ timestamp: "2026-12-15T16:21:12.000Z" }), mark)).toBe(false);
    expect(countUnseen([entry({ timestamp: "2026-12-15T16:21:12.000Z" })], mark)).toBe(1);
  });

  it("does not count an entry at or before what was looked at", () => {
    expect(isSeen(entry({ timestamp: "2026-12-15T16:00:00.000Z" }), mark)).toBe(true);
    expect(isSeen(entry({ timestamp: "2026-12-15T09:55:00.000Z" }), mark)).toBe(true);
  });

  it("never counts a known-harmless event, however new", () => {
    expect(countUnseen([entry({ timestamp: "2026-12-15T16:21:12.000Z", meta: harmless })], mark)).toBe(0);
    expect(countUnseen([entry({ meta: harmless })], {})).toBe(0);
  });

  it("keeps the two sources apart", () => {
    const app = entry({ source: "app", timestamp: "2026-12-15T10:00:00.000Z" });
    expect(isSeen(app, mark)).toBe(false);
    expect(isSeen(app, { app: "2026-12-15T10:00:00.000Z" })).toBe(true);
  });

  it("counts everything when nothing was ever looked at, or the timestamp is unreadable", () => {
    expect(countUnseen([entry(), entry({ id: "e-2" })], {})).toBe(2);
    expect(isSeen(entry({ timestamp: "not a date" }), mark)).toBe(false);
    expect(isSeen(entry(), { system: "not a date" })).toBe(false);
  });
});

describe("advanceSeenUntil", () => {
  it("moves each source's mark to the newest entry looked at", () => {
    const next = advanceSeenUntil(
      [
        entry({ timestamp: "2026-12-15T09:55:00.000Z" }),
        entry({ timestamp: "2026-12-15T16:21:12.000Z" }),
        entry({ source: "app", timestamp: "2026-12-15T12:00:00.000Z" }),
      ],
      {},
    );
    expect(next).toEqual({ system: "2026-12-15T16:21:12.000Z", app: "2026-12-15T12:00:00.000Z" });
  });

  it("never moves a mark backwards", () => {
    const prev = { system: "2026-12-15T17:00:00.000Z" };
    expect(advanceSeenUntil([entry({ timestamp: "2026-12-15T16:21:12.000Z" })], prev)).toEqual(prev);
  });

  it("skips unreadable timestamps", () => {
    expect(advanceSeenUntil([entry({ timestamp: "garbage" })], {})).toEqual({});
  });
});

describe("parseSeenUntil", () => {
  it("reads what markAllSeen writes", () => {
    const value = { system: "2026-12-15T16:21:12.000Z", app: "2026-12-15T12:00:00.000Z" };
    expect(parseSeenUntil(JSON.stringify(value))).toEqual(value);
  });

  it("treats anything else as nothing seen, without throwing", () => {
    expect(parseSeenUntil(null)).toEqual({});
    expect(parseSeenUntil("")).toEqual({});
    expect(parseSeenUntil("{not json")).toEqual({});
    expect(parseSeenUntil("[1,2]")).toEqual({});
    expect(parseSeenUntil('"2026-12-15"')).toEqual({});
    expect(parseSeenUntil(JSON.stringify({ system: "not a date", app: 42, other: "2026-12-15T00:00:00Z" }))).toEqual({});
  });
});

describe("laterSeenUntil", () => {
  it("keeps, per source, whichever mark is later", () => {
    expect(
      laterSeenUntil(
        { system: "2026-12-15T16:00:00.000Z", app: "2026-12-15T12:00:00.000Z" },
        { system: "2026-12-15T17:00:00.000Z", app: "2026-12-15T11:00:00.000Z" },
      ),
    ).toEqual({ system: "2026-12-15T17:00:00.000Z", app: "2026-12-15T12:00:00.000Z" });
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
  const crash = (timestamp: string): ErrorInput => ({
    source: "system",
    severity: "error",
    timestamp,
    title: "Faulting application name: example.exe",
    detail: timestamp,
    origin: "Application Error",
  });

  beforeEach(() => {
    useErrorStore.setState({ entries: [], seenUntil: {}, fetchError: null });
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
});
