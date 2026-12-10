// Mrouter fork restriction: this instance is OpenCode-ONLY (user decision
// 2026-12-10). No provider connections/keys are needed: opencode is noAuth and
// is served from its virtual public connection. The data layer is otherwise
// untouched (usage history/logs persist like 9router). Override with
// MROUTER_ONLY_PROVIDERS (comma-separated provider ids); empty string disables
// the guard entirely (e.g. for a stock 9router build or for tests).

const DEFAULT_ALLOWED = ["opencode"];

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
};

export function providerIdFromAlias(alias) {
  const a = String(alias || "");
  return FORK_ALIAS_MAP[a] || a;
}
