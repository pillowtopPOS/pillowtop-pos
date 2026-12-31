// In-process checks for lib/employees/roleRules.ts — the
// canAssignRole/isValidRole rules enforced by POST /api/employees.
// Run: npx tsx scripts/test_role_rules.ts

import {
  EMPLOYEE_ROLES,
  canAssignRole,
  isValidRole,
} from "../lib/employees/roleRules";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// The enum list itself (001 + 007a): owner, manager, sales, admin,
// employee.
check(
  "enum list is the five real values",
  EMPLOYEE_ROLES.length === 5 &&
    EMPLOYEE_ROLES.includes("owner") &&
    EMPLOYEE_ROLES.includes("admin") &&
    EMPLOYEE_ROLES.includes("manager") &&
    EMPLOYEE_ROLES.includes("sales") &&
    EMPLOYEE_ROLES.includes("employee")
);

// isValidRole
check("owner is valid", isValidRole("owner"));
check("admin is valid", isValidRole("admin"));
check("manager is valid", isValidRole("manager"));
check("sales is valid", isValidRole("sales"));
check("employee is valid", isValidRole("employee"));
check("empty string rejected", !isValidRole(""));
check("garbage string rejected", !isValidRole("superadmin"));
check("Owner (capitalized) rejected", !isValidRole("Owner"));
check("ADMIN (uppercase) rejected", !isValidRole("ADMIN"));
check("whitespace-padded rejected", !isValidRole(" owner"));
check("null rejected", !isValidRole(null));
check("undefined rejected", !isValidRole(undefined));
check("number rejected", !isValidRole(1 as unknown));

// owner may assign every valid role
check("owner -> owner allowed", canAssignRole("owner", "owner"));
check("owner -> admin allowed", canAssignRole("owner", "admin"));
check("owner -> manager allowed", canAssignRole("owner", "manager"));
check("owner -> sales allowed", canAssignRole("owner", "sales"));
check("owner -> employee allowed", canAssignRole("owner", "employee"));

// admin may NOT assign owner or admin, may assign everything else
check("admin -> owner blocked", !canAssignRole("admin", "owner"));
check("admin -> admin blocked", !canAssignRole("admin", "admin"));
check("admin -> manager allowed", canAssignRole("admin", "manager"));
check("admin -> sales allowed", canAssignRole("admin", "sales"));
check("admin -> employee allowed", canAssignRole("admin", "employee"));

// every other caller role assigns nothing
for (const r of ["manager", "sales", "employee", "bogus", ""]) {
  check(
    `${r || "(empty)"} caller assigns nothing`,
    EMPLOYEE_ROLES.every((t) => !canAssignRole(r, t))
  );
}

// invalid target roles are never assignable regardless of caller
check("owner -> bogus blocked", !canAssignRole("owner", "bogus"));
check("owner -> empty blocked", !canAssignRole("owner", ""));
check("admin -> Owner (capitalized) blocked", !canAssignRole("admin", "Owner"));

// case sensitivity of caller role too
check("Owner (capitalized) caller assigns nothing", !canAssignRole("Owner", "sales"));
check("ADMIN (uppercase) caller assigns nothing", !canAssignRole("ADMIN", "sales"));

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
