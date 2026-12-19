// SPDX-License-Identifier: GPL-2.0-or-later
using System.Security.Cryptography;
using System.Text;
using KeePassLib;
using KeePassLib.Keys;
using KeePassLib.Security;
using KeePassLib.Cryptography.KeyDerivation;
using KeePassLib.Serialization;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Quick unlock (docs/architecture.md §4.2): a session hands out its transformed key, which
/// opens that version of the file again without the KDF, read-only. KeePassLib is the oracle
/// for the key (GenerateKey32 of a fresh composite key) and for the content (its XML).
/// </summary>
public class QuickUnlockTests
{
    public static IEnumerable<Func<(Kdf, bool, uint)>> Formats() => RoundTripTests.Formats();
    public static IEnumerable<Func<Fixture>> Fixtures() => RoundTripTests.Fixtures();

    /// <summary>What KeePassLib derives from the key for the file's KDF parameters.</summary>
    private static byte[] OracleKey(byte[] file)
    {
        PwDatabase pd = Load(file, Key());
        return Key().GenerateKey32(pd.KdfParameters).ReadData();
    }

    /// <summary>
    /// The XML of a database loaded from file, without SettingsChanged for KDBX 3.1, which
    /// doesn't store it (see <see cref="StripSettingsChanged"/>).
    /// </summary>
    private static string Content(byte[] file, PwDatabase pd)
        => FileVersion(file) < 0x00040000 ? StripSettingsChanged(Xml(pd)) : Xml(pd);

    /// <summary>Bytes compared as hex: TUnit's collection equivalence needs reflection (AOT).</summary>
    private static string Hex(byte[] bytes) => Convert.ToHexString(bytes);

    private static async Task AssertStatus(EngineStatus status, Action action)
    {
        var ex = Assert.Throws<EngineException>(action);
        await Assert.That(ex.Status).IsEqualTo(status);
    }

    [Test]
    [MethodDataSource(nameof(Formats))]
    public async Task TransformedKeyOpensTheSameContent(Kdf kdf, bool chaCha20, uint forceVersion)
    {
        byte[] file = Save(CreateRich(Key(), kdf, chaCha20), forceVersion);

        byte[] id, key;
        using (Session full = Session.Open(file, KeyInput()))
        {
            await Assert.That(full.ReadOnly).IsFalse();
            (id, key) = full.TransformedKey();
        }
        await Assert.That(Hex(key)).IsEqualTo(Hex(OracleKey(file)));
        await Assert.That(Hex(id)).IsEqualTo(Hex(Session.KdfId(file)));
        await Assert.That(id.Length).IsEqualTo(32);

        using Session quick = Session.OpenTransformed(file, key);
        await Assert.That(quick.ReadOnly).IsTrue();
        await Assert.That(quick.Snapshot().Database.Modified).IsFalse();
        // The same key and id again from the quick session. (Before Xml(), which saves with
        // KdbxFile and so gives the session's database a new salt.)
        (byte[] id2, byte[] key2) = quick.TransformedKey();
        await Assert.That(Hex(id2)).IsEqualTo(Hex(id));
        await Assert.That(Hex(key2)).IsEqualTo(Hex(key));
        await Assert.That(Content(file, quick.Database)).IsEqualTo(Content(file, Load(file, Key())));
    }

    [Test]
    [MethodDataSource(nameof(Fixtures))]
    public async Task WindowsFixturesOpenWithTheirTransformedKey(Fixture f)
    {
        byte[] file = f.Data;
        byte[] key;
        using (Session full = Session.Open(file, f.KeyInput()))
            key = full.TransformedKey().Key;
        PwDatabase oracle = Load(file, f.Key());
        await Assert.That(Hex(key)).IsEqualTo(Hex(f.Key().GenerateKey32(oracle.KdfParameters).ReadData()));

        using Session quick = Session.OpenTransformed(file, key);
        await Assert.That(Content(file, quick.Database)).IsEqualTo(Content(file, oracle));
    }

    [Test]
    public async Task ReadOnlySessionRefusesChanges()
    {
        byte[] file = Save(CreateRich(Key()));
        byte[] key;
        using (Session full = Session.Open(file, KeyInput())) key = full.TransformedKey().Key;
        using Session quick = Session.OpenTransformed(file, key);
        string before = Xml(quick.Database);
        EntryDto entry = quick.Snapshot().Entries.First(e => e.Fields.Any(x => x.Key == "Title" && x.Value == "Example"));

        await AssertStatus(EngineStatus.ReadOnly, () => quick.Apply(new DeleteEntryCommand { Uuid = entry.Uuid }));
        await AssertStatus(EngineStatus.ReadOnly, () => quick.Save());
        await AssertStatus(EngineStatus.ReadOnly, () => quick.Merge(file));
        await Assert.That(Xml(quick.Database)).IsEqualTo(before);

        // Reading works as in a full session.
        await Assert.That(Encoding.UTF8.GetString(quick.GetField(entry.Uuid, "Password"))).IsEqualTo("newer-password");
        await Assert.That(quick.History(entry.Uuid).Count).IsEqualTo(1);
    }

    /// <summary>
    /// The guard inside KeePassLib, beneath the engine's: a key that is only a transformed key
    /// can't encrypt a save, which randomizes the salt. Without it, the file would be written
    /// with a key derived from no user keys at all.
    /// </summary>
    [Test]
    public async Task TransformedOnlyKeyCannotSave()
    {
        byte[] file = Save(CreateRich(Key()));
        byte[] key;
        using (Session full = Session.Open(file, KeyInput())) key = full.TransformedKey().Key;
        using Session quick = Session.OpenTransformed(file, key);
        await Assert.That(quick.Database.MasterKey.UserKeyCount).IsEqualTo(0u);

        Assert.Throws<InvalidOperationException>(() => new KdbxFile(quick.Database).Save(new MemoryStream(), null, KdbxFormat.Default, null));
    }

    /// Also for KDBX 3.1, which the engine saves as 4.x: the id then comes from another header field.
    [Test]
    [MethodDataSource(nameof(Formats))]
    public async Task SavingGivesANewKeyForTheNewSalt(Kdf kdf, bool chaCha20, uint forceVersion)
    {
        byte[] original = Save(CreateRich(Key(), kdf, chaCha20), forceVersion);
        using Session full = Session.Open(original, KeyInput());
        (byte[] oldId, byte[] oldKey) = full.TransformedKey();

        byte[] saved = full.Save();
        (byte[] newId, byte[] newKey) = full.TransformedKey();
        await Assert.That(Hex(newId)).IsEqualTo(Hex(Session.KdfId(saved)));
        await Assert.That(Hex(newId)).IsNotEqualTo(Hex(oldId));
        await Assert.That(Hex(newKey)).IsEqualTo(Hex(OracleKey(saved)));

        using (Session quick = Session.OpenTransformed(saved, newKey))
            await Assert.That(Xml(quick.Database)).IsEqualTo(Xml(Load(saved, Key())));
        // The old key belongs to the old salt.
        await AssertStatus(EngineStatus.Key, () => Session.OpenTransformed(saved, oldKey).Dispose());
    }

    [Test]
    public async Task WrongTransformedKeyIsAKeyError()
    {
        byte[] file = Save(CreateRich(Key()));
        await AssertStatus(EngineStatus.Key, () => Session.OpenTransformed(file, RandomNumberGenerator.GetBytes(32)).Dispose());
        // KDBX 3.1 checks the key differently (stream start bytes, no header HMAC).
        byte[] kdbx3 = Save(CreateRich(Key(), Kdf.Aes), KdbxFile.FileVersion32_3_1);
        await AssertStatus(EngineStatus.Key, () => Session.OpenTransformed(kdbx3, RandomNumberGenerator.GetBytes(32)).Dispose());
        await AssertStatus(EngineStatus.Argument, () => Session.OpenTransformed(file, new byte[31]).Dispose());
        await AssertStatus(EngineStatus.Format, () => Session.OpenTransformed(new byte[] { 1, 2, 3 }, new byte[32]).Dispose());
        await AssertStatus(EngineStatus.Format, () => Session.KdfId(new byte[] { 1, 2, 3 }));
    }

    /// <summary>
    /// The patch remembers a derived key, but a key whose user keys change derives again
    /// (KeePassLib's own behaviour): the same parameters with password B give B's key, not A's.
    /// </summary>
    [Test]
    public async Task AChangedCompositeKeyDerivesAgain()
    {
        var aes = new AesKdf();
        KdfParameters p = aes.GetDefaultParameters();
        aes.Randomize(p);
        p.SetUInt64(AesKdf.ParamRounds, 1000);

        var a = new KcpPassword("A");
        var key = new CompositeKey();
        key.AddUserKey(a);
        string keyA = Hex(key.GenerateKey32(p).ReadData());
        await Assert.That(Hex(key.KedgeGetTransformedKey(p)!.ReadData())).IsEqualTo(keyA);

        key.RemoveUserKey(a);
        await Assert.That(key.KedgeGetTransformedKey(p)).IsNull();
        key.AddUserKey(new KcpPassword("B"));
        string keyB = Hex(key.GenerateKey32(p).ReadData());
        await Assert.That(keyB).IsEqualTo(Hex(Key("B").GenerateKey32(p).ReadData()));
        await Assert.That(keyB).IsNotEqualTo(keyA);
        await Assert.That(Hex(key.KedgeGetTransformedKey(p)!.ReadData())).IsEqualTo(keyB);

        // A transformed-only key given a user key is an ordinary key of that user key.
        var transformed = CompositeKey.KedgeFromTransformedKey(p, new ProtectedBinary(true, Convert.FromHexString(keyA)));
        transformed.AddUserKey(new KcpPassword("B"));
        await Assert.That(transformed.KedgeGetTransformedKey(p)).IsNull();
        await Assert.That(Hex(transformed.GenerateKey32(p).ReadData())).IsEqualTo(keyB);
    }

    /// <summary>
    /// A read-only session doesn't reload. (It once loaded a version with the same salt, which
    /// neither KeePassLib nor KeePassXC saves, and the app doesn't reload unchanged bytes.)
    /// </summary>
    [Test]
    public async Task ReadOnlySessionsDontReload()
    {
        byte[] file = Save(CreateRich(Key()));
        byte[] key;
        using (Session full = Session.Open(file, KeyInput())) key = full.TransformedKey().Key;
        using Session quick = Session.OpenTransformed(file, key);

        // Saved elsewhere (here: by KeePassLib): a new salt, so it needs the master key.
        PwDatabase other = Load(file, Key());
        other.RootGroup.AddEntry(Entry(other, "Elsewhere", "", "", "", ""), true);
        byte[] changed = Save(other);
        string before = Xml(quick.Database);
        await AssertStatus(EngineStatus.ReadOnly, () => quick.Reload(changed));
        await Assert.That(Xml(quick.Database)).IsEqualTo(before);

        await AssertStatus(EngineStatus.ReadOnly, () => quick.Reload(file));
        await Assert.That(Xml(quick.Database)).IsEqualTo(before);
        await Assert.That(quick.ReadOnly).IsTrue();
    }

    [Test]
    public async Task KeyAfterReloadMergeAndCreate()
    {
        byte[] file = Save(CreateRich(Key()));
        PwDatabase other = Load(file, Key());
        other.RootGroup.AddEntry(Entry(other, "Elsewhere", "", "", "", ""), true);
        byte[] changed = Save(other);

        using (Session reloaded = Session.Open(file, KeyInput()))
        {
            reloaded.Reload(changed);
            (byte[] id, byte[] key) = reloaded.TransformedKey();
            await Assert.That(Hex(id)).IsEqualTo(Hex(Session.KdfId(changed)));
            await Assert.That(Hex(key)).IsEqualTo(Hex(OracleKey(changed)));
        }

        // A merge of a version with the same KDF parameters keeps the key, one with others not.
        using (Session merged = Session.Open(file, KeyInput()))
        {
            merged.Merge(file);
            await Assert.That(Hex(merged.TransformedKey().Key)).IsEqualTo(Hex(OracleKey(file)));
            merged.Merge(changed);
            await AssertStatus(EngineStatus.NotFound, () => merged.TransformedKey());
            byte[] saved = merged.Save();
            await Assert.That(Hex(merged.TransformedKey().KdfId)).IsEqualTo(Hex(Session.KdfId(saved)));
        }

        using Session created = Session.Create(KeyInput(), new CreateOptionsDto { Kdf = "argon2id", Argon2Memory = 1 << 20, Argon2Iterations = 2 });
        await AssertStatus(EngineStatus.NotFound, () => created.TransformedKey());
        byte[] first = created.Save();
        (byte[] createdId, byte[] createdKey) = created.TransformedKey();
        await Assert.That(Hex(createdId)).IsEqualTo(Hex(Session.KdfId(first)));
        using Session quick = Session.OpenTransformed(first, createdKey);
        await Assert.That(quick.Snapshot().Database.Name).IsEqualTo("Database");
    }

    [Test]
    public async Task ReadOnlyRepairsDuplicateUuidsInMemoryOnly()
    {
        PwDatabase pd = CreateRich(Key());
        pd.RootGroup.AddEntry(pd.RootGroup.GetEntries(true).First().CloneDeep(), true);
        byte[] file = Save(pd);
        byte[] key;
        using (Session full = Session.Open(file, KeyInput())) key = full.TransformedKey().Key;

        using Session quick = Session.OpenTransformed(file, key);
        SnapshotDto snap = quick.Snapshot();
        await Assert.That(snap.Entries.Select(e => e.Uuid).Distinct().Count()).IsEqualTo(snap.Entries.Count);
        await Assert.That(snap.Database.Modified).IsFalse();
    }

    /// <summary>The id is the same for the file and for the session, whatever key opens it.</summary>
    [Test]
    public async Task KdfIdNeedsNoKey()
    {
        byte[] file = Save(CreateRich(Key("other password")));
        byte[] id = Session.KdfId(file);
        using Session s = Session.Open(file, KeyInput("other password"));
        await Assert.That(Hex(s.TransformedKey().KdfId)).IsEqualTo(Hex(id));
        await Assert.That(Hex(Session.KdfId(Save(CreateRich(Key()))))).IsNotEqualTo(Hex(id));
    }

    /// <summary>
    /// A file cut short (a sync client mid-write) is a format error until its header is
    /// complete, and from then on gives the full file's id: never an internal error.
    /// </summary>
    [Test]
    [MethodDataSource(nameof(Formats))]
    public async Task ATruncatedHeaderIsAFormatError(Kdf kdf, bool chaCha20, uint forceVersion)
    {
        byte[] file = Save(CreateRich(Key(), kdf, chaCha20), forceVersion);
        string id = Hex(Session.KdfId(file));
        int n = 0;
        for (; n < file.Length; n++)
        {
            byte[] prefix = file[..n];
            try { await Assert.That(Hex(Session.KdfId(prefix))).IsEqualTo(id); break; }
            catch (EngineException ex) { await Assert.That(ex.Status).IsEqualTo(EngineStatus.Format); }
            await AssertStatus(EngineStatus.Format, () => Session.OpenTransformed(prefix, new byte[32]));
        }
        await Assert.That(n).IsLessThan(file.Length);
    }

    /// <summary>KDF parameters without a KDF ($UUID renamed) are a format error, not an internal one.</summary>
    [Test]
    public async Task KdfParametersWithoutAKdfAreAFormatError()
    {
        byte[] file = Save(CreateRich(Key()));
        byte[] name = Encoding.ASCII.GetBytes("$UUID");
        int at = file.AsSpan().IndexOf(name);
        await Assert.That(at).IsGreaterThan(0);
        file[at + name.Length - 1] = (byte)'X';
        await AssertStatus(EngineStatus.Format, () => Session.KdfId(file));
        await AssertStatus(EngineStatus.Format, () => Session.OpenTransformed(file, new byte[32]));
    }
}
