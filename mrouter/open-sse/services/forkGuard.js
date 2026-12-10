// Mrouter fork restriction: this instance exposes ONLY the OpenCode free lane
// and Qoder (user decision 2026-12-10). The data layer is untouched (all
// providers remain in the DB); this guard decides what can be listed or used.
// Override with MROUTER_ONLY_PROVIDERS (comma-separated provider ids); empty
// string disables the guard entirely (e.g. for a stock 9router build).

const DEFAULT_ALLOWED = ["opencode", "qoder"];

export function forkAllowedProviderIds() {
  return (process.env.MROUTER_ONLY_PROVIDERS ?? DEFAULT_ALLOWED.join(","))
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
}

export function isForkAllowedProvider(providerId) {
  const allowed = forkAllowedProviderIds();
  if (allowed.length === 0) return true;
  return allowed.includes(providerId);
}

// Alias → provider id (kept local to avoid a heavy registry import here).
const FORK_ALIAS_MAP = {
  oc: "opencode",
  "opencode-free": "opencode",
  ocg: "opencode-go",
  ocz: "opencode-zen",
  opencode: "opencode",
  qd: "qoder",
  "qoder-cn": "qoder",
  qoder: "qoder",
};

export function providerIdFromAlias(alias) {
  const a = String(alias || "");
  return FORK_ALIAS_MAP[a] || a;
}
