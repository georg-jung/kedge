// SPDX-License-Identifier: GPL-2.0-or-later
//
// C ABI exports. See include/kedge_engine.h for the contract. This file only
// marshals; all logic lives in Session. No exception may escape an export.
using System;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;

namespace Kedge.Engine;

[StructLayout(LayoutKind.Sequential)]
public unsafe struct KedgeBuffer
{
    public byte* Data;
    public long Length;
}

[StructLayout(LayoutKind.Sequential)]
public unsafe struct KedgeKey
{
    public byte* Password;
    public long PasswordLength;
    public int HasPassword;
    public byte* KeyFile;
    public long KeyFileLength;
}

public static unsafe class Exports
{
    [UnmanagedCallersOnly(EntryPoint = "kedge_abi_version")]
    public static int AbiVersion() => Abi.Version;

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_open")]
    public static int Open(byte* data, long length, KedgeKey* key, IntPtr* outDb, KedgeBuffer* outError)
    {
        return Guard(outError, () =>
        {
            if (outDb == null || key == null) throw Arg("NULL argument.");
            *outDb = IntPtr.Zero;
            Session s = Session.Open(Span(data, length), ToKeyInput(key));
            *outDb = GCHandle.ToIntPtr(GCHandle.Alloc(s));
        });
    }

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_open_transformed")]
    public static int OpenTransformed(byte* data, long length, byte* transformedKey, long keyLength, IntPtr* outDb, KedgeBuffer* outError)
    {
        return Guard(outError, () =>
        {
            if (outDb == null) throw Arg("NULL argument.");
            *outDb = IntPtr.Zero;
            Session s = Session.OpenTransformed(Span(data, length), Span(transformedKey, keyLength));
            *outDb = GCHandle.ToIntPtr(GCHandle.Alloc(s));
        });
    }

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_kdf_id")]
    public static int KdfId(byte* data, long length, KedgeBuffer* outId, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outId); Return(outId, Session.KdfId(Span(data, length))); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_transformed_key")]
    public static int TransformedKey(IntPtr db, KedgeBuffer* outKdfId, KedgeBuffer* outKey, KedgeBuffer* outError)
        => Guard(outError, () =>
        {
            NonNull(outKdfId);
            NonNull(outKey);
            (byte[] id, byte[] key) = Get(db).TransformedKey();
            ReturnSecret(outKey, key); // first: it zeroes key, also when it fails
            try { Return(outKdfId, id); }
            catch { FreeBuffer(outKey); throw; }
        });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_create")]
    public static int Create(KedgeKey* key, byte* optionsJson, long optionsLength, IntPtr* outDb, KedgeBuffer* outError)
    {
        return Guard(outError, () =>
        {
            if (outDb == null || key == null) throw Arg("NULL argument.");
            *outDb = IntPtr.Zero;
            CreateOptionsDto? options = null;
            if (optionsJson != null && optionsLength > 0)
            {
                try { options = JsonSerializer.Deserialize(Span(optionsJson, optionsLength), EngineJson.Default.CreateOptionsDto); }
                catch (Exception ex) when (ex is JsonException or NotSupportedException) { throw Arg("Invalid options JSON: " + ex.Message); }
            }
            Session s = Session.Create(ToKeyInput(key), options);
            *outDb = GCHandle.ToIntPtr(GCHandle.Alloc(s));
        });
    }

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_snapshot")]
    public static int Snapshot(IntPtr db, KedgeBuffer* outJson, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outJson); Return(outJson, Get(db).SnapshotJson()); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_get_field")]
    public static int GetField(IntPtr db, byte* entryUuid, int version, byte* field, KedgeBuffer* outValue, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outValue); ReturnSecret(outValue, Get(db).GetField(Str(entryUuid), Str(field), version)); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_get_attachment")]
    public static int GetAttachment(IntPtr db, byte* entryUuid, int version, byte* name, KedgeBuffer* outData, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outData); ReturnSecret(outData, Get(db).GetAttachment(Str(entryUuid), Str(name), version)); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_history")]
    public static int History(IntPtr db, byte* entryUuid, KedgeBuffer* outJson, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outJson); Return(outJson, Get(db).HistoryJson(Str(entryUuid))); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_apply")]
    public static int Apply(IntPtr db, byte* commandsJson, long length, KedgeBuffer* outResult, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outResult); Return(outResult, Get(db).ApplyJson(Span(commandsJson, length))); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_save")]
    public static int Save(IntPtr db, KedgeBuffer* outData, KedgeBuffer* outError)
        => Guard(outError, () => { NonNull(outData); Return(outData, Get(db).Save()); });

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_merge")]
    public static int Merge(IntPtr db, byte* data, long length, KedgeBuffer* outError)
        => Guard(outError, () => Get(db).Merge(Span(data, length)));

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_reload")]
    public static int Reload(IntPtr db, byte* data, long length, KedgeBuffer* outError)
        => Guard(outError, () => Get(db).Reload(Span(data, length)));

    [UnmanagedCallersOnly(EntryPoint = "kedge_db_close")]
    public static void Close(IntPtr db)
    {
        if (db == IntPtr.Zero) return;
        try
        {
            GCHandle h = GCHandle.FromIntPtr(db);
            (h.Target as Session)?.Dispose();
            h.Free();
        }
        catch { /* never throw across the ABI */ }
    }

    [UnmanagedCallersOnly(EntryPoint = "kedge_buffer_free")]
    public static void BufferFree(KedgeBuffer* buffer) => FreeBuffer(buffer);

    // ------------------------------------------------------------ helpers

    internal static void FreeBuffer(KedgeBuffer* buffer)
    {
        if (buffer == null || buffer->Data == null) return;
        CryptographicOperations.ZeroMemory(new Span<byte>(buffer->Data, checked((int)buffer->Length)));
        NativeMemory.Free(buffer->Data);
        buffer->Data = null;
        buffer->Length = 0;
    }

    private static int Guard(KedgeBuffer* outError, Action body)
    {
        if (outError != null) { outError->Data = null; outError->Length = 0; }
        try
        {
            body();
            return (int)EngineStatus.Ok;
        }
        catch (EngineException ex)
        {
            return Fail(outError, ex.Status, ex.Message);
        }
        catch (Exception ex)
        {
            return Fail(outError, EngineStatus.Internal, ex.GetType().Name + ": " + ex.Message);
        }
    }

    private static int Fail(KedgeBuffer* outError, EngineStatus status, string message)
    {
        if (outError != null)
        {
            try
            {
                byte[] json = JsonSerializer.SerializeToUtf8Bytes(
                    new ErrorDto { Code = (int)status, Message = message }, EngineJson.Default.ErrorDto);
                Return(outError, json);
            }
            catch { /* out of memory etc.: status code only */ }
        }
        return (int)status;
    }

    private static Session Get(IntPtr db)
    {
        if (db == IntPtr.Zero) throw Arg("NULL database handle.");
        return GCHandle.FromIntPtr(db).Target as Session ?? throw Arg("Invalid database handle.");
    }

    private static KeyInput ToKeyInput(KedgeKey* key) => new()
    {
        HasPassword = key->HasPassword != 0,
        Password = key->HasPassword != 0 ? Span(key->Password, key->PasswordLength) : default,
        HasKeyFile = key->KeyFile != null,
        KeyFile = key->KeyFile != null ? Span(key->KeyFile, key->KeyFileLength) : default,
    };

    private static ReadOnlySpan<byte> Span(byte* p, long length)
    {
        if (length < 0 || length > int.MaxValue) throw Arg("Invalid length.");
        if (length == 0) return ReadOnlySpan<byte>.Empty;
        if (p == null) throw Arg("NULL buffer.");
        return new ReadOnlySpan<byte>(p, (int)length);
    }

    private static string Str(byte* utf8)
    {
        if (utf8 == null) throw Arg("NULL string.");
        return Marshal.PtrToStringUTF8((IntPtr)utf8) ?? "";
    }

    private static void Return(KedgeBuffer* outBuffer, byte[] data)
    {
        if (outBuffer == null) throw Arg("NULL output buffer.");
        // Allocate at least one byte so that Data is never NULL on success.
        byte* p = (byte*)NativeMemory.Alloc((nuint)Math.Max(1, data.Length));
        data.AsSpan().CopyTo(new Span<byte>(p, data.Length));
        outBuffer->Data = p;
        outBuffer->Length = data.Length;
    }

    private static void ReturnSecret(KedgeBuffer* outBuffer, byte[] data)
    {
        try { Return(outBuffer, data); }
        finally { CryptographicOperations.ZeroMemory(data); }
    }

    private static void NonNull(KedgeBuffer* p)
    {
        if (p == null) throw Arg("NULL output buffer.");
    }

    private static EngineException Arg(string message) => new(EngineStatus.Argument, message);
}
