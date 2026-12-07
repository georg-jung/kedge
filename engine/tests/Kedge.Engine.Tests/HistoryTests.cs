// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using KeePassLib;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>Reading and restoring history versions, with KeePass's semantics.</summary>
public class HistoryTests
{
    private static string ExampleId(Session s)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == "Title" && f.Value == "Example")).Uuid;

    private static string Field(Session s, string uuid, string field, int version = -1)
        => Encoding.UTF8.GetString(s.GetField(uuid, field, version));

    [Test]
    public async Task HistoryListsVersionsOldestFirstWithoutSecrets()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        string uuid = ExampleId(s);
        s.Apply(new UpdateEntryCommand
        {
            Uuid = uuid,
            Changes = new() { Fields = new() { ["Title"] = new() { Value = "Example 2" }, ["Password"] = new() { Value = "pw-3" } } },
        });

        List<EntryDto> history = s.History(uuid);
        await Assert.That(history.Count).IsEqualTo(2);
        await Assert.That(history.Select(v => v.Fields.Single(f => f.Key == "Title").Value!))
            .IsEquivalentTo(new[] { "Example", "Example" }, StringComparer.Ordinal);
        await Assert.That(history.All(v => v.Uuid == uuid && v.Group == s.Snapshot().Entries.Single(e => e.Uuid == uuid).Group)).IsTrue();
        FieldDto password = history[1].Fields.Single(f => f.Key == "Password");
        await Assert.That(password.Protected).IsTrue();
        await Assert.That(password.Value).IsNull();

        await Assert.That(Field(s, uuid, "Password", 0)).IsEqualTo("s3cr3t-ä€😀");
        await Assert.That(Field(s, uuid, "Password", 1)).IsEqualTo("newer-password");
        await Assert.That(Field(s, uuid, "Password")).IsEqualTo("pw-3");
        await Assert.That(Assert.Throws<EngineException>(() => s.GetField(uuid, "Password", 2)).Status).IsEqualTo(EngineStatus.NotFound);
        await Assert.That(Assert.Throws<EngineException>(() => s.GetField(uuid, "Password", -2)).Status).IsEqualTo(EngineStatus.NotFound);
    }

    /// <summary>Restore is KeePass's: back up, take the version's data, touch.</summary>
    [Test]
    public async Task RestoreMatchesKeePass()
    {
        byte[] file = Save(CreateRich(Key()));
        using Session s = Session.Open(file, KeyInput());
        string uuid = ExampleId(s);

        CommandResultDto r = s.Apply(new RestoreEntryCommand { Uuid = uuid, Version = 0 });
        await Assert.That(r.Changed).IsTrue();
        await Assert.That(s.Snapshot().Database.Modified).IsTrue();
        await Assert.That(Field(s, uuid, "Password")).IsEqualTo("s3cr3t-ä€😀");
        await Assert.That(Field(s, uuid, "Password", 1)).IsEqualTo("newer-password");

        PwDatabase keepass = Load(file, Key());
        PwEntry pe = keepass.RootGroup.FindEntry(new PwUuid(KeePassLib.Utility.MemUtil.HexStringToByteArray(uuid)), true);
        pe.RestoreFromBackup(0, keepass);
        pe.Touch(true, false);
        // Touch reads the clock; take Kedge's times so the rest can be compared.
        PwEntry kedge = s.Database.RootGroup.FindEntry(pe.Uuid, true);
        pe.LastModificationTime = kedge.LastModificationTime;
        pe.LastAccessTime = kedge.LastAccessTime;
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));
    }

    [Test]
    public async Task RestoringAMissingVersionFailsAndChangesNothing()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        string uuid = ExampleId(s);
        string before = Xml(s.Database);
        foreach (int version in new[] { 1, -1 })
        {
            var ex = Assert.Throws<EngineException>(() => s.Apply(new RestoreEntryCommand { Uuid = uuid, Version = version }));
            await Assert.That(ex.Status).IsEqualTo(EngineStatus.Command);
        }
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
        await Assert.That(s.Snapshot().Database.Modified).IsFalse();
    }
}
