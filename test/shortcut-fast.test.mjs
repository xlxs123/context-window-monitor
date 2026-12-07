import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { access, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";

const execute = promisify(execFile);
const windows = { skip: process.platform !== "win32", timeout: 50_000 };
const application = "context-window-monitor";
const version = "0.5.3";
const marketplace = "personal";
const pluginId = `${application}@${marketplace}`;
const pluginVersion = `${version}+fixture`;
const enabledConfig = `[plugins."${pluginId}"]\nenabled = true\n`;
const quote = value => `'${value.replaceAll("'", "''")}'`;
const writeJson = (file, data) => writeFile(file, JSON.stringify(data));

// This is a GUI-subsystem fixture so it records the delivered deep link without
// starting Codex or creating a console window. A gate lets the test prove that
// the shortcut launcher can finish while the destination process is still alive.
const fakeCodexSource = String.raw`
using System;
using System.IO;
using System.Reflection;
using System.Threading;

internal static class FakeCodex
{
    private static int Main(string[] args)
    {
        string directory = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        string marker = Path.Combine(directory, "codex-arguments.txt");
        string gate = Path.Combine(directory, "allow-codex-exit");
        File.WriteAllLines(marker + ".tmp", args);
        File.Move(marker + ".tmp", marker);
        for (int attempt = 0; attempt < 750 && !File.Exists(gate); attempt++)
        {
            Thread.Sleep(20);
        }
        File.WriteAllText(Path.Combine(directory, "codex-exited"), "done");
        return 0;
    }
}`;

async function waitForFile(file) {
  for (let attempt = 0; attempt < 250; attempt++) {
    try { return await readFile(file, "utf8"); }
    catch (error) { if (error.code !== "ENOENT") throw error; }
    await delay(20);
  }
  assert.fail(`Did not receive the fixture marker: ${path.basename(file)}`);
}

async function fixture(context) {
  const prefix = "cm-fast-中文 空格 $`'-";
  const directory = await mkdtemp(path.join(tmpdir(), prefix));
  const entryDirectory = path.join(directory, "入口");
  const codexDirectory = path.join(directory, "Codex 配置");
  const stateDirectory = path.join(codexDirectory, application);
  const binaryDirectory = path.join(directory, "模拟 Codex");
  const pluginCache = path.join(codexDirectory, "plugins", "cache", marketplace, application);
  const pluginDirectory = path.join(pluginCache, pluginVersion);
  const runtimeDirectory = path.join(pluginDirectory, "runtime");
  const fakeCodex = path.join(binaryDirectory, "Fake Codex.exe");
  const launcher = path.join(entryDirectory, "monitor-launcher.exe");
  const configFile = path.join(codexDirectory, "config.toml");
  const manifest = path.join(pluginDirectory, ".codex-plugin", "plugin.json");
  const stateFile = path.join(stateDirectory, `launcher-${version}.json`);
  const targetFile = path.join(stateDirectory, "shortcut-target.json");
  const diagnosticFile = path.join(stateDirectory, "launcher-last-run.json");
  const hostMarker = path.join(binaryDirectory, "codex-arguments.txt");
  const hostExited = path.join(binaryDirectory, "codex-exited");
  const hostGate = path.join(binaryDirectory, "allow-codex-exit");
  const fallbackMarker = path.join(entryDirectory, "fallback.json");
  const requests = [];
  let statusCode = 200;
  let health = { application, version, pid: process.pid };
  let headers = { "Content-Type": "application/json" };
  const healthServer = createServer((request, response) => {
    requests.push({ method: request.method, url: request.url });
    response.writeHead(statusCode, headers).end(JSON.stringify(health));
  });
  context.after(async () => {
    assert.equal(path.dirname(directory), path.resolve(tmpdir()));
    assert.ok(path.basename(directory).startsWith(prefix));
    if (healthServer.listening) {
      healthServer.closeAllConnections();
      await new Promise((resolve, reject) => healthServer.close(error => error ? reject(error) : resolve()));
    }
    // Also release the fake host if a broken launcher started it during a
    // fallback test. This test owns both the gate and the temporary directory.
    await writeFile(hostGate, "ok").catch(error => { if (error.code !== "ENOENT") throw error; });
    await rm(directory, { recursive: true, force: true, maxRetries: 20, retryDelay: 50 });
  });
  await Promise.all([
    mkdir(entryDirectory, { recursive: true }),
    mkdir(stateDirectory, { recursive: true }),
    mkdir(path.dirname(manifest), { recursive: true }),
    mkdir(runtimeDirectory, { recursive: true }),
    mkdir(binaryDirectory, { recursive: true }),
  ]);
  const fakeSourceFile = path.join(binaryDirectory, "FakeCodex.cs");
  await writeFile(fakeSourceFile, fakeCodexSource);
  const launcherSource = path.resolve("scripts/monitor-launcher.cs");
  const compiler = [
    '$ErrorActionPreference = "Stop"',
    '$ProgressPreference = "SilentlyContinue"',
    "[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)",
    `Add-Type -Path ${quote(launcherSource)} -OutputAssembly ${quote(launcher)} -OutputType WindowsApplication -ReferencedAssemblies 'System.dll','System.Windows.Forms.dll','System.Web.Extensions.dll'`,
    `Add-Type -Path ${quote(fakeSourceFile)} -OutputAssembly ${quote(fakeCodex)} -OutputType WindowsApplication`,
    `[IO.Directory]::GetLastWriteTimeUtc(${quote(pluginCache)}).ToFileTimeUtc().ToString([Globalization.CultureInfo]::InvariantCulture)`,
  ].join("\n");
  const { stdout } = await execute("powershell.exe", ["-NoProfile", "-NonInteractive", "-EncodedCommand", Buffer.from(compiler, "utf16le").toString("base64")], {
    windowsHide: true,
    timeout: 20_000,
  }).catch(error => { throw new Error(`Could not compile the shortcut fixtures:\n${error.stderr || error.message}`); });
  const cacheStamp = stdout.trim();
  assert.match(cacheStamp, /^\d{17,18}$/u);
  await writeFile(path.join(runtimeDirectory, "open-dashboard.mjs"), "throw new Error('The hotkey must not run Node for a warm dashboard.');\n");
  await writeJson(path.join(entryDirectory, "launcher-registration.json"), {
    application,
    schemaVersion: 1,
    pluginId,
    codexHome: codexDirectory,
  });
  await writeFile(path.join(entryDirectory, "open-monitor.ps1"), [
    "\ufeff[CmdletBinding()]",
    "param([switch]$Open,[switch]$ShowErrors)",
    "$ErrorActionPreference = 'Stop'",
    "$payload = @{ open = [bool]$Open; showErrors = [bool]$ShowErrors } | ConvertTo-Json -Compress",
    "[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'fallback.json'), $payload, (New-Object Text.UTF8Encoding($false)))",
    "exit 0",
  ].join("\n"));
  const capabilityPath = `/${"a".repeat(48)}/`;
  healthServer.listen(0, "127.0.0.1");
  await once(healthServer, "listening");
  const url = `http://127.0.0.1:${healthServer.address().port}${capabilityPath}`;
  const state = { version, pid: process.pid, url };
  const target = {
    schemaVersion: 1,
    pluginId,
    pluginVersion,
    cacheStamp,
    configHash: createHash("sha256").update(enabledConfig).digest("hex").toUpperCase(),
    desktopExecutable: fakeCodex,
  };
  async function reset() {
    await Promise.all([
      writeFile(configFile, enabledConfig),
      writeJson(stateFile, state),
      writeJson(targetFile, target),
      writeJson(manifest, { name: application, version: pluginVersion }),
      rm(fallbackMarker, { force: true }),
      rm(diagnosticFile, { force: true }),
    ]);
    requests.length = 0;
    statusCode = 200;
    health = { application, version, pid: process.pid };
    headers = { "Content-Type": "application/json" };
  }
  const run = async () => {
    const child = spawn(launcher, [], {
      windowsHide: true,
      stdio: "ignore",
      env: { ...process.env, CODEX_HOME: codexDirectory, CONTEXT_MONITOR_LAUNCHER_DATA: stateDirectory },
    });
    const timer = setTimeout(() => child.kill(), 10_000);
    try { assert.deepEqual(await once(child, "exit"), [0, null]); }
    finally { clearTimeout(timer); }
  };
  await reset();
  return {
    configFile, stateFile, state, manifest, pluginCache, requests, capabilityPath, url,
    reset, run, hostMarker, hostExited, hostGate, fallbackMarker, diagnosticFile,
    setHealth: (code, data, location) => {
      statusCode = code;
      health = data;
      if (location) headers.Location = location;
    },
  };
}

test("the warm shortcut delivers the local browser deep link and returns without waiting for Codex", windows, async context => {
  const f = await fixture(context);
  try {
    await f.run();
    await assert.rejects(access(f.fallbackMarker), { code: "ENOENT" });
    const argument = (await waitForFile(f.hostMarker)).trim();
    const link = new URL(argument);
    assert.match(argument, /^codex:\/\/browser\?url=/u);
    assert.equal(link.pathname, "");
    assert.deepEqual([...link.searchParams], [["url", `${f.url}?selection=recent-session`]]);
    assert.deepEqual(f.requests, [{ method: "GET", url: `${f.capabilityPath}health?launch=1` }]);
    const diagnostic = JSON.parse(await readFile(f.diagnosticFile, "utf8"));
    assert.equal(diagnostic.mode, "fast");
    assert.equal(diagnostic.dashboard.pid, f.state.pid);
    await assert.rejects(access(f.hostExited), { code: "ENOENT" });
  } finally {
    await writeFile(f.hostGate, "ok");
    const started = await access(f.hostMarker).then(() => true, () => false);
    if (started) await waitForFile(f.hostExited);
  }
});

test("the shortcut falls back when installation metadata or dashboard state cannot be verified", windows, async context => {
  const f = await fixture(context);
  const cases = [
    ["changed plugin config", () => writeFile(f.configFile, enabledConfig.replace("true", "false")), false],
    ["missing installed manifest", () => rm(f.manifest), false],
    ["changed installed version", () => writeJson(f.manifest, { name: application, version: "0.5.3" }), false],
    ["invalid capability URL", () => writeJson(f.stateFile, { ...f.state, url: new URL("/fake/", f.url).href }), false],
    ["dashboard returned an error", () => f.setHealth(503, { error: "unavailable" }), true],
    ["dashboard PID did not match", () => f.setHealth(200, { application, version, pid: f.state.pid + 1 }), true],
    ["health request was redirected", () => f.setHealth(302, {}, "/unexpected-redirect"), true],
    ["a new cache version was added while the old version remained", () => mkdir(path.join(f.pluginCache, `${version}+upgraded`)), false],
  ];
  for (const [label, invalidate, checksHealth] of cases) {
    await context.test(label, async () => {
      await f.reset();
      await invalidate();
      await f.run();
      assert.deepEqual(JSON.parse(await readFile(f.fallbackMarker, "utf8")), { open: true, showErrors: true });
      await assert.rejects(access(f.hostMarker), { code: "ENOENT" });
      assert.deepEqual(f.requests, checksHealth ? [{ method: "GET", url: `${f.capabilityPath}health?launch=1` }] : []);
    });
  }
});
