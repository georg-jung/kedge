// SPDX-License-Identifier: GPL-2.0-or-later
namespace Kedge.Engine.Tests;

public static class Hooks
{
    /// <summary>
    /// Tests run in parallel and build databases with plain KeePassLib before any
    /// Session exists, so initialize KeePassLib's lazy process-wide pools first.
    /// </summary>
    [Before(Assembly)]
    public static void WarmUpKeePassLib() => Session.WarmUp();
}
