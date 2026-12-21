// Error text for the Trucks panel save handlers (S211). The generic
// "Couldn't save" copy hid real failures: thrown errors usually carry
// the server's own message (Postgres P0001 raise, PostgREST error,
// network detail), and that message is exactly what support needs to
// see the real cause -- e.g. "That location is not in your company."
// Pure: unit tested by scripts/test_truck_errors.ts.

export function truckSaveErrorText(e: unknown, fallback: string): string {
  const msg =
    e instanceof Error && typeof e.message === "string"
      ? e.message.trim()
      : typeof e === "string"
        ? e.trim()
        : "";
  return msg.length > 0 ? msg : fallback;
}
