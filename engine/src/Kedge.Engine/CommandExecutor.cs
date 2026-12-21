// SPDX-License-Identifier: GPL-2.0-or-later
//
// Mutations with KeePass semantics. The rules (history backups, touching,
// recycle bin, deleted objects) mirror what KeePass for Windows does in its
// entry dialog and main window, so that files edited by Kedge look like files
// edited by KeePass, and synchronize the same way.
using System;
using System.Collections.Generic;
using KeePassLib;
using KeePassLib.Security;
using KeePassLib.Utility;

namespace Kedge.Engine;

internal static class CommandExecutor
{
    private const string RecycleBinName = "Recycle Bin";

    /// <summary>
    /// Executes one command. A failed command changes nothing: every command
    /// validates (and throws) before its first mutation.
    /// </summary>
    public static CommandResultDto Apply(PwDatabase pd, CommandDto command)
    {
        CommandResultDto result = command switch
        {
            AddEntryCommand c => AddEntry(pd, c),
            UpdateEntryCommand c => UpdateEntry(pd, c),
            DeleteEntryCommand c => DeleteEntry(pd, c),
            DeleteGroupCommand c => DeleteGroup(pd, c),
            MoveEntryCommand c => MoveEntry(pd, c),
            AddGroupCommand c => AddGroup(pd, c),
            RenameGroupCommand c => RenameGroup(pd, c),
            MoveGroupCommand c => MoveGroup(pd, c),
            RestoreEntryCommand c => RestoreEntry(pd, c),
            _ => throw new EngineException(EngineStatus.Command, "Unknown command."),
        };
        if (result.Changed) pd.Modified = true;
        return result;
    }

    // ------------------------------------------------------------ entries

    private static CommandResultDto AddEntry(PwDatabase pd, AddEntryCommand c)
    {
        PwGroup pg = Session.FindGroup(pd, c.Group);

        // As KeePass's "Add Entry": default user name, group icon unless it's a folder.
        var pe = new PwEntry(true, true);
        pe.Strings.Set(PwDefs.UserNameField,
            new ProtectedString(pd.MemoryProtection.ProtectUserName, pd.DefaultUserName));
        if (pg.IconId != PwIcon.Folder && pg.IconId != PwIcon.FolderOpen && pg.IconId != PwIcon.FolderPackage)
            pe.IconId = pg.IconId;

        if (c.Changes != null)
        {
            CustomIconChange? icon = ResolveCustomIcon(pd, c.Changes);
            ApplyChanges(pd, pe, c.Changes, icon);
            icon?.AddToDatabase(pd);
        }
        pg.AddEntry(pe, true, true);
        return new CommandResultDto { Created = pe.Uuid.ToHexString(), Changed = true };
    }

    private static CommandResultDto UpdateEntry(PwDatabase pd, UpdateEntryCommand c)
    {
        PwEntry pe = Session.FindEntry(pd, c.Uuid);

        CustomIconChange? icon = ResolveCustomIcon(pd, c.Changes);
        PwEntry edited = pe.CloneDeep();
        ApplyChanges(pd, edited, c.Changes, icon);

        const PwCompareOptions cmp = PwCompareOptions.NullEmptyEquivStd | PwCompareOptions.IgnoreParentGroup
            | PwCompareOptions.IgnoreHistory | PwCompareOptions.IgnoreTimes;
        if (edited.EqualsEntry(pe, cmp, MemProtCmpMode.CustomOnly))
            return new CommandResultDto { Changed = false }; // no-op edit: no history entry, no touch

        // KeePass: back up the previous state into the history, modify, touch,
        // then enforce the history limits.
        pe.CreateBackup(null);
        ApplyChanges(pd, pe, c.Changes, icon);
        icon?.AddToDatabase(pd);
        pe.Touch(true, false);
        pe.MaintainBackups(pd);
        return new CommandResultDto { Changed = true };
    }

    private static CommandResultDto RestoreEntry(PwDatabase pd, RestoreEntryCommand c)
    {
        PwEntry pe = Session.FindEntry(pd, c.Uuid);
        if (c.Version < 0 || c.Version >= pe.History.UCount)
            throw new EngineException(EngineStatus.NotFound, $"Version {c.Version} not found.");

        // As KeePass's Restore in the entry dialog: the current state goes
        // into the history, the version's data comes back, and the entry is
        // touched.
        pe.RestoreFromBackup((uint)c.Version, pd);
        pe.Touch(true, false);
        return new CommandResultDto { Changed = true };
    }

    /// <summary>
    /// The custom icon an edit sets, worked out before anything changes. A
    /// new icon goes into the database only with the edit that uses it.
    /// </summary>
    private sealed record CustomIconChange(PwUuid Uuid, PwCustomIcon? New)
    {
        public void AddToDatabase(PwDatabase pd)
        {
            if (New != null) pd.CustomIcons.Add(New);
        }
    }

    private static ReadOnlySpan<byte> PngSignature => [0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A];

    private static CustomIconChange? ResolveCustomIcon(PwDatabase pd, EntryChangesDto ch)
    {
        if (ch.CustomIcon != null && ch.CustomIconPng != null)
            throw new EngineException(EngineStatus.Command, "Set either a custom icon or a new one, not both.");
        if (ch.CustomIcon == "") return new CustomIconChange(PwUuid.Zero, null);
        if (ch.CustomIcon != null)
        {
            PwUuid pu = Session.ParseUuid(ch.CustomIcon);
            if (pd.GetCustomIconIndex(pu) < 0)
                throw new EngineException(EngineStatus.NotFound, $"Custom icon {ch.CustomIcon} not found.");
            return new CustomIconChange(pu, null);
        }
        if (ch.CustomIconPng is byte[] png)
        {
            if (!png.AsSpan().StartsWith(PngSignature))
                throw new EngineException(EngineStatus.Command, "A custom icon must be a PNG image.");
            // An icon with the same bytes is reused (KeePassLib's GetCustomIconIndex).
            int existing = pd.GetCustomIconIndex(png);
            if (existing >= 0) return new CustomIconChange(pd.CustomIcons[existing].Uuid, null);
            var icon = new PwCustomIcon(new PwUuid(true), png);
            return new CustomIconChange(icon.Uuid, icon);
        }
        return null;
    }

    private static void ApplyChanges(PwDatabase pd, PwEntry pe, EntryChangesDto ch, CustomIconChange? icon)
    {
        if (ch.Fields != null)
        {
            foreach (KeyValuePair<string, FieldValueDto> kv in ch.Fields)
            {
                if (string.IsNullOrEmpty(kv.Key))
                    throw new EngineException(EngineStatus.Command, "Field names must not be empty.");
                ProtectedString? existing = pe.Strings.Get(kv.Key);
                bool protect = kv.Value.Protected
                               ?? existing?.IsProtected
                               ?? pd.MemoryProtection.GetProtection(kv.Key);
                pe.Strings.Set(kv.Key, new ProtectedString(protect, kv.Value.Value));
            }
        }
        if (ch.RemoveFields != null)
        {
            foreach (string key in ch.RemoveFields)
            {
                if (PwDefs.IsStandardField(key))
                    throw new EngineException(EngineStatus.Command, $"Standard field '{key}' cannot be removed.");
                pe.Strings.Remove(key);
            }
        }
        if (ch.Attachments != null)
        {
            foreach (KeyValuePair<string, byte[]> kv in ch.Attachments)
            {
                if (string.IsNullOrEmpty(kv.Key))
                    throw new EngineException(EngineStatus.Command, "Attachment names must not be empty.");
                // As KeePass's attachment import: not protected in memory.
                pe.Binaries.Set(kv.Key, new ProtectedBinary(false, kv.Value));
            }
        }
        if (ch.RemoveAttachments != null)
        {
            foreach (string name in ch.RemoveAttachments) pe.Binaries.Remove(name);
        }
        if (ch.Expires is bool expires) pe.Expires = expires;
        if (ch.Expiry is DateTime expiry) pe.ExpiryTime = expiry;
        if (ch.Tags != null)
        {
            var tags = new List<string>(ch.Tags);
            StrUtil.NormalizeTags(tags);
            pe.Tags = tags;
        }
        if (ch.Icon is int id)
        {
            if (id < 0 || id >= (int)PwIcon.Count)
                throw new EngineException(EngineStatus.Command, $"There's no standard icon {id}.");
            pe.IconId = (PwIcon)id;
        }
        // The standard icon stays: it shows again when the custom icon is removed.
        if (icon != null) pe.CustomIconUuid = icon.Uuid;
    }

    private static CommandResultDto DeleteEntry(PwDatabase pd, DeleteEntryCommand c)
    {
        PwEntry pe = Session.FindEntry(pd, c.Uuid);
        PwGroup pgParent = pe.ParentGroup
            ?? throw new EngineException(EngineStatus.Command, "Entry has no parent group.");
        PwGroup? pgRecycleBin = pd.RootGroup.FindGroup(pd.RecycleBinUuid, true);

        bool onlyPermanent = !pd.RecycleBinEnabled
                             || (pgRecycleBin != null && (pgParent == pgRecycleBin || pgParent.IsContainedIn(pgRecycleBin)));
        if (onlyPermanent && !c.Permanently) return new CommandResultDto { Changed = false };

        pgParent.Entries.Remove(pe);
        if (c.Permanently)
        {
            pd.DeletedObjects.Add(new PwDeletedObject(pe.Uuid, DateTime.UtcNow));
        }
        else
        {
            pgRecycleBin = EnsureRecycleBin(pd, pgRecycleBin);
            pgRecycleBin.AddEntry(pe, true, true);
            pe.PreviousParentGroup = pgParent.Uuid;
            pe.Touch(false);
        }
        return new CommandResultDto { Changed = true };
    }

    /// <summary>
    /// As KeePass's drag and drop: the entry keeps its times except
    /// LocationChanged, which synchronization uses to carry the move, and
    /// remembers the group it was in (KeePass's "Move to Previous Group").
    /// Moving out of the recycle bin restores the entry.
    /// </summary>
    private static CommandResultDto MoveEntry(PwDatabase pd, MoveEntryCommand c)
    {
        PwEntry pe = Session.FindEntry(pd, c.Uuid);
        PwGroup pgTarget = Session.FindGroup(pd, c.Group);
        PwGroup pgParent = pe.ParentGroup
            ?? throw new EngineException(EngineStatus.Command, "Entry has no parent group.");
        if (pgParent == pgTarget) return new CommandResultDto { Changed = false };

        pgParent.Entries.Remove(pe);
        pgTarget.AddEntry(pe, true, true);
        pe.PreviousParentGroup = pgParent.Uuid;
        return new CommandResultDto { Changed = true };
    }

    // ------------------------------------------------------------ groups

    /// <summary>As KeePass's "Add Group": a folder icon, a new UUID, now as every time.</summary>
    private static CommandResultDto AddGroup(PwDatabase pd, AddGroupCommand c)
    {
        PwGroup pgParent = Session.FindGroup(pd, c.Parent);
        var pg = new PwGroup(true, true, c.Name, PwIcon.Folder);
        CheckDepth(pgParent, pg);
        pgParent.AddGroup(pg, true, true);
        return new CommandResultDto { Created = pg.Uuid.ToHexString(), Changed = true };
    }

    /// <summary>
    /// As KeePass's group dialog: groups keep no history, so a rename only
    /// touches the group. Renaming to the same name changes nothing.
    /// </summary>
    private static CommandResultDto RenameGroup(PwDatabase pd, RenameGroupCommand c)
    {
        PwGroup pg = Session.FindGroup(pd, c.Uuid);
        if (pg.Name == c.Name) return new CommandResultDto { Changed = false };
        pg.Name = c.Name;
        pg.Touch(true, false);
        return new CommandResultDto { Changed = true };
    }

    /// <summary>
    /// As KeePass's drag and drop: the group moves with everything in it and
    /// only its LocationChanged and previous group are updated. A group can't move into itself or
    /// below itself, and the root group can't move.
    /// </summary>
    private static CommandResultDto MoveGroup(PwDatabase pd, MoveGroupCommand c)
    {
        PwGroup pg = Session.FindGroup(pd, c.Uuid);
        PwGroup pgTarget = Session.FindGroup(pd, c.Parent);
        PwGroup pgParent = pg.ParentGroup
            ?? throw new EngineException(EngineStatus.Command, "The root group cannot be moved.");
        if (pgTarget == pg || pgTarget.IsContainedIn(pg))
            throw new EngineException(EngineStatus.Command, "A group cannot be moved into itself or one of its subgroups.");
        if (pgParent == pgTarget) return new CommandResultDto { Changed = false };
        CheckDepth(pgTarget, pg);

        pgParent.Groups.Remove(pg);
        pgTarget.AddGroup(pg, true, true);
        pg.PreviousParentGroup = pgParent.Uuid;
        return new CommandResultDto { Changed = true };
    }

    private static CommandResultDto DeleteGroup(PwDatabase pd, DeleteGroupCommand c)
    {
        PwGroup pg = Session.FindGroup(pd, c.Uuid);
        PwGroup pgParent = pg.ParentGroup
            ?? throw new EngineException(EngineStatus.Command, "The root group cannot be deleted.");
        PwGroup? pgRecycleBin = pd.RootGroup.FindGroup(pd.RecycleBinUuid, true);

        bool onlyPermanent = !pd.RecycleBinEnabled
                             || (pgRecycleBin != null && (pg == pgRecycleBin || pg.IsContainedIn(pgRecycleBin)
                                                          || pgRecycleBin.IsContainedIn(pg)));
        if (onlyPermanent && !c.Permanently) return new CommandResultDto { Changed = false };
        if (!c.Permanently && pgRecycleBin != null && pgRecycleBin != pd.RootGroup) CheckDepth(pgRecycleBin, pg);
        else if (!c.Permanently)
        {
            // A new recycle bin goes at the top level: check against a stand-in
            // that holds the group, without taking it from its parent.
            var pgNewBin = new PwGroup(true, false);
            pgNewBin.Groups.Add(pg);
            CheckDepth(pd.RootGroup, pgNewBin);
        }

        pgParent.Groups.Remove(pg);
        if (c.Permanently)
        {
            if (pgRecycleBin != null && (pg == pgRecycleBin || pgRecycleBin.IsContainedIn(pg)))
            {
                pd.RecycleBinUuid = PwUuid.Zero;
                pd.RecycleBinChanged = DateTime.UtcNow;
            }
            pg.DeleteAllObjects(pd);
            pd.DeletedObjects.Add(new PwDeletedObject(pg.Uuid, DateTime.UtcNow));
        }
        else
        {
            pgRecycleBin = EnsureRecycleBin(pd, pgRecycleBin);
            pgRecycleBin.AddGroup(pg, true, true);
            pg.PreviousParentGroup = pgParent.Uuid;
            pg.Touch(false);
        }
        return new CommandResultDto { Changed = true };
    }

    // ------------------------------------------------------------ helpers

    /// <summary>
    /// KeePassLib's nesting limit, checked before the first mutation: its
    /// AddGroup checks only after we have detached the group from its parent.
    /// </summary>
    private static void CheckDepth(PwGroup pgTarget, PwGroup pg)
    {
        if (!pgTarget.CanAddGroup(pg))
            throw new EngineException(EngineStatus.Command, "Groups can't be nested that deeply.");
    }

    private static PwGroup EnsureRecycleBin(PwDatabase pd, PwGroup? pgRecycleBin)
    {
        if (pgRecycleBin == pd.RootGroup) pgRecycleBin = null;
        if (pgRecycleBin != null) return pgRecycleBin;

        // As KeePass: hidden from search and auto-type, collapsed.
        pgRecycleBin = new PwGroup(true, true, RecycleBinName, PwIcon.TrashBin)
        {
            EnableAutoType = false,
            EnableSearching = false,
            IsExpanded = false,
        };
        pd.RootGroup.AddGroup(pgRecycleBin, true);
        pd.RecycleBinUuid = pgRecycleBin.Uuid;
        pd.RecycleBinChanged = DateTime.UtcNow;
        return pgRecycleBin;
    }
}
