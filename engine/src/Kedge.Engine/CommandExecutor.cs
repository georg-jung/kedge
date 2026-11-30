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

        if (c.Changes != null) ApplyChanges(pd, pe, c.Changes);
        pg.AddEntry(pe, true, true);
        return new CommandResultDto { Created = pe.Uuid.ToHexString(), Changed = true };
    }

    private static CommandResultDto UpdateEntry(PwDatabase pd, UpdateEntryCommand c)
    {
        PwEntry pe = Session.FindEntry(pd, c.Uuid);

        PwEntry edited = pe.CloneDeep();
        ApplyChanges(pd, edited, c.Changes);

        const PwCompareOptions cmp = PwCompareOptions.NullEmptyEquivStd | PwCompareOptions.IgnoreParentGroup
            | PwCompareOptions.IgnoreHistory | PwCompareOptions.IgnoreTimes;
        if (edited.EqualsEntry(pe, cmp, MemProtCmpMode.CustomOnly))
            return new CommandResultDto { Changed = false }; // no-op edit: no history entry, no touch

        // KeePass: back up the previous state into the history, modify, touch,
        // then enforce the history limits.
        pe.CreateBackup(null);
        ApplyChanges(pd, pe, c.Changes);
        pe.Touch(true, false);
        pe.MaintainBackups(pd);
        return new CommandResultDto { Changed = true };
    }

    private static void ApplyChanges(PwDatabase pd, PwEntry pe, EntryChangesDto ch)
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
        if (ch.Tags != null)
        {
            var tags = new List<string>(ch.Tags);
            StrUtil.NormalizeTags(tags);
            pe.Tags = tags;
        }
    }

    private static CommandResultDto DeleteEntry(PwDatabase pd, DeleteEntryCommand c)
    {
        PwEntry pe = Session.FindEntry(pd, c.Uuid);
        PwGroup pgParent = pe.ParentGroup
            ?? throw new EngineException(EngineStatus.Command, "Entry has no parent group.");
        PwGroup? pgRecycleBin = pd.RootGroup.FindGroup(pd.RecycleBinUuid, true);

        bool permanent = !pd.RecycleBinEnabled
                         || (pgRecycleBin != null && (pgParent == pgRecycleBin || pgParent.IsContainedIn(pgRecycleBin)));

        pgParent.Entries.Remove(pe);
        if (permanent)
        {
            pd.DeletedObjects.Add(new PwDeletedObject(pe.Uuid, DateTime.UtcNow));
        }
        else
        {
            pgRecycleBin = EnsureRecycleBin(pd, pgRecycleBin);
            pgRecycleBin.AddEntry(pe, true, true);
            pe.Touch(false);
        }
        return new CommandResultDto { Changed = true };
    }

    // ------------------------------------------------------------ groups

    private static CommandResultDto DeleteGroup(PwDatabase pd, DeleteGroupCommand c)
    {
        PwGroup pg = Session.FindGroup(pd, c.Uuid);
        PwGroup pgParent = pg.ParentGroup
            ?? throw new EngineException(EngineStatus.Command, "The root group cannot be deleted.");
        PwGroup? pgRecycleBin = pd.RootGroup.FindGroup(pd.RecycleBinUuid, true);

        bool permanent = !pd.RecycleBinEnabled
                         || (pgRecycleBin != null && (pg == pgRecycleBin || pg.IsContainedIn(pgRecycleBin)
                                                      || pgRecycleBin.IsContainedIn(pg)));

        pgParent.Groups.Remove(pg);
        if (permanent)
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
            pg.Touch(false);
        }
        return new CommandResultDto { Changed = true };
    }

    // ------------------------------------------------------------ helpers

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
