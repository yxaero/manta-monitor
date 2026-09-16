using System;
using System.IO;

namespace MantaMonitor
{
    /// <summary>
    /// Reads a shipped file without caring whether it is on disk or inside the
    /// exe. Paths use forward slashes and are relative to the payload root, so
    /// "ui/assets/manta-logo.png" is the same string in both layouts and also
    /// matches the URL the panel asks for.
    /// </summary>
    internal static class Payload
    {
        public static bool Exists(string rel) =>
            Bundle.Has(rel) || File.Exists(OnDisk(rel));

        public static byte[] Bytes(string rel)
        {
            var embedded = Bundle.Read(rel);
            if (embedded != null) return embedded;
            string p = OnDisk(rel);
            return File.Exists(p) ? File.ReadAllBytes(p) : null;
        }

        public static string Text(string rel)
        {
            var b = Bytes(rel);
            if (b == null) throw new FileNotFoundException("payload file missing: " + rel);
            // Strip a UTF-8 BOM: WebView2 will render one as a stray character
            // at the top of the page, and it breaks a leading "use strict".
            int skip = b.Length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF ? 3 : 0;
            return System.Text.Encoding.UTF8.GetString(b, skip, b.Length - skip);
        }

        private static string OnDisk(string rel) =>
            Path.Combine(AppPaths.Payload, rel.Replace('/', Path.DirectorySeparatorChar));

        /// <summary>Content types for what ui/ actually contains, nothing more.</summary>
        public static string Mime(string rel)
        {
            int dot = rel.LastIndexOf('.');
            switch (dot < 0 ? "" : rel.Substring(dot).ToLowerInvariant())
            {
                case ".html": return "text/html; charset=utf-8";
                case ".css":  return "text/css; charset=utf-8";
                case ".js":   return "text/javascript; charset=utf-8";
                case ".json": return "application/json; charset=utf-8";
                case ".woff2":return "font/woff2";
                case ".png":  return "image/png";
                case ".svg":  return "image/svg+xml";
                case ".txt":  return "text/plain; charset=utf-8";
                default:      return "application/octet-stream";
            }
        }
    }
}
