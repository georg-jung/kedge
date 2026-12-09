// SPDX-License-Identifier: GPL-2.0-or-later
using KeePassLib;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Choosing an entry's icon, custom or standard, is part of the edit, as in
/// KeePass's entry dialog (history backup and touch); a new image is added once.
/// </summary>
public class CustomIconTests
{
    /// <summary>A PNG signature and some bytes: the engine stores icons as they come.</summary>
    private static readonly byte[] NewPng = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 7, 8, 9];

    private static string Id(Session s, string title)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == "Title" && f.Value == title)).Uuid;

    private static EntryDto Entry(Session s, string uuid) => s.Snapshot().Entries.Single(e => e.Uuid == uuid);

    private static CommandResultDto SetIcon(Session s, string uuid, string? customIcon = null, byte[]? png = null)
        => s.Apply(new UpdateEntryCommand { Uuid = uuid, Changes = new() { CustomIcon = customIcon, CustomIconPng = png } });

    private static PwUuid Uuid(string hex) => new(Convert.FromHexString(hex));

    /// <summary>The same edits in KeePassLib, playing KeePass's entry dialog.</summary>
    private static void KeePassSetsIcon(PwDatabase keepass, Session s, string entry, PwUuid icon, PwIcon? standard = null)
    {
        PwEntry pe = FindEntry(keepass, entry);
        pe.CreateBackup(null);
        pe.CustomIconUuid = icon;
        if (standard is PwIcon id) pe.IconId = id;
        pe.Touch(true, false);
        pe.MaintainBackups(keepass);
        TakeTouchTimes(pe, s);
    }

    [Test]
    public async Task ChoosingAndRemovingAnIconAreEditsAsInKeePass()
    {
        byte[] file = Save(CreateRich(Key()));
        using Session s = Session.Open(file, KeyInput());
        string mail = Id(s, "Mail");
        EntryDto before = Entry(s, mail);
        string existing = s.Snapshot().CustomIcons.Single().Uuid;

        await Assert.That(SetIcon(s, mail, customIcon: existing).Changed).IsTrue();
        PwDatabase keepass = Load(file, Key());
        KeePassSetsIcon(keepass, s, mail, Uuid(existing));
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));
        await Assert.That(Entry(s, mail).CustomIcon).IsEqualTo(existing);
        await Assert.That(Entry(s, mail).HistoryCount).IsEqualTo(before.HistoryCount + 1);

        // The same icon again changes nothing.
        await Assert.That(SetIcon(s, mail, customIcon: existing).Changed).IsFalse();

        // Removing it shows the standard icon again, which was kept.
        await Assert.That(SetIcon(s, mail, customIcon: "").Changed).IsTrue();
        KeePassSetsIcon(keepass, s, mail, PwUuid.Zero);
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));
        await Assert.That(Entry(s, mail).CustomIcon).IsNull();
        await Assert.That(Entry(s, mail).Icon).IsEqualTo(before.Icon);
        await Assert.That(SetIcon(s, mail, customIcon: "").Changed).IsFalse();
    }

    /// <summary>
    /// Choosing a standard icon in KeePass's dialog also removes the custom
    /// icon; Kedge sends both.
    /// </summary>
    [Test]
    public async Task ChoosingAStandardIconIsAnEditAsInKeePass()
    {
        byte[] file = Save(CreateRich(Key()));
        using Session s = Session.Open(file, KeyInput());
        string mail = Id(s, "Mail");
        string existing = s.Snapshot().CustomIcons.Single().Uuid;
        await Assert.That(SetIcon(s, mail, customIcon: existing).Changed).IsTrue();
        PwDatabase keepass = Load(file, Key());
        KeePassSetsIcon(keepass, s, mail, Uuid(existing));

        var choice = new EntryChangesDto { Icon = (int)PwIcon.Money, CustomIcon = "" };
        await Assert.That(s.Apply(new UpdateEntryCommand { Uuid = mail, Changes = choice }).Changed).IsTrue();
        KeePassSetsIcon(keepass, s, mail, PwUuid.Zero, PwIcon.Money);
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));
        await Assert.That(Entry(s, mail).Icon).IsEqualTo((int)PwIcon.Money);
        await Assert.That(s.Apply(new UpdateEntryCommand { Uuid = mail, Changes = choice }).Changed).IsFalse();

        // On a new entry, it replaces the group's icon (World), which the entry
        // gets otherwise (the app shows that in advance: KeePassIcon.newEntryIcon).
        string internet = s.Snapshot().Groups.Single(g => g.Name == "Internet").Uuid;
        CommandResultDto created = s.Apply(new AddEntryCommand { Group = internet, Changes = new() { Icon = (int)PwIcon.Apple } });
        await Assert.That(Entry(s, created.Created!).Icon).IsEqualTo((int)PwIcon.Apple);
        created = s.Apply(new AddEntryCommand { Group = internet });
        await Assert.That(Entry(s, created.Created!).Icon).IsEqualTo((int)PwIcon.World);
    }

    /// <summary>
    /// A new image is added with the edit that uses it, and an image that is
    /// already in the database, byte for byte, is used instead of a copy.
    /// </summary>
    [Test]
    public async Task ANewIconIsAddedOnceAndReusedByItsBytes()
    {
        byte[] file = Save(CreateRich(Key()));
        using Session s = Session.Open(file, KeyInput());
        string mail = Id(s, "Mail");

        await Assert.That(SetIcon(s, mail, png: NewPng).Changed).IsTrue();
        SnapshotDto snap = s.Snapshot();
        await Assert.That(snap.CustomIcons.Count).IsEqualTo(2);
        CustomIconDto added = snap.CustomIcons.Single(i => i.Png.SequenceEqual(NewPng));
        await Assert.That(Entry(s, mail).CustomIcon).IsEqualTo(added.Uuid);

        // Added with no name and no modification time, which would need KDBX 4.1.
        PwDatabase keepass = Load(file, Key());
        keepass.CustomIcons.Add(new PwCustomIcon(Uuid(added.Uuid), NewPng));
        KeePassSetsIcon(keepass, s, mail, Uuid(added.Uuid));
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));

        // The same image again, on the same entry: nothing changes.
        await Assert.That(SetIcon(s, mail, png: NewPng).Changed).IsFalse();
        // On another entry and on a new one: the icon that's there is used.
        string root = Id(s, "Root Entry");
        await Assert.That(SetIcon(s, root, png: (byte[])NewPng.Clone()).Changed).IsTrue();
        CommandResultDto created = s.Apply(new AddEntryCommand
        {
            Group = s.Snapshot().RootGroup,
            Changes = new() { CustomIconPng = NewPng },
        });
        snap = s.Snapshot();
        await Assert.That(snap.CustomIcons.Count).IsEqualTo(2);
        await Assert.That(Entry(s, root).CustomIcon).IsEqualTo(added.Uuid);
        await Assert.That(Entry(s, created.Created!).CustomIcon).IsEqualTo(added.Uuid);

        // Saved, KeePass reads the icon and the references.
        PwDatabase reopened = Load(s.Save(), Key());
        await Assert.That(reopened.GetCustomIconIndex(NewPng)).IsGreaterThanOrEqualTo(0);
        await Assert.That(FindEntry(reopened, root).CustomIconUuid).IsEqualTo(Uuid(added.Uuid));
    }

    [Test]
    public async Task ANewIconOnANewEntryIsAddedWithIt()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        CommandResultDto created = s.Apply(new AddEntryCommand
        {
            Group = s.Snapshot().RootGroup,
            Changes = new() { CustomIconPng = NewPng },
        });
        CustomIconDto added = s.Snapshot().CustomIcons.Single(i => i.Png.SequenceEqual(NewPng));
        await Assert.That(Entry(s, created.Created!).CustomIcon).IsEqualTo(added.Uuid);
    }

    /// <summary>A failed command adds no icon either.</summary>
    [Test]
    public async Task InvalidIconChangesChangeNothing()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        string mail = Id(s, "Mail");
        string before = Xml(s.Database);
        string existing = s.Snapshot().CustomIcons.Single().Uuid;

        async Task Fails(EngineStatus status, EntryChangesDto changes)
        {
            var ex = Assert.Throws<EngineException>(() => s.Apply(new UpdateEntryCommand { Uuid = mail, Changes = changes }));
            await Assert.That(ex.Status).IsEqualTo(status);
            ex = Assert.Throws<EngineException>(() => s.Apply(new AddEntryCommand { Group = s.Snapshot().RootGroup, Changes = changes }));
            await Assert.That(ex.Status).IsEqualTo(status);
            await Assert.That(Xml(s.Database)).IsEqualTo(before);
            await Assert.That(s.Snapshot().Database.Modified).IsFalse();
        }

        await Fails(EngineStatus.NotFound, new() { CustomIcon = new string('0', 31) + "1" });
        await Fails(EngineStatus.Argument, new() { CustomIcon = "not a uuid" });
        await Fails(EngineStatus.Command, new() { CustomIconPng = [1, 2, 3] });
        await Fails(EngineStatus.Command, new() { CustomIcon = existing, CustomIconPng = NewPng });
        await Fails(EngineStatus.Command, new() { CustomIconPng = NewPng, Fields = new() { [""] = new() { Value = "x" } } });
        await Fails(EngineStatus.Command, new() { Icon = (int)PwIcon.Count });
        await Fails(EngineStatus.Command, new() { Icon = -1, CustomIconPng = NewPng });
    }

    /// <summary>
    /// A group's custom icon reaches the snapshot as "customIcon". No command sets
    /// one, so KedgeKit's AbiContractTests can't produce it; it checks the key.
    /// </summary>
    [Test]
    public async Task AGroupsCustomIconIsInTheSnapshot()
    {
        PwDatabase pd = CreateRich(Key());
        PwUuid icon = pd.CustomIcons[0].Uuid;
        pd.RootGroup.Groups.GetAt(0).CustomIconUuid = icon;
        using Session s = Session.Open(Save(pd), KeyInput());

        string uuid = pd.RootGroup.Groups.GetAt(0).Uuid.ToHexString();
        await Assert.That(s.Snapshot().Groups.Single(g => g.Uuid == uuid).CustomIcon).IsEqualTo(icon.ToHexString());
        await Assert.That(System.Text.Encoding.UTF8.GetString(s.SnapshotJson())).Contains($"\"customIcon\":\"{icon.ToHexString()}\"");
    }
}
