// Kedge-owned replacement for upstream KeePassLib/Utility/MessageService.cs,
// which is built on System.Windows.Forms message boxes. Only the members that
// the remaining upstream code references are provided.
using System;

namespace KeePassLib.Utility
{
	public static class MessageService
	{
		/// <summary>Single line break (upstream returns Environment.NewLine too).</summary>
		public static string NewLine { get { return Environment.NewLine; } }

		/// <summary>Paragraph break, two line breaks (as upstream).</summary>
		public static string NewParagraph { get { return Environment.NewLine + Environment.NewLine; } }

		/// <summary>Headless: informational messages are dropped (upstream shows a dialog).</summary>
		public static void ShowInfo(params object[] vLines) { }

		/// <summary>Headless: warnings are dropped (upstream shows a dialog).</summary>
		public static void ShowWarning(params object[] vLines) { }
	}
}
