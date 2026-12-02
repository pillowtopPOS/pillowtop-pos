// In-process checks for the tax turn-on attestation gate in
// lib/journeys/tax. Run: npx tsx scripts/test_tax_turn_on.ts
//
// Mirrors the server gate in upsert_company_tax_settings (198): a flip
// off NONE needs a stored attestation; switching to NONE is free; a
// company already on a provider is grandfathered. Also pins the
// statement version and text so the client constant cannot drift from
// the 198 spec.

import {
  DELIVERY_FEE_BASIS_OPTIONS,
  TAX_ATTESTATION_TEXT,
  TAX_ATTESTATION_VERSION,
  taxAttestationRequired,
} from "../lib/journeys/tax";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// ---- NONE -> provider ----
check(
  "NONE to MANUAL with no attestation requires the statement",
  taxAttestationRequired({
    currentProvider: "NONE",
    nextProvider: "MANUAL",
    hasAttestation: false,
  })
);
check(
  "NONE to TTR with no attestation requires the statement",
  taxAttestationRequired({
    currentProvider: "NONE",
    nextProvider: "TTR",
    hasAttestation: false,
  })
);
check(
  "NONE to MANUAL with an attestation shows the plain confirm",
  !taxAttestationRequired({
    currentProvider: "NONE",
    nextProvider: "MANUAL",
    hasAttestation: true,
  })
);

// ---- switching off is free ----
check(
  "MANUAL to NONE never gates",
  !taxAttestationRequired({
    currentProvider: "MANUAL",
    nextProvider: "NONE",
    hasAttestation: false,
  })
);
check(
  "NONE to NONE never gates",
  !taxAttestationRequired({
    currentProvider: "NONE",
    nextProvider: "NONE",
    hasAttestation: false,
  })
);

// ---- grandfathered: already on a provider ----
check(
  "MANUAL to TTR with no attestation is grandfathered",
  !taxAttestationRequired({
    currentProvider: "MANUAL",
    nextProvider: "TTR",
    hasAttestation: false,
  })
);
check(
  "MANUAL to MANUAL with no attestation is grandfathered",
  !taxAttestationRequired({
    currentProvider: "MANUAL",
    nextProvider: "MANUAL",
    hasAttestation: false,
  })
);
check(
  "TTR to MANUAL with no attestation is grandfathered",
  !taxAttestationRequired({
    currentProvider: "TTR",
    nextProvider: "MANUAL",
    hasAttestation: false,
  })
);

// ---- statement constants ----
check("statement version is 2026-12-v1", TAX_ATTESTATION_VERSION === "2026-12-v1");
check(
  "statement text is the 198 wording",
  TAX_ATTESTATION_TEXT ===
    "I understand PillowTop calculates tax from the rates and rules I " +
      "configure. I am responsible for confirming my tax settings with my " +
      "own tax advisor. PillowTop records tax and refunds but does not " +
      "file or remit tax."
);

// ---- fee basis select options (198 follow-up A) ----
check(
  "basis select offers exactly two options",
  DELIVERY_FEE_BASIS_OPTIONS.length === 2
);
check(
  "PER_ORDER option maps to the stored value",
  DELIVERY_FEE_BASIS_OPTIONS.some(
    (o) => o.value === "PER_ORDER" && o.label === "Once per delivery order"
  )
);
check(
  "PER_STOP option maps to the stored value",
  DELIVERY_FEE_BASIS_OPTIONS.some(
    (o) => o.value === "PER_STOP" && o.label === "Once per delivery stop"
  )
);
check(
  "option values are exactly the server enum",
  DELIVERY_FEE_BASIS_OPTIONS.every(
    (o) => o.value === "PER_ORDER" || o.value === "PER_STOP"
  )
);

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
