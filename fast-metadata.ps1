# Windows PowerShell 5.1. Builds a local JPEG candidate from existing, padded XMP.
function Get-FastMetadataPatch {
    param(
        [string]$OriginalPath,
        [string]$StagedPath,
        [string]$Mode,
        [string]$Tag
    )

    if ($Mode -ne 'add' -or [string]::IsNullOrEmpty($Tag)) { return $null }
    if (-not ('SynthTag.JpegXmpPatch' -as [type])) {
        Add-Type -ReferencedAssemblies 'System.Xml.dll' -TypeDefinition @'
using System;
using System.IO;
using System.Security;
using System.Text;
using System.Xml;

namespace SynthTag {
    public sealed class JpegXmpPatch {
        const string Dc = "http://purl.org/dc/elements/1.1/";
        const string Rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
        static readonly byte[] XmpHeader = Encoding.ASCII.GetBytes("http://ns.adobe.com/xap/1.0/\0");
        static readonly byte[] ExtendedHeader = Encoding.ASCII.GetBytes("http://ns.adobe.com/xmp/extension/\0");
        static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
        static readonly char[] LineBreaks = { '\r', '\n' };

        public long Offset { get; private set; }
        public int Length { get; private set; }

        JpegXmpPatch(long offset, int length) {
            Offset = offset;
            Length = length;
        }

        public static JpegXmpPatch Create(string originalPath, string stagedPath, string tag) {
            bool createdStage = false;
            bool completed = false;
            try {
                JpegXmpPatch patch;
                using (var original = File.OpenRead(originalPath)) {
                    long packetOffset;
                    byte[] packet = ReadXmp(original, out packetOffset);
                    if (packet == null) return null;

                    int packetChangeOffset;
                    byte[] change = AppendSubject(packet, tag, out packetChangeOffset);
                    if (change == null) return null;

                    int start = 0;
                    int end = change.Length;
                    while (start < end && change[start] == packet[packetChangeOffset + start]) start++;
                    while (end > start && change[end - 1] == packet[packetChangeOffset + end - 1]) end--;
                    patch = new JpegXmpPatch(packetOffset + packetChangeOffset + start, end - start);
                    if (patch.Length == 0) return null;

                    using (var stage = new FileStream(stagedPath, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                        createdStage = true;
                        original.Position = 0;
                        original.CopyTo(stage, 1024 * 1024);
                        stage.Position = patch.Offset;
                        stage.Write(change, start, patch.Length);
                        stage.Flush(true);
                    }
                }
                completed = true;
                return patch;
            } catch (IOException) {
                return null;
            } catch (UnauthorizedAccessException) {
                return null;
            } catch (ArgumentException) {
                return null;
            } catch (XmlException) {
                return null;
            } finally {
                if (createdStage && !completed) File.Delete(stagedPath);
            }
        }

        static byte[] ReadXmp(Stream source, out long packetOffset) {
            packetOffset = 0;
            if (source.ReadByte() != 0xff || source.ReadByte() != 0xd8) return null;

            byte[] packet = null;
            byte[] header = new byte[ExtendedHeader.Length];
            while (source.ReadByte() == 0xff) {
                int marker;
                do { marker = source.ReadByte(); } while (marker == 0xff);
                if (marker == 0xda) return packet; // Start of Scan
                if (marker <= 0 || marker == 0x01 || (marker >= 0xd0 && marker <= 0xd9)) return null;

                int high = source.ReadByte();
                int low = source.ReadByte();
                if (high < 0 || low < 0) return null;
                int length = (high << 8 | low) - 2;
                long segmentEnd = source.Position + length;
                if (length < 0 || segmentEnd > source.Length) return null;
                if (marker == 0xe1 && length >= XmpHeader.Length) {
                    int headerLength = Math.Min(length, header.Length);
                    if (!ReadBytes(source, header, headerLength)) return null;
                    if (Matches(header, headerLength, ExtendedHeader)) return null;
                    if (Matches(header, headerLength, XmpHeader)) {
                        if (packet != null) return null;
                        packetOffset = segmentEnd - length + XmpHeader.Length;
                        source.Position = packetOffset;
                        packet = new byte[length - XmpHeader.Length];
                        if (!ReadBytes(source, packet, packet.Length)) return null;
                    }
                }
                source.Position = segmentEnd;
            }
            return null;
        }

        static bool ReadBytes(Stream source, byte[] bytes, int length) {
            int offset = 0;
            while (offset < length) {
                int read = source.Read(bytes, offset, length - offset);
                if (read == 0) return false;
                offset += read;
            }
            return true;
        }

        static bool Matches(byte[] bytes, int length, byte[] prefix) {
            if (length < prefix.Length) return false;
            for (int i = 0; i < prefix.Length; i++) {
                if (bytes[i] != prefix[i]) return false;
            }
            return true;
        }

        static byte[] AppendSubject(byte[] packet, string tag, out int packetChangeOffset) {
            packetChangeOffset = 0;
            string xmp = Utf8.GetString(packet);
            var document = new XmlDocument { PreserveWhitespace = true, XmlResolver = null };
            using (XmlReader reader = ReadXml(xmp)) document.Load(reader);
            XmlNode lastNode = document.LastChild;
            while (lastNode != null && lastNode.NodeType == XmlNodeType.Whitespace) lastNode = lastNode.PreviousSibling;
            if (!(lastNode is XmlProcessingInstruction) || lastNode.Name != "xpacket") return null;
            string directive = lastNode.Value.Trim();
            if (directive != "end='w'" && directive != "end=\"w\"") return null;
            if (document.GetElementsByTagName("HasExtendedXMP", "http://ns.adobe.com/xmp/note/").Count > 0 ||
                document.SelectSingleNode("//@*[local-name()='HasExtendedXMP' and namespace-uri()='http://ns.adobe.com/xmp/note/']") != null) return null;

            XmlNodeList subjects = document.GetElementsByTagName("subject", Dc);
            if (subjects.Count != 1) return null;
            XmlNode subject = subjects[0];
            if (!IsElement(subject.ParentNode, "Description", Rdf) || !IsElement(subject.ParentNode.ParentNode, "RDF", Rdf)) return null;
            if (document.SelectSingleNode("//@*[local-name()='subject' and namespace-uri()='http://purl.org/dc/elements/1.1/']") != null) return null;

            XmlNodeList properties = subject.SelectNodes("*");
            if (properties.Count != 1) return null;
            XmlElement bag = properties[0] as XmlElement;
            if (!IsElement(bag, "Bag", Rdf) || bag.IsEmpty ||
                subject.SelectSingleNode("text()[normalize-space(.) != '']") != null ||
                bag.SelectSingleNode("text()[normalize-space(.) != '']") != null) return null;
            foreach (XmlNode item in bag.SelectNodes("*")) {
                if (!IsElement(item, "li", Rdf) || item.SelectSingleNode("*") != null || item.Attributes["resource", Rdf] != null ||
                    String.Equals(item.InnerText, tag, StringComparison.OrdinalIgnoreCase)) return null;
            }

            int bagEnd = FindBagEnd(xmp);
            if (bagEnd < 0) return null;
            string listItem = bag.Prefix.Length == 0 ? "li" : bag.Prefix + ":li";
            string insertion = "<" + listItem + ">" + SecurityElement.Escape(XmlConvert.VerifyXmlChars(tag)) + "</" + listItem + ">";
            int insertionBytes = Utf8.GetByteCount(insertion);

            // Consume only outer XML padding, keeping segment size and every other marker fixed.
            int paddingEnd = xmp.LastIndexOf("<?xpacket", StringComparison.Ordinal);
            int paddingStart = paddingEnd;
            while (paddingStart > 0 && IsXmlWhitespace(xmp[paddingStart - 1])) paddingStart--;
            if (paddingEnd - paddingStart < insertionBytes || paddingStart < bagEnd) return null;
            packetChangeOffset = Utf8.GetByteCount(xmp.Substring(0, bagEnd));
            return Utf8.GetBytes(insertion + xmp.Substring(bagEnd, paddingStart - bagEnd));
        }

        static bool IsElement(XmlNode node, string localName, string ns) {
            return node is XmlElement && node.LocalName == localName && node.NamespaceURI == ns;
        }

        static bool IsXmlWhitespace(char value) {
            return value == ' ' || value == '\t' || value == '\r' || value == '\n';
        }

        static XmlReader ReadXml(string xmp) {
            var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null };
            return XmlReader.Create(new StringReader(xmp), settings);
        }

        static int FindBagEnd(string xmp) {
            // XmlDocument identifies the subject. XmlReader supplies its closing tag's source position.
            using (XmlReader reader = ReadXml(xmp)) {
                int subjectDepth = -1;
                while (reader.Read()) {
                    if (reader.NodeType == XmlNodeType.Element && reader.LocalName == "subject" && reader.NamespaceURI == Dc) {
                        subjectDepth = reader.Depth;
                    }
                    if (subjectDepth < 0 || reader.NodeType != XmlNodeType.EndElement || reader.Depth != subjectDepth + 1 ||
                        reader.LocalName != "Bag" || reader.NamespaceURI != Rdf) continue;

                    IXmlLineInfo position = (IXmlLineInfo)reader;
                    int lineStart = 0;
                    for (int line = 1; line < position.LineNumber; line++) {
                        lineStart = xmp.IndexOfAny(LineBreaks, lineStart);
                        if (lineStart < 0) return -1;
                        if (xmp[lineStart++] == '\r' && lineStart < xmp.Length && xmp[lineStart] == '\n') lineStart++;
                    }
                    int offset = lineStart + position.LinePosition - 3;
                    return offset >= 0 && offset + 1 < xmp.Length && xmp[offset] == '<' && xmp[offset + 1] == '/' ? offset : -1;
                }
            }
            return -1;
        }
    }
}
'@ -ErrorAction Stop
    }

    return [SynthTag.JpegXmpPatch]::Create($OriginalPath, $StagedPath, $Tag)
}
