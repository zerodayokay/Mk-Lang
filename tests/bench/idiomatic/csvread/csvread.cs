// csvread, C#, idiomatic standard library.
// Why: TextFieldParser handles quoted fields using the .NET libraries.
// What: read UTF-8 through a capped stream and check every decoded field.
// How: turn off whitespace trimming and convert each string back to UTF-8
// in one reusable byte array. The weighted checksum uses ulong throughout.
using System;
using System.Globalization;
using System.IO;
using System.Text;
using Microsoft.VisualBasic.FileIO;

internal static class Program
{
    private sealed class Fragments(byte[] data, int step) : MemoryStream(data, writable: false)
    {
        public override int Read(byte[] buf, int off, int count) =>
            base.Read(buf, off, Math.Min(count, step));

        public override int Read(Span<byte> buf) =>
            base.Read(buf[..Math.Min(buf.Length, step)]);
    }

    private static ulong Mix(ulong z)
    {
        z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9UL;
        z = (z ^ (z >> 27)) * 0x94d049bb133111ebUL;
        return z ^ (z >> 31);
    }

    private static byte[] Input(int n, ulong seed)
    {
        var payload = new StringBuilder();
        for (int i = 0; i < 512; i++)
        {
            payload.Append("0123456789abcdef");
        }
        string large = payload.ToString();
        var buf = new StringBuilder();
        for (int i = 0; i < n; i++)
        {
            seed += 0x9e3779b97f4a7c15UL;
            ulong k = Mix(seed) & 63UL;
            if (k == 0)
            {
                buf.Append("invoice,\"").Append(large).Append("\",net\r\n");
            }
            else if (k < 16)
            {
                buf.Append("refund,\"a\"\"b\n松\",card\r\n");
            }
            else if (k < 32)
            {
                buf.Append("fee,,cash\r\n");
            }
            else
            {
                buf.Append("sale,\"Bristol, UK\",wire\r\n");
            }
        }
        return Encoding.UTF8.GetBytes(buf.ToString());
    }

    private static ulong Read(byte[] data, int step, int expected, byte[] bytes)
    {
        using var src = new Fragments(data, step);
        using var rows = new TextFieldParser(src, Encoding.UTF8, detectEncoding: false);
        rows.SetDelimiters(",");
        rows.HasFieldsEnclosedInQuotes = true;
        rows.TrimWhiteSpace = false;
        int count = 0;
        ulong pos = 0, sum = 0;
        while (rows.ReadFields() is string[] row)
        {
            if (row.Length != 3)
            {
                throw new InvalidDataException("field count");
            }
            foreach (string field in row)
            {
                int n = Encoding.UTF8.GetBytes(field, bytes);
                ulong value = 1;
                for (int i = 0; i < n; i++)
                {
                    value += (ulong)(i + 1) * ((ulong)bytes[i] + 1);
                }
                sum += ++pos * value;
            }
            count++;
        }
        if (count != expected)
        {
            throw new InvalidDataException("record count");
        }
        return sum;
    }

    private static void Main(string[] args)
    {
        int n = int.Parse(args[0], CultureInfo.InvariantCulture);
        int step = int.Parse(args[1], CultureInfo.InvariantCulture);
        int rounds = int.Parse(args[2], CultureInfo.InvariantCulture);
        ulong seed = ulong.Parse(args[3], CultureInfo.InvariantCulture);
        byte[] data = Input(n, seed);
        var bytes = new byte[8192];
        ulong total = 0;
        for (int r = 0; r < rounds; r++)
        {
            total += Read(data, step, n, bytes);
        }
        Console.WriteLine(total);
    }
}
