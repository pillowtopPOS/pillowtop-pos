// Truck-panel save errors: truckSaveErrorText surfaces the server's own
// message instead of the generic copy, and every save handler wires it
// in with a console.error so the real cause is no longer invisible.
// Pure logic only, no database. Run: npx tsx scripts/test_truck_errors.ts
import { readFileSync } from "node:fs";
import { truckSaveErrorText } from "../lib/delivery/truckErrors";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

const FALLBACK = "Couldn't save the truck. Please try again.";

check(
  "server message wins over the generic copy",
  truckSaveErrorText(
    new Error("That location is not in your company"),
    FALLBACK
  ) === "That location is not in your company"
);
check(
  "PostgREST-shaped error exposes its message",
  truckSaveErrorText(
    Object.assign(new Error('duplicate key value violates unique constraint "trucks_name_key"'), { code: "23505" }),
    FALLBACK
  ).includes("trucks_name_key")
);
check(
  "empty / missing / non-Error payloads fall back",
  truckSaveErrorText(new Error(""), FALLBACK) === FALLBACK &&
    truckSaveErrorText(new Error("   "), FALLBACK) === FALLBACK &&
    truckSaveErrorText(null, FALLBACK) === FALLBACK &&
    truckSaveErrorText(undefined, FALLBACK) === FALLBACK &&
    truckSaveErrorText({}, FALLBACK) === FALLBACK &&
    truckSaveErrorText(42, FALLBACK) === FALLBACK
);
check(
  "a thrown string is used as the message",
  truckSaveErrorText("raw failure text", FALLBACK) === "raw failure text"
);

// ---------- wiring --------------------------------------------------------
const src = readFileSync("components/delivery/TrucksPanel.tsx", "utf8");
check(
  "all five save handlers show the server message, not the generic copy",
  (src.match(/truckSaveErrorText\(e, SAVE_ERROR\)/g) ?? []).length === 5 &&
    (src.match(/console\.error\(/g) ?? []).length >= 5 &&
    !src.includes("} catch {")
);
check(
  "helper imported from the pure module",
  src.includes('import { truckSaveErrorText } from "@/lib/delivery/truckErrors"')
);

console.log("");
if (failures > 0) {
  console.log(`${failures} check(s) FAILED`);
  process.exit(1);
}
console.log("ALL PASS");
