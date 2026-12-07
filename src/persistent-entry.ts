import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import { parse } from "smol-toml";

/** Scope installation checks to one marketplace whenever the user's config identifies it. */
export async function findMonitorPluginId(codexHome: string): Promise<string | undefined> {
  try {
    const plugins = parse(await readFile(path.join(codexHome, "config.toml"), "utf8")).plugins;
    if (!plugins || typeof plugins !== "object" || Array.isArray(plugins)) return;
    const enabled = Object.entries(plugins).filter(([id, value]) => /^context-window-monitor@[A-Za-z0-9_-]+$/u.test(id) &&
      value && typeof value === "object" && "enabled" in value && value.enabled === true);
    if (enabled.length === 1) return enabled[0]![0];
  } catch { /* Use Codex's plugin listing if the local configuration is unavailable. */ }
}

/** A Shell shortcut survives closing the monitor and resolves the installed version on each click. */
export async function ensurePersistentEntry(pluginRoot: string, repair = false, pluginId?: string): Promise<unknown> {
  if (process.platform !== "win32" || process.env.CONTEXT_MONITOR_DISABLE_DESKTOP_ENTRY === "1") return null;
  const powershell = path.join(process.env.SystemRoot || "C:\\Windows", "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
  const args = ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
    path.join(pluginRoot, "scripts", "configure-launcher.ps1"), "-NodePath", process.execPath,
    "-CodexHome", process.env.CODEX_HOME || path.join(homedir(), ".codex"), "-PrepareTarget"];
  if (pluginId) args.push("-PluginId", pluginId);
  if (repair) args.push("-Repair");
  const { stdout } = await promisify(execFile)(powershell, args, { windowsHide: true, timeout: 15_000 });
  return JSON.parse(stdout);
}
