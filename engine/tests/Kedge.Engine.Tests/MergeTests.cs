// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using KeePassLib;
using KeePassLib.Security;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Concurrent edits: Kedge edits through the engine, "Windows KeePass" edits
/// the same base with plain KeePassLib. The engine merge must equal a plain
/// KeePassLib Synchronize of the same two versions.
/// </summary>
public class MergeTests
{
    private static Dictionary<string, FieldValueDto> Fields(params (string Key, string Value)[] f)
        => f.ToDictionary(x => x.Key, x => new FieldValueDto { Value = x.Value });

    private static string Uuid(PwDatabase pd, string title)
        => pd.RootGroup.GetEntries(true).First(e => e.Strings.ReadSafe(PwDefs.TitleField) == title).Uuid.ToHexString();

    [Test]
    public async Task MergeEqualsKeePassLibSynchronize()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        PwDatabase baseDb = Load(baseBytes, Key());
        string example = Uuid(baseDb, "Example");
        string mail = Uuid(baseDb, "Mail");
        string internet = baseDb.RootGroup.Groups.First(g => g.Name == "Internet").Uuid.ToHexString();

        // Make base, Kedge and Windows edits fall into distinct seconds: KDBX times have one-second
        // resolution on disk but the engine's in-memory edit times do not, so history entries that
        // share a second are deduplicated differently before and after a save/load round trip.
        Thread.Sleep(1100);

        // Kedge: edit "Example", add an entry, delete "Mail".
        using Session kedge = Session.Open(baseBytes, KeyInput());
        kedge.Database.RecycleBinEnabled = false; // delete for good, as the oracle comparison expects
        kedge.Apply(new UpdateEntryCommand { Uuid = example, Changes = new() { Fields = Fields(("UserName", "alice-kedge")) } });
        kedge.Apply(new AddEntryCommand { Group = internet, Changes = new() { Fields = Fields(("Title", "Added in Kedge")) } });
        kedge.Apply(new DeleteEntryCommand { Uuid = mail, Permanently = true });
        byte[] kedgeBytes = kedge.Save();

        Thread.Sleep(1100); // KDBX times have one-second resolution; make "Windows" strictly newer.

        // "Windows KeePass": edit another field of "Example", and add an entry.
        PwDatabase windows = Load(baseBytes, Key());
        PwEntry pe = windows.RootGroup.GetEntries(true).First(e => e.Uuid.ToHexString() == example);
        pe.CreateBackup(windows);
        pe.Strings.Set(PwDefs.UrlField, new ProtectedString(false, "https://windows.example.com"));
        pe.Touch(true, false);
        windows.RootGroup.AddEntry(Entry(windows, "Added on Windows", "", "", "", ""), true);
        byte[] windowsBytes = Save(windows);

        kedge.Merge(windowsBytes);

        // Oracle: KeePassLib's own Synchronize of the same two files.
        PwDatabase oracle = Load(kedgeBytes, Key());
        oracle.MergeIn(Load(windowsBytes, Key()), PwMergeMethod.Synchronize);
        await Assert.That(Xml(kedge.Database)).IsEqualTo(Xml(oracle));

        // And the obvious expectations.
        SnapshotDto s = kedge.Snapshot();
        await Assert.That(s.Entries.Any(e => Title(e) == "Added in Kedge")).IsTrue();
        await Assert.That(s.Entries.Any(e => Title(e) == "Added on Windows")).IsTrue();
        await Assert.That(s.Entries.Any(e => e.Uuid == mail)).IsFalse();
        EntryDto ex = s.Entries.Single(e => e.Uuid == example);
        // Entry-level last-writer-wins: Windows edited later, so its version
        // is current and Kedge's version is kept in the history.
        await Assert.That(ex.Fields.Single(f => f.Key == "URL").Value).IsEqualTo("https://windows.example.com");
        await Assert.That(s.Database.Modified).IsTrue();
    }

    /// <summary>
    /// Kedge moves, renames and adds groups and moves an entry; "Windows" then
    /// edits the moved entry. The merge must equal KeePassLib's Synchronize,
    /// and Kedge's moves survive: LocationChanged decides where an item lives,
    /// independent of who edited its content last.
    /// </summary>
    [Test]
    public async Task MovesAndGroupChangesMergeLikeKeePassLib()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        PwDatabase baseDb = Load(baseBytes, Key());
        string example = Uuid(baseDb, "Example");
        string email = baseDb.RootGroup.Groups.First(g => g.Name == "eMail").Uuid.ToHexString();
        string nested = baseDb.RootGroup.GetGroups(true).First(g => g.Name == "Nested").Uuid.ToHexString();
        string root = baseDb.RootGroup.Uuid.ToHexString();
        Thread.Sleep(1100);

        using Session kedge = Session.Open(baseBytes, KeyInput());
        kedge.Apply(new MoveEntryCommand { Uuid = example, Group = email });
        kedge.Apply(new MoveGroupCommand { Uuid = nested, Parent = root });
        kedge.Apply(new RenameGroupCommand { Uuid = email, Name = "Mail Accounts" });
        string added = kedge.Apply(new AddGroupCommand { Parent = nested, Name = "Added in Kedge" }).Created!;
        byte[] kedgeBytes = kedge.Save();

        Thread.Sleep(1100);

        PwDatabase windows = Load(baseBytes, Key());
        PwEntry pe = windows.RootGroup.GetEntries(true).First(e => e.Uuid.ToHexString() == example);
        pe.CreateBackup(windows);
        pe.Strings.Set(PwDefs.UrlField, new ProtectedString(false, "https://windows.example.com"));
        pe.Touch(true, false);
        byte[] windowsBytes = Save(windows);

        kedge.Merge(windowsBytes);

        PwDatabase oracle = Load(kedgeBytes, Key());
        oracle.MergeIn(Load(windowsBytes, Key()), PwMergeMethod.Synchronize);
        await Assert.That(Xml(kedge.Database)).IsEqualTo(Xml(oracle));

        SnapshotDto s = kedge.Snapshot();
        EntryDto ex = s.Entries.Single(e => e.Uuid == example);
        await Assert.That(ex.Group).IsEqualTo(email);
        await Assert.That(ex.Fields.Single(f => f.Key == "URL").Value).IsEqualTo("https://windows.example.com");
        await Assert.That(s.Groups.Single(g => g.Uuid == nested).Parent).IsEqualTo(root);
        await Assert.That(s.Groups.Single(g => g.Uuid == email).Name).IsEqualTo("Mail Accounts");
        await Assert.That(s.Groups.Single(g => g.Uuid == added).Parent).IsEqualTo(nested);
    }

    [Test]
    public async Task MergeWithDifferentKeyFailsAndChangesNothing()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        PwDatabase windows = Load(baseBytes, Key());
        windows.MasterKey = Key("changed on windows");
        windows.MasterKeyChanged = DateTime.UtcNow;
        byte[] windowsBytes = Save(windows);

        using Session kedge = Session.Open(baseBytes, KeyInput());
        string before = Xml(kedge.Database);
        var ex = Assert.Throws<EngineException>(() => kedge.Merge(windowsBytes));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Key);
        await Assert.That(Xml(kedge.Database)).IsEqualTo(before);
    }

    /// <summary>A different vault at the same path, with the same key, must not be merged in.</summary>
    [Test]
    public async Task MergeOfDifferentDatabaseIsRejected()
    {
        using Session kedge = Session.Open(Save(CreateRich(Key())), KeyInput());
        byte[] otherVault = Save(CreateRich(Key())); // same key, new UUIDs, different root
        string before = Xml(kedge.Database);
        var ex = Assert.Throws<EngineException>(() => kedge.Merge(otherVault));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.DifferentDatabase);
        await Assert.That(Xml(kedge.Database)).IsEqualTo(before);
    }

    /// <summary>
    /// The other version has a new entry stored twice under one UUID.
    /// KeePassLib's merge adds both, and KeePass repairs that before it saves;
    /// Kedge repairs it with the merge, as the app needs unique UUIDs right away.
    /// </summary>
    [Test]
    public async Task MergeRepairsDuplicateUuids()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        using Session kedge = Session.Open(baseBytes, KeyInput());
        int entriesBefore = kedge.Snapshot().Entries.Count;

        PwDatabase windows = Load(baseBytes, Key());
        PwEntry added = Entry(windows, "Added twice", "", "", "", "");
        windows.RootGroup.AddEntry(added, true);
        windows.RootGroup.Groups.First().AddEntry(added.CloneDeep(), true);

        kedge.Merge(Save(windows));
        SnapshotDto snap = kedge.Snapshot();
        await Assert.That(snap.Entries.Count(e => Title(e) == "Added twice")).IsEqualTo(2);
        await Assert.That(snap.Entries.Count).IsEqualTo(entriesBefore + 2);
        await Assert.That(snap.Entries.Select(e => e.Uuid).Distinct().Count()).IsEqualTo(snap.Entries.Count);
    }

    // Reload: a version saved elsewhere replaces an unchanged session (live reload).

    /// <summary>The session then holds exactly what KeePassLib reads from that version, and saves with the same key.</summary>
    [Test]
    public async Task ReloadTakesTheOtherVersionAsIs()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        using Session kedge = Session.Open(baseBytes, KeyInput());

        PwDatabase windows = Load(baseBytes, Key());
        windows.RootGroup.AddEntry(Entry(windows, "Added on Windows", "", "", "", ""), true);
        PwEntry mail = windows.RootGroup.GetEntries(true).First(e => e.Strings.ReadSafe(PwDefs.TitleField) == "Mail");
        mail.ParentGroup.Entries.Remove(mail);
        windows.DeletedObjects.Add(new PwDeletedObject(mail.Uuid, DateTime.UtcNow));
        byte[] windowsBytes = Save(windows);

        kedge.Reload(windowsBytes);
        await Assert.That(Xml(kedge.Database)).IsEqualTo(Xml(Load(windowsBytes, Key())));
        await Assert.That(kedge.Snapshot().Database.Modified).IsFalse();
        await Assert.That(Xml(Load(kedge.Save(), Key()))).IsEqualTo(Xml(Load(windowsBytes, Key())));
    }

    /// <summary>As on open, and the snapshot says so, for the app to save the repair.</summary>
    [Test]
    public async Task ReloadRepairsDuplicateUuids()
    {
        PwDatabase pd = CreateRich(Key());
        byte[] baseBytes = Save(pd);
        pd.RootGroup.AddEntry(pd.RootGroup.GetEntries(true).First().CloneDeep(), true);
        byte[] withDuplicates = Save(pd);

        using Session kedge = Session.Open(baseBytes, KeyInput());
        kedge.Reload(withDuplicates);
        SnapshotDto snap = kedge.Snapshot();
        await Assert.That(snap.Entries.Select(e => e.Uuid).Distinct().Count()).IsEqualTo(snap.Entries.Count);
        await Assert.That(snap.Database.Modified).IsTrue();
    }

    [Test]
    public async Task ReloadWithDifferentKeyOrDatabaseFailsAndChangesNothing()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        PwDatabase windows = Load(baseBytes, Key());
        windows.MasterKey = Key("changed on windows");
        windows.MasterKeyChanged = DateTime.UtcNow;
        byte[] otherKey = Save(windows);
        byte[] otherVault = Save(CreateRich(Key()));

        using Session kedge = Session.Open(baseBytes, KeyInput());
        string before = Xml(kedge.Database);
        var keyError = Assert.Throws<EngineException>(() => kedge.Reload(otherKey));
        await Assert.That(keyError.Status).IsEqualTo(EngineStatus.Key);
        var vaultError = Assert.Throws<EngineException>(() => kedge.Reload(otherVault));
        await Assert.That(vaultError.Status).IsEqualTo(EngineStatus.DifferentDatabase);
        await Assert.That(Xml(kedge.Database)).IsEqualTo(before);
    }

    private static string? Title(EntryDto e) => e.Fields.FirstOrDefault(f => f.Key == "Title")?.Value;
}
