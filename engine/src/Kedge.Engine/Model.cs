// SPDX-License-Identifier: GPL-2.0-or-later
//
// JSON data model shared with Swift (apple/KedgeKit/Sources/KedgeCore/Model.swift).
// Changing a name or shape here is an ABI change: bump Abi.Version.
using System;
using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Kedge.Engine;

// ---------------------------------------------------------------- snapshot

public sealed class SnapshotDto
{
    public required DatabaseInfoDto Database { get; set; }
    public required string RootGroup { get; set; }
    /// <summary>All groups in tree (pre-)order; the root first.</summary>
    public required List<GroupDto> Groups { get; set; }
    public required List<EntryDto> Entries { get; set; }
    public required List<CustomIconDto> CustomIcons { get; set; }
}

public sealed class DatabaseInfoDto
{
    public required string Name { get; set; }
    public required string Description { get; set; }
    public required string DefaultUserName { get; set; }
    public bool Modified { get; set; }
    public bool RecycleBinEnabled { get; set; }
    public string? RecycleBinGroup { get; set; }
    public required string Cipher { get; set; }
    public required KdfDto Kdf { get; set; }
}

public sealed class KdfDto
{
    /// <summary>"aes", "argon2d", "argon2id" or the UUID of an unknown KDF.</summary>
    public required string Kind { get; set; }
    public ulong? Rounds { get; set; }
    public ulong? Iterations { get; set; }
    public ulong? Memory { get; set; }
    public uint? Parallelism { get; set; }
}

public sealed class TimesDto
{
    public DateTime Created { get; set; }
    public DateTime Modified { get; set; }
    public bool Expires { get; set; }
    public DateTime Expiry { get; set; }
}

public sealed class GroupDto
{
    public required string Uuid { get; set; }
    public string? Parent { get; set; }
    public required string Name { get; set; }
    public int Icon { get; set; }
    public string? CustomIcon { get; set; }
    public bool IsExpanded { get; set; }
    /// <summary>Child groups, in order.</summary>
    public required List<string> Groups { get; set; }
    /// <summary>Entries directly in this group, in order.</summary>
    public required List<string> Entries { get; set; }
}

public sealed class EntryDto
{
    public required string Uuid { get; set; }
    public required string Group { get; set; }
    public int Icon { get; set; }
    public string? CustomIcon { get; set; }
    public required List<string> Tags { get; set; }
    public required TimesDto Times { get; set; }
    /// <summary>Standard fields first (Title, UserName, Password, URL, Notes), then custom fields sorted by name.</summary>
    public required List<FieldDto> Fields { get; set; }
    public required List<AttachmentDto> Attachments { get; set; }
    public int HistoryCount { get; set; }
}

public sealed class FieldDto
{
    public required string Key { get; set; }
    public bool Protected { get; set; }
    /// <summary>The value, or null for protected fields (fetch with kedge_db_get_field).</summary>
    public string? Value { get; set; }
    /// <summary>Length in characters; lets the UI show a mask without the value.</summary>
    public int Length { get; set; }
}

public sealed class AttachmentDto
{
    public required string Name { get; set; }
    public long Size { get; set; }
}

public sealed class CustomIconDto
{
    public required string Uuid { get; set; }
    public required string Name { get; set; }
    public required byte[] Png { get; set; }
}

// ---------------------------------------------------------------- commands

[JsonPolymorphic(TypeDiscriminatorPropertyName = "op")]
[JsonDerivedType(typeof(AddEntryCommand), "addEntry")]
[JsonDerivedType(typeof(UpdateEntryCommand), "updateEntry")]
[JsonDerivedType(typeof(DeleteEntryCommand), "deleteEntry")]
[JsonDerivedType(typeof(DeleteGroupCommand), "deleteGroup")]
[JsonDerivedType(typeof(MoveEntryCommand), "moveEntry")]
[JsonDerivedType(typeof(AddGroupCommand), "addGroup")]
[JsonDerivedType(typeof(RenameGroupCommand), "renameGroup")]
[JsonDerivedType(typeof(MoveGroupCommand), "moveGroup")]
[JsonDerivedType(typeof(RestoreEntryCommand), "restoreEntry")]
public abstract class CommandDto { }

/// <summary>Changes to an entry's data. Null members are left unchanged.</summary>
public sealed class EntryChangesDto
{
    /// <summary>Fields to set (added if missing).</summary>
    public Dictionary<string, FieldValueDto>? Fields { get; set; }
    /// <summary>Custom fields to remove. Standard fields cannot be removed, only emptied.</summary>
    public List<string>? RemoveFields { get; set; }
    public List<string>? Tags { get; set; }
    /// <summary>Attachments to add, or to replace if the name exists. Base64 in JSON.</summary>
    public Dictionary<string, byte[]>? Attachments { get; set; }
    public List<string>? RemoveAttachments { get; set; }
    public bool? Expires { get; set; }
    /// <summary>The expiry time; KeePass keeps it while Expires is off.</summary>
    public DateTime? Expiry { get; set; }
    /// <summary>
    /// The custom icon to show: the UUID of one in the database, or "" for
    /// none, which shows the standard icon again.
    /// </summary>
    public string? CustomIcon { get; set; }
    /// <summary>
    /// A new custom icon, as PNG. One in the database with the same bytes is
    /// used instead, so the same image isn't stored twice. Not with CustomIcon.
    /// </summary>
    public byte[]? CustomIconPng { get; set; }
    /// <summary>The standard icon (PwIcon, 0 to 68). It shows while there's no custom icon.</summary>
    public int? Icon { get; set; }
}

public sealed class FieldValueDto
{
    public required string Value { get; set; }
    /// <summary>Null keeps the field's current protection, or uses the database default for new fields.</summary>
    public bool? Protected { get; set; }
}

public sealed class AddEntryCommand : CommandDto
{
    public required string Group { get; set; }
    public EntryChangesDto? Changes { get; set; }
}

public sealed class UpdateEntryCommand : CommandDto
{
    public required string Uuid { get; set; }
    public required EntryChangesDto Changes { get; set; }
}

public sealed class DeleteEntryCommand : CommandDto
{
    public required string Uuid { get; set; }
    /// <summary>
    /// The user confirmed a permanent deletion: delete for good, wherever the
    /// item is now. Without it the item goes to the recycle bin, and where
    /// that isn't possible (it's in the bin, or the bin is off) nothing
    /// changes: the app decided from an outdated snapshot, after a repeated
    /// delete or another client's change.
    /// </summary>
    public bool Permanently { get; set; }
}

public sealed class DeleteGroupCommand : CommandDto
{
    public required string Uuid { get; set; }
    /// <inheritdoc cref="DeleteEntryCommand.Permanently"/>
    public bool Permanently { get; set; }
}

public sealed class MoveEntryCommand : CommandDto
{
    public required string Uuid { get; set; }
    /// <summary>The group to move the entry into.</summary>
    public required string Group { get; set; }
}

public sealed class AddGroupCommand : CommandDto
{
    public required string Parent { get; set; }
    public required string Name { get; set; }
}

public sealed class RenameGroupCommand : CommandDto
{
    public required string Uuid { get; set; }
    public required string Name { get; set; }
}

public sealed class MoveGroupCommand : CommandDto
{
    public required string Uuid { get; set; }
    /// <summary>The new parent group.</summary>
    public required string Parent { get; set; }
}

/// <summary>Reverts an entry to one of its history versions, as KeePass's Restore.</summary>
public sealed class RestoreEntryCommand : CommandDto
{
    public required string Uuid { get; set; }
    /// <summary>Index into the entry's history, oldest first (as kedge_db_history lists it).</summary>
    public required int Version { get; set; }
}

public sealed class CommandResultDto
{
    /// <summary>UUID of the created entry or group (addEntry, addGroup), otherwise null.</summary>
    public string? Created { get; set; }
    /// <summary>False when the command was a no-op (e.g. an edit that changes nothing).</summary>
    public bool Changed { get; set; }
}

// ---------------------------------------------------------------- misc

public sealed class CreateOptionsDto
{
    public string? Name { get; set; }
    public string? Kdf { get; set; }
    public ulong? Argon2Memory { get; set; }
    public ulong? Argon2Iterations { get; set; }
    public uint? Argon2Parallelism { get; set; }
    public ulong? AesRounds { get; set; }
}

public sealed class ErrorDto
{
    public int Code { get; set; }
    public required string Message { get; set; }
}

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    AllowOutOfOrderMetadataProperties = true,
    UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
    Converters = new[] { typeof(UtcSecondsConverter) })]
[JsonSerializable(typeof(SnapshotDto))]
[JsonSerializable(typeof(List<EntryDto>))]
[JsonSerializable(typeof(CommandDto))]
[JsonSerializable(typeof(CommandResultDto))]
[JsonSerializable(typeof(CreateOptionsDto))]
[JsonSerializable(typeof(ErrorDto))]
public sealed partial class EngineJson : JsonSerializerContext { }

/// <summary>
/// Times cross the ABI as ISO 8601 UTC with whole seconds ("2026-11-30T10:00:00Z"),
/// which is KDBX's own precision and what Swift's .iso8601 strategy parses.
/// </summary>
public sealed class UtcSecondsConverter : JsonConverter<DateTime>
{
    public override DateTime Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.GetDateTimeOffset().UtcDateTime;

    public override void Write(Utf8JsonWriter writer, DateTime value, JsonSerializerOptions options)
    {
        DateTime utc = value.Kind == DateTimeKind.Local ? value.ToUniversalTime() : DateTime.SpecifyKind(value, DateTimeKind.Utc);
        writer.WriteStringValue(utc.ToString("yyyy'-'MM'-'dd'T'HH':'mm':'ss'Z'", System.Globalization.CultureInfo.InvariantCulture));
    }
}

public static class Abi
{
    /// <summary>Must match KEDGE_ABI_VERSION in include/kedge_engine.h.</summary>
    public const int Version = 6;
}
