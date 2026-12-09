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
/// attachment contents, the master key), and after every step of an entry's
/// lifecycle the raw JSON the ABI hands out must contain none of them: not a
/// sentinel's random core (so a value with only its prefix masked counts), in
/// plain text, hex or base64.
/// </summary>
public class InvariantTests
{
    private const string Vault = "Vault";
    private const string SecretField = "Secret Custom";
    private const string SecretAttachment = "secret.txt";

    /// <summary>
    /// The secrets put into the database so far. Each is "kedge-kind-" and a
    /// random core of 32 hex digits, which can't occur in the JSON by chance.
    /// </summary>
    private sealed class Secrets
    {
        private readonly List<string> _values = new();
        private readonly List<string[]> _needles = new();

        public string New(string kind)
        {
            string core = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));
            _values.Add($"kedge-{kind}-{core}");
            _needles.Add(Needles(core));
            return _values[^1];
        }

        public IReadOnlyList<string> Values => _values;

        /// <summary>What must not appear: any of these betrays (part of) a secret.</summary>
        public IEnumerable<string> All => _needles.SelectMany(n => n);

        /// <summary>
        /// The core in plain text and as hex of its bytes, and as base64 at each
        /// of the three alignments it can have inside a longer payload (without
        /// the characters at either end that depend on the neighbouring bytes).
        /// </summary>
        private static string[] Needles(string core)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(core);
            var needles = new List<string> { core, Convert.ToHexString(bytes), Convert.ToHexStringLower(bytes) };
            for (int offset = 0; offset < 3; offset++)
            {
                string b64 = Convert.ToBase64String(new byte[offset].Concat(bytes).ToArray());
                int start = offset == 0 ? 0 : 4;
                needles.Add(b64.Substring(start, b64.TrimEnd('=').Length - 4 - start));
            }
            return needles.ToArray();
        }
    }

    /// <summary>The secrets of the entry <see cref="Vault"/>, now and in its history version.</summary>
    private sealed record Seeded(
        byte[] File, string HistoryPassword, string HistoryCustom, string HistoryAttachment,
        string CurrentPassword, string Custom, string Attachment);

    /// <summary>
    /// A database written by plain KeePassLib with secrets in the current
    /// entry and in a history version of it. Its master password is
    /// TestDatabases.Password unless one is given. With
    /// <paramref name="protectPassword"/> off, as KeePass lets a user set it,
    /// KeePassLib writes and loads passwords without memory protection.
    /// </summary>
    private static Seeded CreateDatabase(Secrets secrets, string password = Password, bool protectPassword = true)
    {
        PwDatabase pd = CreateRich(Key(password));
        pd.MemoryProtection.ProtectPassword = protectPassword;
        string historyPassword = secrets.New("history-password"), historyCustom = secrets.New("history-custom"),
            historyAttachment = secrets.New("history-attachment");
        PwEntry pe = Entry(pd, Vault, "alice", historyPassword, "https://example.com", "notes");
        pe.Strings.Set(SecretField, new ProtectedString(true, historyCustom));
        pe.Binaries.Set(SecretAttachment, new ProtectedBinary(false, Encoding.UTF8.GetBytes(historyAttachment)));
        pe.CreateBackup(pd);
        string current = secrets.New("password"), custom = secrets.New("custom"), attachment = secrets.New("attachment");
        pe.Strings.Set(PwDefs.PasswordField, new ProtectedString(true, current));
        pe.Strings.Set(SecretField, new ProtectedString(true, custom));
        pe.Binaries.Set(SecretAttachment, new ProtectedBinary(false, Encoding.UTF8.GetBytes(attachment)));
        pd.RootGroup.AddEntry(pe, true);
        return new Seeded(Save(pd), historyPassword, historyCustom, historyAttachment, current, custom, attachment);
    }

    private static string VaultId(Session s)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == PwDefs.TitleField && f.Value == Vault)).Uuid;

    /// <summary>
    /// The snapshot and every entry's history, as the ABI returns them, contain
    /// no secret: not in the raw bytes, not in any (unescaped) string or
    /// property name, and not in any string that decodes as base64.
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

        // Strings as they are once parsed: JSON may escape any character
        // (System.Text.Json writes '+' as \u002B), which the raw bytes hide.
        // Base64 strings are decoded too, and searched in turn.
        var decoded = new List<string>();
        foreach (string value in strings)
            if (TryDecodeBase64(value) is byte[] bytes)
                decoded.Add(Encoding.Latin1.GetString(bytes));
        string raw = Encoding.UTF8.GetString(json);
        foreach (string needle in secrets.All)
        {
            await Assert.That(raw.Contains(needle, StringComparison.Ordinal)).IsFalse()
                .Because($"{what} contains a secret");
            foreach (string value in strings.Concat(decoded))
                await Assert.That(value.Contains(needle, StringComparison.Ordinal)).IsFalse()
                    .Because($"{what} contains a secret in a string");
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

    /// <summary>
    /// The checker itself finds a secret, also an escaped one, part of one, and
    /// one in base64, alone or inside a longer payload or string.
    /// </summary>
    [Test]
    public async Task TheCheckFindsALeak()
    {
        var secrets = new Secrets();
        string secret = secrets.New("leak");
        string core = secret["kedge-leak-".Length..];
        // \u escapes of the first character and of every '+', as an encoder may write them.
        static string Escape(string s) => "\\u" + ((int)s[0]).ToString("x4") + s[1..].Replace("+", "\\u002B");
        string Base64(string prefix, string suffix) => Convert.ToBase64String(Encoding.UTF8.GetBytes(prefix + secret + suffix));
        foreach (string json in new[]
                 {
                     $$"""{"a":"{{secret}}"}""",
                     $$"""{"a":"{{Escape(secret)}}"}""",
                     $$"""{"{{Escape(secret)}}":1}""",
                     $$"""{"a":"*{{secret[1..]}}"}""",
                     $$"""{"a":"{{core}}"}""",
                     $$"""{"a":"{{Convert.ToHexString(Encoding.UTF8.GetBytes(core))}}"}""",
                     $$"""{"a":"{{Escape(Base64("", ""))}}"}""",
                     $$"""{"png":"{{Escape(Base64("x", "y"))}}"}""",
                     $$"""{"png":"{{Escape(Base64("xx", "yy"))}}"}""",
                     $$"""{"a":"see {{Base64("xxx", "")}} here"}""",
                     $$"""{"a":"see {{Base64("x", "")}} here"}""",
                     $$"""{"a":"see {{Base64("xx", "")}} here"}""",
                 })
        {
            Exception? ex = await Assert.That(async () => await AssertNoSecrets(Encoding.UTF8.GetBytes(json), secrets, "test"))
                .Throws<Exception>();
            await Assert.That(ex!.Message).Contains("contains a secret").Because(json);
        }
        await AssertNoSecrets("""{"a":"nothing to see","b":"bm90aGluZyB0byBzZWU="}"""u8.ToArray(), secrets, "test");
    }

    /// <summary>
    /// Runs a command as the ABI does, from JSON, and checks that its result
    /// carries no secret either.
    /// </summary>
    private static async Task<CommandResultDto> Apply(Session s, Secrets secrets, CommandDto command, string step)
    {
        byte[] result = s.ApplyJson(JsonSerializer.SerializeToUtf8Bytes(command, EngineJson.Default.CommandDto));
        await AssertNoSecrets(result, secrets, $"{step}: command result");
        CommandResultDto dto = JsonSerializer.Deserialize(result, EngineJson.Default.CommandResultDto)!;
        await AssertNoSecrets(s, secrets, step);
        return dto;
    }

    private static string Text(byte[] utf8) => Encoding.UTF8.GetString(utf8);

    /// <summary>
    /// Also with memory protection for passwords off (a KeePass setting):
    /// KeePassLib then loads passwords as plain strings, and the snapshot must
    /// still withhold them.
    /// </summary>
    [Test]
    [Arguments(true)]
    [Arguments(false)]
    public async Task SecretsStayOutOfSnapshotsAndHistoryThroughoutTheLifecycle(bool protectPassword)
    {
        var secrets = new Secrets();
        Seeded seeded = CreateDatabase(secrets, protectPassword: protectPassword);

        Session s = Session.Open(seeded.File, KeyInput());
        try
        {
            await AssertNoSecrets(s, secrets, "open");
            string vault = VaultId(s);
            string group = s.Snapshot().RootGroup;
            FieldDto password = s.Snapshot().Entries.Single(e => e.Uuid == vault).Fields.Single(f => f.Key == PwDefs.PasswordField);
            await Assert.That(password.Protected).IsTrue();
            await Assert.That(password.Length).IsEqualTo(seeded.CurrentPassword.Length);

            // The secrets are there, they just aren't in the JSON.
            await Assert.That(Text(s.GetField(vault, PwDefs.PasswordField))).IsEqualTo(seeded.CurrentPassword);
            await Assert.That(Text(s.GetField(vault, SecretField, 0))).IsEqualTo(seeded.HistoryCustom);
            await Assert.That(Text(s.GetAttachment(vault, SecretAttachment, 0))).IsEqualTo(seeded.HistoryAttachment);

            string added = (await Apply(s, secrets, new AddEntryCommand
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
            }, "add entry")).Created!;

            await Apply(s, secrets, Update(vault, new()
            {
                Fields = new()
                {
                    [PwDefs.PasswordField] = new() { Value = secrets.New("updated-password") },
                    [SecretField] = new() { Value = secrets.New("updated-custom") },
                },
            }), "update entry");
            await Assert.That(s.History(vault).Count).IsEqualTo(2);

            string folder = (await Apply(s, secrets, new AddGroupCommand { Parent = group, Name = "Folder" }, "add group")).Created!;
            await Apply(s, secrets, new MoveEntryCommand { Uuid = vault, Group = folder }, "move entry");

            await Apply(s, secrets, Update(vault, new()
            {
                Attachments = new() { ["more.txt"] = Encoding.UTF8.GetBytes(secrets.New("more-attachment")) },
            }), "add attachment");
            await Apply(s, secrets, Update(vault, new() { RemoveAttachments = new() { SecretAttachment } }), "remove attachment");

            await Apply(s, secrets, Update(vault, new() { CustomIconPng = Png }), "custom icon");

            await Apply(s, secrets, new RestoreEntryCommand { Uuid = vault, Version = 0 }, "restore from history");
            await Assert.That(Text(s.GetField(vault, PwDefs.PasswordField))).IsEqualTo(seeded.HistoryPassword);

            // A concurrent edit, made with plain KeePassLib (Windows KeePass).
            byte[] saved = s.Save();
            await AssertNoSecrets(s, secrets, "save");
            PwDatabase other = Load(saved, Key());
            PwEntry pe = FindEntry(other, vault);
            pe.CreateBackup(other);
            string concurrentPassword = secrets.New("concurrent-password"), concurrentCustom = secrets.New("concurrent-custom");
            pe.Strings.Set(PwDefs.PasswordField, new ProtectedString(true, concurrentPassword));
            pe.Strings.Set("Concurrent", new ProtectedString(true, concurrentCustom));
            pe.Binaries.Set("concurrent.txt", new ProtectedBinary(false, Encoding.UTF8.GetBytes(secrets.New("concurrent-attachment"))));
            pe.LastModificationTime = pe.LastModificationTime.AddMinutes(1);
            await Apply(s, secrets, Update(added, new() { Fields = new() { [PwDefs.PasswordField] = new() { Value = secrets.New("local-password") } } }), "local edit");
            s.Merge(Save(other));
            await Assert.That(Text(s.GetField(vault, PwDefs.PasswordField))).IsEqualTo(concurrentPassword);
            await Assert.That(Text(s.GetField(vault, "Concurrent"))).IsEqualTo(concurrentCustom);
            await AssertNoSecrets(s, secrets, "merge");

            byte[] reopened = s.Save();
            s.Dispose();
            s = Session.Open(reopened, KeyInput());
            // Not an exact count: the merge collapses versions with the same modification time.
            await Assert.That(s.History(vault).Count).IsGreaterThan(2);
            await AssertNoSecrets(s, secrets, "reopen");
        }
        finally
        {
            s.Dispose();
        }
    }

    /// <summary>
    /// An entry with no password string (KeePassLib's new PwEntry has none,
    /// and other clients may leave an empty one out) shows an empty, plain
    /// password: one reported as protected would be fetched, and not found.
    /// </summary>
    [Test]
    [Arguments(true)]
    [Arguments(false)]
    public async Task AnEntryWithoutAPasswordShowsAnEmptyOne(bool protectPassword)
    {
        PwDatabase pd = CreateRich(Key());
        pd.MemoryProtection.ProtectPassword = protectPassword;
        var pe = new PwEntry(true, true);
        pe.Strings.Set(PwDefs.TitleField, new ProtectedString(false, "No password"));
        pd.RootGroup.AddEntry(pe, true);
        using Session s = Session.Open(Save(pd), KeyInput());

        FieldDto password = s.Snapshot().Entries.Single(e => e.Uuid == pe.Uuid.ToHexString())
            .Fields.Single(f => f.Key == PwDefs.PasswordField);
        await Assert.That(password.Protected).IsFalse();
        await Assert.That(password.Value).IsEqualTo("");
        await Assert.That(password.Length).IsEqualTo(0);
    }

    /// <summary>
    /// Messages of errors, which the ABI returns as JSON, carry no secret. Any
    /// exception counts: the ABI reports one that isn't an EngineException with
    /// its type name and message.
    /// </summary>
    [Test]
    public async Task ErrorMessagesDoNotEchoSecrets()
    {
        var secrets = new Secrets();
        // The master password is a secret too: an error must not echo the key it tried.
        string master = secrets.New("master");
        byte[] file = CreateDatabase(secrets, master).File;
        string wrongPassword = secrets.New("wrong-password");
        string keyFileData = secrets.New("key-file");

        var messages = new List<(string What, Exception Error)>();
        void Capture(string what, Action action)
        {
            try { action(); }
            catch (Exception ex) { messages.Add((what, ex)); return; }
            throw new InvalidOperationException($"{what} succeeded; it should fail");
        }

        Capture("wrong password", () => Session.Open(file, KeyInput(wrongPassword)));
        // An XML key file whose structure is broken; the key data in it is secret.
        Capture("broken key file", () => Session.Open(file, KeyInput(master, keyFile: Encoding.UTF8.GetBytes(
            $"""<?xml version="1.0" encoding="utf-8"?><KeyFile><Meta><Version>2.0</Version></Meta><Key><Data Hash="00">{keyFileData}</Data></Key></KeyFile>"""))));
        Capture("corrupt file", () => Session.Open(file.AsSpan(0, file.Length / 2), KeyInput(master)));

        using Session s = Session.Open(file, KeyInput(master));
        string vault = VaultId(s);
        string secret = secrets.New("command");

        // Commands that carry a secret and fail, in the JSON and in the executor.
        string png = Convert.ToBase64String(Encoding.UTF8.GetBytes(secret));
        foreach (string template in new[]
                 {
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET","protected":"yes"}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET" x}}}}""",
                     // System.Text.Json quotes the rest of a bad literal in its message.
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":tSECRET}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":SECRET}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":null},"PIN":{"value":"SECRET"}}}}""",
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
        // The same database with another master key: merge and reload try the session's key (master) on it.
        PwDatabase rekeyed = Load(file, Key(master));
        rekeyed.MasterKey = Key(wrongPassword);
        byte[] rekeyedFile = Save(rekeyed);
        Capture("merge with another key", () => s.Merge(rekeyedFile));
        await Assert.That(((EngineException)messages[^1].Error).Status).IsEqualTo(EngineStatus.Key);
        Capture("reload with another key", () => s.Reload(rekeyedFile));
        await Assert.That(((EngineException)messages[^1].Error).Status).IsEqualTo(EngineStatus.Key);
        // Another database with the same key.
        byte[] otherFile = CreateDatabase(secrets, master).File;
        Capture("merge another database", () => s.Merge(otherFile));
        await Assert.That(((EngineException)messages[^1].Error).Status).IsEqualTo(EngineStatus.DifferentDatabase);
        Capture("reload another database", () => s.Reload(otherFile));

        await Assert.That(s.Snapshot().Database.Modified).IsFalse();
        foreach ((string what, Exception error) in messages)
        {
            for (Exception? ex = error; ex != null; ex = ex.InnerException)
            {
                // As the ABI reports it (Exports.Guard).
                string message = ex is EngineException ? ex.Message : ex.GetType().Name + ": " + ex.Message;
                foreach (string needle in secrets.All)
                    await Assert.That(message.Contains(needle, StringComparison.Ordinal)).IsFalse()
                        .Because($"the error for {what} echoes a secret: {message}");
            }
        }
    }
}
