// SPDX-License-Identifier: GPL-2.0-or-later
using System;
using System.Collections.Generic;
using KeePassLib;
using KeePassLib.Collections;
using KeePassLib.Cryptography.KeyDerivation;
using KeePassLib.Interfaces;
using KeePassLib.Security;

namespace Kedge.Engine;

internal static class SnapshotBuilder
{
    private static readonly string[] StandardFields =
    {
        PwDefs.TitleField, PwDefs.UserNameField, PwDefs.PasswordField, PwDefs.UrlField, PwDefs.NotesField,
    };

    private static readonly PwUuid AesKdfUuid = new AesKdf().Uuid;
    private static readonly PwUuid Argon2dUuid = new Argon2Kdf(Argon2Type.D).Uuid;
    private static readonly PwUuid Argon2idUuid = new Argon2Kdf(Argon2Type.ID).Uuid;

    public static SnapshotDto Build(PwDatabase pd)
    {
        var groups = new List<GroupDto>();
        var entries = new List<EntryDto>();
        AddGroup(pd.RootGroup, groups, entries);

        var icons = new List<CustomIconDto>(pd.CustomIcons.Count);
        foreach (PwCustomIcon ci in pd.CustomIcons)
            icons.Add(new CustomIconDto { Uuid = ci.Uuid.ToHexString(), Name = ci.Name ?? "", Png = ci.ImageDataPng });

        return new SnapshotDto
        {
            Database = new DatabaseInfoDto
            {
                Name = pd.Name,
                Description = pd.Description,
                DefaultUserName = pd.DefaultUserName,
                Modified = pd.Modified,
                RecycleBinEnabled = pd.RecycleBinEnabled,
                RecycleBinGroup = UuidOrNull(pd.RecycleBinUuid),
                Cipher = Session.CipherName(pd.DataCipherUuid),
                Kdf = Kdf(pd.KdfParameters),
            },
            RootGroup = pd.RootGroup.Uuid.ToHexString(),
            Groups = groups,
            Entries = entries,
            CustomIcons = icons,
        };
    }

    private static void AddGroup(PwGroup pg, List<GroupDto> groups, List<EntryDto> entries)
    {
        string uuid = pg.Uuid.ToHexString();
        var dto = new GroupDto
        {
            Uuid = uuid,
            Parent = pg.ParentGroup?.Uuid.ToHexString(),
            Name = pg.Name,
            Icon = (int)pg.IconId,
            CustomIcon = UuidOrNull(pg.CustomIconUuid),
            IsExpanded = pg.IsExpanded,
            Groups = new List<string>((int)pg.Groups.UCount),
            Entries = new List<string>((int)pg.Entries.UCount),
        };
        groups.Add(dto);

        foreach (PwEntry pe in pg.Entries)
        {
            dto.Entries.Add(pe.Uuid.ToHexString());
            entries.Add(Entry(pe, uuid));
        }
        foreach (PwGroup child in pg.Groups)
        {
            dto.Groups.Add(child.Uuid.ToHexString());
            AddGroup(child, groups, entries);
        }
    }

    internal static EntryDto Entry(PwEntry pe, string groupUuid)
    {
        var fields = new List<FieldDto>(pe.Strings.UCount > 0 ? (int)pe.Strings.UCount : 5);
        foreach (string key in StandardFields)
        {
            ProtectedString ps = pe.Strings.GetSafe(key);
            fields.Add(Field(key, ps));
        }
        var custom = new List<string>();
        foreach (KeyValuePair<string, ProtectedString> kv in pe.Strings)
            if (!PwDefs.IsStandardField(kv.Key)) custom.Add(kv.Key);
        custom.Sort(StringComparer.Ordinal);
        foreach (string key in custom) fields.Add(Field(key, pe.Strings.Get(key)));

        var attachments = new List<AttachmentDto>((int)pe.Binaries.UCount);
        foreach (KeyValuePair<string, ProtectedBinary> kv in pe.Binaries)
            attachments.Add(new AttachmentDto { Name = kv.Key, Size = kv.Value.Length });

        return new EntryDto
        {
            Uuid = pe.Uuid.ToHexString(),
            Group = groupUuid,
            Icon = (int)pe.IconId,
            CustomIcon = UuidOrNull(pe.CustomIconUuid),
            Tags = new List<string>(pe.Tags),
            Times = Times(pe),
            Fields = fields,
            Attachments = attachments,
            HistoryCount = (int)pe.History.UCount,
        };
    }

    private static FieldDto Field(string key, ProtectedString ps)
    {
        // Length is in UTF-16 code units for unprotected values; for protected
        // values compute it without creating a managed string. A password is
        // always withheld, also in a database whose memory protection for it is
        // off (KeePassLib then loads it unprotected). An empty or missing one
        // isn't: there's nothing to fetch (GetField finds no missing field).
        if (ps.IsProtected || (key == PwDefs.PasswordField && !ps.IsEmpty))
        {
            byte[] utf8 = ps.ReadUtf8();
            int len;
            try { len = System.Text.Encoding.UTF8.GetCharCount(utf8); }
            finally { Array.Clear(utf8); }
            return new FieldDto { Key = key, Protected = true, Value = null, Length = len };
        }
        string v = ps.ReadString();
        return new FieldDto { Key = key, Protected = false, Value = v, Length = v.Length };
    }

    private static TimesDto Times(ITimeLogger t) => new()
    {
        Created = t.CreationTime,
        Modified = t.LastModificationTime,
        Expires = t.Expires,
        Expiry = t.ExpiryTime,
    };

    private static KdfDto Kdf(KdfParameters p)
    {
        if (p.KdfUuid.Equals(AesKdfUuid))
            return new KdfDto { Kind = "aes", Rounds = p.GetUInt64(AesKdf.ParamRounds, 0) };

        bool d = p.KdfUuid.Equals(Argon2dUuid);
        bool id = p.KdfUuid.Equals(Argon2idUuid);
        if (d || id)
            return new KdfDto
            {
                Kind = d ? "argon2d" : "argon2id",
                Iterations = p.GetUInt64(Argon2Kdf.ParamIterations, 0),
                Memory = p.GetUInt64(Argon2Kdf.ParamMemory, 0),
                Parallelism = p.GetUInt32(Argon2Kdf.ParamParallelism, 0),
            };

        return new KdfDto { Kind = p.KdfUuid.ToHexString() };
    }

    private static string? UuidOrNull(PwUuid pu) => pu.Equals(PwUuid.Zero) ? null : pu.ToHexString();

}
