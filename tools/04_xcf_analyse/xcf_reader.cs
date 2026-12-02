using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Threading.Tasks;

namespace CToolsXcf {
    public class XcfLayerInfo {
        public string Name = "";
        public int Width;
        public int Height;
        public int TypeCode;
        public int OffsetX;
        public int OffsetY;
        public bool Visible = true;
        public bool IsGroup;
        public bool IsText;
        public bool HasMask;
        public bool IsEmpty;
        public bool IsOversized;
        public bool ExtendsOutside;
        public uint[] ItemPath;
        public long HierarchyOffset;
    }

    public class XcfFileInfo {
        public string Path = "";
        public string Name = "";
        public long FileSize;
        public bool IsGz;
        public bool IsValid;
        public string Error = "";
        public int Version;
        public int Width;
        public int Height;
        public int BaseType; // 0=RGB, 1=Gray, 2=Indexed
        public int PrecisionCode = 150;
        public string PrecisionText = "8-bit int";
        public int BitDepth = 8;
        public bool IsFloat;
        public bool IsLinear;
        public int CompressionCode = -1; // 0=None, 1=RLE, 2=zlib
        public string CompressionText = "unbekannt";
        public double DpiX = 72.0;
        public double DpiY = 72.0;
        public bool HasResolution;
        public string ColorProfile = "";
        public bool LayersInspected;
        public bool EmptyLayersChecked;
        public int LayerCount;
        public int GroupCount;
        public int HiddenLayers;
        public int OversizedLayers;
        public int OutOfBoundsLayers;
        public int MaxLayerW;
        public int MaxLayerH;
        public int EmptyLayers;
        public int TextLayers;
        public List<string> OversizedNames = new List<string>();
        public List<string> EmptyNames = new List<string>();
        public List<XcfLayerInfo> Layers = new List<XcfLayerInfo>();
    }

    public static class XcfReader {
        private static uint ReadU32(byte[] b, int o) {
            return ((uint)b[o] << 24) | ((uint)b[o + 1] << 16) | ((uint)b[o + 2] << 8) | (uint)b[o + 3];
        }
        private static int ReadI32(byte[] b, int o) {
            return (int)ReadU32(b, o);
        }
        private static ulong ReadU64(byte[] b, int o) {
            return ((ulong)ReadU32(b, o) << 32) | (ulong)ReadU32(b, o + 4);
        }
        private static float ReadF32(byte[] b, int o) {
            byte[] t = new byte[4] { b[o + 3], b[o + 2], b[o + 1], b[o] };
            return BitConverter.ToSingle(t, 0);
        }
        private static int ReadExact(Stream s, byte[] buf, int off, int count) {
            int total = 0;
            while (total < count) {
                int n = s.Read(buf, off + total, count - total);
                if (n <= 0) break;
                total += n;
            }
            return total;
        }
        private static bool SkipBytes(Stream s, long count, byte[] scratch) {
            if (count <= 0) return true;
            if (s.CanSeek) {
                long target = s.Position + count;
                if (target > s.Length) return false;
                s.Seek(target, SeekOrigin.Begin);
                return true;
            }
            long rem = count;
            while (rem > 0) {
                int step = (int)Math.Min(rem, scratch.Length);
                int got = ReadExact(s, scratch, 0, step);
                if (got < step) return false;
                rem -= got;
            }
            return true;
        }
        private static string ReadXcfString(Stream s, byte[] scratch, int maxBytes) {
            if (ReadExact(s, scratch, 0, 4) < 4) return null;
            uint len = ReadU32(scratch, 0);
            if (len == 0) return "";
            if (len > (uint)maxBytes) return null;
            byte[] sb = (len <= scratch.Length) ? scratch : new byte[len];
            if (ReadExact(s, sb, 0, (int)len) < (int)len) return null;
            int strBytes = (int)len;
            while (strBytes > 0 && sb[strBytes - 1] == 0) strBytes--;
            return Encoding.UTF8.GetString(sb, 0, strBytes);
        }
        private static string ExtractIccDescription(byte[] icc, int length) {
            try {
                if (length < 132) return "";
                uint tagCount = ReadU32(icc, 128);
                if (tagCount > 200) tagCount = 200;
                for (int i = 0; i < (int)tagCount; i++) {
                    int pos = 132 + i * 12;
                    if (pos + 12 > length) break;
                    if (icc[pos] == 'd' && icc[pos + 1] == 'e' && icc[pos + 2] == 's' && icc[pos + 3] == 'c') {
                        uint tOff = ReadU32(icc, pos + 4);
                        uint tLen = ReadU32(icc, pos + 8);
                        if (tOff + 12 > (uint)length || tLen < 12) return "";
                        int o = (int)tOff;
                        if (icc[o] == 'd' && icc[o + 1] == 'e' && icc[o + 2] == 's' && icc[o + 3] == 'c') {
                            uint aLen = ReadU32(icc, o + 8);
                            if (aLen == 0 || o + 12 + aLen > length) return "";
                            int n = (int)aLen;
                            while (n > 0 && icc[o + 12 + n - 1] == 0) n--;
                            return Encoding.ASCII.GetString(icc, o + 12, n).Trim();
                        }
                        if (icc[o] == 'm' && icc[o + 1] == 'l' && icc[o + 2] == 'u' && icc[o + 3] == 'c') {
                            uint recCount = ReadU32(icc, o + 8);
                            if (recCount == 0 || o + 28 > length) return "";
                            uint sLen = ReadU32(icc, o + 20);
                            uint sOff = ReadU32(icc, o + 24);
                            if (sLen == 0 || o + sOff + sLen > length) return "";
                            return Encoding.BigEndianUnicode.GetString(icc, (int)(o + sOff), (int)sLen).Trim('\0', ' ');
                        }
                    }
                }
            } catch { }
            return "";
        }

        private static void DecodePrecision(int code, XcfFileInfo info) {
            info.PrecisionCode = code;
            switch (code) {
                case 100: info.PrecisionText = "8-bit linear";  info.BitDepth = 8;  info.IsFloat = false; info.IsLinear = true;  break;
                case 150: info.PrecisionText = "8-bit int";     info.BitDepth = 8;  info.IsFloat = false; info.IsLinear = false; break;
                case 200: info.PrecisionText = "16-bit linear"; info.BitDepth = 16; info.IsFloat = false; info.IsLinear = true;  break;
                case 250: info.PrecisionText = "16-bit int";    info.BitDepth = 16; info.IsFloat = false; info.IsLinear = false; break;
                case 300: info.PrecisionText = "32-bit linear"; info.BitDepth = 32; info.IsFloat = false; info.IsLinear = true;  break;
                case 350: info.PrecisionText = "32-bit int";    info.BitDepth = 32; info.IsFloat = false; info.IsLinear = false; break;
                case 500: info.PrecisionText = "16-bit float";  info.BitDepth = 16; info.IsFloat = true;  info.IsLinear = true;  break;
                case 550: info.PrecisionText = "16-bit float";  info.BitDepth = 16; info.IsFloat = true;  info.IsLinear = false; break;
                case 600: info.PrecisionText = "32-bit float";  info.BitDepth = 32; info.IsFloat = true;  info.IsLinear = true;  break;
                case 650: info.PrecisionText = "32-bit float";  info.BitDepth = 32; info.IsFloat = true;  info.IsLinear = false; break;
                case 700: info.PrecisionText = "64-bit float";  info.BitDepth = 64; info.IsFloat = true;  info.IsLinear = true;  break;
                case 750: info.PrecisionText = "64-bit float";  info.BitDepth = 64; info.IsFloat = true;  info.IsLinear = false; break;
                default:  info.PrecisionText = "Code " + code;  info.BitDepth = 8;  break;
            }
        }

        private static bool IsSingleTileTransparent(byte[] buf, int start, int len, int tilePixels, int bpp, int compBytes, int compCode, bool isFloat, byte[] decompBuf) {
            if (compCode == 1) {
                int pos = start;
                int end = start + len;
                int firstAlphaPlane = bpp - compBytes;
                for (int plane = 0; plane < bpp; plane++) {
                    int rem = tilePixels;
                    bool isAlpha = (plane >= firstAlphaPlane);
                    bool isAlphaMsbFloat = (isFloat && plane == firstAlphaPlane);
                    while (rem > 0) {
                        if (pos >= end) return false;
                        int op = buf[pos++];
                        if (op <= 126) {
                            int run = op + 1;
                            if (pos >= end) return false;
                            byte val = buf[pos++];
                            if (isAlpha && (isAlphaMsbFloat ? ((val & 0x7F) != 0) : (val != 0))) return false;
                            rem -= run;
                        } else if (op == 127) {
                            if (pos + 2 >= end) return false;
                            int run = (buf[pos] << 8) | buf[pos + 1];
                            byte val = buf[pos + 2];
                            pos += 3;
                            if (run <= 0) return false;
                            if (isAlpha && (isAlphaMsbFloat ? ((val & 0x7F) != 0) : (val != 0))) return false;
                            rem -= run;
                        } else if (op == 128) {
                            if (pos + 1 >= end) return false;
                            int run = (buf[pos] << 8) | buf[pos + 1];
                            pos += 2;
                            if (run <= 0 || pos + run > end) return false;
                            if (isAlpha) {
                                for (int k = 0; k < run; k++) {
                                    byte val = buf[pos + k];
                                    if (isAlphaMsbFloat ? ((val & 0x7F) != 0) : (val != 0)) return false;
                                }
                            }
                            pos += run;
                            rem -= run;
                        } else {
                            int run = 256 - op;
                            if (pos + run > end) return false;
                            if (isAlpha) {
                                for (int k = 0; k < run; k++) {
                                    byte val = buf[pos + k];
                                    if (isAlphaMsbFloat ? ((val & 0x7F) != 0) : (val != 0)) return false;
                                }
                            }
                            pos += run;
                            rem -= run;
                        }
                    }
                }
                return true;
            } else if (compCode == 2) {
                if (len < 6 || (buf[start] & 0x0F) != 8) return false;
                int totalBytes = tilePixels * bpp;
                if (decompBuf.Length < totalBytes) decompBuf = new byte[totalBytes];
                try {
                    using (MemoryStream ms = new MemoryStream(buf, start + 2, len - 2, false))
                    using (DeflateStream ds = new DeflateStream(ms, CompressionMode.Decompress)) {
                        if (ReadExact(ds, decompBuf, 0, totalBytes) < totalBytes) return false;
                    }
                } catch { return false; }
                int firstAlphaPlane = bpp - compBytes;
                for (int plane = firstAlphaPlane; plane < bpp; plane++) {
                    bool isAlphaMsbFloat = (isFloat && plane == firstAlphaPlane);
                    int baseOff = plane * tilePixels;
                    for (int k = 0; k < tilePixels; k++) {
                        byte val = decompBuf[baseOff + k];
                        if (isAlphaMsbFloat ? ((val & 0x7F) != 0) : (val != 0)) return false;
                    }
                }
                return true;
            } else if (compCode == 0) {
                if (len < tilePixels * bpp) return false;
                int alphaOff = bpp - compBytes;
                for (int p = 0; p < tilePixels; p++) {
                    int pOff = start + p * bpp + alphaOff;
                    for (int cb = 0; cb < compBytes; cb++) {
                        byte v = buf[pOff + cb];
                        if ((isFloat && cb == 0) ? ((v & 0x7F) != 0) : (v != 0)) return false;
                    }
                }
                return true;
            }
            return false;
        }

        private static bool ProbeSingleTileOnDisk(FileStream fs, long fileLen, long[] tileOffs, int ntiles, int t, int tilesX, int tilesY, int lw, int lh, int bpp, int compBytes, int compCode, bool isFloat, int maxSingleTileBytes, byte[] chunkBuf, byte[] decompBuf) {
            int tx = t % tilesX;
            int ty = t / tilesX;
            int tw = (tx == tilesX - 1 && (lw % 64) != 0) ? (lw % 64) : 64;
            int th = (ty == tilesY - 1 && (lh % 64) != 0) ? (lh % 64) : 64;
            int tilePixels = tw * th;
            long off = tileOffs[t];
            long tLenLong = (t + 1 < ntiles && tileOffs[t + 1] > off)
                ? (tileOffs[t + 1] - off)
                : Math.Min(fileLen - off, (long)maxSingleTileBytes);
            if (tLenLong <= 0 || tLenLong > chunkBuf.Length) return false;
            int tLen = (int)tLenLong;
            fs.Seek(off, SeekOrigin.Begin);
            int got = ReadExact(fs, chunkBuf, 0, tLen);
            if (got <= 0) return false;
            return IsSingleTileTransparent(chunkBuf, 0, got, tilePixels, bpp, compBytes, compCode, isFloat, decompBuf);
        }

        private static bool CheckLayerEmpty(FileStream fs, long fileLen, int ptrSize, int compCode, bool isFloat, XcfLayerInfo lyr, byte[] scratch, byte[] chunkBuf, byte[] decompBuf) {
            if (lyr.Width <= 0 || lyr.Height <= 0) return true;
            if ((lyr.TypeCode & 1) == 0) return false; // No alpha channel -> 100% opaque
            if (lyr.HierarchyOffset <= 0 || lyr.HierarchyOffset + 12 + ptrSize > fileLen) return false;

            fs.Seek(lyr.HierarchyOffset, SeekOrigin.Begin);
            if (ReadExact(fs, scratch, 0, 12 + ptrSize) < 12 + ptrSize) return false;
            int bpp = ReadI32(scratch, 8);
            long level0 = (ptrSize == 8) ? (long)ReadU64(scratch, 12) : (long)ReadU32(scratch, 12);

            int numComp = (lyr.TypeCode == 1) ? 4 : 2;
            if (bpp < numComp || (bpp % numComp) != 0 || bpp > 64) return false;
            int compBytes = bpp / numComp;
            if (level0 <= 0 || level0 + 8 + ptrSize > fileLen) return false;

            fs.Seek(level0, SeekOrigin.Begin);
            if (ReadExact(fs, scratch, 0, 8) < 8) return false;
            int lw = ReadI32(scratch, 0);
            int lh = ReadI32(scratch, 4);
            if (lw <= 0 || lh <= 0) return true;

            int tilesX = (lw + 63) / 64;
            int tilesY = (lh + 63) / 64;
            long ntilesLong = (long)tilesX * (long)tilesY;
            if (ntilesLong <= 0 || ntilesLong > 2000000) return false;
            int ntiles = (int)ntilesLong;

            byte[] ptrBuf = new byte[ntiles * ptrSize];
            if (ReadExact(fs, ptrBuf, 0, ptrBuf.Length) < ptrSize) return false;

            long[] tileOffs = new long[ntiles];
            int actualTiles = 0;
            for (int i = 0; i < ntiles; i++) {
                long tp = (ptrSize == 8) ? (long)ReadU64(ptrBuf, i * 8) : (long)ReadU32(ptrBuf, i * 4);
                if (tp == 0) {
                    if (i == 0) return true;
                    break;
                }
                if (tp < 0 || tp >= fileLen) return false;
                tileOffs[actualTiles++] = tp;
            }
            if (actualTiles < ntiles) return false;

            int maxSingleTileBytes = 4096 * bpp * 2 + 512;
            if (chunkBuf.Length < maxSingleTileBytes) chunkBuf = new byte[Math.Max(131072, maxSingleTileBytes)];

            if (ntiles > 4) {
                int maxIdx = 0;
                long maxSz = -1;
                for (int i = 0; i < ntiles - 1; i++) {
                    long sz = tileOffs[i + 1] - tileOffs[i];
                    if (sz > maxSz) { maxSz = sz; maxIdx = i; }
                }
                int centerIdx = (tilesY / 2) * tilesX + (tilesX / 2);
                int q1 = (tilesY / 4) * tilesX + (tilesX / 4);
                int q2 = (tilesY / 4) * tilesX + ((3 * tilesX) / 4);
                int q3 = ((3 * tilesY) / 4) * tilesX + (tilesX / 4);
                int q4 = ((3 * tilesY) / 4) * tilesX + ((3 * tilesX) / 4);
                int[] probes = new int[] { maxIdx, centerIdx, q1, q2, q3, q4 };
                for (int p = 0; p < probes.Length; p++) {
                    int ti = probes[p];
                    if (ti >= 0 && ti < ntiles) {
                        if (!ProbeSingleTileOnDisk(fs, fileLen, tileOffs, ntiles, ti, tilesX, tilesY, lw, lh, bpp, compBytes, compCode, isFloat, maxSingleTileBytes, chunkBuf, decompBuf)) {
                            return false;
                        }
                    }
                }
            }

            int idx = 0;
            while (idx < ntiles) {
                long batchStart = tileOffs[idx];
                int batchEndIdx = idx;
                while (batchEndIdx + 1 < ntiles) {
                    long nextOff = tileOffs[batchEndIdx + 1];
                    long nextLen = (batchEndIdx + 2 < ntiles)
                        ? (tileOffs[batchEndIdx + 2] - nextOff)
                        : Math.Min(fileLen - nextOff, (long)maxSingleTileBytes);
                    if (nextOff < tileOffs[batchEndIdx] || nextLen <= 0 || (nextOff + nextLen - batchStart) > chunkBuf.Length) break;
                    batchEndIdx++;
                }

                long lastTileOff = tileOffs[batchEndIdx];
                long lastTileMaxLen = (batchEndIdx + 1 < ntiles)
                    ? (tileOffs[batchEndIdx + 1] - lastTileOff)
                    : Math.Min(fileLen - lastTileOff, (long)maxSingleTileBytes);
                int totalToRead = (int)(lastTileOff + lastTileMaxLen - batchStart);
                if (totalToRead <= 0 || totalToRead > chunkBuf.Length) return false;

                fs.Seek(batchStart, SeekOrigin.Begin);
                int gotBytes = ReadExact(fs, chunkBuf, 0, totalToRead);

                for (int t = idx; t <= batchEndIdx; t++) {
                    int tx = t % tilesX;
                    int ty = t / tilesX;
                    int tw = (tx == tilesX - 1 && (lw % 64) != 0) ? (lw % 64) : 64;
                    int th = (ty == tilesY - 1 && (lh % 64) != 0) ? (lh % 64) : 64;
                    int tilePixels = tw * th;

                    int relStart = (int)(tileOffs[t] - batchStart);
                    int tileLen = (t + 1 < ntiles)
                        ? (int)(tileOffs[t + 1] - tileOffs[t])
                        : (gotBytes - relStart);
                    if (relStart < 0 || tileLen <= 0 || relStart + tileLen > gotBytes) return false;

                    if (!IsSingleTileTransparent(chunkBuf, relStart, tileLen, tilePixels, bpp, compBytes, compCode, isFloat, decompBuf)) {
                        return false;
                    }
                }
                idx = batchEndIdx + 1;
            }
            return true;
        }

        public static XcfFileInfo Inspect(string filePath) {
            return Inspect(filePath, true);
        }

        public static XcfFileInfo Inspect(string filePath, bool checkEmptyLayers) {
            XcfFileInfo info = new XcfFileInfo();
            info.Path = filePath;
            FileInfo fi = new FileInfo(filePath);
            info.Name = fi.Name;
            info.FileSize = fi.Length;
            info.IsGz = fi.Name.EndsWith(".xcf.gz", StringComparison.OrdinalIgnoreCase);

            byte[] scratch = new byte[8192];
            byte[] chunkBuf = checkEmptyLayers ? new byte[131072] : null;
            byte[] decompBuf = checkEmptyLayers ? new byte[4096 * 16] : null;
            try {
                using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 16384)) {
                    Stream s = info.IsGz ? (Stream)new GZipStream(fs, CompressionMode.Decompress, true) : (Stream)fs;
                    try {
                        if (ReadExact(s, scratch, 0, 26) < 26) { info.Error = "Datei zu kurz für XCF-Header"; return info; }
                        string magic = Encoding.ASCII.GetString(scratch, 0, 13);
                        if (!magic.StartsWith("gimp xcf")) { info.Error = "Keine gültige GIMP-XCF-Signatur"; return info; }
                        info.IsValid = true;
                        if (magic.Length >= 13 && magic[9] == 'v') {
                            int v;
                            if (int.TryParse(magic.Substring(10, 3), out v)) info.Version = v;
                        }
                        info.Width = ReadI32(scratch, 14);
                        info.Height = ReadI32(scratch, 18);
                        info.BaseType = ReadI32(scratch, 22);

                        if (info.Version >= 4) {
                            if (ReadExact(s, scratch, 0, 4) < 4) return info;
                            DecodePrecision(ReadI32(scratch, 0), info);
                        } else {
                            DecodePrecision(150, info);
                        }

                        while (true) {
                            if (ReadExact(s, scratch, 0, 8) < 8) break;
                            uint pType = ReadU32(scratch, 0);
                            uint pLen = ReadU32(scratch, 4);
                            if (pType == 0) break;

                            long propStart = s.CanSeek ? s.Position : -1;
                            if (pType == 17 && pLen >= 1) {
                                if (ReadExact(s, scratch, 0, 1) == 1) info.CompressionCode = scratch[0];
                                if (!SkipBytes(s, (long)pLen - 1, scratch)) break;
                            } else if (pType == 19 && pLen >= 8) {
                                if (ReadExact(s, scratch, 0, 8) == 8) {
                                    float rx = ReadF32(scratch, 0);
                                    float ry = ReadF32(scratch, 4);
                                    if (rx >= 1f && rx <= 100000f && ry >= 1f && ry <= 100000f) {
                                        info.DpiX = Math.Round(rx, 1);
                                        info.DpiY = Math.Round(ry, 1);
                                        info.HasResolution = true;
                                    }
                                }
                                if (!SkipBytes(s, (long)pLen - 8, scratch)) break;
                            } else if (pType == 21 && pLen > 0 && pLen < 50 * 1024 * 1024) {
                                long bytesRead = 0;
                                while (bytesRead + 12 <= (long)pLen) {
                                    if (ReadExact(s, scratch, 0, 4) < 4) { bytesRead = (long)pLen; break; }
                                    uint nLen = ReadU32(scratch, 0);
                                    bytesRead += 4;
                                    if (nLen > 1024 || bytesRead + nLen + 8 > (long)pLen) break;
                                    string pName = "";
                                    if (nLen > 0) {
                                        if (ReadExact(s, scratch, 0, (int)nLen) < (int)nLen) break;
                                        bytesRead += nLen;
                                        int sn = (int)nLen;
                                        while (sn > 0 && scratch[sn - 1] == 0) sn--;
                                        pName = Encoding.UTF8.GetString(scratch, 0, sn);
                                    }
                                    if (ReadExact(s, scratch, 0, 8) < 8) break;
                                    uint pDataLen = ReadU32(scratch, 4);
                                    bytesRead += 8;
                                    if (bytesRead + pDataLen > (long)pLen) break;

                                    if (pName == "icc-profile" && pDataLen >= 132 && pDataLen <= 10 * 1024 * 1024) {
                                        int readIcc = (int)Math.Min(pDataLen, 65536);
                                        byte[] iccBuf = new byte[readIcc];
                                        if (ReadExact(s, iccBuf, 0, readIcc) == readIcc) {
                                            info.ColorProfile = ExtractIccDescription(iccBuf, readIcc);
                                        }
                                        if (!SkipBytes(s, (long)pDataLen - readIcc, scratch)) break;
                                    } else {
                                        if (!SkipBytes(s, (long)pDataLen, scratch)) break;
                                    }
                                    bytesRead += pDataLen;
                                }
                                if (s.CanSeek && propStart >= 0) s.Seek(propStart + pLen, SeekOrigin.Begin);
                                else if (bytesRead < (long)pLen) { if (!SkipBytes(s, (long)pLen - bytesRead, scratch)) break; }
                            } else {
                                if (!SkipBytes(s, (long)pLen, scratch)) break;
                            }
                        }

                        if (string.IsNullOrEmpty(info.ColorProfile)) {
                            if (info.BaseType == 1) info.ColorProfile = "GIMP Standard (Graustufen)";
                            else if (info.IsLinear) info.ColorProfile = "GIMP Built-in Linear sRGB";
                            else info.ColorProfile = "GIMP Built-in sRGB";
                        }

                        string innerComp = (info.CompressionCode == 0) ? "Keine"
                                         : (info.CompressionCode == 1) ? "RLE"
                                         : (info.CompressionCode == 2) ? "zlib"
                                         : (info.CompressionCode >= 0) ? ("Code " + info.CompressionCode) : "unbekannt";
                        info.CompressionText = info.IsGz ? ("Gzip (" + innerComp + ")") : innerComp;

                        if (checkEmptyLayers && !info.IsGz && s.CanSeek) {
                            info.LayersInspected = true;
                            int ptrSize = (info.Version >= 11) ? 8 : 4;
                            List<long> layerOffsets = new List<long>();
                            while (layerOffsets.Count < 10000) {
                                if (ReadExact(fs, scratch, 0, ptrSize) < ptrSize) break;
                                long ptr = (ptrSize == 8) ? (long)ReadU64(scratch, 0) : (long)ReadU32(scratch, 0);
                                if (ptr == 0) break;
                                if (ptr > 0 && ptr < info.FileSize) layerOffsets.Add(ptr);
                            }

                            double canvasArea = Math.Max(1.0, (double)info.Width * (double)info.Height);
                            uint topCounter = 0;

                            foreach (long lOff in layerOffsets) {
                                if (lOff + 16 > info.FileSize) continue;
                                fs.Seek(lOff, SeekOrigin.Begin);
                                if (ReadExact(fs, scratch, 0, 12) < 12) continue;

                                XcfLayerInfo lyr = new XcfLayerInfo();
                                lyr.Width = ReadI32(scratch, 0);
                                lyr.Height = ReadI32(scratch, 4);
                                lyr.TypeCode = ReadI32(scratch, 8);
                                if (lyr.Width < 0 || lyr.Height < 0 || lyr.Width > 500000 || lyr.Height > 500000) continue;

                                string lName = ReadXcfString(fs, scratch, 65536);
                                if (lName == null) continue;
                                lyr.Name = lName;

                                bool propsOk = true;
                                while (true) {
                                    if (ReadExact(fs, scratch, 0, 8) < 8) { propsOk = false; break; }
                                    uint lt = ReadU32(scratch, 0);
                                    uint ll = ReadU32(scratch, 4);
                                    if (lt == 0) break;
                                    long lpStart = fs.Position;
                                    if (lpStart + ll > info.FileSize) { propsOk = false; break; }

                                    if (lt == 8 && ll >= 4) {
                                        if (ReadExact(fs, scratch, 0, 4) == 4) lyr.Visible = (ReadU32(scratch, 0) != 0);
                                    } else if (lt == 15 && ll >= 8) {
                                        if (ReadExact(fs, scratch, 0, 8) == 8) {
                                            lyr.OffsetX = ReadI32(scratch, 0);
                                            lyr.OffsetY = ReadI32(scratch, 4);
                                        }
                                    } else if (lt == 26) {
                                        lyr.IsText = true;
                                    } else if (lt == 29) {
                                        lyr.IsGroup = true;
                                    } else if (lt == 30 && ll >= 4 && ll <= 1024 && (ll % 4) == 0) {
                                        int depth = (int)(ll / 4);
                                        if (ReadExact(fs, scratch, 0, (int)ll) == (int)ll) {
                                            lyr.ItemPath = new uint[depth];
                                            for (int d = 0; d < depth; d++) lyr.ItemPath[d] = ReadU32(scratch, d * 4);
                                        }
                                    } else if (lt == 21 && ll > 0 && ll < 10 * 1024 * 1024) {
                                        long br = 0;
                                        while (br + 12 <= (long)ll) {
                                            if (ReadExact(fs, scratch, 0, 4) < 4) break;
                                            uint nl = ReadU32(scratch, 0);
                                            br += 4;
                                            if (nl > 1024 || br + nl + 8 > (long)ll) break;
                                            string pn = "";
                                            if (nl > 0) {
                                                if (ReadExact(fs, scratch, 0, (int)nl) < (int)nl) break;
                                                br += nl;
                                                int sn = (int)nl;
                                                while (sn > 0 && scratch[sn - 1] == 0) sn--;
                                                pn = Encoding.UTF8.GetString(scratch, 0, sn);
                                            }
                                            if (ReadExact(fs, scratch, 0, 8) < 8) break;
                                            uint dl = ReadU32(scratch, 4);
                                            br += 8;
                                            if (pn == "gimp-text-layer") lyr.IsText = true;
                                            if (!SkipBytes(fs, (long)dl, scratch)) break;
                                            br += dl;
                                        }
                                    }
                                    fs.Seek(lpStart + ll, SeekOrigin.Begin);
                                }
                                if (!propsOk) continue;

                                if (lyr.ItemPath == null) {
                                    lyr.ItemPath = new uint[] { topCounter };
                                    topCounter++;
                                }

                                if (ReadExact(fs, scratch, 0, ptrSize * 2) == ptrSize * 2) {
                                    lyr.HierarchyOffset = (ptrSize == 8) ? (long)ReadU64(scratch, 0) : (long)ReadU32(scratch, 0);
                                    long maskOff = (ptrSize == 8) ? (long)ReadU64(scratch, ptrSize) : (long)ReadU32(scratch, ptrSize);
                                    lyr.HasMask = (maskOff > 0);
                                }
                                info.Layers.Add(lyr);
                            }

                            for (int i = 0; i < info.Layers.Count; i++) {
                                XcfLayerInfo lyr = info.Layers[i];
                                if (lyr.IsGroup) {
                                    info.GroupCount++;
                                    bool hasChild = false;
                                    for (int j = 0; j < info.Layers.Count; j++) {
                                        if (i == j) continue;
                                        uint[] cp = info.Layers[j].ItemPath;
                                        if (cp != null && cp.Length > lyr.ItemPath.Length) {
                                            bool match = true;
                                            for (int k = 0; k < lyr.ItemPath.Length; k++) {
                                                if (cp[k] != lyr.ItemPath[k]) { match = false; break; }
                                            }
                                            if (match) { hasChild = true; break; }
                                        }
                                    }
                                    if (!hasChild) {
                                        lyr.IsEmpty = true;
                                        info.EmptyLayers++;
                                        info.EmptyNames.Add("[Gruppe] " + lyr.Name);
                                    }
                                } else {
                                    info.LayerCount++;
                                    if (lyr.IsText) info.TextLayers++;
                                    if (!lyr.Visible) info.HiddenLayers++;
                                    if (lyr.Width > info.MaxLayerW) info.MaxLayerW = lyr.Width;
                                    if (lyr.Height > info.MaxLayerH) info.MaxLayerH = lyr.Height;

                                    if (!lyr.IsText && (lyr.OffsetX < 0 || lyr.OffsetY < 0 || (lyr.OffsetX + lyr.Width) > info.Width || (lyr.OffsetY + lyr.Height) > info.Height)) {
                                        lyr.ExtendsOutside = true;
                                        info.OutOfBoundsLayers++;
                                    }

                                    if (((double)lyr.Width * (double)lyr.Height) > (canvasArea * 1.5)) {
                                        lyr.IsOversized = true;
                                        info.OversizedLayers++;
                                        info.OversizedNames.Add(string.Format("{0} ({1}×{2} px)", lyr.Name, lyr.Width, lyr.Height));
                                    }

                                    if (checkEmptyLayers && CheckLayerEmpty(fs, info.FileSize, ptrSize, info.CompressionCode, info.IsFloat, lyr, scratch, chunkBuf, decompBuf)) {
                                        lyr.IsEmpty = true;
                                        info.EmptyLayers++;
                                        info.EmptyNames.Add(lyr.Name);
                                    }
                                }
                            }
                            if (checkEmptyLayers) {
                                info.EmptyLayersChecked = true;
                            }
                        }
                    } finally {
                        if (info.IsGz && s != null) s.Dispose();
                    }
                }
            } catch (Exception ex) {
                info.Error = ex.Message;
            }
            return info;
        }

        public static XcfFileInfo[] InspectBatch(string[] paths, int maxParallel) {
            return InspectBatch(paths, maxParallel, true);
        }

        public static XcfFileInfo[] InspectBatch(string[] paths, int maxParallel, bool checkEmptyLayers) {
            XcfFileInfo[] results = new XcfFileInfo[paths.Length];
            ParallelOptions opts = new ParallelOptions();
            opts.MaxDegreeOfParallelism = Math.Max(1, maxParallel);
            Parallel.For(0, paths.Length, opts, delegate(int i) {
                results[i] = Inspect(paths[i], checkEmptyLayers);
            });
            return results;
        }

        // Returns: 0 = patched in-place, 1 = already at target DPI, -1 = fallback to GIMP needed (.xcf.gz or missing PROP_RESOLUTION)
        public static int PatchDpiInPlace(string filePath, float dpiX, float dpiY) {
            if (string.IsNullOrEmpty(filePath) || filePath.EndsWith(".xcf.gz", StringComparison.OrdinalIgnoreCase)) {
                return -1;
            }
            byte[] hdr = new byte[30];
            byte[] propHdr = new byte[8];
            using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.ReadWrite, FileShare.None, 4096)) {
                if (ReadExact(fs, hdr, 0, 26) < 26) return -1;
                string magic = Encoding.ASCII.GetString(hdr, 0, 13);
                if (!magic.StartsWith("gimp xcf")) return -1;
                int version = 0;
                if (magic.Length >= 13 && magic[9] == 'v') {
                    int.TryParse(magic.Substring(10, 3), out version);
                }
                if (version >= 4) {
                    if (ReadExact(fs, hdr, 26, 4) < 4) return -1;
                }

                while (true) {
                    if (ReadExact(fs, propHdr, 0, 8) < 8) return -1;
                    uint pType = ReadU32(propHdr, 0);
                    uint pLen = ReadU32(propHdr, 4);
                    if (pType == 0) return -1; // PROP_END reached without PROP_RESOLUTION
                    long payloadPos = fs.Position;
                    if (payloadPos + pLen > fs.Length) return -1;

                    if (pType == 19 && pLen == 8) {
                        byte[] cur = new byte[8];
                        if (ReadExact(fs, cur, 0, 8) < 8) return -1;
                        float curX = ReadF32(cur, 0);
                        float curY = ReadF32(cur, 4);
                        if (Math.Abs(curX - dpiX) < 0.05f && Math.Abs(curY - dpiY) < 0.05f) {
                            return 1; // Already at target DPI
                        }
                        byte[] bx = BitConverter.GetBytes(dpiX);
                        byte[] by = BitConverter.GetBytes(dpiY);
                        byte[] outBytes = new byte[8] {
                            bx[3], bx[2], bx[1], bx[0],
                            by[3], by[2], by[1], by[0]
                        };
                        fs.Seek(payloadPos, SeekOrigin.Begin);
                        fs.Write(outBytes, 0, 8);
                        fs.Flush(true);
                        return 0;
                    }
                    fs.Seek(payloadPos + pLen, SeekOrigin.Begin);
                }
            }
        }
    }
}
