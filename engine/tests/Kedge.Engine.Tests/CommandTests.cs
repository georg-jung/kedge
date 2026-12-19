// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using KeePassLib;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>Mutation semantics must match what KeePass for Windows does.</summary>
public class CommandTests
{
    private static FieldValueDto V(string s, bool? prot = null) => new() { Value = s, Protected = prot };

    private static Session Open() => Session.Open(Save(CreateRich(Key())), KeyInput());

    private static EntryDto Entry(Session s, string title)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == "Title" && f.Value == title));

    private static CommandResultDto Run(Session s, CommandDto command) => s.Apply(command);

    [Test]
    public async Task EditCreatesHistoryAndTouches()
    {
        using Session s = Open();
        EntryDto before = Entry(s, "Example");
        Thread.Sleep(1100);
        Run(s, new UpdateEntryCommand
        {
            Uuid = before.Uuid,
            Changes = new() { Fields = new() { ["Title"] = V("Example 2"), ["Password"] = V("pw-new") } },
        });

        EntryDto after = Entry(s, "Example 2");
        await Assert.That(after.HistoryCount).IsEqualTo(before.HistoryCount + 1);
        await Assert.That(after.Times.Modified > before.Times.Modified).IsTrue();
        await Assert.That(after.Times.Created).IsEqualTo(before.Times.Created);
        FieldDto pw = after.Fields.Single(f => f.Key == "Password");
        await Assert.That(pw.Protected).IsTrue();
        await Assert.That(pw.Value).IsNull();
        await Assert.That(Encoding.UTF8.GetString(s.GetField(after.Uuid, "Password"))).IsEqualTo("pw-new");
        await Assert.That(s.Snapshot().Database.Modified).IsTrue();
    }

    [Test]
    public async Task NoOpEditDoesNotCreateHistory()
    {
        using Session s = Open();
        EntryDto before = Entry(s, "Example");
        CommandResultDto r = s.Apply(new UpdateEntryCommand { Uuid = before.Uuid, Changes = new() { Fields = new() { ["Title"] = V("Example") } } });
        EntryDto after = Entry(s, "Example");
        await Assert.That(r.Changed).IsFalse();
        await Assert.That(s.Snapshot().Database.Modified).IsFalse();
        await Assert.That(after.HistoryCount).IsEqualTo(before.HistoryCount);
        await Assert.That(after.Times.Modified).IsEqualTo(before.Times.Modified);
    }

    [Test]
    public async Task HistoryLimitIsEnforced()
    {
        using Session s = Open();
        s.Database.HistoryMaxItems = 2;
        string uuid = Entry(s, "Example").Uuid;
        for (int i = 0; i < 5; i++)
            Run(s, new UpdateEntryCommand { Uuid = uuid, Changes = new() { Fields = new() { ["Notes"] = V("v" + i) } } });
        await Assert.That(s.Snapshot().Entries.Single(e => e.Uuid == uuid).HistoryCount).IsEqualTo(2);
    }

    /// <summary>Expiry is an ordinary edit, as in KeePass's entry dialog.</summary>
    [Test]
    public async Task ExpiryEditsMatchKeePass()
    {
        byte[] file = Save(CreateRich(Key()));
        using Session s = Session.Open(file, KeyInput());
        string uuid = Entry(s, "Mail").Uuid;
        var expiry = new DateTime(2031, 5, 6, 7, 8, 9, DateTimeKind.Utc);
        await Assert.That(s.Apply(new UpdateEntryCommand { Uuid = uuid, Changes = new() { Expires = true, Expiry = expiry } }).Changed).IsTrue();

        PwDatabase keepass = Load(file, Key());
        PwEntry pe = FindEntry(keepass, uuid);
        pe.CreateBackup(null);
        pe.Expires = true;
        pe.ExpiryTime = expiry;
        pe.Touch(true, false);
        pe.MaintainBackups(keepass);
        TakeTouchTimes(pe, s);
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));

        TimesDto times = Entry(s, "Mail").Times;
        await Assert.That(times.Expires).IsTrue();
        await Assert.That(times.Expiry).IsEqualTo(expiry);
        // The same again changes nothing; the time alone is an edit.
        await Assert.That(s.Apply(new UpdateEntryCommand { Uuid = uuid, Changes = new() { Expires = true, Expiry = expiry } }).Changed).IsFalse();
        DateTime later = expiry.AddDays(1);
        await Assert.That(s.Apply(new UpdateEntryCommand { Uuid = uuid, Changes = new() { Expiry = later } }).Changed).IsTrue();
        await Assert.That(Entry(s, "Mail").Times.Expiry).IsEqualTo(later);

        // Switching it off is an edit too, and keeps the time, as KeePass does.
        int history = Entry(s, "Mail").HistoryCount;
        await Assert.That(s.Apply(new UpdateEntryCommand { Uuid = uuid, Changes = new() { Expires = false } }).Changed).IsTrue();
        EntryDto off = Entry(s, "Mail");
        await Assert.That(off.Times.Expires).IsFalse();
        await Assert.That(off.Times.Expiry).IsEqualTo(later);
        await Assert.That(off.HistoryCount).IsEqualTo(history + 1);
    }

    [Test]
    public async Task NewEntryGetsDefaultsAndProtection()
    {
        using Session s = Open();
        string root = s.Snapshot().RootGroup;
        CommandResultDto r = s.Apply(new AddEntryCommand { Group = root, Changes = new() { Fields = new() { ["Title"] = V("New"), ["Password"] = V("x"), ["PIN"] = V("1234", true) } } });
        EntryDto e = s.Snapshot().Entries.Single(x => x.Uuid == r.Created);
        await Assert.That(e.Fields.Single(f => f.Key == "UserName").Value).IsEqualTo("alice"); // database default user name
        await Assert.That(e.Fields.Single(f => f.Key == "Password").Protected).IsTrue();
        await Assert.That(e.Fields.Single(f => f.Key == "PIN").Protected).IsTrue();
        await Assert.That(e.HistoryCount).IsEqualTo(0);
    }

    [Test]
    public async Task DeleteMovesToRecycleBinThenPermanently()
    {
        using Session s = Open();
        await Assert.That(s.Snapshot().Database.RecycleBinGroup).IsNull();
        string uuid = Entry(s, "Mail").Uuid;
        int deletedBefore = s.Database.DeletedObjects.Count();

        Run(s, new DeleteEntryCommand { Uuid = uuid });
        SnapshotDto snap = s.Snapshot();
        string bin = snap.Database.RecycleBinGroup!;
        await Assert.That(snap.Database.RecycleBinGroup).IsNotNull();
        await Assert.That(snap.Entries.Single(e => e.Uuid == uuid).Group).IsEqualTo(bin);
        GroupDto binGroup = snap.Groups.Single(g => g.Uuid == bin);
        await Assert.That(binGroup.Parent).IsEqualTo(snap.RootGroup);
        await Assert.That(binGroup.Icon).IsEqualTo((int)PwIcon.TrashBin);
        await Assert.That(s.Database.DeletedObjects.Count()).IsEqualTo(deletedBefore);

        Run(s, new DeleteEntryCommand { Uuid = uuid, Permanently = true }); // in the bin: permanent
        await Assert.That(s.Snapshot().Entries.Any(e => e.Uuid == uuid)).IsFalse();
        await Assert.That(s.Database.DeletedObjects.Any(d => d.Uuid.ToHexString() == uuid)).IsTrue();
    }

    /// <summary>
    /// The app asks for confirmation from its snapshot. A delete it sent as a
    /// move to the recycle bin changes nothing where it would be permanent: a
    /// second press before the snapshot caught up, or another client moved
    /// the item to the bin first.
    /// </summary>
    [Test]
    public async Task PermanentDeleteNeedsConfirmation()
    {
        using Session s = Open();
        string mail = Entry(s, "Mail").Uuid;
        string internet = s.Snapshot().Groups.Single(g => g.Name == "Internet").Uuid;
        Run(s, new DeleteEntryCommand { Uuid = mail });
        Run(s, new DeleteGroupCommand { Uuid = internet });
        string before = Xml(s.Database);

        await Assert.That(Run(s, new DeleteEntryCommand { Uuid = mail }).Changed).IsFalse();
        await Assert.That(Run(s, new DeleteGroupCommand { Uuid = internet }).Changed).IsFalse();
        await Assert.That(Xml(s.Database)).IsEqualTo(before);

        s.Database.RecycleBinEnabled = false; // every delete is permanent
        before = Xml(s.Database);
        await Assert.That(Run(s, new DeleteEntryCommand { Uuid = Entry(s, "Root Entry").Uuid }).Changed).IsFalse();
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
    }

    /// <summary>
    /// A confirmed permanent delete deletes for good, also where the item has
    /// left the recycle bin since (another client restored it).
    /// </summary>
    [Test]
    public async Task ConfirmedPermanentDeleteIsPermanentOutsideTheRecycleBin()
    {
        using Session s = Open();
        string root = Entry(s, "Root Entry").Uuid;
        string internet = s.Snapshot().Groups.Single(g => g.Name == "Internet").Uuid;
        string example = Entry(s, "Example").Uuid;

        Run(s, new DeleteEntryCommand { Uuid = root, Permanently = true });
        Run(s, new DeleteGroupCommand { Uuid = internet, Permanently = true });
        SnapshotDto snap = s.Snapshot();
        await Assert.That(snap.Database.RecycleBinGroup).IsNull(); // none was created
        await Assert.That(snap.Entries.Any(e => e.Uuid == root || e.Uuid == example)).IsFalse();
        await Assert.That(snap.Groups.Any(g => g.Uuid == internet)).IsFalse();
        var deleted = s.Database.DeletedObjects.Select(d => d.Uuid.ToHexString()).ToHashSet();
        await Assert.That(new[] { root, internet, example }.All(deleted.Contains)).IsTrue();
    }

    [Test]
    public async Task TagsAreNormalizedLikeKeePass()
    {
        using Session s = Open();
        string root = s.Snapshot().RootGroup;
        var input = new List<string> { "b", "a", "a", " c " };
        var expected = new List<string>(input);
        KeePassLib.Utility.StrUtil.NormalizeTags(expected);
        CommandResultDto r = Run(s, new AddEntryCommand { Group = root, Changes = new() { Tags = input } });
        EntryDto e = s.Snapshot().Entries.Single(x => x.Uuid == r.Created);
        await Assert.That(string.Join("|", e.Tags)).IsEqualTo(string.Join("|", expected));
    }

    [Test]
    public async Task DeletingTheRecycleBinPermanentlyClearsIt()
    {
        using Session s = Open();
        Run(s, new DeleteEntryCommand { Uuid = Entry(s, "Mail").Uuid });
        string bin = s.Snapshot().Database.RecycleBinGroup!;
        await Assert.That(bin).IsNotNull();
        Run(s, new DeleteGroupCommand { Uuid = bin, Permanently = true });
        await Assert.That(s.Snapshot().Database.RecycleBinGroup).IsNull();
        await Assert.That(s.Snapshot().Groups.Any(g => g.Uuid == bin)).IsFalse();
    }

    [Test]
    public async Task DeleteGroupWithoutRecycleBinRecordsAllObjects()
    {
        using Session s = Open();
        s.Database.RecycleBinEnabled = false;
        SnapshotDto snap = s.Snapshot();
        GroupDto internet = snap.Groups.Single(g => g.Name == "Internet");
        string example = snap.Entries.Single(e => e.Fields.Any(f => f.Key == "Title" && f.Value == "Example")).Uuid;
        Run(s, new DeleteGroupCommand { Uuid = internet.Uuid, Permanently = true });
        var deleted = s.Database.DeletedObjects.Select(d => d.Uuid.ToHexString()).ToHashSet();
        await Assert.That(deleted).Contains(internet.Uuid);
        await Assert.That(deleted).Contains(snap.Groups.Single(g => g.Name == "Nested").Uuid);
        await Assert.That(deleted).Contains(example);
    }

    [Test]
    public async Task FailedCommandChangesNothing()
    {
        using Session s = Open();
        string before = Xml(s.Database);
        bool modified = s.Snapshot().Database.Modified;
        string example = Entry(s, "Example").Uuid;

        var ex1 = Assert.Throws<EngineException>(() => Run(s,
            new UpdateEntryCommand { Uuid = example, Changes = new() { Fields = new() { ["Title"] = V("changed") }, RemoveFields = new() { "Password" } } }));
        await Assert.That(ex1.Status).IsEqualTo(EngineStatus.Command);
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
        await Assert.That(s.Snapshot().Database.Modified).IsEqualTo(modified);

        var ex2 = Assert.Throws<EngineException>(() => Run(s,
            new AddEntryCommand { Group = "00000000000000000000000000000000", Changes = new() { Fields = new() { ["Title"] = V("x") } } }));
        await Assert.That(ex2.Status).IsEqualTo(EngineStatus.NotFound);
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
        await Assert.That(s.Snapshot().Database.Modified).IsEqualTo(modified);

        var ex3 = Assert.Throws<EngineException>(() => Run(s,
            new UpdateEntryCommand { Uuid = example, Changes = new() { Fields = new() { ["Title"] = V("changed"), [""] = V("nameless") } } }));
        await Assert.That(ex3.Status).IsEqualTo(EngineStatus.Command);
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
        await Assert.That(s.Snapshot().Database.Modified).IsEqualTo(modified);
    }

    /// The entry editor removes custom fields this way. KeePass keeps the old
    /// value in the entry's history, and the rest of the entry is untouched.
    [Test]
    public async Task RemovingACustomFieldKeepsTheRest()
    {
        using Session s = Open();
        EntryDto before = Entry(s, "Example");
        Run(s, new UpdateEntryCommand { Uuid = before.Uuid, Changes = new() { RemoveFields = new() { "Plain Custom" } } });

        EntryDto after = Entry(s, "Example");
        await Assert.That(after.Fields.Select(f => f.Key))
            .IsEquivalentTo(before.Fields.Select(f => f.Key).Where(k => k != "Plain Custom"), StringComparer.Ordinal);
        await Assert.That(Encoding.UTF8.GetString(s.GetField(after.Uuid, "API Key"))).IsEqualTo("protected-custom");
        await Assert.That(after.Attachments.Count).IsEqualTo(before.Attachments.Count);

        // The old value stays recoverable: the new history version still has the field.
        await Assert.That(after.HistoryCount).IsEqualTo(before.HistoryCount + 1);
        PwEntry entry = s.Database.RootGroup.FindEntry(new PwUuid(Convert.FromHexString(after.Uuid)), true);
        await Assert.That(entry.History.GetAt(entry.History.UCount - 1).Strings.ReadSafe("Plain Custom")).IsEqualTo("plain-custom");
    }

    /// Deleting a group moves it, with everything in it, to the recycle bin;
    /// deleting it there removes the whole subtree and records it for sync.
    [Test]
    public async Task DeleteGroupMovesTheSubtreeToTheRecycleBinThenPermanently()
    {
        using Session s = Open();
        SnapshotDto snap = s.Snapshot();
        string internet = snap.Groups.Single(g => g.Name == "Internet").Uuid;
        string nested = snap.Groups.Single(g => g.Name == "Nested").Uuid;
        string example = Entry(s, "Example").Uuid;
        string nestedEntry = Entry(s, "Nested Entry").Uuid;
        int deletedBefore = s.Database.DeletedObjects.Count();

        Run(s, new DeleteGroupCommand { Uuid = internet });
        snap = s.Snapshot();
        string bin = snap.Database.RecycleBinGroup!;
        await Assert.That(snap.Groups.Single(g => g.Uuid == internet).Parent).IsEqualTo(bin);
        await Assert.That(snap.Groups.Single(g => g.Uuid == nested).Parent).IsEqualTo(internet);
        await Assert.That(snap.Entries.Single(e => e.Uuid == example).Group).IsEqualTo(internet);
        await Assert.That(snap.Entries.Single(e => e.Uuid == nestedEntry).Group).IsEqualTo(nested);
        await Assert.That(s.Database.DeletedObjects.Count()).IsEqualTo(deletedBefore);

        Run(s, new DeleteGroupCommand { Uuid = internet, Permanently = true }); // in the bin: permanent
        snap = s.Snapshot();
        await Assert.That(snap.Groups.Any(g => g.Uuid == internet || g.Uuid == nested)).IsFalse();
        await Assert.That(snap.Entries.Any(e => e.Uuid == example || e.Uuid == nestedEntry)).IsFalse();
        var deleted = s.Database.DeletedObjects.Select(d => d.Uuid.ToHexString()).ToHashSet();
        await Assert.That(new[] { internet, nested, example, nestedEntry }.All(deleted.Contains)).IsTrue();
    }

    [Test]
    public async Task ApplyJsonWithoutOpIsArgumentError()
    {
        using Session s = Open();
        var ex = Assert.Throws<EngineException>(() => s.ApplyJson("{}"u8));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Argument);
    }

    [Test]
    public async Task ApplyJsonContract()
    {
        using Session s = Open();
        string root = s.Snapshot().RootGroup;
        string json = "{\"op\":\"addEntry\",\"group\":\"" + root + "\",\"changes\":{\"fields\":{\"Title\":{\"value\":\"x\",\"protected\":false}},\"tags\":[\"t\"]}}";
        string result = Encoding.UTF8.GetString(s.ApplyJson(Encoding.UTF8.GetBytes(json)));
        string created = System.Text.Json.JsonDocument.Parse(result).RootElement.GetProperty("created").GetString()!;
        EntryDto e = s.Snapshot().Entries.Single(x => x.Uuid == created);
        await Assert.That(e.Fields.Single(f => f.Key == "Title").Value).IsEqualTo("x");
        await Assert.That(string.Join("|", e.Tags)).IsEqualTo("t");

        string del = Encoding.UTF8.GetString(s.ApplyJson(Encoding.UTF8.GetBytes("{\"op\":\"deleteEntry\",\"uuid\":\"" + created + "\"}")));
        await Assert.That(del).IsEqualTo("{\"changed\":true}");
    }

    [Test]
    public async Task StandardFieldsCannotBeRemoved()
    {
        using Session s = Open();
        var ex = Assert.Throws<EngineException>(() => Run(s,
            new UpdateEntryCommand { Uuid = Entry(s, "Example").Uuid, Changes = new() { RemoveFields = new() { "Password" } } }));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Command);
    }

    [Test]
    public async Task SnapshotHidesProtectedValues()
    {
        using Session s = Open();
        SnapshotDto snap = s.Snapshot();
        EntryDto e = snap.Entries.Single(x => x.Fields.Any(f => f.Value == "Example"));
        await Assert.That(string.Join("|", e.Fields.Select(f => f.Key))).IsEqualTo("Title|UserName|Password|URL|Notes|API Key|Plain Custom");
        foreach (FieldDto f in e.Fields.Where(f => f.Protected))
            await Assert.That(f.Value).IsNull();
        await Assert.That(e.Fields.Single(f => f.Key == "Password").Length).IsEqualTo("newer-password".Length);
        await Assert.That(Encoding.UTF8.GetString(s.GetField(e.Uuid, "API Key"))).IsEqualTo("protected-custom");
        await Assert.That(e.Attachments.Any(a => a.Name == "secret.bin" && a.Size == 5)).IsTrue();
        await Assert.That(string.Join("|", e.Tags)).IsEqualTo("important|work");
        await Assert.That(e.HistoryCount).IsEqualTo(1);
        await Assert.That(e.CustomIcon).IsNotNull();
        await Assert.That(snap.CustomIcons).HasSingleItem();

        byte[] json = s.SnapshotJson();
        await Assert.That(Encoding.UTF8.GetString(json)).DoesNotContain("newer-password");
        await Assert.That(Encoding.UTF8.GetString(json)).DoesNotContain("protected-custom");
    }
}
