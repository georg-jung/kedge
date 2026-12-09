// SPDX-License-Identifier: GPL-2.0-or-later
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using KeePassLib;
using KeePassLib.Security;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// The invariant "secrets never appear in snapshots, history JSON or error
/// messages" (AGENTS.md), checked generically: unique sentinels go into every
/// kind of secret (password, protected custom field, both in the history too,
/// attachment contents), and after every step of an entry's lifecycle the raw
/// JSON the ABI hands out must contain none of them, in plain text or base64.
/// </summary>
public class InvariantTests
{
    private const string Vault = "Vault";
    private const string SecretField = "Secret Custom";
    private const string SecretAttachment = "secret.txt";

    /// <summary>A fresh high-entropy value; it can't occur in the JSON by chance.</summary>
    private static string Sentinel(string kind) => $"kedge-{kind}-{Convert.ToHexString(RandomNumberGenerator.GetBytes(16))}";

    /// <summary>The secrets put into the database so far.</summary>
    private sealed class Secrets
    {
        private readonly List<string> _values = new();

        public string New(string kind)
        {
            string s = Sentinel(kind);
            _values.Add(s);
            return s;
        }

        public IReadOnlyList<string> Values => _values;
    }

    /// <summary>
    /// A database written by plain KeePassLib with secrets in the current
    /// entry and in a history version of it.
    /// </summary>
    private static byte[] CreateDatabase(Secrets secrets)
    {
        PwDatabase pd = CreateRich(Key());
        PwEntry pe = Entry(pd, Vault, "alice", secrets.New("history-password"), "https://example.com", "notes");
        pe.Strings.Set(SecretField, new ProtectedString(true, secrets.New("history-custom")));
        pe.Binaries.Set(SecretAttachment, new ProtectedBinary(false, Encoding.UTF8.GetBytes(secrets.New("history-attachment"))));
        pe.CreateBackup(pd);
        pe.Strings.Set(PwDefs.PasswordField, new ProtectedString(true, secrets.New("password")));
        pe.Strings.Set(SecretField, new ProtectedString(true, secrets.New("custom")));
        pe.Binaries.Set(SecretAttachment, new ProtectedBinary(false, Encoding.UTF8.GetBytes(secrets.New("attachment"))));
        pd.RootGroup.AddEntry(pe, true);
        return Save(pd);
    }

    private static string VaultId(Session s)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == PwDefs.TitleField && f.Value == Vault)).Uuid;

    /// <summary>
    /// The snapshot and every entry's history, as the ABI returns them, contain
    /// no secret: not in the raw bytes, not in any (unescaped) string, and not
    /// in any string that decodes as base64.
    /// </summary>
    private static async Task AssertNoSecrets(Session s, Secrets secrets, string step)
    {
        byte[] snapshot = s.SnapshotJson();
        await AssertNoSecrets(snapshot, secrets, $"{step}: snapshot");
        foreach (EntryDto e in s.Snapshot().Entries)
            await AssertNoSecrets(s.HistoryJson(e.Uuid), secrets, $"{step}: history of {e.Uuid}");
    }

    private static async Task AssertNoSecrets(byte[] json, Secrets secrets, string what)
    {
        var strings = new List<string>();
        using (JsonDocument doc = JsonDocument.Parse(json)) CollectStrings(doc.RootElement, strings);

        foreach (string secret in secrets.Values)
        {
            byte[] plain = Encoding.UTF8.GetBytes(secret);
            string base64 = Convert.ToBase64String(plain);
            await Assert.That(json.AsSpan().IndexOf(plain) < 0).IsTrue().Because($"{what} contains a secret");
            await Assert.That(json.AsSpan().IndexOf(Encoding.UTF8.GetBytes(base64)) < 0).IsTrue()
                .Because($"{what} contains a secret in base64");
            foreach (string value in strings)
            {
                await Assert.That(value.Contains(secret, StringComparison.Ordinal)).IsFalse()
                    .Because($"{what} contains a secret in a string");
                await Assert.That(value.Contains(base64, StringComparison.Ordinal)).IsFalse()
                    .Because($"{what} contains a secret in base64 in a string");
                // Base64 of a payload that merely contains the secret, at any alignment.
                if (TryDecodeBase64(value) is byte[] decoded)
                    await Assert.That(decoded.AsSpan().IndexOf(plain) < 0).IsTrue()
                        .Because($"{what} contains a secret in a base64 value");
            }
        }
    }

    private static void CollectStrings(JsonElement e, List<string> into)
    {
        switch (e.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (JsonProperty p in e.EnumerateObject())
                {
                    into.Add(p.Name);
                    CollectStrings(p.Value, into);
                }
                break;
            case JsonValueKind.Array:
                foreach (JsonElement item in e.EnumerateArray()) CollectStrings(item, into);
                break;
            case JsonValueKind.String:
                into.Add(e.GetString()!);
                break;
        }
    }

    private static byte[]? TryDecodeBase64(string s)
    {
        if (s.Length == 0 || s.Length % 4 != 0) return null;
        var buffer = new byte[s.Length / 4 * 3];
        return Convert.TryFromBase64String(s, buffer, out int n) ? buffer.AsSpan(0, n).ToArray() : null;
    }

    private static UpdateEntryCommand Update(string uuid, EntryChangesDto changes) => new() { Uuid = uuid, Changes = changes };

    private static readonly byte[] Png = { 0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4 };

    /// <summary>The checker itself finds a secret, also one in base64 inside a longer payload.</summary>
    [Test]
    public async Task TheCheckFindsALeak()
    {
        var secrets = new Secrets();
        string secret = secrets.New("leak");
        byte[] payload = Encoding.UTF8.GetBytes("x" + secret + "y");
        foreach (string json in new[]
                 {
                     $$"""{"a":"{{secret}}"}""",
                     $$"""{"{{secret}}":1}""",
                     $$"""{"png":"{{Convert.ToBase64String(payload)}}"}""",
                     $$"""{"a":"k{{secret.Substring(1)}}"}""",
                 })
        {
            await Assert.That(async () => await AssertNoSecrets(Encoding.UTF8.GetBytes(json), secrets, "test"))
                .Throws<Exception>();
        }
        await AssertNoSecrets("""{"a":"nothing to see"}"""u8.ToArray(), secrets, "test");
    }

    [Test]
    public async Task SecretsStayOutOfSnapshotsAndHistoryThroughoutTheLifecycle()
    {
        var secrets = new Secrets();
        byte[] file = CreateDatabase(secrets);

        Session s = Session.Open(file, KeyInput());
        try
        {
            await AssertNoSecrets(s, secrets, "open");
            string vault = VaultId(s);
            string group = s.Snapshot().RootGroup;

            // The secrets are there, they just aren't in the JSON.
            await Assert.That(Encoding.UTF8.GetString(s.GetField(vault, PwDefs.PasswordField))).IsEqualTo(secrets.Values[3]);
            await Assert.That(Encoding.UTF8.GetString(s.GetField(vault, SecretField, 0))).IsEqualTo(secrets.Values[1]);
            await Assert.That(Encoding.UTF8.GetString(s.GetAttachment(vault, SecretAttachment, 0))).IsEqualTo(secrets.Values[2]);

            string added = s.Apply(new AddEntryCommand
            {
                Group = group,
                Changes = new()
                {
                    Fields = new()
                    {
                        [PwDefs.TitleField] = new() { Value = "Added" },
                        [PwDefs.PasswordField] = new() { Value = secrets.New("added-password") },
                        ["PIN"] = new() { Value = secrets.New("added-custom"), Protected = true },
                    },
                    Attachments = new() { ["key.txt"] = Encoding.UTF8.GetBytes(secrets.New("added-attachment")) },
                },
            }).Created!;
            await AssertNoSecrets(s, secrets, "add entry");

            s.Apply(Update(vault, new()
            {
                Fields = new()
                {
                    [PwDefs.PasswordField] = new() { Value = secrets.New("updated-password") },
                    [SecretField] = new() { Value = secrets.New("updated-custom") },
                },
            }));
            await Assert.That(s.History(vault).Count).IsEqualTo(2);
            await AssertNoSecrets(s, secrets, "update entry");

            string folder = s.Apply(new AddGroupCommand { Parent = group, Name = "Folder" }).Created!;
            s.Apply(new MoveEntryCommand { Uuid = vault, Group = folder });
            await AssertNoSecrets(s, secrets, "move entry");

            s.Apply(Update(vault, new()
            {
                Attachments = new() { ["more.txt"] = Encoding.UTF8.GetBytes(secrets.New("more-attachment")) },
            }));
            await AssertNoSecrets(s, secrets, "add attachment");
            s.Apply(Update(vault, new() { RemoveAttachments = new() { SecretAttachment } }));
            await AssertNoSecrets(s, secrets, "remove attachment");

            s.Apply(Update(vault, new() { CustomIconPng = Png }));
            await AssertNoSecrets(s, secrets, "custom icon");

            s.Apply(new RestoreEntryCommand { Uuid = vault, Version = 0 });
            await Assert.That(Encoding.UTF8.GetString(s.GetField(vault, PwDefs.PasswordField))).IsEqualTo(secrets.Values[0]);
            await AssertNoSecrets(s, secrets, "restore from history");

            // A concurrent edit, made with plain KeePassLib (Windows KeePass).
            byte[] saved = s.Save();
            await AssertNoSecrets(s, secrets, "save");
            PwDatabase other = Load(saved, Key());
            PwEntry pe = FindEntry(other, vault);
            pe.CreateBackup(other);
            pe.Strings.Set(PwDefs.PasswordField, new ProtectedString(true, secrets.New("concurrent-password")));
            pe.Strings.Set("Concurrent", new ProtectedString(true, secrets.New("concurrent-custom")));
            pe.Binaries.Set("concurrent.txt", new ProtectedBinary(false, Encoding.UTF8.GetBytes(secrets.New("concurrent-attachment"))));
            pe.LastModificationTime = pe.LastModificationTime.AddMinutes(1);
            s.Apply(Update(added, new() { Fields = new() { [PwDefs.PasswordField] = new() { Value = secrets.New("local-password") } } }));
            s.Merge(Save(other));
            await Assert.That(Encoding.UTF8.GetString(s.GetField(vault, "Concurrent"))).StartsWith("kedge-concurrent-custom-");
            await AssertNoSecrets(s, secrets, "merge");

            byte[] reopened = s.Save();
            s.Dispose();
            s = Session.Open(reopened, KeyInput());
            await Assert.That(s.History(vault).Count).IsGreaterThan(2);
            await AssertNoSecrets(s, secrets, "reopen");
        }
        finally
        {
            s.Dispose();
        }
    }

    /// <summary>Messages of errors, which the ABI returns as JSON, carry no secret.</summary>
    [Test]
    public async Task ErrorMessagesDoNotEchoSecrets()
    {
        var secrets = new Secrets();
        byte[] file = CreateDatabase(secrets);
        string wrongPassword = secrets.New("wrong-password");
        string keyFileData = secrets.New("key-file");

        var messages = new List<(string What, EngineException Error)>();
        void Capture(string what, Action action)
            => messages.Add((what, Assert.Throws<EngineException>(action)));

        Capture("wrong password", () => Session.Open(file, KeyInput(wrongPassword)));
        // An XML key file whose structure is broken; the key data in it is secret.
        Capture("broken key file", () => Session.Open(file, KeyInput(keyFile: Encoding.UTF8.GetBytes(
            $"""<?xml version="1.0" encoding="utf-8"?><KeyFile><Meta><Version>2.0</Version></Meta><Key><Data Hash="00">{keyFileData}</Data></Key></KeyFile>"""))));
        Capture("corrupt file", () => Session.Open(file.AsSpan(0, file.Length / 2), KeyInput()));

        using Session s = Session.Open(file, KeyInput());
        string vault = VaultId(s);
        string secret = secrets.New("command");

        // Commands that carry a secret and fail, in the JSON and in the executor.
        string png = Convert.ToBase64String(Encoding.UTF8.GetBytes(secret));
        foreach (string template in new[]
                 {
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET","protected":"yes"}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET" x}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET","unknown":1}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET"}},"icon":1000}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET"},"":{"value":"x"}}}}""",
                     """{"op":"updateEntry","uuid":"00000000000000000000000000000000","changes":{"fields":{"Password":{"value":"SECRET"}}}}""",
                     """{"op":"steal","value":"SECRET"}""",
                     """{"value":"SECRET"}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"customIconPng":"PNG"}}""",
                 })
        {
            string json = template.Replace("VAULT", vault).Replace("SECRET", secret).Replace("PNG", png);
            Capture($"command {template}", () => s.ApplyJson(Encoding.UTF8.GetBytes(json)));
        }

        Capture("missing field", () => s.GetField(vault, "Missing"));
        Capture("missing history version", () => s.GetField(vault, PwDefs.PasswordField, 7));
        Capture("missing attachment", () => s.GetAttachment(vault, "missing.txt"));
        Capture("missing entry", () => s.History("00000000000000000000000000000000"));
        Capture("merge with another key", () => s.Merge(Save(CreateRich(Key(wrongPassword)))));

        await Assert.That(s.Snapshot().Database.Modified).IsFalse();
        foreach ((string what, EngineException error) in messages)
        {
            for (Exception? ex = error; ex != null; ex = ex.InnerException)
            {
                foreach (string value in secrets.Values)
                {
                    await Assert.That(ex.Message.Contains(value, StringComparison.Ordinal)).IsFalse()
                        .Because($"the error for {what} echoes a secret: {ex.Message}");
                    await Assert.That(ex.Message.Contains(Convert.ToBase64String(Encoding.UTF8.GetBytes(value)), StringComparison.Ordinal)).IsFalse()
                        .Because($"the error for {what} echoes a secret in base64: {ex.Message}");
                }
            }
        }
    }
}
