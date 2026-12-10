import fs from "node:fs";
import path from "path";
import os from "os";

const APP_NAME = "mrouter";

function defaultDir() {
  const modern = process.platform === "win32"
    ? path.join(process.env.APPDATA || path.join(os.homedir(), "AppData", "Roaming"), APP_NAME)
    : path.join(os.homedir(), `.${APP_NAME}`);
  // Mrouter fork: fall back to the pre-rebrand ~/.9router data dir when no
  // ~/.mrouter data exists yet but a legacy DB is present, so an existing
  // install keeps its settings instead of starting empty.
  if (!fs.existsSync(modern)) {
    const legacy = process.platform === "win32"
      ? path.join(process.env.APPDATA || path.join(os.homedir(), "AppData", "Roaming"), "9router")
      : path.join(os.homedir(), ".9router");
    if (fs.existsSync(path.join(legacy, "db", "data.sqlite"))) return legacy;
  }
  return modern;
}

export function getDataDir() {
  const configured = process.env.DATA_DIR;
  if (!configured) return defaultDir();

  // On Windows, ignore Unix-style absolute paths (e.g. /var/lib/...) that come
  // from a Linux-targeted .env or Docker config — they are not valid here.
  if (process.platform === "win32" && /^\//.test(configured)) {
    console.warn(`[DATA_DIR] '${configured}' is a Unix path on Windows → fallback to default`);
    return defaultDir();
  }

  try {
    fs.mkdirSync(configured, { recursive: true });
    return configured;
  } catch (e) {
    if (e?.code === "EACCES" || e?.code === "EPERM") {
      console.warn(`[DATA_DIR] '${configured}' not writable → fallback ~/.${APP_NAME}`);
      return defaultDir();
    }
    throw e;
  }
}

export const DATA_DIR = getDataDir();
