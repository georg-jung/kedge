// SPDX-License-Identifier: GPL-2.0-or-later
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using KeePassLib.Cryptography.KeyDerivation;
using KeePassLib.Native;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Skips a test outside Native AOT. libargon2 is linked into AOT builds only
/// (engine/native/Argon2.targets); JIT runs use KeePassLib's managed Argon2.
/// </summary>
[AttributeUsage(AttributeTargets.Class | AttributeTargets.Method)]
public sealed class RequiresNativeAotAttribute : SkipAttribute
{
    public RequiresNativeAotAttribute() : base("native Argon2 is linked into Native AOT builds only") { }

    public override Task<bool> ShouldSkip(TestRegisteredContext context)
        => Task.FromResult(RuntimeFeature.IsDynamicCodeSupported);
}

/// <summary>
/// Native libargon2 against KeePassLib's managed Argon2 as the oracle. Under
/// Native AOT the native path must be taken; a silent fallback to the managed
/// code would hide a broken link and make unlocking several times slower.
/// </summary>
[RequiresNativeAot]
[NotInParallel(nameof(NativeLib.AllowNative))] // toggled below; process-wide
public class Argon2Tests
{
    public record Case(Argon2Type Type, uint Version, uint Parallelism, ulong MemoryKiB, ulong Iterations, int SaltLength);

    public static IEnumerable<Func<Case>> Cases()
    {
        yield return () => new(Argon2Type.D, 0x13, 2, 1024, 2, 32);   // TestDatabases' parameters
        yield return () => new(Argon2Type.ID, 0x13, 2, 1024, 2, 32);
        yield return () => new(Argon2Type.D, 0x10, 1, 64, 1, 8);      // Argon2 1.0, minimum salt
        yield return () => new(Argon2Type.ID, 0x10, 4, 2048, 3, 16);
        yield return () => new(Argon2Type.D, 0x13, 3, 1000, 1, 64);   // memory not a multiple of 4 × lanes
        yield return () => new(Argon2Type.ID, 0x13, 8, 4096, 2, 32);  // more lanes than most Macs have P-cores
        yield return () => new(Argon2Type.D, 0x13, 1, 8, 4, 32);      // minimum memory
    }

    [Test]
    [MethodDataSource(nameof(Cases))]
    public async Task NativeMatchesManaged(Case c)
    {
        var kdf = new Argon2Kdf(c.Type);
        KdfParameters p = Parameters(kdf, c);
        byte[] msg = Bytes(32, 7);

        byte[] managed = WithNative(false, () => kdf.Transform(msg, p));
        int before = NativeArgon2.SucceededOnThisThread;
        byte[] native = WithNative(true, () => kdf.Transform(msg, p));

        await Assert.That(NativeArgon2.SucceededOnThisThread).IsEqualTo(before + 1);
        await Assert.That(Convert.ToHexString(native)).IsEqualTo(Convert.ToHexString(managed));
    }

    /// libargon2's argon2_hash has no secret key or associated data, so
    /// KeePassLib computes those in managed code, with the same result.
    [Test]
    public async Task SecretKeyFallsBackToManaged()
    {
        var kdf = new Argon2Kdf(Argon2Type.D);
        KdfParameters p = Parameters(kdf, new(Argon2Type.D, 0x13, 2, 1024, 2, 32));
        p.SetByteArray(Argon2Kdf.ParamSecretKey, Bytes(16, 3));
        byte[] msg = Bytes(32, 7);

        byte[] managed = WithNative(false, () => kdf.Transform(msg, p));
        int before = NativeArgon2.SucceededOnThisThread;
        byte[] result = WithNative(true, () => kdf.Transform(msg, p));

        await Assert.That(NativeArgon2.SucceededOnThisThread).IsEqualTo(before);
        await Assert.That(Convert.ToHexString(result)).IsEqualTo(Convert.ToHexString(managed));
    }

    /// The whole engine path: opening an Argon2 database goes through libargon2.
    [Test]
    [Arguments(Kdf.Argon2d)]
    [Arguments(Kdf.Argon2id)]
    public async Task OpeningADatabaseUsesNativeArgon2(Kdf kdf)
    {
        byte[] data = Save(CreateRich(Key(), kdf));
        int before = NativeArgon2.SucceededOnThisThread;
        using (Session.Open(data, KeyInput())) { }
        await Assert.That(NativeArgon2.SucceededOnThisThread).IsEqualTo(before + 1);
    }

    internal static KdfParameters Parameters(Argon2Kdf kdf, Case c)
    {
        KdfParameters p = kdf.GetDefaultParameters();
        p.SetUInt32(Argon2Kdf.ParamVersion, c.Version);
        p.SetUInt32(Argon2Kdf.ParamParallelism, c.Parallelism);
        p.SetUInt64(Argon2Kdf.ParamMemory, c.MemoryKiB * 1024);
        p.SetUInt64(Argon2Kdf.ParamIterations, c.Iterations);
        p.SetByteArray(Argon2Kdf.ParamSalt, Bytes(c.SaltLength, 11));
        return p;
    }

    internal static byte[] WithNative(bool allow, Func<byte[]> f)
    {
        bool old = NativeLib.AllowNative;
        NativeLib.AllowNative = allow;
        try { return f(); }
        finally { NativeLib.AllowNative = old; }
    }

    private static byte[] Bytes(int n, int seed)
    {
        var b = new byte[n];
        new Random(seed).NextBytes(b);
        return b;
    }
}

/// <summary>
/// Opt-in: unlock time with native and managed Argon2 at KeePass's default
/// parameters and a heavier set. Runs only with KEDGE_ARGON2_BENCH set to an
/// output path, where it writes a Markdown table (CI adds it to the summary on
/// macOS). Not a gate: no timing is asserted.
/// </summary>
[RequiresNativeAot]
public class Argon2Benchmark
{
    [Test]
    [NotInParallel] // alone, for clean timings
    public async Task NativeAndManagedUnlockTimes()
    {
        string? output = Environment.GetEnvironmentVariable("KEDGE_ARGON2_BENCH");
        if (string.IsNullOrEmpty(output))
            Skip.Test("KEDGE_ARGON2_BENCH is not set (output path for the table)");

        var sb = new StringBuilder();
        sb.AppendLine("### Argon2 unlock time (Native AOT)").AppendLine();
        sb.AppendLine("| Argon2d | native | managed | managed / native |");
        sb.AppendLine("|---|---:|---:|---:|");
        foreach (var c in new Argon2Tests.Case[]
        {
            new(Argon2Type.D, 0x13, 2, 64 * 1024, 2, 32),   // KeePass 2.x default
            new(Argon2Type.D, 0x13, 4, 256 * 1024, 4, 32),  // heavier
        })
        {
            var kdf = new Argon2Kdf(c.Type);
            KdfParameters p = Argon2Tests.Parameters(kdf, c);
            byte[] msg = new byte[32];
            double native = MedianMs(() => Argon2Tests.WithNative(true, () => kdf.Transform(msg, p)));
            double managed = MedianMs(() => Argon2Tests.WithNative(false, () => kdf.Transform(msg, p)));
            sb.AppendLine(string.Format(CultureInfo.InvariantCulture,
                "| {0} MiB, {1} iterations, {2} lanes | {3:F0} ms | {4:F0} ms | {5:F1}× |",
                c.MemoryKiB / 1024, c.Iterations, c.Parallelism, native, managed, managed / native));
        }
        sb.AppendLine().AppendLine(string.Format(CultureInfo.InvariantCulture,
            "{0}, {1} logical CPUs; median of 3 after one warm-up run.",
            System.Runtime.InteropServices.RuntimeInformation.OSDescription, Environment.ProcessorCount));

        await File.WriteAllTextAsync(output!, sb.ToString());
        Console.WriteLine(sb);
    }

    private static double MedianMs(Func<byte[]> f)
    {
        f();
        var ms = new double[3];
        for (int i = 0; i < ms.Length; i++)
        {
            var sw = Stopwatch.StartNew();
            f();
            ms[i] = sw.Elapsed.TotalMilliseconds;
        }
        Array.Sort(ms);
        return ms[1];
    }
}
