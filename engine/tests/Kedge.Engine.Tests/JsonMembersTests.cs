// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using KeePassLib;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// The JSON members of every type the ABI exchanges, as Model.cs declares them,
/// match engine/include/json-members.txt. KedgeKit's AbiContractTests checks
/// Model.swift against the same list, so a member added, renamed or removed on
/// one side fails until both sides and the list agree. Unlike a round trip,
/// this also covers members that are null (and so left out) in a given JSON.
/// </summary>
public class JsonMembersTests
{
    private static readonly string ListFile = Path.Combine(AppContext.BaseDirectory, "json-members.txt");

    /// <summary>
    /// One line per object type, from the source-generated metadata (no
    /// reflection): "Type: members" or, for a command, "Type (op name): members".
    /// </summary>
    private static List<string> Generate()
    {
        var lines = new List<string>();
        var seen = new HashSet<Type>();
        void Visit(Type type, string? op)
        {
            if (!seen.Add(type)) return;
            JsonTypeInfo info = EngineJson.Default.GetTypeInfo(type)
                ?? throw new InvalidOperationException($"EngineJson has no metadata for {type.Name}");
            switch (info.Kind)
            {
                case JsonTypeInfoKind.Enumerable or JsonTypeInfoKind.Dictionary:
                    Visit(info.ElementType!, null);
                    break;
                case JsonTypeInfoKind.Object:
                    foreach (JsonDerivedType derived in info.PolymorphismOptions?.DerivedTypes ?? [])
                        Visit(derived.DerivedType, (string)derived.TypeDiscriminator!);
                    if (type.IsAbstract) break;
                    // [JsonIgnore] members have metadata, but neither getter nor setter.
                    List<JsonPropertyInfo> properties = info.Properties.Where(p => p.Get is not null || p.Set is not null).ToList();
                    string members = string.Concat(properties.Select(p => " " + p.Name).Order(StringComparer.Ordinal));
                    lines.Add($"{type.Name}{(op is null ? "" : $" (op {op})")}:{members}");
                    foreach (JsonPropertyInfo p in properties) Visit(p.PropertyType, null);
                    break;
            }
        }
        // What the ABI hands out and takes in: every [JsonSerializable] root of EngineJson.
        foreach (Type root in new[] { typeof(SnapshotDto), typeof(List<EntryDto>), typeof(CommandDto), typeof(CommandResultDto),
                                      typeof(CreateOptionsDto), typeof(ErrorDto) })
            Visit(root, null);
        lines.Sort(StringComparer.Ordinal);
        return lines;
    }

    [Test]
    public async Task ModelMatchesTheListOfJsonMembers()
    {
        string expected = string.Join("\n", Generate());
        string listed = string.Join("\n", File.ReadAllLines(ListFile).Where(l => l.Length > 0 && !l.StartsWith('#')));
        await Assert.That(listed).IsEqualTo(expected)
            .Because($"engine/include/json-members.txt must list Model.cs's JSON members; update it, and Model.swift, to:\n{expected}\n");
    }

    /// <summary>
    /// A group's custom icon, which no command sets and a database made through
    /// the ABI therefore lacks, reaches the snapshot under its listed name.
    /// </summary>
    [Test]
    public async Task AGroupsCustomIconIsInTheSnapshot()
    {
        PwDatabase pd = CreateRich(Key());
        PwUuid icon = pd.CustomIcons[0].Uuid;
        pd.RootGroup.Groups.GetAt(0).CustomIconUuid = icon;
        using Session s = Session.Open(Save(pd), KeyInput());

        string uuid = pd.RootGroup.Groups.GetAt(0).Uuid.ToHexString();
        await Assert.That(s.Snapshot().Groups.Single(g => g.Uuid == uuid).CustomIcon).IsEqualTo(icon.ToHexString());
        await Assert.That(System.Text.Encoding.UTF8.GetString(s.SnapshotJson())).Contains($"\"customIcon\":\"{icon.ToHexString()}\"");
    }
}
