// SPDX-License-Identifier: GPL-2.0-or-later
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Skips a test unless KEDGE_KEEPASSXC_CLI names a keepassxc-cli executable, so
/// the suite reports "skipped" (not "passed") where KeePassXC is not installed.
/// </summary>
[AttributeUsage(AttributeTargets.Class | AttributeTargets.Method)]
public sealed class RequiresKeePassXcAttribute : SkipAttribute
{
    public RequiresKeePassXcAttribute() : base("KEDGE_KEEPASSXC_CLI is not set (path to keepassxc-cli)") { }

    public override Task<bool> ShouldSkip(TestRegisteredContext context)
        => Task.FromResult(string.IsNullOrEmpty(KeePassXcCli.Path));
}

/// <summary>Thin wrapper around keepassxc-cli. Secrets go through stdin, never argv.</summary>
internal static class KeePassXcCli
{
    public static string? Path => Environment.GetEnvironmentVariable("KEDGE_KEEPASSXC_CLI");

    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(60);

    public sealed record Result(int ExitCode, string Stdout, string Stderr);

    /// <summary>Runs keepassxc-cli with <paramref name="stdinLines"/> on stdin; throws on a non-zero exit.</summary>
    public static Result Run(IEnumerable<string> args, params string[] stdinLines)
    {
        Result r = RunRaw(args, stdinLines);
        if (r.ExitCode != 0)
            throw new InvalidOperationException(
                $"keepassxc-cli {string.Join(' ', args)} exited with {r.ExitCode}\nstdout: {r.Stdout}\nstderr: {r.Stderr}");
        return r;
    }

    public static Result RunRaw(IEnumerable<string> args, params string[] stdinLines)
    {
        var psi = new ProcessStartInfo(Path!)
        {
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false),
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (string a in args) psi.ArgumentList.Add(a);
        psi.Environment["QT_QPA_PLATFORM"] = "offscreen";
        psi.Environment["LC_ALL"] = "C.UTF-8";

        using var p = new Process { StartInfo = psi };
        p.Start();
        // Drain both pipes concurrently so a full pipe cannot deadlock the child.
        Task<string> stdout = p.StandardOutput.ReadToEndAsync();
        Task<string> stderr = p.StandardError.ReadToEndAsync();
        try
        {
            foreach (string line in stdinLines) p.StandardInput.Write(line + "\n");
            p.StandardInput.Close();
        }
        catch (IOException) { /* child exited early; its exit code and stderr explain why */ }

        if (!p.WaitForExit(Timeout))
        {
            try { p.Kill(true); } catch (InvalidOperationException) { }
            throw new TimeoutException($"keepassxc-cli {string.Join(' ', args)} timed out after {Timeout.TotalSeconds}s\nstdout: {stdout.GetAwaiter().GetResult()}\nstderr: {stderr.GetAwaiter().GetResult()}");
        }
        p.WaitForExit(); // flush async readers
        return new Result(p.ExitCode, stdout.GetAwaiter().GetResult(), stderr.GetAwaiter().GetResult());
    }
}

/// <summary>A database file on disk plus the credentials keepassxc-cli needs to open it.</summary>
internal sealed record KxDb(string Path, string? Password, string? KeyFilePath)
{
    /// <summary>"-q [--no-password] [-k key] db", ready for a subcommand name in front.</summary>
    public List<string> Args(string command, params string[] extra)
    {
        var a = new List<string> { command, "-q" };
        if (Password == null) a.Add("--no-password");
        if (KeyFilePath != null) { a.Add("-k"); a.Add(KeyFilePath); }
        a.AddRange(extra);
        a.Add(Path);
        return a;
    }

    private string[] Stdin(params string[] more)
        => (Password == null ? Array.Empty<string>() : new[] { Password }).Concat(more).ToArray();

    public string Ls() => KeePassXcCli.Run(Args("ls", "-R", "-f"), Stdin()).Stdout.Replace("\r\n", "\n");

    public string Attr(string entry, string attribute)
    {
        List<string> a = Args("show", "-s", "-a", attribute);
        a.Add(entry);
        string o = KeePassXcCli.Run(a, Stdin()).Stdout.Replace("\r\n", "\n");
        return o.EndsWith('\n') ? o[..^1] : o; // exactly one terminating newline
    }

    /// <summary>`show --all` without -s: protected values are masked.</summary>
    public string ShowAll(string entry)
    {
        List<string> a = Args("show", "--all");
        a.Add(entry);
        return KeePassXcCli.Run(a, Stdin()).Stdout.Replace("\r\n", "\n");
    }

    public void Add(string entry, string? username, string? url, string? notes, string? password)
    {
        var extra = new List<string>();
        if (username != null) { extra.Add("-u"); extra.Add(username); }
        if (url != null) { extra.Add("--url"); extra.Add(url); }
        if (notes != null) { extra.Add("--notes"); extra.Add(notes); }
        if (password != null) extra.Add("-p");
        List<string> a = Args("add", extra.ToArray());
        a.Add(entry);
        KeePassXcCli.Run(a, password == null ? Stdin() : Stdin(password));
    }

    public void Mkdir(string group)
    {
        List<string> a = Args("mkdir");
        a.Add(group);
        KeePassXcCli.Run(a, Stdin());
    }

    /// <summary>Asserts every expected attribute of an entry, reporting all mismatches at once.</summary>
    public void ExpectEntry(string entry, IReadOnlyDictionary<string, string> expected)
    {
        var bad = new List<string>();
        foreach ((string attr, string want) in expected)
        {
            string got = Attr(entry, attr);
            if (got != want) bad.Add($"  {attr}: expected [{want}] but keepassxc-cli shows [{got}]");
        }
        if (bad.Count > 0)
            throw new InvalidOperationException($"Entry '{entry}' in {System.IO.Path.GetFileName(Path)} differs:\n{string.Join('\n', bad)}");
    }
}

[RequiresKeePassXc]
public class KeePassXcInteropTests
{
    private const string UnicodePassword = "pässwörd-€-日本語-😀";

    private static readonly IReadOnlyDictionary<string, string> RichExpected = new Dictionary<string, string>
    {
        ["Title"] = "Rich ünï €",
        ["UserName"] = "алиса@example.com",
        ["Password"] = "s3cr3t-ä€😀 \"quoted\" 'single' \\back",
        ["URL"] = "https://example.com/path?q=1&r=日本",
        ["Notes"] = "line1\nline2 ünï\n\ttabbed",
        ["API Key"] = "protected-custom-ö",
        ["Plain Custom"] = "plain-custom-ß",
        ["Empty Custom"] = "",
    };

    private static FieldValueDto V(string s, bool? prot = null) => new() { Value = s, Protected = prot };

    // --------------------------------------------------------------- helpers

    private static string NewDir() => Directory.CreateTempSubdirectory("kedge-kxc-").FullName;

    private static void Cleanup(string dir)
    {
        try { Directory.Delete(dir, true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
    }

    private static byte[] RandomKeyFile() => RandomNumberGenerator.GetBytes(32);

    /// <summary>Creates a database with the rich entry plus one more, returns the saved bytes.</summary>
    private static byte[] BuildKedgeDatabase(string? password, byte[]? keyFile, CreateOptionsDto options)
    {
        using Session s = CreateSession(password, keyFile, options);
        string root = s.Snapshot().RootGroup;
        s.Apply(new AddEntryCommand
        {
            Group = root,
            Changes = new()
            {
                Fields = new()
                {
                    ["Title"] = V(RichExpected["Title"]),
                    ["UserName"] = V(RichExpected["UserName"]),
                    ["Password"] = V(RichExpected["Password"]),
                    ["URL"] = V(RichExpected["URL"]),
                    ["Notes"] = V(RichExpected["Notes"]),
                    ["API Key"] = V(RichExpected["API Key"], true),
                    ["Plain Custom"] = V(RichExpected["Plain Custom"], false),
                    ["Empty Custom"] = V(""),
                },
                Tags = new() { "work", "ünï", "important" },
            },
        });
        s.Apply(new AddEntryCommand
        {
            Group = root,
            Changes = new() { Fields = new() { ["Title"] = V("Second"), ["UserName"] = V("bob"), ["Password"] = V("pw2") } },
        });
        return s.Save();
    }

    private static Session CreateSession(string? password, byte[]? keyFile, CreateOptionsDto options)
        => Session.Create(KeyInput(password, keyFile), options);

    // The full content check, run for every KDF and key mode.
    private static async Task VerifyWithKeePassXc(KxDb db)
    {
        // Layout: both entries directly under the root group.
        string[] listed = db.Ls().Split('\n', StringSplitOptions.RemoveEmptyEntries);
        await Assert.That(Sorted(listed)).IsEqualTo(Sorted(new[] { RichExpected["Title"], "Second" }));

        db.ExpectEntry("/" + RichExpected["Title"], RichExpected);
        db.ExpectEntry("/Second", new Dictionary<string, string> { ["UserName"] = "bob", ["Password"] = "pw2", ["URL"] = "", ["Notes"] = "" });

        // KeePassXC separates tags with ';' or ','; compare as a set.
        string tags = db.Attr("/" + RichExpected["Title"], "Tags");
        string[] tagSet = tags.Split(new[] { ';', ',' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        await Assert.That(Sorted(tagSet)).IsEqualTo(Sorted(new[] { "important", "work", "ünï" }));

        // The custom field is protected in the file: `show --all` without -s lists it, masked.
        string all = db.ShowAll("/" + RichExpected["Title"]);
        await Assert.That(all).Contains("API Key: PROTECTED");
        await Assert.That(all.Contains(RichExpected["API Key"], StringComparison.Ordinal)).IsFalse();
    }

    // --------------------------------------------------- Kedge -> KeePassXC

    [Test]
    [Arguments("aes")]
    [Arguments("argon2d")]
    [Arguments("argon2id")]
    public async Task KedgeDatabaseReadByKeePassXc(string kdf)
    {
        string dir = NewDir();
        try
        {
            byte[] bytes = BuildKedgeDatabase(UnicodePassword, null, new CreateOptionsDto
            {
                Name = "Kedge → KeePassXC ünï",
                Kdf = kdf,
                AesRounds = 1000,
                Argon2Memory = 1024 * 1024,
                Argon2Iterations = 2,
                Argon2Parallelism = 2,
            });
            string path = Path.Combine(dir, kdf + ".kdbx");
            await File.WriteAllBytesAsync(path, bytes);
            await VerifyWithKeePassXc(new KxDb(path, UnicodePassword, null));
        }
        finally { Cleanup(dir); }
    }

    [Test]
    public async Task KedgeDatabaseWithPasswordAndKeyFile()
    {
        string dir = NewDir();
        try
        {
            byte[] keyFile = RandomKeyFile();
            string keyPath = Path.Combine(dir, "key.key");
            await File.WriteAllBytesAsync(keyPath, keyFile);
            byte[] bytes = BuildKedgeDatabase(Password, keyFile, new CreateOptionsDto { Kdf = "argon2id", Argon2Memory = 1024 * 1024, Argon2Iterations = 2, Argon2Parallelism = 2 });
            string path = Path.Combine(dir, "pwkey.kdbx");
            await File.WriteAllBytesAsync(path, bytes);

            await VerifyWithKeePassXc(new KxDb(path, Password, keyPath));

            // Without the key file KeePassXC must refuse, proving the key file really is part of the key.
            // Not -q, so stderr names the reason (rather than, say, a missing file).
            KeePassXcCli.Result r = KeePassXcCli.RunRaw(new[] { "ls", path }, Password);
            await Assert.That(r.ExitCode).IsNotEqualTo(0);
            await Assert.That(r.Stderr).Contains("Invalid credentials");
        }
        finally { Cleanup(dir); }
    }

    [Test]
    public async Task KedgeDatabaseWithKeyFileOnly()
    {
        string dir = NewDir();
        try
        {
            byte[] keyFile = RandomKeyFile();
            string keyPath = Path.Combine(dir, "key.key");
            await File.WriteAllBytesAsync(keyPath, keyFile);
            byte[] bytes = BuildKedgeDatabase(null, keyFile, new CreateOptionsDto { Kdf = "aes", AesRounds = 1000 });
            string path = Path.Combine(dir, "keyonly.kdbx");
            await File.WriteAllBytesAsync(path, bytes);
            await VerifyWithKeePassXc(new KxDb(path, null, keyPath));
        }
        finally { Cleanup(dir); }
    }

    [Test]
    public async Task WrongPasswordIsRejectedByBothImplementations()
    {
        string dir = NewDir();
        try
        {
            // Written by Kedge: KeePassXC opens it with the password, and refuses another one.
            string kedgePath = Path.Combine(dir, "kedge.kdbx");
            await File.WriteAllBytesAsync(kedgePath, BuildKedgeDatabase(Password, null, new CreateOptionsDto { Kdf = "aes", AesRounds = 1000 }));
            new KxDb(kedgePath, Password, null).Ls();
            KeePassXcCli.Result r = KeePassXcCli.RunRaw(new[] { "ls", kedgePath }, "not the password");
            await Assert.That(r.ExitCode).IsNotEqualTo(0);
            await Assert.That(r.Stderr).Contains("Invalid credentials");

            // Written by KeePassXC: Kedge opens it with the password, and reports a key error for another one.
            string kxcPath = Path.Combine(dir, "kxc.kdbx");
            KeePassXcCli.Run(new[] { "db-create", "-q", "-p", "-t", "100", kxcPath }, Password, Password);
            byte[] kxcBytes = File.ReadAllBytes(kxcPath);
            using (Session.Open(kxcBytes, KeyInput(Password))) { }
            var ex = Assert.Throws<EngineException>(() => Session.Open(kxcBytes, KeyInput("not the password")));
            await Assert.That(ex.Status).IsEqualTo(EngineStatus.Key);
        }
        finally { Cleanup(dir); }
    }

    // --------------------------------------------------- KeePassXC -> Kedge

    [Test]
    public async Task KeePassXcDatabaseReadAndEditedByKedge()
    {
        string dir = NewDir();
        try
        {
            string path = Path.Combine(dir, "kxc.kdbx");
            // db-create -p reads the password and its confirmation from stdin; -t keeps the KDF fast.
            KeePassXcCli.Run(new[] { "db-create", "-q", "-p", "-t", "100", path }, UnicodePassword, UnicodePassword);
            var db = new KxDb(path, UnicodePassword, null);

            db.Add("Mail", "carol@example.com", "https://mail.example.com", "multi\nline note", "pässwörd-€1");
            db.Mkdir("Work");
            db.Add("Work/Server ünï", "root", null, null, "srv-😀-pw");

            // KeePassXC -> Kedge
            string workGroup;
            string serverUuid;
            {
                using Session s = Session.Open(File.ReadAllBytes(path), KeyInput(UnicodePassword));
                SnapshotDto snap = s.Snapshot();

                GroupDto work = snap.Groups.Single(g => g.Name == "Work");
                workGroup = work.Uuid;
                await Assert.That(work.Parent).IsEqualTo(snap.RootGroup);
                await Assert.That(snap.Entries.Count).IsEqualTo(2);

                EntryDto mail = snap.Entries.Single(e => Field(e, "Title") == "Mail");
                await Assert.That(mail.Group).IsEqualTo(snap.RootGroup);
                await Assert.That(Field(mail, "UserName")).IsEqualTo("carol@example.com");
                await Assert.That(Field(mail, "URL")).IsEqualTo("https://mail.example.com");
                await Assert.That(Field(mail, "Notes")).IsEqualTo("multi\nline note");
                await Assert.That(Encoding.UTF8.GetString(s.GetField(mail.Uuid, "Password"))).IsEqualTo("pässwörd-€1");

                EntryDto server = snap.Entries.Single(e => Field(e, "Title") == "Server ünï");
                serverUuid = server.Uuid;
                await Assert.That(server.Group).IsEqualTo(work.Uuid);
                await Assert.That(Field(server, "UserName")).IsEqualTo("root");
                await Assert.That(Encoding.UTF8.GetString(s.GetField(server.Uuid, "Password"))).IsEqualTo("srv-😀-pw");

                // Edit through Kedge: change a password, add a protected custom field and tags, add an entry in the sub-group.
                s.Apply(new UpdateEntryCommand
                {
                    Uuid = mail.Uuid,
                    Changes = new()
                    {
                        Fields = new() { ["Password"] = V("edited-pw-ä"), ["Token"] = V("tok-€", true) },
                        Tags = new() { "edited", "kedge" },
                    },
                });
                s.Apply(new AddEntryCommand
                {
                    Group = workGroup,
                    Changes = new() { Fields = new() { ["Title"] = V("Added by Kedge"), ["UserName"] = V("kedge"), ["Password"] = V("kp-ü") } },
                });
                File.WriteAllBytes(path, s.Save());
            }

            // Kedge -> KeePassXC: the edited file still reads, with both sides' data intact.
            string[] listed = db.Ls().Split('\n', StringSplitOptions.RemoveEmptyEntries);
            await Assert.That(Sorted(listed)).IsEqualTo(Sorted(new[] { "Mail", "Work/", "Work/Added by Kedge", "Work/Server ünï" }));
            db.ExpectEntry("/Mail", new Dictionary<string, string>
            {
                ["UserName"] = "carol@example.com",
                ["URL"] = "https://mail.example.com",
                ["Notes"] = "multi\nline note",
                ["Password"] = "edited-pw-ä",
                ["Token"] = "tok-€",
            });
            await Assert.That(db.ShowAll("/Mail")).Contains("Token: PROTECTED");
            string[] mailTags = db.Attr("/Mail", "Tags").Split(new[] { ';', ',' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            await Assert.That(Sorted(mailTags)).IsEqualTo(Sorted(new[] { "edited", "kedge" }));
            db.ExpectEntry("/Work/Added by Kedge", new Dictionary<string, string> { ["UserName"] = "kedge", ["Password"] = "kp-ü" });
            db.ExpectEntry("/Work/Server ünï", new Dictionary<string, string> { ["UserName"] = "root", ["Password"] = "srv-😀-pw" });

            // And KeePassXC can write to the Kedge-saved file, which Kedge then reads back.
            db.Add("Work/Back again", "xc", null, null, "xc-pw");
            using Session again = Session.Open(File.ReadAllBytes(path), KeyInput(UnicodePassword));
            SnapshotDto last = again.Snapshot();
            await Assert.That(last.Entries.Count).IsEqualTo(4);
            await Assert.That(last.Entries.Any(e => e.Uuid == serverUuid)).IsTrue();
            EntryDto back = last.Entries.Single(e => Field(e, "Title") == "Back again");
            await Assert.That(back.Group).IsEqualTo(workGroup);
        }
        finally { Cleanup(dir); }
    }

    private static string Sorted(IEnumerable<string> xs) => string.Join("\n", xs.OrderBy(x => x, StringComparer.Ordinal));

    private static string? Field(EntryDto e, string key) => e.Fields.FirstOrDefault(f => f.Key == key)?.Value;
}
