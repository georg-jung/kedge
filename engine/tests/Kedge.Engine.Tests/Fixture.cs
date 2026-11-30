// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using KeePassLib.Keys;

namespace Kedge.Engine.Tests;

/// <summary>A database file from engine/tests/fixtures, described in fixtures.json.</summary>
internal sealed record Fixture(string File, string? Password, string? KeyFile, string? CreatedBy)
{
    private static readonly string Dir = Path.Combine(AppContext.BaseDirectory, "fixtures");

    public byte[] Data => System.IO.File.ReadAllBytes(Path.Combine(Dir, File));
    private byte[]? KeyFileData => KeyFile == null ? null : System.IO.File.ReadAllBytes(Path.Combine(Dir, KeyFile));

    public CompositeKey Key() => TestDatabases.Key(Password!, KeyFileData);
    public KeyInput KeyInput() => TestDatabases.KeyInput(Password!, KeyFileData);

    public static IEnumerable<Fixture> All()
    {
        string manifest = Path.Combine(Dir, "fixtures.json");
        if (!System.IO.File.Exists(manifest)) yield break;
        var list = JsonSerializer.Deserialize(System.IO.File.ReadAllText(manifest, Encoding.UTF8),
            FixtureJson.Default.ListFixture) ?? new();
        foreach (Fixture f in list) yield return f;
    }
}

[JsonSourceGenerationOptions(PropertyNameCaseInsensitive = true)]
[JsonSerializable(typeof(List<Fixture>))]
internal sealed partial class FixtureJson : JsonSerializerContext { }
