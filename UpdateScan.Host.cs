using System;
using System.Collections.ObjectModel;
using System.Diagnostics;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Text;
using System.Threading;
using System.Windows.Forms;

internal static class UpdateScanHost
{
    [STAThread]
    private static int Main(string[] args)
    {
        string folder = AppDomain.CurrentDomain.BaseDirectory;
        bool mcpMode = Array.IndexOf(args, "--mcp") >= 0;
        bool selfTest = Array.IndexOf(args, "--self-test") >= 0;
        Stopwatch timer = Stopwatch.StartNew();
        string logName = mcpMode ? "MCP-错误.log" : (selfTest ? "启动自检.log" : "启动错误.log");
        string logFile = Path.Combine(folder, logName);
        Action<string> writeSafeLog = delegate(string content)
        {
            try
            {
                File.WriteAllText(logFile, content, new UTF8Encoding(true));
            }
            catch
            {
                try
                {
                    string fallbackDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "UpdateScan");
                    Directory.CreateDirectory(fallbackDir);
                    File.WriteAllText(Path.Combine(fallbackDir, logName), content, new UTF8Encoding(true));
                }
                catch { }
            }
        };

        if (mcpMode)
        {
            return RunMcpServer(folder, writeSafeLog);
        }

        try
        {
            Directory.SetCurrentDirectory(folder);
            string script = Path.Combine(folder, "UpdateScanGUI.ps1");
            if (!File.Exists(script)) throw new FileNotFoundException("缺少软件界面文件，请保持 UpdateScan 文件夹完整。", script);
            // Host Windows PowerShell's engine in this GUI process. No console or child powershell.exe.
            InitialSessionState state = InitialSessionState.CreateDefault();
            state.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
            using (Runspace runspace = RunspaceFactory.CreateRunspace(state))
            {
                runspace.ApartmentState = ApartmentState.STA;
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                Runspace.DefaultRunspace = runspace;
                using (PowerShell shell = PowerShell.Create())
                {
                    shell.Runspace = runspace;
                    shell.AddCommand(script);
                    if (selfTest) shell.AddParameter("SelfTest");
                    shell.Invoke();
                    StringBuilder details = new StringBuilder();
                    details.AppendLine("启动耗时（毫秒）：" + timer.ElapsedMilliseconds);
                    foreach (InformationRecord message in shell.Streams.Information) details.AppendLine(message.ToString());
                    foreach (ErrorRecord error in shell.Streams.Error) details.AppendLine(error.ToString());
                    if (selfTest || shell.HadErrors) writeSafeLog(details.ToString());
                    return shell.HadErrors ? 1 : 0;
                }
            }
        }
        catch (Exception error)
        {
            writeSafeLog(error.ToString());
            if (!selfTest) MessageBox.Show("启动失败：" + error.Message + "\n详情已写入启动错误日志。", "UpdateScan", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static int RunMcpServer(string folder, Action<string> writeSafeLog)
    {
        try
        {
            Directory.SetCurrentDirectory(folder);
            string mcpScript = Path.Combine(folder, "UpdateScan.Mcp.ps1");
            if (!File.Exists(mcpScript))
            {
                writeSafeLog("Missing UpdateScan.Mcp.ps1 at " + mcpScript);
                return 1;
            }

            InitialSessionState state = InitialSessionState.CreateDefault();
            state.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
            using (Runspace runspace = RunspaceFactory.CreateRunspace(state))
            {
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                Runspace.DefaultRunspace = runspace;

                using (PowerShell init = PowerShell.Create())
                {
                    init.Runspace = runspace;
                    init.AddScript(". $args[0]");
                    init.AddArgument(mcpScript);
                    init.Invoke();
                    if (init.HadErrors)
                    {
                        StringBuilder errSb = new StringBuilder("MCP init errors:\r\n");
                        foreach (ErrorRecord er in init.Streams.Error) errSb.AppendLine(er.ToString());
                        writeSafeLog(errSb.ToString());
                        return 1;
                    }
                }

                Encoding utf8NoBom = new UTF8Encoding(false);
                Stream stdin = Console.OpenStandardInput();
                Stream stdout = Console.OpenStandardOutput();
                if (stdin == Stream.Null || stdout == Stream.Null)
                {
                    return 0;
                }

                using (StreamReader reader = new StreamReader(stdin, utf8NoBom))
                {
                    string line;
                    while ((line = reader.ReadLine()) != null)
                    {
                        string trimmed = line.Trim();
                        if (trimmed.Length == 0) continue;

                        bool useContentLength = false;
                        string jsonPayload = null;

                        if (trimmed.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                        {
                            useContentLength = true;
                            int contentLength = int.Parse(trimmed.Substring("Content-Length:".Length).Trim());
                            string headerLine;
                            while ((headerLine = reader.ReadLine()) != null && headerLine.Trim().Length > 0) { }
                            char[] buf = new char[contentLength];
                            int readTotal = 0;
                            while (readTotal < contentLength)
                            {
                                int n = reader.Read(buf, readTotal, contentLength - readTotal);
                                if (n <= 0) break;
                                readTotal += n;
                            }
                            jsonPayload = new string(buf, 0, readTotal);
                        }
                        else
                        {
                            jsonPayload = trimmed;
                        }

                        string responseJson = DispatchMcpMessage(runspace, jsonPayload);
                        if (!string.IsNullOrEmpty(responseJson))
                        {
                            if (useContentLength)
                            {
                                byte[] bodyBytes = utf8NoBom.GetBytes(responseJson);
                                byte[] headerBytes = Encoding.ASCII.GetBytes("Content-Length: " + bodyBytes.Length + "\r\n\r\n");
                                stdout.Write(headerBytes, 0, headerBytes.Length);
                                stdout.Write(bodyBytes, 0, bodyBytes.Length);
                                stdout.Flush();
                            }
                            else
                            {
                                byte[] lineBytes = utf8NoBom.GetBytes(responseJson + "\n");
                                stdout.Write(lineBytes, 0, lineBytes.Length);
                                stdout.Flush();
                            }
                        }
                    }
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            writeSafeLog(ex.ToString());
            return 1;
        }
    }

    private static string DispatchMcpMessage(Runspace runspace, string rawJson)
    {
        using (PowerShell ps = PowerShell.Create())
        {
            ps.Runspace = runspace;
            ps.AddCommand("Invoke-UpdateScanMcpMessage");
            ps.AddParameter("RawJson", rawJson);
            Collection<PSObject> results = ps.Invoke();
            if (results != null && results.Count > 0 && results[0] != null)
            {
                return results[0].ToString();
            }
            return string.Empty;
        }
    }
}
