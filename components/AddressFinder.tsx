"use client";

import {
  useEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";

// Reusable street-address input with Google suggestions, structured fill
// and a soft completeness check. Everything here is best-effort: when the
// server says the service is unavailable, throttled or broken, this input
// behaves exactly like a plain text input and shows nothing.

type Suggestion = {
  placeId: string;
  primaryText: string;
  secondaryText: string;
};

export type AddressValidationStatus =
  | "COMPLETE"
  | "MISSING_UNIT"
  | "NOT_CONFIRMED"
  | "UNAVAILABLE";

export type AddressResolvedInfo = {
  lat: number | null;
  lng: number | null;
  placeId: string | null;
  county: string | null;
  status: AddressValidationStatus | null;
};

export type AddressFillParts = {
  street: string;
  city: string;
  state: string;
  zip: string;
};

type Props = {
  value: string;
  onChange: (value: string) => void;
  // Called once when a suggestion is chosen; the parent sets street,
  // city, state and zip through its normal state setters.
  onFill: (parts: AddressFillParts) => void;
  // Current values of the sibling fields, used for validation.
  line2: string;
  city: string;
  state: string;
  zip: string;
  inputClassName?: string;
  placeholder?: string;
  // Optional label rendered directly above the input.
  label?: ReactNode;
  // Spacing class for the wrapper around input, children and the note,
  // so the block keeps the layout it had before.
  contentClassName?: string;
  onResolved?: (info: AddressResolvedInfo) => void;
  children?: ReactNode;
};

const NOTE_STYLES: Record<string, string> = {
  COMPLETE: "text-green-700",
  MISSING_UNIT: "text-amber-700",
  NOT_CONFIRMED: "text-amber-700",
};

const FALLBACK_MESSAGES: Record<string, string> = {
  COMPLETE: "Address looks complete",
  MISSING_UNIT: "This address may need an apartment or unit number",
  NOT_CONFIRMED: "We could not confirm this address. You can keep it.",
};

function addressKey(street: string, line2: string, city: string, state: string, zip: string) {
  return [street, line2, city, state, zip]
    .map((s) => s.trim().toLowerCase())
    .join("|");
}

// Suggestions may only open while the street input is focused — a
// response that lands after the user moved to another field must never
// pop a list over it. Exported for unit tests.
export function shouldOpenSuggestions(focused: boolean, hasResponse: boolean): boolean {
  return focused && hasResponse;
}

// The visible note after a suggestion fill replaces the typed values.
// Exported for unit tests.
export function suggestionPickNote(parts: AddressFillParts): string {
  const cityStateZip = [
    parts.city,
    [parts.state, parts.zip].filter((p) => p && p.trim()).join(" ") || null,
  ]
    .filter((p) => p && p.trim())
    .join(", ");
  const line = [parts.street, cityStateZip].filter((p) => p && p.trim()).join(", ");
  return `Filled from suggestion: ${line}. Check it.`;
}

export default function AddressFinder({
  value,
  onChange,
  onFill,
  line2,
  city,
  state,
  zip,
  inputClassName,
  placeholder,
  label,
  contentClassName,
  onResolved,
  children,
}: Props) {
  const [suggestions, setSuggestions] = useState<Suggestion[]>([]);
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(-1);
  const [note, setNote] = useState<{ status: string; message: string; key: string } | null>(null);
  // After a suggestion fill: the visible "check it" note plus the exact
  // pre-pick values so Undo can restore them. Hidden as soon as the
  // fields differ from what the fill wrote (any edit, or the undo itself).
  const [fillNote, setFillNote] = useState<{
    text: string;
    key: string;
    restore: AddressFillParts;
  } | null>(null);

  const rootRef = useRef<HTMLDivElement | null>(null);
  const tokenRef = useRef<string | null>(null);
  const debounceRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const seqRef = useRef(0);
  const valueRef = useRef(value);
  const validatedRef = useRef(new Map<string, { status: string; message: string }>());
  const resolvedRef = useRef<AddressResolvedInfo>({
    lat: null,
    lng: null,
    placeId: null,
    county: null,
    status: null,
  });
  // Latest field values for blur-triggered validation, which can fire
  // in the same tick the parent state was updated.
  const fieldsRef = useRef({ street: value, line2, city, state, zip });
  // Whether the street input currently has focus. A ref (not state)
  // because fetchSuggestions reads it inside a promise callback.
  const focusedRef = useRef(false);
  valueRef.current = value;
  fieldsRef.current = { street: value, line2, city, state, zip };

  useEffect(() => {
    function onDocMouseDown(e: MouseEvent) {
      if (rootRef.current && !rootRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    }
    document.addEventListener("mousedown", onDocMouseDown);
    return () => {
      document.removeEventListener("mousedown", onDocMouseDown);
      if (debounceRef.current) clearTimeout(debounceRef.current);
      // Invalidate any in-flight autocomplete responses.
      seqRef.current += 1;
    };
  }, []);

  function emitResolved(patch: Partial<AddressResolvedInfo>) {
    resolvedRef.current = { ...resolvedRef.current, ...patch };
    onResolved?.(resolvedRef.current);
  }

  function closeDropdown() {
    setOpen(false);
    setSuggestions([]);
    setActive(-1);
  }

  function fetchSuggestions(input: string) {
    const seq = ++seqRef.current;
    if (!tokenRef.current) {
      tokenRef.current =
        typeof crypto !== "undefined" && crypto.randomUUID
          ? crypto.randomUUID()
          : `${Date.now()}-${Math.random()}`;
    }
    const sessionToken = tokenRef.current;
    fetch("/api/address/autocomplete", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ input, sessionToken }),
    })
      .then((r) => (r.ok ? r.json().catch(() => null) : null))
      .then((data) => {
        // Ignore responses for input the user has already moved past.
        if (seq !== seqRef.current || valueRef.current !== input) return;
        if (!data || data.available !== true || !Array.isArray(data.suggestions)) {
          closeDropdown();
          return;
        }
        const list = data.suggestions as Suggestion[];
        setSuggestions(list);
        // Never pop the list over a field the user already moved to.
        setOpen(shouldOpenSuggestions(focusedRef.current, list.length > 0));
        setActive(-1);
      })
      .catch(() => {
        // Quiet fallback to manual entry.
      });
  }

  function handleChange(next: string) {
    onChange(next);
    if (debounceRef.current) clearTimeout(debounceRef.current);
    if (next.trim().length < 3) {
      closeDropdown();
      return;
    }
    const input = next;
    debounceRef.current = setTimeout(() => fetchSuggestions(input), 150);
  }

  async function validateNow(street: string, vLine2: string, vCity: string, vState: string, vZip: string) {
    if (!street.trim() || !vCity.trim() || !vZip.trim()) return;
    const key = addressKey(street, vLine2, vCity, vState, vZip);
    const cached = validatedRef.current.get(key);
    if (cached) {
      setNote(cached.status === "UNAVAILABLE" ? null : { ...cached, key });
      if (cached.status !== "UNAVAILABLE") emitResolved({ status: cached.status as any });
      return;
    }
    try {
      const r = await fetch("/api/address/validate", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ street, line2: vLine2, city: vCity, state: vState, zip: vZip }),
      });
      const data = r.ok ? await r.json().catch(() => null) : null;
      const status: string =
        data && typeof data.status === "string" && data.available !== false
          ? data.status
          : "UNAVAILABLE";
      const message =
        (data && typeof data.message === "string" && data.message) ||
        FALLBACK_MESSAGES[status] ||
        "";
      const entry = { status, message };
      validatedRef.current.set(key, entry);
      // The address may have changed again while the call was in flight.
      const now = fieldsRef.current;
      if (addressKey(now.street, now.line2, now.city, now.state, now.zip) !== key) return;
      if (status === "UNAVAILABLE") {
        setNote(null);
      } else {
        setNote({ ...entry, key });
        emitResolved({ status: status as any });
      }
    } catch {
      // Quiet fallback to manual entry.
    }
  }

  async function choose(s: Suggestion) {
    closeDropdown();
    const sessionToken = tokenRef.current;
    // The session token is single use: discard it after the details call
    // and start a fresh one when the user types again.
    tokenRef.current = null;
    seqRef.current += 1;
    try {
      const r = await fetch("/api/address/details", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ placeId: s.placeId, sessionToken }),
      });
      const data = r.ok ? await r.json().catch(() => null) : null;
      if (!data || data.available !== true) return;
      const parts: AddressFillParts = {
        street: typeof data.street === "string" && data.street ? data.street : s.primaryText,
        city: typeof data.city === "string" ? data.city : "",
        state: typeof data.state === "string" ? data.state : "",
        zip: typeof data.zip === "string" ? data.zip : "",
      };
      // Capture the typed values before the fill overwrites them — the
      // Undo button restores exactly these.
      const restore: AddressFillParts = {
        street: fieldsRef.current.street,
        city: fieldsRef.current.city,
        state: fieldsRef.current.state,
        zip: fieldsRef.current.zip,
      };
      onFill(parts);
      setFillNote({
        text: suggestionPickNote(parts),
        key: addressKey(
          parts.street,
          fieldsRef.current.line2,
          parts.city,
          parts.state,
          parts.zip
        ),
        restore,
      });
      emitResolved({
        lat: typeof data.lat === "number" ? data.lat : null,
        lng: typeof data.lng === "number" ? data.lng : null,
        placeId: typeof data.placeId === "string" ? data.placeId : s.placeId,
        county: typeof data.county === "string" ? data.county : null,
      });
      // Validate the structured result once, using the current line 2.
      void validateNow(parts.street, fieldsRef.current.line2, parts.city, parts.state, parts.zip);
    } catch {
      // Quiet fallback to manual entry.
    }
  }

  function handleKeyDown(e: React.KeyboardEvent<HTMLInputElement>) {
    if (!open || suggestions.length === 0) return;
    if (e.key === "ArrowDown") {
      e.preventDefault();
      setActive((a) => (a + 1) % suggestions.length);
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setActive((a) => (a <= 0 ? suggestions.length - 1 : a - 1));
    } else if (e.key === "Enter") {
      if (active >= 0 && active < suggestions.length) {
        e.preventDefault();
        void choose(suggestions[active]);
      }
    } else if (e.key === "Escape") {
      e.preventDefault();
      closeDropdown();
    }
  }

  function handleBlurCapture() {
    // Fires when focus leaves any input inside the block, including the
    // ZIP field. Validation is cached per distinct address, so repeat
    // blurs within the block cost nothing.
    const f = fieldsRef.current;
    void validateNow(f.street, f.line2, f.city, f.state, f.zip);
  }

  return (
    <div ref={rootRef} className={contentClassName} onBlurCapture={handleBlurCapture}>
      <div className="relative">
        {label}
        <input
          value={value}
          onChange={(e) => handleChange(e.target.value)}
          onKeyDown={handleKeyDown}
          onFocus={() => {
            focusedRef.current = true;
            if (suggestions.length > 0) setOpen(true);
          }}
          onBlur={() => {
            focusedRef.current = false;
            setOpen(false);
          }}
          placeholder={placeholder}
          autoComplete="off"
          className={inputClassName}
        />
        {open && suggestions.length > 0 && (
          // In normal flow, never absolute: the list pushes the line-2 /
          // city / state / zip inputs down instead of sitting on top of
          // them (a click meant for a sibling field could silently pick a
          // suggestion when it overlapped).
          <ul className="mt-1 overflow-hidden rounded-md border border-slate-200 bg-white shadow-lg">
            {suggestions.map((s, i) => (
              <li key={s.placeId}>
                <button
                  type="button"
                  onMouseDown={(e) => {
                    // Mouse down fires before the input blur; preventing
                    // default keeps focus on the input during the pick.
                    e.preventDefault();
                    void choose(s);
                  }}
                  onMouseEnter={() => setActive(i)}
                  className={`block w-full px-3 py-2 text-left text-sm ${
                    active === i ? "bg-brand-50" : "bg-white"
                  }`}
                >
                  <span className="block truncate text-slate-900">{s.primaryText}</span>
                  {s.secondaryText && (
                    <span className="block truncate text-xs text-slate-500">{s.secondaryText}</span>
                  )}
                </button>
              </li>
            ))}
          </ul>
        )}
      </div>
      {children}
      {fillNote &&
        fillNote.key === addressKey(value, line2, city, state, zip) && (
          <p className="text-xs text-amber-700">
            {fillNote.text}{" "}
            <button
              type="button"
              className="font-medium underline"
              onClick={() => {
                // Restore exactly what was typed before the pick.
                onFill(fillNote.restore);
                setFillNote(null);
              }}
            >
              Undo
            </button>
          </p>
        )}
      {note &&
        note.status !== "UNAVAILABLE" &&
        note.key === addressKey(value, line2, city, state, zip) && (
          <p className={`text-xs ${NOTE_STYLES[note.status] ?? "text-amber-700"}`}>{note.message}</p>
        )}
    </div>
  );
}
