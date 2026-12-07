import assert from "node:assert/strict";
import {execFile} from "node:child_process";
import {createHash} from "node:crypto";
import {access, mkdir, mkdtemp, readFile, readdir, rm, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import path from "node:path";
import {promisify} from "node:util";
import test from "node:test";

const execute=promisify(execFile);
const configure=path.resolve("scripts/configure-launcher.ps1");
const login=path.resolve("scripts/start-on-login.ps1");
const windows={skip:process.platform!=="win32"};
const name="Codex 上下文监控.lnk";
const quote=value=>"'"+value.replaceAll("'","''")+"'";
const fingerprint=async file=>createHash("sha256").update(await readFile(file)).digest("hex");
async function ps(args,env=process.env){
  return execute("powershell.exe",["-NoProfile","-NonInteractive","-ExecutionPolicy","Bypass",...args],{env,windowsHide:true,timeout:20000});
}
async function command(code,env=process.env){
  const utf8='[Console]::OutputEncoding=New-Object System.Text.UTF8Encoding($false); '+code;
  return ps(["-EncodedCommand",Buffer.from(utf8,"utf16le").toString("base64")],env);
}
async function shortcut(file){
  const code=`$shell=New-Object -ComObject WScript.Shell; $link=$shell.CreateShortcut(${quote(file)}); @{target=$link.TargetPath;arguments=$link.Arguments;workingDirectory=$link.WorkingDirectory;hotkey=$link.Hotkey;icon=$link.IconLocation;description=$link.Description} | ConvertTo-Json -Compress`;
  return JSON.parse((await command(code)).stdout);
}
async function fixture(context){
  const directory=await mkdtemp(path.join(tmpdir(),"context-entry-中文 空格 $`'-"));
  const home=path.join(directory,"Codex home $`'"),source=path.join(directory,"plugin source $`'");
  const entry=path.join(directory,"permanent entry $`'"),desktop=path.join(directory,"temporary desktop $`'"),startMenu=path.join(directory,"temporary 开始菜单 $`'");
  const cli=path.join(directory,"codex-fixture.ps1"),listing=path.join(directory,"plugins.json"),marker=path.join(directory,"opened.json");
  const desktopPath=path.join(desktop,name),startMenuPath=path.join(startMenu,name),bootstrap=path.join(entry,"open-monitor.ps1"),launcher=path.join(entry,"monitor-launcher.exe");
  await Promise.all([home,source,entry,desktop,startMenu].map(folder=>mkdir(folder,{recursive:true})));
  await writeFile(cli,'[IO.File]::ReadAllText((Join-Path $PSScriptRoot "plugins.json")); exit 0');
  const plugin={pluginId:"context-window-monitor@personal",name:"context-window-monitor",marketplaceName:"personal",version:"0.5.1+fixture.1",installed:true,enabled:true,source:{source:"local",path:source}};
  const save=()=>writeFile(listing,JSON.stringify({installed:[plugin]}));
  await save();
  const runtime=async(root,version=plugin.version)=>{
    await mkdir(path.join(root,".codex-plugin"),{recursive:true});await mkdir(path.join(root,"runtime"),{recursive:true});
    await writeFile(path.join(root,".codex-plugin","plugin.json"),JSON.stringify({name:plugin.name,version}));
    // Only this fixture executes: it records arguments and never starts a
    // browser, monitor server, tray, or login-registration process.
    const code=`import {writeFileSync} from "node:fs"; writeFileSync(${JSON.stringify(marker)},JSON.stringify({root:${JSON.stringify(root)},args:process.argv.slice(2)})); console.log(JSON.stringify({desktopEntry:{visible:false},browserTarget:"codex",url:"http://127.0.0.1:1/fixture/"}));`;
    await writeFile(path.join(root,"runtime","open-dashboard.mjs"),code);
  };
  await runtime(source);
  const env={...process.env,CONTEXT_MONITOR_DISABLE_AUTO_PROJECTS:"1",CONTEXT_MONITOR_DISABLE_DESKTOP_ENTRY:"1",CONTEXT_MONITOR_DISABLE_LOGIN_STARTUP:"1"};
  // Install opts in to creating temporary shortcuts; opening still runs with
  // tray and login startup disabled to verify their independence.
  const registrationEnv={...env,CONTEXT_MONITOR_DISABLE_DESKTOP_ENTRY:"0"};
  const register=async(mode="Install",...args)=>JSON.parse((await ps(["-File",configure,"-Mode",mode,"-PluginId",plugin.pluginId,"-CodexHome",home,"-NodePath",process.execPath,"-EntryDirectory",entry,"-DesktopDirectory",desktop,"-StartMenuDirectory",startMenu,...args],registrationEnv)).stdout);
  const run=async(...args)=>JSON.parse((await ps(["-File",login,"-PluginId",plugin.pluginId,"-CodexHome",home,"-NodePath",process.execPath,"-CodexExecutable",cli,...args],env)).stdout);
  const runEntry=async(...args)=>JSON.parse((await ps(["-File",bootstrap,"-CodexExecutable",cli,...args],env)).stdout);
  context.after(async()=>{
    // The only removal target is the exact mkdtemp directory belonging to
    // this test; no real Desktop, Start menu, or registry value is touched.
    assert.equal(path.dirname(directory),path.resolve(tmpdir()));
    assert.ok(path.basename(directory).startsWith("context-entry-中文 空格 $`'-"));
    await rm(directory,{recursive:true,force:true});
  });
  return {directory,home,source,entry,desktop,startMenu,cli,listing,marker,desktopPath,startMenuPath,bootstrap,launcher,plugin,save,runtime,env,register,run,runEntry};
}
function assertRegistration(result,f){
  assert.equal(result.registered,true);
  assert.equal(result.owned,true);
  assert.equal(result.bootstrapPath,f.bootstrap);
  assert.equal(result.desktopPath,f.desktopPath);
  assert.equal(result.startMenuPath,f.startMenuPath);
  assert.equal(typeof result.hotkey,"string");
  assert.equal(typeof result.preservedUserEdit,"boolean");
  assert.equal(result.entries.length,2);
  assert.equal(new Set(result.entries.map(entry=>entry.kind)).size,2);
  assert.deepEqual(new Set(result.entries.map(entry=>entry.path)),new Set([f.desktopPath,f.startMenuPath]));
  assert.ok(result.entries.every(entry=>entry.present&&entry.owned));
}

test("permanent desktop and Start menu shortcuts target the owned GUI launcher with empty arguments",windows,async context=>{
  const f=await fixture(context),result=await f.register();
  assertRegistration(result,f);
  assert.equal(result.preservedUserEdit,false);
  assert.equal(result.hotkey,"Ctrl+Alt+Shift+M");
  assert.equal(await readFile(f.bootstrap,"utf8"),await readFile(login,"utf8"));
  await access(path.join(f.entry,"monitor.ico"));
  const settings=JSON.parse(await readFile(path.join(f.entry,"launcher-registration.json"),"utf8"));
  assert.equal(settings.pluginId,f.plugin.pluginId);assert.equal(settings.codexHome,f.home);assert.equal(settings.nodePath,process.execPath);
  assert.equal(settings.launcherHash.toLowerCase(),await fingerprint(f.launcher));
  assert.equal(settings.launcherSourceHash.toLowerCase(),await fingerprint(path.resolve("scripts/monitor-launcher.cs")));
  for(const file of [f.desktopPath,f.startMenuPath]){
    const link=await shortcut(file);
    assert.equal(link.target,f.launcher);
    assert.equal(link.arguments,"");
    assert.equal(link.workingDirectory,f.entry);
    assert.ok(link.icon.startsWith(path.join(f.entry,"monitor.ico")));
    if(file===f.desktopPath)assert.equal(link.hotkey,"");
    else assert.deepEqual(link.hotkey.toUpperCase().split("+").sort(),["ALT","CTRL","M","SHIFT"]);
  }
  await assert.rejects(access(f.marker));
  await assert.rejects(access(path.join(f.home,"context-window-monitor","desktop-entry.json")));
  await assert.rejects(access(path.join(f.entry,"startup-registration.json")));
});

test("the compiled GUI launcher passes Open and ShowErrors to its adjacent simulated bootstrap",windows,async context=>{
  const f=await fixture(context);await f.register("Install","-DisableHotkey");
  const binary=await readFile(f.launcher),peOffset=binary.readUInt32LE(0x3c);
  assert.equal(binary.subarray(peOffset,peOffset+4).toString("hex"),"50450000");
  assert.equal(binary.readUInt16LE(peOffset+24+68),2,"PE subsystem must be Windows GUI");
  // A BOM keeps the Chinese path literal intact in Windows PowerShell 5.1.
  // This script records switches and exits; it never calls Codex, a browser,
  // a monitor process, or MessageBox even though ShowErrors is supplied.
  const code='\ufeff[CmdletBinding()]\nparam([switch]$Open,[switch]$ShowErrors)\n$ErrorActionPreference="Stop"\n'+
    '[IO.File]::WriteAllText('+quote(f.marker)+', (@{open=[bool]$Open;showErrors=[bool]$ShowErrors;otherArgumentCount=($args | Measure-Object).Count} | ConvertTo-Json -Depth 4 -Compress), (New-Object Text.UTF8Encoding($false)))\nexit 0\n';
  await writeFile(f.bootstrap,code);
  await execute(f.launcher,[],{env:f.env,windowsHide:true,timeout:10000});
  assert.deepEqual(JSON.parse(await readFile(f.marker,"utf8")),{open:true,showErrors:true,otherArgumentCount:0});
  await assert.rejects(access(path.join(f.home,"context-window-monitor")));
  await assert.rejects(access(path.join(f.entry,"startup-registration.json")));
});

test("permanent-entry Install is idempotent and Check does not rewrite owned files",windows,async context=>{
  const f=await fixture(context);
  assertRegistration(await f.register(),f);assertRegistration(await f.register(),f);
  const files=[f.desktopPath,f.startMenuPath,f.bootstrap,f.launcher,path.join(f.entry,"monitor.ico"),path.join(f.entry,"launcher-registration.json")];
  const before=await Promise.all(files.map(fingerprint));
  assertRegistration(await f.register("Check"),f);
  assert.deepEqual(await Promise.all(files.map(fingerprint)),before);
  assert.deepEqual((await readdir(f.desktop)).filter(file=>file.endsWith(".lnk")),[name]);
  assert.deepEqual((await readdir(f.startMenu)).filter(file=>file.endsWith(".lnk")),[name]);
});

test("the installed shortcut bootstrap opens --recent independently of tray and login startup",windows,async context=>{
  const f=await fixture(context);await f.register("Install","-DisableHotkey");
  assert.equal((await f.runEntry("-Open")).status,"opened");
  assert.deepEqual(JSON.parse(await readFile(f.marker,"utf8")),{root:f.source,args:["--recent"]});
  await assert.rejects(access(path.join(f.home,"context-window-monitor","desktop-entry.json")));
  await assert.rejects(access(path.join(f.entry,"startup-registration.json")));
});

test("-Open -CheckOnly resolves metadata without executing the fixture launcher",windows,async context=>{
  const f=await fixture(context);await f.register();
  assert.equal((await f.runEntry("-Open","-CheckOnly")).status,"enabled");
  await assert.rejects(access(f.marker));
  await assert.rejects(access(path.join(f.home,"context-window-monitor")));
  assert.equal((await f.run("-Open","-CheckOnly")).status,"enabled");
  await assert.rejects(access(f.marker));
});

test("the permanent opener follows the current installed cache version after an upgrade",windows,async context=>{
  const f=await fixture(context);await f.register();
  f.plugin.version="0.5.1+fixture.2";await f.save();
  const current=path.join(f.home,"plugins","cache",f.plugin.marketplaceName,f.plugin.name,f.plugin.version);
  await f.runtime(current);
  assert.equal((await f.runEntry("-Open")).status,"opened");
  assert.deepEqual(JSON.parse(await readFile(f.marker,"utf8")),{root:current,args:["--recent"]});
});

test("-Open does not execute a disabled or uninstalled plugin even with stale runtime files",windows,async context=>{
  const f=await fixture(context);await f.register();
  f.plugin.enabled=false;await f.save();assert.equal((await f.runEntry("-Open")).status,"disabled");
  await assert.rejects(access(f.marker));
  f.plugin.enabled=true;f.plugin.installed=false;await f.save();assert.equal((await f.runEntry("-Open")).status,"not-installed");
  await assert.rejects(access(f.marker));
  await writeFile(f.listing,JSON.stringify({installed:[]}));assert.equal((await f.runEntry("-Open")).status,"not-installed");
  await assert.rejects(access(f.marker));
});

test("explicit Open arguments work without persistent settings and errors fail closed",windows,async context=>{
  const f=await fixture(context);
  assert.equal((await f.run("-Open")).status,"opened");
  assert.deepEqual(JSON.parse(await readFile(f.marker,"utf8")),{root:f.source,args:["--recent"]});
  await rm(f.marker);
  await writeFile(f.listing,"invalid JSON");await assert.rejects(f.run("-Open"));await assert.rejects(access(f.marker));
  await f.save();await writeFile(f.cli,"exit 42");await assert.rejects(f.run("-Open"));await assert.rejects(access(f.marker));
});

test("deleted owned shortcuts stay deleted until Repair is explicitly requested",windows,async context=>{
  const f=await fixture(context);await f.register();
  await rm(f.desktopPath);
  const kept=await f.register();
  assert.equal(kept.registered,true);
  assert.equal(kept.entries.find(entry=>entry.path===f.desktopPath).present,false);
  await assert.rejects(access(f.desktopPath));await access(f.startMenuPath);
  await rm(f.startMenuPath);
  const removed=await f.register();
  assert.equal(removed.registered,false);assert.equal(removed.hotkey,"");
  assert.equal((await f.register("Check")).registered,false);
  await assert.rejects(access(f.desktopPath));await assert.rejects(access(f.startMenuPath));
  assertRegistration(await f.register("Install","-Repair"),f);
});

test("edited shortcuts are preserved by Install, Repair, and Remove",windows,async context=>{
  const f=await fixture(context);await f.register();
  await command(`$shell=New-Object -ComObject WScript.Shell; $link=$shell.CreateShortcut(${quote(f.desktopPath)}); $link.Description='User edited description'; $link.Save()`);
  const edited=await fingerprint(f.desktopPath);
  const check=await f.register("Check");
  assert.equal(check.entries.find(entry=>entry.path===f.desktopPath).owned,false);
  assert.equal((await f.register()).preservedUserEdit,true);
  assert.equal((await f.register("Install","-Repair")).preservedUserEdit,true);
  assert.equal(await fingerprint(f.desktopPath),edited);
  const removed=await f.register("Remove");
  assert.equal(removed.preservedUserEdit,true);
  assert.equal(await fingerprint(f.desktopPath),edited);
  await assert.rejects(access(f.startMenuPath));
});

test("a pre-existing same-name shortcut is preserved while the other entry can be installed",windows,async context=>{
  const f=await fixture(context),custom="This is a pre-existing user file, not an owned shortcut.";
  await writeFile(f.desktopPath,custom);
  const result=await f.register();
  assert.equal(result.registered,true);assert.equal(result.preservedUserEdit,true);
  assert.equal(result.entries.find(entry=>entry.path===f.desktopPath).owned,false);
  assert.equal(await readFile(f.desktopPath,"utf8"),custom);
  await access(f.startMenuPath);
  await f.register("Remove");
  assert.equal(await readFile(f.desktopPath,"utf8"),custom);
  await assert.rejects(access(f.startMenuPath));
});

test("DisableHotkey stores no shortcut keyboard binding and Remove deletes unchanged owned files",windows,async context=>{
  const f=await fixture(context),result=await f.register("Install","-DisableHotkey");
  assertRegistration(result,f);assert.equal(result.hotkey,"");
  assert.equal((await shortcut(f.desktopPath)).hotkey,"");assert.equal((await shortcut(f.startMenuPath)).hotkey,"");
  assert.equal((await f.register()).hotkey,"", "reloading the entry must honor the explicit hotkey opt-out");
  await f.register("Remove");
  for(const file of [f.desktopPath,f.startMenuPath,f.bootstrap,f.launcher,path.join(f.entry,"monitor.ico"),path.join(f.entry,"launcher-registration.json")])await assert.rejects(access(file));
  assert.equal((await f.register("Check")).registered,false);
});

test("edited owned bootstrap and icon bytes are preserved during update and removal",windows,async context=>{
  const f=await fixture(context);await f.register();
  const code="# user edited permanent bootstrap\n",icon=Buffer.from("user edited icon bytes");
  await writeFile(f.bootstrap,code);await writeFile(path.join(f.entry,"monitor.ico"),icon);
  assert.equal((await f.register("Check")).registered,false);
  await assert.rejects(f.register(),error=>error.code===1&&error.stderr.replace(/\s/gu,"").includes("bootstrapwasedited;itwaspreserved"));
  assert.equal(await readFile(f.bootstrap,"utf8"),code);
  assert.deepEqual(await readFile(path.join(f.entry,"monitor.ico")),icon);
  await f.register("Remove");
  assert.equal(await readFile(f.bootstrap,"utf8"),code);
  assert.deepEqual(await readFile(path.join(f.entry,"monitor.ico")),icon);
});

test("an edited owned GUI executable is rejected by Install and Repair and preserved by Remove",windows,async context=>{
  const f=await fixture(context);await f.register();
  const edited=Buffer.from("User-edited executable bytes; never execute this fixture.");
  await writeFile(f.launcher,edited);
  assert.equal((await f.register("Check")).registered,false);
  const rejected=error=>error.code===1&&error.stderr.replace(/\s/gu,"").includes("launcherexecutablewasedited;itwaspreserved");
  await assert.rejects(f.register(),rejected);
  await assert.rejects(f.register("Install","-Repair"),rejected);
  assert.deepEqual(await readFile(f.launcher),edited);
  await f.register("Remove");
  assert.deepEqual(await readFile(f.launcher),edited);
  for(const file of [f.desktopPath,f.startMenuPath,f.bootstrap,path.join(f.entry,"monitor.ico"),path.join(f.entry,"launcher-registration.json")])await assert.rejects(access(file));
});
