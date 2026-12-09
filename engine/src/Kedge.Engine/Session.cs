// SPDX-License-Identifier: GPL-2.0-or-later
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Xml;
using KeePassLib;
using KeePassLib.Cryptography.Cipher;
using KeePassLib.Cryptography.KeyDerivation;
using KeePassLib.Keys;
using KeePassLib.Security;
using KeePassLib.Serialization;
using KeePassLib.Utility;

namespace Kedge.Engine;

/// <summary>Composite key components as raw bytes (see kedge_key).</summary>
public readonly ref struct KeyInput
{
    public ReadOnlySpan<byte> Password { get; init; }
    public bool HasPassword { get; init; }
    /// <summary>Key file contents; empty means "no key file".</summary>
    public ReadOnlySpan<byte> KeyFile { get; init; }
    public bool HasKeyFile { get; init; }

    public CompositeKey ToCompositeKey()
    {
        if (!HasPassword && !HasKeyFile)
            throw new EngineException(EngineStatus.Argument, "The composite key has no components.");

        var key = new CompositeKey();
        if (HasPassword)
        {
            byte[] pw = Password.ToArray();
            try { key.AddUserKey(new KcpPassword(pw)); }
            finally { Array.Clear(pw); }
        }
        if (HasKeyFile)
        {
            byte[] kf = KeyFile.ToArray();
            try { key.AddUserKey(new KcpKeyFile(kf)); }
            catch (Exception ex) when (ex is InvalidDataException or FormatException or NotSupportedException or XmlException)
            {
                throw new EngineException(EngineStatus.Key, "The key file is invalid or unsupported: " + ex.Message, ex);
            }
            finally { Array.Clear(kf); }
        }
        return key;
    }
}

/// <summary>
/// One open database. All public members are thread-safe; calls are
/// serialized because KeePassLib is not thread-safe.
/// </summary>
public sealed class Session : IDisposable
{
    private readonly object _sync = new();
    private PwDatabase? _db;

    private Session(PwDatabase db) { _db = db; }

    static Session() => WarmUp();

    /// <summary>
    /// KeePassLib initializes some process-wide pools lazily without locking
    /// (e.g. KdfPool.EnsureInitialized), which races when databases are first
    /// used from several threads at once. Force that initialization up front.
    /// </summary>
    public static void WarmUp()
    {
        _ = KdfPool.Engines.Count();
        _ = CipherPool.GlobalPool;
    }

    internal PwDatabase Database => _db ?? throw new ObjectDisposedException(nameof(Session));

    // ------------------------------------------------------------ lifecycle

    public static Session Open(ReadOnlySpan<byte> data, in KeyInput key)
    {
        PwDatabase pd = Load(data, key.ToCompositeKey());
        // As KeePass for Windows does on open: repair duplicate UUIDs and mark modified.
        if (pd.HasDuplicateUuids())
        {
            pd.FixDuplicateUuids();
            pd.Modified = true;
        }
        return new Session(pd);
    }

    public static Session Create(in KeyInput key, CreateOptionsDto? options)
    {
        var pd = new PwDatabase();
        pd.New(new IOConnectionInfo(), key.ToCompositeKey());

        string name = options?.Name ?? "Database";
        pd.Name = name;
        pd.RootGroup.Name = name;
        pd.KdfParameters = CreateKdfParameters(options);
        return new Session(pd);
    }

    public void Dispose()
    {
        lock (_sync)
        {
            _db?.Close();
            _db = null;
        }
    }

    // ------------------------------------------------------------ read

    public SnapshotDto Snapshot()
    {
        lock (_sync) return SnapshotBuilder.Build(Database);
    }

    public byte[] SnapshotJson()
    {
        SnapshotDto s = Snapshot();
        return JsonSerializer.SerializeToUtf8Bytes(s, EngineJson.Default.SnapshotDto);
    }

    /// <summary>
    /// UTF-8 value of a string field of an entry, or of one of its history
    /// versions (an index into <see cref="History"/>; -1 is the entry itself).
    /// The caller owns (and should zero) the array.
    /// </summary>
    public byte[] GetField(string entryUuid, string field, int version = -1)
    {
        lock (_sync)
        {
            PwEntry pe = FindVersion(FindEntry(Database, entryUuid), version);
            ProtectedString? ps = pe.Strings.Get(field);
            if (ps == null) throw new EngineException(EngineStatus.NotFound, $"Field '{field}' not found.");
            return ps.ReadUtf8();
        }
    }

    /// <summary>
    /// Contents of an attachment of an entry or of one of its history versions.
    /// The caller owns (and should zero) the array.
    /// </summary>
    public byte[] GetAttachment(string entryUuid, string name, int version = -1)
    {
        lock (_sync)
        {
            PwEntry pe = FindVersion(FindEntry(Database, entryUuid), version);
            ProtectedBinary? pb = pe.Binaries.Get(name);
            if (pb == null) throw new EngineException(EngineStatus.NotFound, $"Attachment '{name}' not found.");
            return pb.ReadData();
        }
    }

    /// <summary>An entry's history versions, oldest first, without protected values.</summary>
    public List<EntryDto> History(string entryUuid)
    {
        lock (_sync)
        {
            PwEntry pe = FindEntry(Database, entryUuid);
            string group = pe.ParentGroup?.Uuid.ToHexString() ?? "";
            var versions = new List<EntryDto>((int)pe.History.UCount);
            foreach (PwEntry version in pe.History) versions.Add(SnapshotBuilder.Entry(version, group));
            return versions;
        }
    }

    public byte[] HistoryJson(string entryUuid)
        => JsonSerializer.SerializeToUtf8Bytes(History(entryUuid), EngineJson.Default.ListEntryDto);

    // ------------------------------------------------------------ write

    public CommandResultDto Apply(CommandDto command)
    {
        lock (_sync) return CommandExecutor.Apply(Database, command);
    }

    public byte[] ApplyJson(ReadOnlySpan<byte> json)
    {
        CommandDto command;
        try
        {
            command = JsonSerializer.Deserialize(json, EngineJson.Default.CommandDto)
                ?? throw new EngineException(EngineStatus.Argument, "Empty command.");
        }
        catch (JsonException ex)
        {
            // Neither ex.Message, which quotes the offending token, nor ex.Path,
            // which names the properties on the way: either can be a secret.
            throw new EngineException(EngineStatus.Argument,
                $"Invalid command JSON at line {ex.LineNumber}, byte {ex.BytePositionInLine}.");
        }
        catch (NotSupportedException)
        {
            // System.Text.Json's only NotSupportedException here: no type discriminator.
            throw new EngineException(EngineStatus.Argument, "Invalid command JSON: the command has no \"op\".");
        }

        CommandResultDto result = Apply(command);
        return JsonSerializer.SerializeToUtf8Bytes(result, EngineJson.Default.CommandResultDto);
    }

    public byte[] Save()
    {
        lock (_sync)
        {
            using var ms = new MemoryStream();
            Database.Save(ms, null);
            return ms.ToArray();
        }
    }

    /// <summary>
    /// KeePassLib Synchronize of another version of this database, opened with
    /// this database's key, into this one. Rejects a different database
    /// (another root group). On error nothing changes.
    /// </summary>
    public void Merge(ReadOnlySpan<byte> data)
    {
        lock (_sync)
        {
            PwDatabase pd = Database;
            PwDatabase other = Load(data, pd.MasterKey);
            try
            {
                if (!other.RootGroup.Uuid.Equals(pd.RootGroup.Uuid))
                    throw new EngineException(EngineStatus.DifferentDatabase,
                        "The other file is a different database (its root group differs).");
                pd.MergeIn(other, PwMergeMethod.Synchronize, null);
                pd.Modified = true;
            }
            finally
            {
                // Close() only drops the source's references; our key stays valid.
                other.Close();
            }
        }
    }

    /// <summary>
    /// Replaces this database with another version of it, opened with this database's
    /// key: for a version saved elsewhere while this one has no unsaved changes, so the
    /// file stays the truth (KeePassXC reloads the same way). Repairs duplicate UUIDs as
    /// Open does. Rejects a different database (another root group). On error nothing
    /// changes.
    /// </summary>
    public void Reload(ReadOnlySpan<byte> data)
    {
        lock (_sync)
        {
            PwDatabase old = Database;
            PwDatabase other = Load(data, old.MasterKey);
            if (!other.RootGroup.Uuid.Equals(old.RootGroup.Uuid))
            {
                other.Close();
                throw new EngineException(EngineStatus.DifferentDatabase,
                    "The other file is a different database (its root group differs).");
            }
            if (other.HasDuplicateUuids())
            {
                other.FixDuplicateUuids();
                other.Modified = true;
            }
            _db = other;
            // Close() only drops references; the key, now the new database's, stays valid.
            old.Close();
        }
    }

    // ------------------------------------------------------------ helpers

    private static PwDatabase Load(ReadOnlySpan<byte> data, CompositeKey key)
    {
        var pd = new PwDatabase();
        try
        {
            using var ms = new MemoryStream(data.ToArray(), writable: false);
            pd.Open(ms, key, null);
            return pd;
        }
        catch (InvalidCompositeKeyException ex)
        {
            throw new EngineException(EngineStatus.Key, "The composite key is invalid.", ex);
        }
        catch (OldFormatException ex)
        {
            throw new EngineException(EngineStatus.Format, "KeePass 1.x (KDB) databases are not supported.", ex);
        }
        catch (Exception ex) when (ex is FormatException or InvalidDataException or EndOfStreamException
                                       or XmlException or IOException or System.Security.SecurityException
                                       or System.Security.Cryptography.CryptographicException)
        {
            throw new EngineException(EngineStatus.Format, "The file is not a valid KeePass database: " + ex.Message, ex);
        }
    }

    internal static PwEntry FindEntry(PwDatabase pd, string uuid)
        => pd.RootGroup.FindEntry(ParseUuid(uuid), true)
           ?? throw new EngineException(EngineStatus.NotFound, $"Entry {uuid} not found.");

    /// <summary>The entry itself for -1, otherwise that history version.</summary>
    internal static PwEntry FindVersion(PwEntry pe, int version)
    {
        if (version == -1) return pe;
        if (version < 0 || version >= pe.History.UCount)
            throw new EngineException(EngineStatus.NotFound, $"Version {version} not found.");
        return pe.History.GetAt((uint)version);
    }

    internal static PwGroup FindGroup(PwDatabase pd, string uuid)
    {
        PwUuid pu = ParseUuid(uuid);
        if (pd.RootGroup.Uuid.Equals(pu)) return pd.RootGroup;
        return pd.RootGroup.FindGroup(pu, true)
               ?? throw new EngineException(EngineStatus.NotFound, $"Group {uuid} not found.");
    }

    internal static PwUuid ParseUuid(string hex)
    {
        if (hex is not { Length: 32 } || !hex.All(Uri.IsHexDigit))
            throw new EngineException(EngineStatus.Argument, $"Invalid UUID '{hex}'.");
        return new PwUuid(MemUtil.HexStringToByteArray(hex));
    }

    private static KdfParameters CreateKdfParameters(CreateOptionsDto? o)
    {
        string kind = (o?.Kdf ?? "argon2d").ToLowerInvariant();
        switch (kind)
        {
            case "aes":
            {
                KdfParameters p = new AesKdf().GetDefaultParameters();
                if (o?.AesRounds is ulong r) p.SetUInt64(AesKdf.ParamRounds, r);
                return p;
            }
            case "argon2d":
            case "argon2id":
            {
                KdfParameters p = (kind == "argon2d" ? new Argon2Kdf(Argon2Type.D) : new Argon2Kdf(Argon2Type.ID))
                    .GetDefaultParameters();
                if (o?.Argon2Memory is ulong m) p.SetUInt64(Argon2Kdf.ParamMemory, m);
                if (o?.Argon2Iterations is ulong i) p.SetUInt64(Argon2Kdf.ParamIterations, i);
                if (o?.Argon2Parallelism is uint par) p.SetUInt32(Argon2Kdf.ParamParallelism, par);
                return p;
            }
            default:
                throw new EngineException(EngineStatus.Argument, $"Unknown KDF '{o?.Kdf}'.");
        }
    }

    internal static string CipherName(PwUuid uuid)
        => CipherPool.GlobalPool.GetCipher(uuid)?.DisplayName ?? uuid.ToHexString();
}
