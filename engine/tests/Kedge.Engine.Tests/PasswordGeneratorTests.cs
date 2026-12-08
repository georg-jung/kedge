// SPDX-License-Identifier: GPL-2.0-or-later
using System.Text;
using KeePassLib.Cryptography.PasswordGenerator;

namespace Kedge.Engine.Tests;

/// <summary>KeePass's character-set generator with the options Kedge offers.</summary>
public class PasswordGeneratorTests
{
    private static string Generate(PasswordProfileDto p) => Encoding.UTF8.GetString(PasswordGenerator.Generate(p));

    [Test]
    public async Task UsesOnlyTheChosenCharacters()
    {
        string all = Generate(new() { Length = 64, Upper = true, Lower = true, Digits = true, Special = true });
        await Assert.That(all.Length).IsEqualTo(64);
        string allowed = PwCharSet.UpperCase + PwCharSet.LowerCase + PwCharSet.Digits + PwCharSet.PrintableAsciiSpecial;
        await Assert.That(all.All(allowed.Contains)).IsTrue();

        string digits = Generate(new() { Length = 200, Digits = true });
        await Assert.That(digits.All(char.IsAsciiDigit)).IsTrue();
        // Random: two passwords differ.
        await Assert.That(Generate(new() { Length = 32, Lower = true })).IsNotEqualTo(Generate(new() { Length = 32, Lower = true }));
    }

    [Test]
    public async Task ExcludesLookAlikes()
    {
        string s = Generate(new() { Length = 1000, Upper = true, Lower = true, Digits = true, Special = true, ExcludeLookAlike = true });
        await Assert.That(s.Any(PwCharSet.LookAlike.Contains)).IsFalse();
    }

    [Test]
    [Arguments(0, true)]
    [Arguments(PasswordGenerator.MaxLength + 1, true)]
    [Arguments(20, false)] // no kind of character
    public async Task RejectsImpossibleProfiles(int length, bool lower)
    {
        var ex = Assert.Throws<EngineException>(() => PasswordGenerator.Generate(new() { Length = length, Lower = lower }));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Argument);
    }
}
