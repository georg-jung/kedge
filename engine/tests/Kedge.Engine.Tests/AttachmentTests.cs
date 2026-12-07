// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using KeePassLib;
using KeePassLib.Security;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>Adding, replacing, removing and reading attachments, as KeePass does.</summary>
public class AttachmentTests
{
    private static readonly byte[] NewBytes = { 9, 8, 7, 0, 255 };
    private static readonly byte[] NoteBytes = Encoding.UTF8.GetBytes("edited content");

    private static string ExampleId(Session s)
        => s.Snapshot().Entries.Single(e => e.Fields.Any(f => f.Key == "Title" && f.Value == "Example")).Uuid;

    private static UpdateEntryCommand Edit(string uuid) => new()
    {
        Uuid = uuid,
        Changes = new()
        {
            Attachments = new() { ["new.bin"] = NewBytes, ["note.txt"] = NoteBytes },
            RemoveAttachments = new() { "secret.bin" },
        },
    };

    /// <summary>One edit: a backup into the history, the changes, a touch.</summary>
    [Test]
    public async Task AddReplaceAndRemoveMatchKeePass()
    {
        byte[] file = Save(CreateRich(Key()));
        using Session s = Session.Open(file, KeyInput());
        string uuid = ExampleId(s);
        await Assert.That(s.Apply(Edit(uuid)).Changed).IsTrue();

        PwDatabase keepass = Load(file, Key());
        PwEntry pe = keepass.RootGroup.FindEntry(new PwUuid(KeePassLib.Utility.MemUtil.HexStringToByteArray(uuid)), true);
        pe.CreateBackup(null);
        pe.Binaries.Set("new.bin", new ProtectedBinary(false, NewBytes));
        pe.Binaries.Set("note.txt", new ProtectedBinary(false, NoteBytes));
        pe.Binaries.Remove("secret.bin");
        pe.Touch(true, false);
        pe.MaintainBackups(keepass);
        // Touch reads the clock; take Kedge's times so the rest can be compared.
        PwEntry kedge = s.Database.RootGroup.FindEntry(pe.Uuid, true);
        pe.LastModificationTime = kedge.LastModificationTime;
        pe.LastAccessTime = kedge.LastAccessTime;
        await Assert.That(Xml(s.Database)).IsEqualTo(Xml(keepass));

        EntryDto e = s.Snapshot().Entries.Single(x => x.Uuid == uuid);
        await Assert.That(e.Attachments.Select(a => a.Name)).IsEquivalentTo(new[] { "new.bin", "note.txt" }, StringComparer.Ordinal);
    }

    [Test]
    public async Task AttachmentsAreReadFromTheEntryAndItsHistory()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        string uuid = ExampleId(s);
        s.Apply(Edit(uuid));
        int previous = s.History(uuid).Count - 1;

        await Assert.That(s.GetAttachment(uuid, "new.bin").SequenceEqual(NewBytes)).IsTrue();
        await Assert.That(s.GetAttachment(uuid, "note.txt").SequenceEqual(NoteBytes)).IsTrue();
        await Assert.That(s.GetAttachment(uuid, "secret.bin", previous).SequenceEqual(new byte[] { 0, 1, 2, 3, 255 })).IsTrue();
        await Assert.That(Encoding.UTF8.GetString(s.GetAttachment(uuid, "note.txt", previous))).IsEqualTo("attachment content");
        await Assert.That(Assert.Throws<EngineException>(() => s.GetAttachment(uuid, "secret.bin")).Status).IsEqualTo(EngineStatus.NotFound);
    }

    [Test]
    public async Task AddingTheSameContentAgainIsANoOp()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        string uuid = ExampleId(s);
        CommandResultDto r = s.Apply(new UpdateEntryCommand
        {
            Uuid = uuid,
            Changes = new() { Attachments = new() { ["note.txt"] = Encoding.UTF8.GetBytes("attachment content") } },
        });
        await Assert.That(r.Changed).IsFalse();
        await Assert.That(s.Snapshot().Database.Modified).IsFalse();
    }

    [Test]
    public async Task AnEmptyNameFailsAndChangesNothing()
    {
        using Session s = Session.Open(Save(CreateRich(Key())), KeyInput());
        string uuid = ExampleId(s);
        string before = Xml(s.Database);
        var ex = Assert.Throws<EngineException>(() => s.Apply(new UpdateEntryCommand
        {
            Uuid = uuid,
            Changes = new() { Attachments = new() { [""] = NewBytes } },
        }));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Command);
        await Assert.That(Xml(s.Database)).IsEqualTo(before);
    }
}
