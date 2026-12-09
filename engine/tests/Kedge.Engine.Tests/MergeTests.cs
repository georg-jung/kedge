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
        kedge.Apply(new DeleteEntryCommand { Uuid = mail });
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

    // Merge tells whether its result differs from the other version, i.e. whether
    // the result has to be saved to be stored (live reload writes only then).

    /// <summary>
    /// Kedge saved; another app then edited that file (add, edit, move, delete) and
    /// saved. Merging that version back adds nothing to it, although Kedge's own
    /// in-memory times are finer than the file's.
    /// </summary>
    [Test]
    public async Task MergeOfALaterVersionAddsNothing()
    {
        using Session kedge = Session.Open(Save(CreateRich(Key())), KeyInput());
        PwDatabase baseDb = Load(kedge.Save(), Key());
        string example = Uuid(baseDb, "Example");
        kedge.Apply(new UpdateEntryCommand { Uuid = example, Changes = new() { Fields = Fields(("UserName", "alice-kedge")) } });
        byte[] kedgeBytes = kedge.Save();
        Thread.Sleep(1100);

        PwDatabase windows = Load(kedgeBytes, Key());
        PwEntry pe = FindEntry(windows, example);
        pe.CreateBackup(windows);
        pe.Strings.Set(PwDefs.UrlField, new ProtectedString(false, "https://windows.example.com"));
        pe.Touch(true, false);
        windows.RootGroup.AddEntry(Entry(windows, "Added on Windows", "", "", "", ""), true);
        PwEntry mail = windows.RootGroup.GetEntries(true).First(e => e.Strings.ReadSafe(PwDefs.TitleField) == "Mail");
        mail.ParentGroup.Entries.Remove(mail);
        windows.DeletedObjects.Add(new PwDeletedObject(mail.Uuid, DateTime.UtcNow));
        byte[] windowsBytes = Save(windows);

        await Assert.That(kedge.Merge(windowsBytes)).IsFalse();
        // The other version's entries, as they are there.
        SnapshotDto s = kedge.Snapshot();
        await Assert.That(s.Entries.Select(e => Title(e) ?? "").Order().ToArray())
            .IsEquivalentTo(Load(windowsBytes, Key()).RootGroup.GetEntries(true).Select(e => e.Strings.ReadSafe(PwDefs.TitleField)).Order().ToArray(), StringComparer.Ordinal);
        await Assert.That(s.Entries.Single(e => e.Uuid == example).Fields.Single(f => f.Key == "URL").Value).IsEqualTo("https://windows.example.com");
        await Assert.That(kedge.Merge(windowsBytes)).IsFalse(); // and again
    }

    /// <summary>
    /// The other version lacks something Kedge has: an entry it never saw (it
    /// overwrote the file without merging, or a backup was restored), a newer edit,
    /// a deletion. The result differs and needs saving.
    /// </summary>
    [Test]
    public async Task MergeKeepingWhatTheOtherVersionLacksDiffers()
    {
        byte[] baseBytes = Save(CreateRich(Key()));
        string example = Uuid(Load(baseBytes, Key()), "Example");
        string mail = Uuid(Load(baseBytes, Key()), "Mail");
        string root = Load(baseBytes, Key()).RootGroup.Uuid.ToHexString();

        using (Session added = Session.Open(baseBytes, KeyInput()))
        {
            added.Apply(new AddEntryCommand { Group = root, Changes = new() { Fields = Fields(("Title", "Mine")) } });
            await Assert.That(added.Merge(baseBytes)).IsTrue();
        }
        Thread.Sleep(1100);
        using (Session edited = Session.Open(baseBytes, KeyInput()))
        {
            edited.Apply(new UpdateEntryCommand { Uuid = example, Changes = new() { Fields = Fields(("UserName", "newer")) } });
            await Assert.That(edited.Merge(baseBytes)).IsTrue();
        }
        using (Session deleted = Session.Open(baseBytes, KeyInput()))
        {
            deleted.Database.RecycleBinEnabled = false;
            deleted.Apply(new DeleteEntryCommand { Uuid = mail });
            await Assert.That(deleted.Merge(baseBytes)).IsTrue();
        }
        using (Session same = Session.Open(baseBytes, KeyInput()))
            await Assert.That(same.Merge(baseBytes)).IsFalse();
    }

    private static string? Title(EntryDto e) => e.Fields.FirstOrDefault(f => f.Key == "Title")?.Value;
}
