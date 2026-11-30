// SPDX-License-Identifier: GPL-2.0-or-later
using System.Security.Cryptography;
using KeePassLib;
using KeePassLib.Keys;
using KeePassLib.Serialization;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Open with the engine, save with the engine, then compare with plain KeePassLib.
/// KeePassLib's own serialization of the data is the oracle.
/// </summary>
public class RoundTripTests
{
    public static IEnumerable<Func<(Kdf, bool, uint)>> Formats()
    {
        yield return () => (Kdf.Argon2d, false, 0u);
        yield return () => (Kdf.Argon2id, true, 0u);
        yield return () => (Kdf.Aes, false, 0u);
        yield return () => (Kdf.Aes, false, KdbxFile.FileVersion32_3_1);
        yield return () => (Kdf.Aes, true, KdbxFile.FileVersion32_3_1);
    }

    [Test]
    [MethodDataSource(nameof(Formats))]
    public async Task EngineRoundTripPreservesAllData(Kdf kdf, bool chaCha20, uint forceVersion)
    {
        CompositeKey key = Key();
        byte[] original = Save(CreateRich(key, kdf, chaCha20), forceVersion);
        if (forceVersion != 0) await Assert.That(FileVersion(original)).IsEqualTo(forceVersion);

        byte[] resaved;
        using (Session s = Session.Open(original, KeyInput()))
            resaved = s.Save();

        // Like KeePass 2.62, the engine always writes KDBX 4.x (3.1 files are upgraded).
        await Assert.That(FileVersion(resaved) >= 0x00040000).IsTrue();
        await Assert.That(resaved.AsSpan().SequenceEqual(original)).IsFalse();

        string expected = Xml(Load(original, Key()));
        string actual = Xml(Load(resaved, Key()));
        if (forceVersion != 0)
        {
            // KDBX 3.1 has no SettingsChanged field: KeePassLib stamps "now" when loading such a
            // file, so the value is a load-time artifact (and flips with the clock's second).
            expected = StripSettingsChanged(expected);
            actual = StripSettingsChanged(actual);
        }
        await Assert.That(actual).IsEqualTo(expected);
    }

    [Test]
    public async Task SaveUsesFreshSeedsButSameKdfKind()
    {
        byte[] original = Save(CreateRich(Key()));
        using Session s = Session.Open(original, KeyInput());
        byte[] a = s.Save();
        byte[] b = s.Save();
        await Assert.That(a.AsSpan().SequenceEqual(b)).IsFalse(); // fresh master seed / IV per save, as KeePass
        await Assert.That(s.Snapshot().Database.Kdf.Kind).IsEqualTo("argon2d");
    }

    [Test]
    [Arguments("xml2")]
    [Arguments("xml1")]
    [Arguments("binary32")]
    [Arguments("hex64")]
    [Arguments("arbitrary")]
    public async Task KeyFileFormats(string format)
    {
        byte[] raw = RandomNumberGenerator.GetBytes(32);
        byte[] keyFile = format switch
        {
            "xml2" => KfxBytes(0x0002000000000000, raw),
            "xml1" => KfxBytes(0x0001000000000000, raw),
            "binary32" => raw,
            "hex64" => System.Text.Encoding.ASCII.GetBytes(Convert.ToHexString(raw)),
            _ => RandomNumberGenerator.GetBytes(1000),
        };

        // KeePassLib with the path-free constructor plays KeePass here.
        byte[] data = Save(CreateRich(Key(Password, keyFile)));

        using Session s = Session.Open(data, KeyInput(Password, keyFile));
        await Assert.That(s.Snapshot().Database.Name).IsEqualTo("Rich");

        var ex = Assert.Throws<EngineException>(() => Session.Open(data, KeyInput(Password)));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Key);
    }

    [Test]
    public void KeyFileOnlyAndEmptyPassword()
    {
        byte[] keyFile = RandomNumberGenerator.GetBytes(64);
        byte[] data = Save(CreateRich(Key(null!, keyFile)));
        using (Session.Open(data, KeyInput(null!, keyFile))) { }

        byte[] data2 = Save(CreateRich(Key("")));
        using (Session.Open(data2, KeyInput(""))) { }
        // "No password" is a different composite key than "empty password".
        Assert.Throws<EngineException>(() => Session.Open(data2, new KeyInput { HasPassword = false, HasKeyFile = true, KeyFile = keyFile }));
    }

    [Test]
    public async Task WrongPasswordIsKeyError()
    {
        byte[] data = Save(CreateRich(Key()));
        var ex = Assert.Throws<EngineException>(() => Session.Open(data, KeyInput("wrong")));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Key);
    }

    [Test]
    [Arguments(new byte[0])]
    [Arguments(new byte[] { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 })]
    public async Task GarbageIsFormatError(byte[] data)
    {
        var ex = Assert.Throws<EngineException>(() => Session.Open(data, KeyInput()));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Format);
    }

    [Test]
    public async Task TruncatedFileIsFormatOrKeyError()
    {
        byte[] data = Save(CreateRich(Key()));
        var ex = Assert.Throws<EngineException>(() => Session.Open(data.AsSpan(0, data.Length / 2), KeyInput()));
        await Assert.That(new[] { EngineStatus.Format, EngineStatus.Key }).Contains(ex.Status);
    }

    [Test]
    public async Task CreatedDatabaseOpensInKeePassLib()
    {
        using Session s = Session.Create(KeyInput(), new CreateOptionsDto
        {
            Name = "New", Kdf = "argon2id", Argon2Memory = 1024 * 1024, Argon2Iterations = 2,
        });
        byte[] data = s.Save();
        PwDatabase pd = Load(data, Key());
        await Assert.That(pd.Name).IsEqualTo("New");
        await Assert.That(pd.RootGroup.Name).IsEqualTo("New");
        await Assert.That(pd.KdfParameters.KdfUuid).IsEqualTo(new KeePassLib.Cryptography.KeyDerivation.Argon2Kdf(
            KeePassLib.Cryptography.KeyDerivation.Argon2Type.ID).Uuid);
    }

    /// <summary>Databases created by KeePass for Windows, see fixtures/README.md.</summary>
    [Test]
    public async Task WindowsFixturesRoundTrip()
    {
        foreach (Fixture f in Fixture.All())
        {
            byte[] resaved;
            using (Session s = Session.Open(f.Data, f.KeyInput()))
                resaved = s.Save();
            await Assert.That(Xml(Load(resaved, f.Key()))).IsEqualTo(Xml(Load(f.Data, f.Key())));
        }
    }

    [Test]
    public async Task DuplicateUuidsAreFixedOnOpen()
    {
        PwDatabase pd = CreateRich(Key());
        PwEntry a = pd.RootGroup.GetEntries(true).First();
        PwEntry dup = a.CloneDeep();
        pd.RootGroup.AddEntry(dup, true);
        await Assert.That(pd.HasDuplicateUuids()).IsTrue();
        byte[] data = Save(pd);

        using Session s = Session.Open(data, KeyInput());
        SnapshotDto snap = s.Snapshot();
        await Assert.That(snap.Entries.Select(e => e.Uuid).Distinct().Count()).IsEqualTo(snap.Entries.Count);
        await Assert.That(snap.Database.Modified).IsTrue();
    }

    private static string StripSettingsChanged(string xml)
        => System.Text.RegularExpressions.Regex.Replace(xml, "<SettingsChanged>[^<]*</SettingsChanged>", "<SettingsChanged/>");

    private static byte[] KfxBytes(ulong version, byte[] key)
    {
        using var ms = new MemoryStream();
        KfxFile.Create(version, key, null).Save(ms);
        return ms.ToArray();
    }

    [Test]
    public async Task CorruptXmlKeyFileIsAKeyError()
    {
        byte[] bad = System.Text.Encoding.UTF8.GetBytes("<KeyFile><Key><Data>zz</Data></Key></KeyFile>");
        var ex = Assert.Throws<EngineException>(() => Session.Open(new byte[] { 1, 2, 3 }, TestDatabases.KeyInput("pw", bad)));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Key);
    }
}
