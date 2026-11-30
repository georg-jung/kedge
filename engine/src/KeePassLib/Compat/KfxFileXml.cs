// SPDX-License-Identifier: GPL-2.0-or-later
//
// Kedge: replacement for KfxFile.Load/Save (upstream uses XmlSerializer, which
// is not trim/Native AOT compatible). Reads and writes the small KeePass XML
// key file schema (v1.0 and v2.0) directly:
//   <KeyFile><Meta><Version/></Meta><Key><Data Hash="..">..</Data></Key></KeyFile>
// Wired up by the "KeePassLib patch: read and write XML key files without
// XmlSerializer" commit in upstream/KeePassLib/Keys/KcpKeyFile.Xml.cs.
using System;
using System.IO;
using System.Xml;
using System.Xml.Linq;
using KeePassLib.Resources;
using KeePassLib.Utility;

namespace KeePassLib.Keys
{
	internal static class KfxFileXml
	{
		public static KfxFile Load(Stream s)
		{
			if(s == null) throw new ArgumentNullException("s");

			XDocument xd;
			using(XmlReader xr = XmlUtilEx.CreateXmlReader(s))
			{
				xd = XDocument.Load(xr);
			}

			XElement xeRoot = xd.Root;
			if((xeRoot == null) || (xeRoot.Name != "KeyFile"))
				throw new InvalidDataException(KLRes.FileCorrupted);

			KfxFile kf = new KfxFile();

			XElement xeVer = xeRoot.Element("Meta")?.Element("Version");
			if(xeVer != null) kf.Meta.Version = xeVer.Value;

			XElement xeData = xeRoot.Element("Key")?.Element("Data");
			if(xeData != null)
			{
				kf.Key.Data.Value = xeData.Value;
				XAttribute xaHash = xeData.Attribute("Hash");
				if(xaHash != null) kf.Key.Data.Hash = xaHash.Value;
			}

			return kf;
		}

		public static void Save(Stream s, KfxFile kf)
		{
			if(s == null) throw new ArgumentNullException("s");
			if(kf == null) throw new ArgumentNullException("kf");

			using(XmlWriter xw = XmlUtilEx.CreateXmlWriter(s))
			{
				xw.WriteStartDocument();
				xw.WriteStartElement("KeyFile");

				if(!string.IsNullOrEmpty(kf.Meta.Version))
				{
					xw.WriteStartElement("Meta");
					xw.WriteElementString("Version", kf.Meta.Version);
					xw.WriteEndElement();
				}

				xw.WriteStartElement("Key");
				xw.WriteStartElement("Data");
				if(!string.IsNullOrEmpty(kf.Key.Data.Hash))
					xw.WriteAttributeString("Hash", kf.Key.Data.Hash);
				if(!string.IsNullOrEmpty(kf.Key.Data.Value))
					xw.WriteString(kf.Key.Data.Value);
				xw.WriteEndElement();
				xw.WriteEndElement();

				xw.WriteEndElement();
				xw.WriteEndDocument();
			}
		}
	}
}
