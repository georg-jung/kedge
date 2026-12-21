// SPDX-License-Identifier: GPL-2.0-or-later
using KeePassLib;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Group management and moves, with KeePass's semantics: moves update only
/// LocationChanged, renames touch the group, nothing ends up inside itself.
/// MergeTests checks that moves synchronize like KeePassLib's own.
/// </summary>
public class GroupCommandTests
{
    private static Session Open() => Session.Open(Save(CreateRich(Key())), KeyInput());

    private static string GroupId(Session s, string name) => s.Snapshot().Groups.Single(g => g.Name == name).Uuid;

    private static string EntryId(Session s, string title)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == "Title" && f.Value == title)).Uuid;

    private static PwGroup Group(Session s, string uuid) => s.Database.RootGroup.FindGroup(new PwUuid(Convert.FromHexString(uuid)), true);

    private static PwEntry EntryObject(Session s, string uuid) => s.Database.RootGroup.FindEntry(new PwUuid(Convert.FromHexString(uuid)), true);

    [Test]
    public async Task AddGroupCreatesAFolderInTheParent()
    {
        using Session s = Open();
        string internet = GroupId(s, "Internet");
        CommandResultDto r = s.Apply(new AddGroupCommand { Parent = internet, Name = "Shops" });

        SnapshotDto snap = s.Snapshot();
        GroupDto created = snap.Groups.Single(g => g.Uuid == r.Created);
        await Assert.That(r.Changed).IsTrue();
        await Assert.That(created.Name).IsEqualTo("Shops");
        await Assert.That(created.Parent).IsEqualTo(internet);
        await Assert.That(created.Icon).IsEqualTo((int)PwIcon.Folder);
        await Assert.That(snap.Groups.Single(g => g.Uuid == internet).Groups[^1]).IsEqualTo(r.Created!);
        await Assert.That(snap.Database.Modified).IsTrue();
    }

    [Test]
    public async Task RenameTouchesTheGroupOnlyWhenTheNameChanges()
    {
        using Session s = Open();
        string email = GroupId(s, "eMail");
        DateTime modifiedBefore = Group(s, email).LastModificationTime = DateTime.UtcNow.AddMinutes(-5);

        CommandResultDto same = s.Apply(new RenameGroupCommand { Uuid = email, Name = "eMail" });
        await Assert.That(same.Changed).IsFalse();
        await Assert.That(s.Snapshot().Database.Modified).IsFalse();

        CommandResultDto r = s.Apply(new RenameGroupCommand { Uuid = email, Name = "Mail Accounts" });
        await Assert.That(r.Changed).IsTrue();
        await Assert.That(s.Snapshot().Groups.Single(g => g.Uuid == email).Name).IsEqualTo("Mail Accounts");
        await Assert.That(Group(s, email).LastModificationTime > modifiedBefore).IsTrue();
        await Assert.That(s.Snapshot().Database.Modified).IsTrue();
    }

    [Test]
    public async Task MovingAnEntryKeepsItsTimesButUpdatesItsLocation()
    {
        using Session s = Open();
        string mail = EntryId(s, "Mail");
        string internet = GroupId(s, "Internet");
        string email = GroupId(s, "eMail");
        EntryObject(s, mail).LocationChanged = DateTime.UtcNow.AddMinutes(-5);
        PwEntry before = EntryObject(s, mail).CloneDeep();

        CommandResultDto same = s.Apply(new MoveEntryCommand { Uuid = mail, Group = email });
        await Assert.That(same.Changed).IsFalse();
        await Assert.That(s.Snapshot().Database.Modified).IsFalse();

        CommandResultDto r = s.Apply(new MoveEntryCommand { Uuid = mail, Group = internet });
        await Assert.That(r.Changed).IsTrue();
        SnapshotDto snap = s.Snapshot();
        await Assert.That(snap.Entries.Single(e => e.Uuid == mail).Group).IsEqualTo(internet);
        await Assert.That(snap.Groups.Single(g => g.Uuid == email).Entries.Contains(mail)).IsFalse();
        PwEntry after = EntryObject(s, mail);
        await Assert.That(after.LastModificationTime).IsEqualTo(before.LastModificationTime);
        await Assert.That(after.History.UCount).IsEqualTo(before.History.UCount);
        await Assert.That(after.LocationChanged > before.LocationChanged).IsTrue();
        await Assert.That(snap.Database.Modified).IsTrue();
    }

    /// <summary>KeePass restores from the recycle bin by moving the item out.</summary>
    [Test]
    public async Task MovingOutOfTheRecycleBinRestores()
    {
        using Session s = Open();
        string mail = EntryId(s, "Mail");
        string email = GroupId(s, "eMail");
        string internet = GroupId(s, "Internet");
        s.Apply(new DeleteEntryCommand { Uuid = mail });
        s.Apply(new DeleteGroupCommand { Uuid = internet });
        string bin = s.Snapshot().Database.RecycleBinGroup!;
        await Assert.That(s.Snapshot().Entries.Single(e => e.Uuid == mail).Group).IsEqualTo(bin);

        s.Apply(new MoveEntryCommand { Uuid = mail, Group = email });
        s.Apply(new MoveGroupCommand { Uuid = internet, Parent = s.Snapshot().RootGroup });

        SnapshotDto snap = s.Snapshot();
        await Assert.That(snap.Entries.Single(e => e.Uuid == mail).Group).IsEqualTo(email);
        await Assert.That(snap.Groups.Single(g => g.Uuid == internet).Parent).IsEqualTo(snap.RootGroup);
        await Assert.That(snap.Groups.Single(g => g.Uuid == bin).Entries).IsEmpty();
        await Assert.That(snap.Groups.Single(g => g.Uuid == bin).Groups).IsEmpty();
    }

    /// <summary>
    /// KeePass remembers where an item was on every move and every delete to
    /// the recycle bin, for its "Move to Previous Group". An older value must
    /// not stay: that command would put the item in the wrong group.
    /// </summary>
    [Test]
    public async Task MovesAndDeletesRememberThePreviousGroup()
    {
        using Session s = Open();
        string root = s.Snapshot().RootGroup;
        string mail = EntryId(s, "Mail");
        string email = GroupId(s, "eMail");
        string internet = GroupId(s, "Internet");
        string nested = GroupId(s, "Nested");
        string Previous(string entry) => EntryObject(s, entry).PreviousParentGroup.ToHexString();
        string PreviousOfGroup(string group) => Group(s, group).PreviousParentGroup.ToHexString();
        EntryObject(s, mail).PreviousParentGroup = new PwUuid(Convert.FromHexString(nested)); // from an earlier move

        s.Apply(new MoveEntryCommand { Uuid = mail, Group = internet });
        await Assert.That(Previous(mail)).IsEqualTo(email);
        s.Apply(new DeleteEntryCommand { Uuid = mail });
        await Assert.That(Previous(mail)).IsEqualTo(internet);
        string bin = s.Snapshot().Database.RecycleBinGroup!;
        s.Apply(new MoveEntryCommand { Uuid = mail, Group = email }); // restored
        await Assert.That(Previous(mail)).IsEqualTo(bin);

        s.Apply(new MoveGroupCommand { Uuid = nested, Parent = email });
        await Assert.That(PreviousOfGroup(nested)).IsEqualTo(internet);
        s.Apply(new DeleteGroupCommand { Uuid = nested });
        await Assert.That(PreviousOfGroup(nested)).IsEqualTo(email);

        // What changes nothing leaves it alone.
        s.Apply(new MoveGroupCommand { Uuid = internet, Parent = root });
        await Assert.That(Group(s, internet).PreviousParentGroup.IsZero).IsTrue();
    }

    [Test]
    public async Task MovingAGroupTakesItsSubtreeAlong()
    {
        using Session s = Open();
        string internet = GroupId(s, "Internet");
        string nested = GroupId(s, "Nested");
        string email = GroupId(s, "eMail");
        string nestedEntry = EntryId(s, "Nested Entry");
        DateTime locationBefore = Group(s, internet).LocationChanged = DateTime.UtcNow.AddMinutes(-5);
        DateTime modifiedBefore = Group(s, internet).LastModificationTime;
        // What moves along keeps all its times: only the moved group changes location.
        PwGroup nestedBefore = Group(s, nested).CloneDeep();
        PwEntry nestedEntryBefore = EntryObject(s, nestedEntry).CloneDeep();

        CommandResultDto same = s.Apply(new MoveGroupCommand { Uuid = internet, Parent = s.Snapshot().RootGroup });
        await Assert.That(same.Changed).IsFalse();

        CommandResultDto r = s.Apply(new MoveGroupCommand { Uuid = internet, Parent = email });
        await Assert.That(r.Changed).IsTrue();
        SnapshotDto snap = s.Snapshot();
        await Assert.That(snap.Groups.Single(g => g.Uuid == internet).Parent).IsEqualTo(email);
        await Assert.That(snap.Groups.Single(g => g.Uuid == nested).Parent).IsEqualTo(internet);
        await Assert.That(snap.Entries.Single(e => e.Uuid == nestedEntry).Group).IsEqualTo(nested);
        await Assert.That(snap.Groups.Single(g => g.Uuid == snap.RootGroup).Groups.Contains(internet)).IsFalse();
        await Assert.That(Group(s, internet).LocationChanged > locationBefore).IsTrue();
        await Assert.That(Group(s, internet).LastModificationTime).IsEqualTo(modifiedBefore);
        await Assert.That(Group(s, nested).LocationChanged).IsEqualTo(nestedBefore.LocationChanged);
        await Assert.That(Group(s, nested).LastModificationTime).IsEqualTo(nestedBefore.LastModificationTime);
        await Assert.That(EntryObject(s, nestedEntry).LocationChanged).IsEqualTo(nestedEntryBefore.LocationChanged);
        await Assert.That(EntryObject(s, nestedEntry).LastModificationTime).IsEqualTo(nestedEntryBefore.LastModificationTime);
    }

    [Test]
    public async Task ImpossibleMovesFailAndChangeNothing()
    {
        using Session s = Open();
        string internet = GroupId(s, "Internet");
        string nested = GroupId(s, "Nested");
        string root = s.Snapshot().RootGroup;
        string before = Xml(s.Database);

        foreach (CommandDto c in new CommandDto[]
                 {
                     new MoveGroupCommand { Uuid = internet, Parent = internet },
                     new MoveGroupCommand { Uuid = internet, Parent = nested },
                     new MoveGroupCommand { Uuid = root, Parent = internet },
                 })
        {
            var ex = Assert.Throws<EngineException>(() => s.Apply(c));
            await Assert.That(ex.Status).IsEqualTo(EngineStatus.Command);
        }
        var missing = Assert.Throws<EngineException>(() => s.Apply(
            new MoveEntryCommand { Uuid = EntryId(s, "Mail"), Group = "00000000000000000000000000000000" }));
        await Assert.That(missing.Status).IsEqualTo(EngineStatus.NotFound);

        await Assert.That(Xml(s.Database)).IsEqualTo(before);
        await Assert.That(s.Snapshot().Database.Modified).IsFalse();
    }

    /// <summary>
    /// A chain of groups under the root, built with plain KeePassLib; the last
    /// one is at <paramref name="depth"/> (KeePassLib allows 126).
    /// </summary>
    private static string Chain(Session s, int depth)
    {
        PwGroup pg = s.Database.RootGroup;
        for (int i = 1; i <= depth; i++)
        {
            var child = new PwGroup(true, true, "Level " + i, PwIcon.Folder);
            pg.AddGroup(child, true);
            pg = child;
        }
        return pg.Uuid.ToHexString();
    }

    /// <summary>
    /// KeePassLib refuses groups nested deeper than 126 levels. Moves, adds and
    /// deletes that would go deeper fail as commands and leave the database as
    /// it was; the group being moved must not get lost on the way.
    /// </summary>
    [Test]
    public async Task TooDeepNestingFailsAndChangesNothing()
    {
        using Session s = Open();
        string level126 = Chain(s, 126);
        string level125 = s.Snapshot().Groups.Single(g => g.Uuid == level126).Parent!;
        string internet = GroupId(s, "Internet"); // has a subgroup: height 1
        s.Apply(new DeleteEntryCommand { Uuid = EntryId(s, "Mail") }); // creates the recycle bin
        string bin = s.Snapshot().Database.RecycleBinGroup!;
        s.Apply(new MoveGroupCommand { Uuid = bin, Parent = level125 }); // the bin at depth 126
        string before = Xml(s.Database);
        int groupsBefore = s.Snapshot().Groups.Count;

        foreach (CommandDto c in new CommandDto[]
                 {
                     new MoveGroupCommand { Uuid = internet, Parent = level125 },
                     new AddGroupCommand { Parent = level126, Name = "Too deep" },
                     new DeleteGroupCommand { Uuid = internet }, // into the bin, at depth 127
                 })
        {
            var ex = Assert.Throws<EngineException>(() => s.Apply(c));
            await Assert.That(ex.Status).IsEqualTo(EngineStatus.Command);
            await Assert.That(Xml(s.Database)).IsEqualTo(before);
            await Assert.That(s.Snapshot().Groups.Count).IsEqualTo(groupsBefore);
        }
    }

    /// Without a recycle bin, deleting creates one at the top level: a group
    /// that fits at the top level but not one level below fails the same way.
    [Test]
    public async Task TooDeepDeleteWithoutRecycleBinFailsAndChangesNothing()
    {
        using Session s = Open();
        Chain(s, 126);
        string level1 = GroupId(s, "Level 1"); // at the top level, height 125
        await Assert.That(s.Snapshot().Database.RecycleBinGroup).IsNull();
        string before = Xml(s.Database);
        int groupsBefore = s.Snapshot().Groups.Count;

        var ex = Assert.Throws<EngineException>(() => s.Apply(new DeleteGroupCommand { Uuid = level1 }));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Command);
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
        await Assert.That(s.Snapshot().Groups.Count).IsEqualTo(groupsBefore);
    }
}
