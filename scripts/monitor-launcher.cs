// Windows GUI launcher and optional message-only hotkey listener.
// Forward a verified, already-running dashboard to Codex. The PowerShell
// bootstrap handles installation changes and a stopped dashboard.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

internal static class ContextMonitorLauncher
{
    private const string ApplicationName = "context-window-monitor";
    private const string Hotkey = "Ctrl+Alt+Shift+M";
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 65536 };

    [STAThread]
    private static int Main(string[] args)
    {
        string directory = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        if (args.Length == 1 && args[0] == "--listen") return ListenForHotkey(directory);
        return OpenDashboard(directory, Stopwatch.StartNew(), "shortcut");
    }

    private static int OpenDashboard(string directory, Stopwatch elapsed, string trigger)
    {
        try
        {
            if (TryOpenRunningDashboard(directory, elapsed, trigger)) return 0;

            string script = Path.Combine(directory, "open-monitor.ps1");
            if (!File.Exists(script)) throw new FileNotFoundException("The monitor launcher is incomplete. Run Install.cmd to repair it.", script);
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
            var start = new ProcessStartInfo(powershell)
            {
                Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" -Open -ShowErrors",
                WorkingDirectory = directory,
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            start.EnvironmentVariables["CONTEXT_MONITOR_OPEN_TRIGGER"] = trigger;
            using (Process process = Process.Start(start))
            {
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Codex Context Monitor", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static bool TryOpenRunningDashboard(string directory, Stopwatch elapsed, string trigger)
    {
        try
        {
            var registration = ReadJson(Path.Combine(directory, "launcher-registration.json"));
            string pluginId = Text(registration, "pluginId");
            string codexHome = Text(registration, "codexHome");
            var selector = Regex.Match(pluginId, @"\Acontext-window-monitor@([A-Za-z0-9_-]+)\z");
            if (Text(registration, "application") != ApplicationName || !HasInteger(registration, "schemaVersion", 1) || !selector.Success || !LocalPath(codexHome)) return false;

            string data = Path.Combine(codexHome, ApplicationName);
            var target = ReadJson(Path.Combine(data, "shortcut-target.json"));
            if (!HasInteger(target, "schemaVersion", 1) || Text(target, "pluginId") != pluginId) return false;
            string installedVersion = Text(target, "pluginVersion");
            var version = Regex.Match(installedVersion, @"\A(\d+\.\d+\.\d+)(?:[-+][A-Za-z0-9.+_-]+)?\z");
            if (!version.Success) return false;

            string configFile = Path.Combine(codexHome, "config.toml");
            if (!String.Equals(Text(target, "configHash"), Sha256(configFile), StringComparison.OrdinalIgnoreCase)) return false;
            string pluginCache = Path.Combine(codexHome, "plugins", "cache", selector.Groups[1].Value, ApplicationName);
            if (!Directory.Exists(pluginCache)) return false;
            string cacheStamp = Directory.GetLastWriteTimeUtc(pluginCache).ToFileTimeUtc().ToString(CultureInfo.InvariantCulture);
            string expectedStamp = Text(target, "cacheStamp");
            if (cacheStamp != expectedStamp) return false;

            string install = Path.Combine(pluginCache, installedVersion);
            if (!File.Exists(Path.Combine(install, "runtime", "open-dashboard.mjs"))) return false;
            var manifest = ReadJson(Path.Combine(install, ".codex-plugin", "plugin.json"));
            if (Text(manifest, "name") != ApplicationName || Text(manifest, "version") != installedVersion) return false;

            string runtimeVersion = version.Groups[1].Value;
            var state = ReadJson(Path.Combine(data, "launcher-" + runtimeVersion + ".json"));
            object pidValue;
            if (!state.TryGetValue("pid", out pidValue) || !(pidValue is int) || (int)pidValue <= 0) return false;
            int pid = (int)pidValue;
            string url = Text(state, "url");
            Uri localUrl;
            if (Text(state, "version") != runtimeVersion || !Regex.IsMatch(url, @"\Ahttp://127\.0\.0\.1:[1-9][0-9]{0,4}/[a-f0-9]{48}/\z") ||
                !Uri.TryCreate(url, UriKind.Absolute, out localUrl)) return false;

            object executable;
            if (!target.TryGetValue("desktopExecutable", out executable)) return false;
            string desktop = executable as string;
            if (executable != null && (String.IsNullOrEmpty(desktop) || !LocalPath(desktop) ||
                !String.Equals(Path.GetExtension(desktop), ".exe", StringComparison.OrdinalIgnoreCase) || !File.Exists(desktop))) return false;
            if (!DashboardIsReady(url, runtimeVersion, pid)) return false;

            string deepLink = "codex://browser?url=" + Uri.EscapeDataString(url + "?selection=recent-session");
            var start = desktop == null
                ? new ProcessStartInfo(deepLink) { UseShellExecute = true }
                : new ProcessStartInfo(desktop, deepLink) { UseShellExecute = true };
            using (Process.Start(start)) { }
            RecordHandoff(data, pluginId, pid, url + "?selection=recent-session", deepLink, trigger, elapsed.ElapsedMilliseconds);
            return true;
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
        catch (ArgumentException) { return false; }
        catch (InvalidOperationException) { return false; }
        catch (System.ComponentModel.Win32Exception) { return false; }
    }

    private static bool DashboardIsReady(string url, string version, int pid)
    {
        var request = (HttpWebRequest)WebRequest.Create(url + "health?launch=1");
        request.Proxy = null;
        request.AllowAutoRedirect = false;
        request.KeepAlive = false;
        request.Timeout = 250;
        request.ReadWriteTimeout = 250;
        using (var response = (HttpWebResponse)request.GetResponse())
        {
            if (response.StatusCode != HttpStatusCode.OK || response.ContentLength > 1024) return false;
            using (var reader = new StreamReader(response.GetResponseStream()))
            {
                char[] body = new char[1025];
                int read = reader.ReadBlock(body, 0, body.Length);
                if (read == body.Length) return false;
                var health = Json.Deserialize<Dictionary<string, object>>(new String(body, 0, read));
                return Text(health, "application") == ApplicationName && Text(health, "version") == version && HasInteger(health, "pid", pid);
            }
        }
    }

    private static Dictionary<string, object> ReadJson(string path)
    {
        if (new FileInfo(path).Length > Json.MaxJsonLength) throw new IOException("Launcher state is too large.");
        return Json.Deserialize<Dictionary<string, object>>(File.ReadAllText(path)) ?? new Dictionary<string, object>();
    }

    private static string Text(Dictionary<string, object> record, string field)
    {
        object value;
        return record != null && record.TryGetValue(field, out value) ? (value as string ?? "") : "";
    }

    private static bool HasInteger(Dictionary<string, object> record, string field, int expected)
    {
        object value;
        return record != null && record.TryGetValue(field, out value) && value is int && (int)value == expected;
    }

    private static bool LocalPath(string value)
    {
        return Regex.IsMatch(value, @"\A[A-Za-z]:[\\/]");
    }

    private static string Sha256(string file)
    {
        using (var source = File.Open(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        using (var algorithm = SHA256.Create())
        {
            return BitConverter.ToString(algorithm.ComputeHash(source)).Replace("-", "");
        }
    }

    private static void RecordHandoff(string data, string pluginId, int pid, string url, string deepLink, string trigger, long milliseconds)
    {
        // Losing a diagnostic write must not trigger a second launch.
        try
        {
            var info = new Dictionary<string, object> {
                { "pluginId", pluginId }, { "status", "opened" }, { "checkedAt", DateTime.UtcNow.ToString("o") },
                { "error", null }, { "mode", "fast" }, { "trigger", trigger }, { "handoffMs", milliseconds },
                { "dashboard", new Dictionary<string, object> {
                    { "browserTarget", "codex" }, { "pid", pid }, { "url", url }, { "launchUrl", deepLink }, { "sessionId", null }
                } }
            };
            var file = Path.Combine(data, "launcher-last-run.json");
            File.WriteAllText(file, Json.Serialize(info));
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static int ListenForHotkey(string directory)
    {
        string key;
        using (var hash = SHA256.Create())
            key = BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(directory.ToUpperInvariant()))).Replace("-", "");
        bool created;
        using (var mutex = new Mutex(true, "Local\\CodexContextMonitorHotkey-" + key, out created))
        {
            if (!created) return 0;
            try
            {
                var registration = ReadJson(Path.Combine(directory, "launcher-registration.json"));
                if (Text(registration, "application") != ApplicationName || Text(registration, "hotkeyMode") != "native") return 0;
                using (var listener = new HotkeyListener(directory)) Application.Run();
                return 0;
            }
            catch (IOException) { return 1; }
            catch (UnauthorizedAccessException) { return 1; }
            catch (ArgumentException) { return 1; }
            finally { mutex.ReleaseMutex(); }
        }
    }

    private sealed class HotkeyListener : NativeWindow, IDisposable
    {
        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);
        [DllImport("user32.dll")]
        private static extern bool UnregisterHotKey(IntPtr window, int id);

        private readonly string directory, stateFile, stopFile, instance;
        private readonly System.Windows.Forms.Timer timer;
        private bool registered;
        private int registrationError = -1;
        private bool statePending;
        private int opening;

        public HotkeyListener(string directory)
        {
            this.directory = directory;
            instance = Guid.NewGuid().ToString("N");
            stateFile = Path.Combine(directory, "hotkey-listener.json");
            stopFile = Path.Combine(directory, "hotkey-stop-" + instance);
            CreateHandle(new CreateParams { Parent = new IntPtr(-3) }); // HWND_MESSAGE
            BindHotkey();
            timer = new System.Windows.Forms.Timer { Interval = 750 };
            timer.Tick += (sender, args) =>
            {
                if (File.Exists(stopFile)) Application.ExitThread();
                else if (!registered) BindHotkey();
                else if (statePending) PublishState();
            };
            timer.Start();
        }

        private void BindHotkey()
        {
            registered = RegisterHotKey(Handle, 1, 0x4007, 0x4D); // Alt, Ctrl, Shift, no repeat; M
            int error = registered ? 0 : Marshal.GetLastWin32Error();
            if (error == registrationError && !statePending && File.Exists(stateFile)) return;
            registrationError = error;
            PublishState();
        }

        private void PublishState()
        {
            var state = new Dictionary<string, object> {
                { "application", ApplicationName }, { "pid", Process.GetCurrentProcess().Id }, { "instanceId", instance },
                { "registered", registered }, { "error", registrationError }, { "hotkey", Hotkey }
            };
            statePending = true;
            try
            {
                File.WriteAllText(stateFile, new JavaScriptSerializer().Serialize(state));
                statePending = false;
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        protected override void WndProc(ref Message message)
        {
            if (message.Msg == 0x0312 && message.WParam.ToInt32() == 1 && Interlocked.Exchange(ref opening, 1) == 0)
            {
                var elapsed = Stopwatch.StartNew();
                ThreadPool.QueueUserWorkItem(_ =>
                {
                    try { OpenDashboard(directory, elapsed, "hotkey"); }
                    finally { Interlocked.Exchange(ref opening, 0); }
                });
            }
            base.WndProc(ref message);
        }

        public void Dispose()
        {
            timer.Dispose();
            if (registered) UnregisterHotKey(Handle, 1);
            DestroyHandle();
            try { File.Delete(stateFile); File.Delete(stopFile); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}
