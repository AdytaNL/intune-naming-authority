// Test double, compiled at test time with Add-Type. Not part of the function.
//
// 1. A small Azure Table Storage REST emulation on localhost:
//    POST /<account>/<table>                                       insert: 204, or 409 EntityAlreadyExists
//    GET  /<account>/<table>(PartitionKey='..',RowKey='..')        point read: 200 or 404 ResourceNotFound
//    Keys with characters Table Storage forbids (/ \ # ? control characters) or over 1 KiB: 400.
//    No "Authorization: Bearer ..." header: 403, so a shared key or a missing token fails the test.
//    FailNext: the next N storage requests answer with FailStatus (for error-path tests).
// 2. /fn/: a scripted stand-in for the Azure Function, used by the client tests that run in a
//    separate Windows PowerShell 5.1 / PowerShell 7 process. Each request takes the next entry of
//    FnScript: "status|retryAfterSeconds|json body".
// 3. HttpResponseContext: stand-in for the type the Functions PowerShell worker provides.
using System;
using System.Collections.Concurrent;
using System.IO;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public class HttpResponseContext {
    public object StatusCode { get; set; }
    public System.Collections.Hashtable Headers { get; set; }
    public object Body { get; set; }
}

public static class TableEmulator {
    public static ConcurrentDictionary<string, string> Store = new ConcurrentDictionary<string, string>();
    public static ConcurrentQueue<string> FnScript = new ConcurrentQueue<string>();
    public static int DelayMs = 0;
    public static int InsertCalls = 0;
    public static int ReadCalls = 0;
    public static int FnCalls = 0;
    public static int FailNext = 0;
    public static int FailStatus = 500;
    public static int Port = 0;
    static HttpListener L;

    static bool BadKey(string k) {
        return Regex.IsMatch(k, @"[/\\#?\u0000-\u001F\u007F-\u009F]") || Encoding.UTF8.GetByteCount(k) > 1024;
    }

    public static void Start(int port) {
        if (L != null) return;
        Port = port;
        L = new HttpListener();
        L.Prefixes.Add("http://localhost:" + port + "/");
        L.Start();
        new Thread(() => { while (true) { var c = L.GetContext(); ThreadPool.QueueUserWorkItem(_ => Handle(c)); } }) { IsBackground = true }.Start();
    }

    public static void Reset() {
        Store.Clear(); string x; while (FnScript.TryDequeue(out x)) { }
        InsertCalls = 0; ReadCalls = 0; FnCalls = 0; FailNext = 0; FailStatus = 500; DelayMs = 0;
    }

    static void Write(HttpListenerContext c, int status, string body, string retryAfter) {
        c.Response.StatusCode = status;
        if (retryAfter != null) c.Response.Headers.Add("Retry-After", retryAfter);
        if (body != null) {
            var b = Encoding.UTF8.GetBytes(body);
            c.Response.ContentType = "application/json";
            c.Response.ContentLength64 = b.Length;
            c.Response.OutputStream.Write(b, 0, b.Length);
        }
        c.Response.Close();
    }

    static void Err(HttpListenerContext c, int s, string code, string msg) {
        Write(c, s, "{\"odata.error\":{\"code\":\"" + code + "\",\"message\":{\"lang\":\"en-US\",\"value\":\"" + msg + "\"}}}", null);
    }

    static string Field(string json, string name) {
        return Regex.Unescape(Regex.Match(json, "\"" + name + "\":\"((?:[^\"\\\\]|\\\\.)*)\"").Groups[1].Value);
    }

    static void Handle(HttpListenerContext c) {
        try {
            string path = Uri.UnescapeDataString(c.Request.Url.AbsolutePath);
            if (path.StartsWith("/fn/")) {
                Interlocked.Increment(ref FnCalls);
                string entry;
                if (!FnScript.TryDequeue(out entry)) { Write(c, 500, "{\"status\":\"Error\",\"message\":\"script empty\"}", null); return; }
                var p = entry.Split(new[] { '|' }, 3);
                Write(c, int.Parse(p[0]), p[2], p[1].Length > 0 ? p[1] : null);
                return;
            }
            if (DelayMs > 0) Thread.Sleep(DelayMs);
            string auth = c.Request.Headers["Authorization"] ?? "";
            if (!auth.StartsWith("Bearer ")) { Err(c, 403, "AuthorizationFailure", "Bearer token required"); return; }
            if (FailNext > 0 && Interlocked.Decrement(ref FailNext) >= 0) { Err(c, FailStatus, "InjectedFailure", "injected"); return; }
            var m = Regex.Match(path, @"^/([a-z0-9]+)/([A-Za-z0-9]+)(\(PartitionKey='(.*)',RowKey='(.*)'\))?$");
            if (!m.Success) { Err(c, 400, "InvalidUri", "bad path"); return; }
            string table = m.Groups[2].Value;
            if (c.Request.HttpMethod == "POST" && !m.Groups[3].Success) {
                Interlocked.Increment(ref InsertCalls);
                string body = new StreamReader(c.Request.InputStream).ReadToEnd();
                string pk = Field(body, "PartitionKey"), rk = Field(body, "RowKey");
                if (pk.Length == 0 || rk.Length == 0 || BadKey(pk) || BadKey(rk)) { Err(c, 400, "OutOfRangeInput", "One of the request inputs is out of range."); return; }
                if (!Store.TryAdd(table + "\u0001" + pk + "\u0001" + rk, body)) { Err(c, 409, "EntityAlreadyExists", "The specified entity already exists."); return; }
                Write(c, 204, null, null);
                return;
            }
            if (c.Request.HttpMethod == "GET" && m.Groups[3].Success) {
                Interlocked.Increment(ref ReadCalls);
                string pk = m.Groups[4].Value.Replace("''", "'"), rk = m.Groups[5].Value.Replace("''", "'");
                if (BadKey(pk) || BadKey(rk)) { Err(c, 400, "OutOfRangeInput", "One of the request inputs is out of range."); return; }
                string v;
                if (Store.TryGetValue(table + "\u0001" + pk + "\u0001" + rk, out v)) { Write(c, 200, v, null); return; }
                Err(c, 404, "ResourceNotFound", "The specified resource does not exist.");
                return;
            }
            Err(c, 400, "Unsupported", "unsupported");
        }
        catch (Exception ex) { try { Err(c, 500, "EmulatorError", ex.Message.Replace("\"", "'")); } catch { } }
    }
}
