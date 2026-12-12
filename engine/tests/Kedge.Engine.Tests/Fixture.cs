// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using KeePassLib.Keys;

namespace Kedge.Engine.Tests;

/// <summary>A database file from engine/tests/fixtures, described in fixtures.json.</summary>
public sealed record Fixture(string File, string? Password, string? KeyFile, string Expected, string? CreatedBy)
{
    private static readonly string Dir = Path.Combine(AppContext.BaseDirectory, "fixtures");

    public byte[] Data => System.IO.File.ReadAllBytes(Path.Combine(Dir, File));
    /// <summary>The content as KeePass for Windows itself exported it ("KeePass XML (2.x)").</summary>
    public string ExpectedXml => System.IO.File.ReadAllText(Path.Combine(Dir, Expected), Encoding.UTF8);
    private byte[]? KeyFileData => KeyFile == null ? null : System.IO.File.ReadAllBytes(Path.Combine(Dir, KeyFile));

    public CompositeKey Key() => TestDatabases.Key(Password, KeyFileData);
    public KeyInput KeyInput() => TestDatabases.KeyInput(Password, KeyFileData);

    public static IReadOnlyList<Fixture> All()
    {
        string manifest = System.IO.File.ReadAllText(Path.Combine(Dir, "fixtures.json"), Encoding.UTF8);
        List<Fixture>? list = JsonSerializer.Deserialize(manifest, FixtureJson.Default.ListFixture);
        if (list is not { Count: > 0 }) throw new InvalidDataException("fixtures.json lists no fixtures");
        return list;
    }

    public override string ToString() => File;
}

[JsonSourceGenerationOptions(PropertyNameCaseInsensitive = true)]
[JsonSerializable(typeof(List<Fixture>))]
internal sealed partial class FixtureJson : JsonSerializerContext { }
