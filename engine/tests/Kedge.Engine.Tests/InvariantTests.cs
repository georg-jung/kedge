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
/// messages" (AGENTS.md): sentinels go into every kind of secret, and the JSON
/// the ABI hands out must contain none of their random cores, in plain text
/// or in a base64 string.
/// </summary>
public class InvariantTests
{
    private const string Vault = "Vault";
    private const string SecretField = "Secret Custom";

    /// <summary>The random cores of the secrets made so far.</summary>
    private sealed class Secrets
    {
        public readonly List<string> Cores = new();

        public string New(string kind)
        {
            Cores.Add(Convert.ToHexString(RandomNumberGenerator.GetBytes(16)));
            return $"kedge-{kind}-{Cores[^1]}";
        }
    }

    /// <summary>
    /// A database written by plain KeePassLib with secrets in an entry and in
    /// a history version of it. With <paramref name="protectPassword"/> off,
    /// KeePassLib writes and loads passwords without memory protection.
    /// </summary>
    private static (byte[] File, string Password) CreateDatabase(Secrets secrets, string password = Password, bool protectPassword = true)
    {
        PwDatabase pd = CreateRich(Key(password));
        pd.MemoryProtection.ProtectPassword = protectPassword;
        PwEntry pe = Entry(pd, Vault, "alice", secrets.New("history-password"), "https://example.com", "notes");
        pe.Strings.Set(SecretField, new ProtectedString(true, secrets.New("history-custom")));
        pe.Binaries.Set("secret.txt", new ProtectedBinary(false, Encoding.UTF8.GetBytes(secrets.New("history-attachment"))));
        pe.CreateBackup(pd);
        string current = secrets.New("password");
        pe.Strings.Set(PwDefs.PasswordField, new ProtectedString(true, current));
        pe.Strings.Set(SecretField, new ProtectedString(true, secrets.New("custom")));
        pe.Binaries.Set("secret.txt", new ProtectedBinary(false, Encoding.UTF8.GetBytes(secrets.New("attachment"))));
        pd.RootGroup.AddEntry(pe, true);
        return (Save(pd), current);
    }

    private static string VaultId(Session s)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == PwDefs.TitleField && f.Value == Vault)).Uuid;

    /// <summary>The snapshot and every entry's history, as the ABI returns them.</summary>
    private static async Task AssertNoSecrets(Session s, Secrets secrets, string step)
    {
        await AssertNoSecrets(s.SnapshotJson(), secrets, $"{step}: snapshot");
        foreach (EntryDto e in s.Snapshot().Entries)
            await AssertNoSecrets(s.HistoryJson(e.Uuid), secrets, $"{step}: history of {e.Uuid}");
    }

    /// <summary>Every string in the JSON, and every one that decodes as base64 (byte[] values).</summary>
    private static async Task AssertNoSecrets(byte[] json, Secrets secrets, string what)
    {
        var strings = new List<string>();
        using (JsonDocument doc = JsonDocument.Parse(json)) CollectStrings(doc.RootElement, strings);
        foreach (string value in strings.ToArray())
        {
            var buffer = new byte[value.Length];
            if (Convert.TryFromBase64String(value, buffer, out int n)) strings.Add(Encoding.Latin1.GetString(buffer, 0, n));
        }
        foreach (string core in secrets.Cores)
            foreach (string value in strings)
                await Assert.That(value.Contains(core, StringComparison.Ordinal)).IsFalse().Because($"{what} contains a secret");
    }

    private static void CollectStrings(JsonElement e, List<string> into)
    {
        switch (e.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (JsonProperty p in e.EnumerateObject()) CollectStrings(p.Value, into);
                break;
            case JsonValueKind.Array:
                foreach (JsonElement item in e.EnumerateArray()) CollectStrings(item, into);
                break;
            case JsonValueKind.String:
                into.Add(e.GetString()!);
                break;
        }
    }

    [Test]
    public async Task TheCheckFindsALeak()
    {
        var secrets = new Secrets();
        string secret = secrets.New("leak");
        string base64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(secret));
        foreach (string json in new[] { $$"""{"a":"{{secret}}"}""", $$"""{"a":"*{{secret[1..]}}"}""", $$"""{"a":["{{base64}}"]}""" })
        {
            Exception? ex = await Assert.That(async () => await AssertNoSecrets(Encoding.UTF8.GetBytes(json), secrets, "test"))
                .Throws<Exception>();
            await Assert.That(ex!.Message).Contains("contains a secret").Because(json);
        }
        await AssertNoSecrets("""{"a":"nothing to see","b":"bm90aGluZyB0byBzZWU="}"""u8.ToArray(), secrets, "test");
    }

    /// <summary>Also with memory protection for passwords off (a KeePass setting).</summary>
    [Test]
    [Arguments(true)]
    [Arguments(false)]
    public async Task SecretsStayOutOfSnapshotsAndHistory(bool protectPassword)
    {
        var secrets = new Secrets();
        (byte[] file, string current) = CreateDatabase(secrets, protectPassword: protectPassword);
        using Session s = Session.Open(file, KeyInput());
        await AssertNoSecrets(s, secrets, "open");
        string vault = VaultId(s);
        FieldDto password = s.Snapshot().Entries.Single(e => e.Uuid == vault).Fields.Single(f => f.Key == PwDefs.PasswordField);
        await Assert.That(password.Protected).IsTrue();
        await Assert.That(password.Length).IsEqualTo(current.Length);
        await Assert.That(Encoding.UTF8.GetString(s.GetField(vault, PwDefs.PasswordField))).IsEqualTo(current);

        // Secrets put in by commands, from JSON as the ABI runs them.
        s.ApplyJson(JsonSerializer.SerializeToUtf8Bytes<CommandDto>(new AddEntryCommand
        {
            Group = s.Snapshot().RootGroup,
            Changes = new()
            {
                Fields = new()
                {
                    [PwDefs.PasswordField] = new() { Value = secrets.New("added-password") },
                    ["PIN"] = new() { Value = secrets.New("added-custom"), Protected = true },
                },
                Attachments = new() { ["key.txt"] = Encoding.UTF8.GetBytes(secrets.New("added-attachment")) },
            },
        }, EngineJson.Default.CommandDto));
        s.ApplyJson(JsonSerializer.SerializeToUtf8Bytes<CommandDto>(new UpdateEntryCommand
        {
            Uuid = vault,
            Changes = new()
            {
                Fields = new()
                {
                    [PwDefs.PasswordField] = new() { Value = secrets.New("updated-password") },
                    [SecretField] = new() { Value = secrets.New("updated-custom") },
                },
            },
        }, EngineJson.Default.CommandDto));
        await Assert.That(s.History(vault).Count).IsEqualTo(2);
        await AssertNoSecrets(s, secrets, "after commands");
    }

    /// <summary>
    /// An entry with no password string shows an empty, plain password: one
    /// reported as protected would be fetched, and not found.
    /// </summary>
    [Test]
    public async Task AnEntryWithoutAPasswordShowsAnEmptyOne()
    {
        PwDatabase pd = CreateRich(Key());
        pd.MemoryProtection.ProtectPassword = false;
        var pe = new PwEntry(true, true);
        pd.RootGroup.AddEntry(pe, true);
        using Session s = Session.Open(Save(pd), KeyInput());

        FieldDto password = s.Snapshot().Entries.Single(e => e.Uuid == pe.Uuid.ToHexString())
            .Fields.Single(f => f.Key == PwDefs.PasswordField);
        await Assert.That(password.Protected).IsFalse();
        await Assert.That(password.Value).IsEqualTo("");
    }

    /// <summary>
    /// Messages of errors, which the ABI returns as JSON (Exports.Guard), carry no secret.
    /// </summary>
    [Test]
    public async Task ErrorMessagesDoNotEchoSecrets()
    {
        var secrets = new Secrets();
        string master = secrets.New("master");
        byte[] file = CreateDatabase(secrets, master).File;
        string wrongPassword = secrets.New("wrong-password");

        async Task Check(string what, Action action)
        {
            try { action(); }
            catch (Exception ex)
            {
                string message = ex is EngineException ? ex.Message : ex.GetType().Name + ": " + ex.Message;
                foreach (string core in secrets.Cores)
                    await Assert.That(message.Contains(core, StringComparison.Ordinal)).IsFalse()
                        .Because($"the error for {what} echoes a secret: {message}");
                return;
            }
            throw new InvalidOperationException($"{what} succeeded; it should fail");
        }

        await Check("wrong password", () => Session.Open(file, KeyInput(wrongPassword)));
        // An XML key file whose structure is broken; the key data in it is secret.
        await Check("broken key file", () => Session.Open(file, KeyInput(master, keyFile: Encoding.UTF8.GetBytes(
            $"""<?xml version="1.0" encoding="utf-8"?><KeyFile><Meta><Version>2.0</Version></Meta><Key><Data Hash="00">{secrets.New("key-file")}</Data></Key></KeyFile>"""))));

        using Session s = Session.Open(file, KeyInput(master));
        string vault = VaultId(s);
        string secret = secrets.New("command");
        foreach (string template in new[]
                 {
                     // System.Text.Json quotes the rest of a bad literal in its message.
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":tSECRET}}}}""",
                     // A property name in the JSON path of the error.
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"SECRET":{"value":1}}}}""",
                     """{"op":"updateEntry","uuid":"VAULT","changes":{"fields":{"Password":{"value":"SECRET"},"":{"value":"x"}}}}""",
                     """{"op":"steal","value":"SECRET"}""",
                     """{"value":"SECRET"}""",
                 })
            await Check($"command {template}", () => s.ApplyJson(Encoding.UTF8.GetBytes(template.Replace("VAULT", vault).Replace("SECRET", secret))));

        // The same database with another master key: merge tries the session's key (master) on it.
        PwDatabase rekeyed = Load(file, Key(master));
        rekeyed.MasterKey = Key(wrongPassword);
        await Check("merge with another key", () => s.Merge(Save(rekeyed)));
    }
}
