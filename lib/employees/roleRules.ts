// Role-assignment rules for employee management. Pure — used by the
// /api/employees route (the enforcement) and by the EmployeeManagement
// UI (which options to show).
//
// EMPLOYEE_ROLES mirrors the employee_role Postgres enum: created in
// 001_initial_schema as ('owner','manager','sales'), extended in
// 007a_phase1_roles_enum with 'admin' and 'employee'. Keep this list in
// sync if a migration ever changes the enum.

export const EMPLOYEE_ROLES = [
  "owner",
  "admin",
  "manager",
  "sales",
  "employee",
] as const;

export function isValidRole(role: unknown): role is string {
  return (
    typeof role === "string" &&
    (EMPLOYEE_ROLES as readonly string[]).includes(role)
  );
}

// Who may assign which role. An owner may assign any valid role (they
// own the company). An admin may create staff but never another admin
// or an owner — anything else would be self-service privilege
// escalation. Every other caller role cannot create employees at all.
export function canAssignRole(callerRole: string, targetRole: string): boolean {
  if (!isValidRole(targetRole)) return false;
  if (callerRole === "owner") return true;
  if (callerRole === "admin") {
    return targetRole !== "owner" && targetRole !== "admin";
  }
  return false;
}
