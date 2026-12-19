// SPDX-License-Identifier: GPL-2.0-or-later
using System.Drawing;
using System.Text;
using KeePassLib;
using KeePassLib.Collections;
using KeePassLib.Cryptography.Cipher;
using KeePassLib.Cryptography.KeyDerivation;
using KeePassLib.Keys;
using KeePassLib.Security;
using KeePassLib.Serialization;
using KeePassLib.Utility;

namespace Kedge.Engine.Tests;

/// <summary>
/// Builds databases with plain KeePassLib, playing the role of KeePass for
/// Windows. Small KDF parameters keep the tests fast.
/// </summary>
public static class TestDatabases
{
    public const string Password = "correct horse battery staple";

    public enum Kdf { Aes, Argon2d, Argon2id }

    public static CompositeKey Key(string? password = Password, byte[]? keyFile = null)
    {
        var k = new CompositeKey();
        if (password != null) k.AddUserKey(new KcpPassword(password));
        if (keyFile != null) k.AddUserKey(new KcpKeyFile(keyFile));
        return k;
    }

    public static KeyInput KeyInput(string? password = Password, byte[]? keyFile = null) => new()
    {
        HasPassword = password != null,
        Password = password != null ? Encoding.UTF8.GetBytes(password) : default,
        HasKeyFile = keyFile != null,
        KeyFile = keyFile,
    };

    public static KdfParameters KdfParameters(Kdf kdf) => kdf switch
    {
        Kdf.Aes => WithRounds(new AesKdf().GetDefaultParameters(), 1000),
        Kdf.Argon2d => SmallArgon2(new Argon2Kdf(Argon2Type.D)),
        Kdf.Argon2id => SmallArgon2(new Argon2Kdf(Argon2Type.ID)),
        _ => throw new ArgumentOutOfRangeException(nameof(kdf)),
    };

    private static KdfParameters WithRounds(KdfParameters p, ulong rounds)
    {
        p.SetUInt64(AesKdf.ParamRounds, rounds);
        return p;
    }

    private static KdfParameters SmallArgon2(Argon2Kdf kdf)
    {
        KdfParameters p = kdf.GetDefaultParameters();
        p.SetUInt64(Argon2Kdf.ParamMemory, 1024 * 1024);
        p.SetUInt64(Argon2Kdf.ParamIterations, 2);
        p.SetUInt32(Argon2Kdf.ParamParallelism, 2);
        return p;
    }

    /// <summary>A database that exercises most of the KDBX data model.</summary>
    public static PwDatabase CreateRich(CompositeKey key, Kdf kdf = Kdf.Argon2d, bool chaCha20 = false)
    {
        var pd = new PwDatabase();
        pd.New(new IOConnectionInfo(), key);
        pd.Name = "Rich";
        pd.Description = "Fixture with most KDBX features";
        pd.DefaultUserName = "alice";
        pd.Color = Color.FromArgb(255, 0xFF, 0x80, 0);
        pd.KdfParameters = KdfParameters(kdf);
        if (chaCha20) pd.DataCipherUuid = ChaCha20Engine.ChaCha20Uuid;
        pd.CustomData.Set("Plugin.Setting", "42");
        pd.PublicCustomData.SetString("Public.Setting", "visible");
        pd.RootGroup.Name = "Rich";

        var iconId = new PwUuid(true);
        pd.CustomIcons.Add(new PwCustomIcon(iconId, new byte[] { 0x89, 0x50, 0x4E, 0x47, 1, 2, 3 }));

        var internet = new PwGroup(true, true, "Internet", PwIcon.World) { Notes = "web accounts" };
        internet.Tags.Add("web");
        pd.RootGroup.AddGroup(internet, true);
        var nested = new PwGroup(true, true, "Nested", PwIcon.Folder);
        internet.AddGroup(nested, true);
        var email = new PwGroup(true, true, "eMail", PwIcon.EMail);
        pd.RootGroup.AddGroup(email, true);

        PwEntry e1 = Entry(pd, "Example", "alice", "s3cr3t-ä€😀", "https://example.com", "line1\nline2");
        e1.Strings.Set("API Key", new ProtectedString(true, "protected-custom"));
        e1.Strings.Set("Plain Custom", new ProtectedString(false, "plain-custom"));
        e1.Binaries.Set("note.txt", new ProtectedBinary(false, Encoding.UTF8.GetBytes("attachment content")));
        e1.Binaries.Set("secret.bin", new ProtectedBinary(true, new byte[] { 0, 1, 2, 3, 255 }));
        e1.CustomIconUuid = iconId;
        e1.Tags.Add("important");
        e1.Tags.Add("work");
        e1.ForegroundColor = Color.FromArgb(255, 10, 20, 30);
        e1.BackgroundColor = Color.FromArgb(255, 200, 210, 220);
        e1.OverrideUrl = "cmd://firefox %1";
        e1.Expires = true;
        e1.ExpiryTime = new DateTime(2030, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        e1.CustomData.Set("Entry.Plugin", "x");
        e1.AutoType.Add(new AutoTypeAssociation("Example - *", "{USERNAME}{TAB}{PASSWORD}{ENTER}"));
        e1.CreateBackup(pd);
        e1.Strings.Set(PwDefs.PasswordField, new ProtectedString(true, "newer-password"));
        internet.AddEntry(e1, true);

        PwEntry e2 = Entry(pd, "Nested Entry", "bob", "pw2", "", "");
        e2.QualityCheck = false; // KDBX 4.1 feature
        nested.AddEntry(e2, true);

        PwEntry e3 = Entry(pd, "Mail", "alice@example.com", "pw3", "imaps://mail.example.com", "");
        email.AddEntry(e3, true);

        PwEntry e4 = Entry(pd, "Root Entry", "", "", "", "");
        pd.RootGroup.AddEntry(e4, true);

        pd.DeletedObjects.Add(new PwDeletedObject(new PwUuid(true), new DateTime(2024, 5, 6, 7, 8, 9, DateTimeKind.Utc)));
        return pd;
    }

    public static PwEntry Entry(PwDatabase pd, string title, string user, string password, string url, string notes)
    {
        var pe = new PwEntry(true, true);
        pe.Strings.Set(PwDefs.TitleField, new ProtectedString(pd.MemoryProtection.ProtectTitle, title));
        pe.Strings.Set(PwDefs.UserNameField, new ProtectedString(pd.MemoryProtection.ProtectUserName, user));
        pe.Strings.Set(PwDefs.PasswordField, new ProtectedString(pd.MemoryProtection.ProtectPassword, password));
        pe.Strings.Set(PwDefs.UrlField, new ProtectedString(pd.MemoryProtection.ProtectUrl, url));
        pe.Strings.Set(PwDefs.NotesField, new ProtectedString(pd.MemoryProtection.ProtectNotes, notes));
        return pe;
    }

    public static byte[] Save(PwDatabase pd, uint forceVersion = 0)
    {
        using var ms = new MemoryStream();
        var kdbx = new KdbxFile(pd) { ForceVersion = forceVersion };
        kdbx.Save(ms, null, KdbxFormat.Default, null);
        return ms.ToArray();
    }

    public static PwDatabase Load(byte[] data, CompositeKey key)
    {
        var pd = new PwDatabase();
        pd.Open(new MemoryStream(data), key, null);
        return pd;
    }

    /// <summary>
    /// The decrypted inner XML of a database, as KeePassLib serializes it.
    /// Used as the oracle for "no data lost": two databases are equal when
    /// their XML is equal.
    /// </summary>
    public static string Xml(PwDatabase pd)
    {
        using var ms = new MemoryStream();
        new KdbxFile(pd).Save(ms, null, KdbxFormat.PlainXml, null);
        return Encoding.UTF8.GetString(ms.ToArray());
    }

    /// <summary>
    /// What the XML does not contain because it is in the outer header: cipher, compression,
    /// KDF parameters and public custom data. Without the KDF's salt, which changes on each save.
    /// </summary>
    public static string HeaderSettings(PwDatabase pd)
    {
        var kdf = new VariantDictionary();
        pd.KdfParameters.CopyTo(kdf);
        kdf.Remove(Argon2Kdf.ParamSalt);
        kdf.Remove(AesKdf.ParamSeed);
        return string.Join('\n',
            "Cipher " + pd.DataCipherUuid.ToHexString(),
            "Compression " + pd.Compression,
            "KDF " + Convert.ToHexString(VariantDictionary.Serialize(kdf)),
            "PublicCustomData " + Convert.ToHexString(VariantDictionary.Serialize(pd.PublicCustomData)));
    }

    public static PwEntry FindEntry(PwDatabase pd, string uuid)
        => pd.RootGroup.FindEntry(new PwUuid(MemUtil.HexStringToByteArray(uuid)), true);

    /// <summary>
    /// Touch reads the clock: gives an entry that KeePassLib edited the times
    /// of the same entry in Kedge's session, so that the rest can be compared.
    /// </summary>
    public static void TakeTouchTimes(PwEntry keepass, Session s)
    {
        PwEntry kedge = s.Database.RootGroup.FindEntry(keepass.Uuid, true);
        keepass.LastModificationTime = kedge.LastModificationTime;
        keepass.LastAccessTime = kedge.LastAccessTime;
    }

    /// <summary>KDBX version field from the outer header (e.g. 0x00040001).</summary>
    public static uint FileVersion(byte[] kdbx) => BitConverter.ToUInt32(kdbx, 8);

    /// <summary>
    /// KDBX 3.1 has no SettingsChanged field: KeePassLib stamps "now" when loading such a file,
    /// so two loads differ when a second ticks between them. Blank it for those files only.
    /// </summary>
    public static string StripSettingsChanged(string xml)
        => System.Text.RegularExpressions.Regex.Replace(xml, "<SettingsChanged>[^<]*</SettingsChanged>", "<SettingsChanged/>");
}
