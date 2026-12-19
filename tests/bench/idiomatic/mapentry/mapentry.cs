// mapentry, C#, idiomatic standard library.
// Why: a dictionary can return a writable reference for either outcome.
// What: mapentry, C#, Dictionary<ulong, ulong> with the default fixed hash.
// How: grow from empty and finish with the reference before any later
// insertion. Sum the tokens in visit order with unsigned wraparound.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;

internal static class Program
{
    private static ulong Mix(ulong z)
    {
        z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9UL;
        z = (z ^ (z >> 27)) * 0x94d049bb133111ebUL;
        return z ^ (z >> 31);
    }

    private static ulong Round(int keys, int passes, ulong seed)
    {
        var ids = new Dictionary<ulong, ulong>();
        ulong sum = 0, pos = 0;
        for (int pass = 0; pass < passes; pass++)
        {
            ulong st = seed;
            for (int i = 0; i < keys; i++)
            {
                st += 0x9e3779b97f4a7c15UL;
                ulong k = Mix(st);
                pos++;
                ref ulong token = ref CollectionsMarshal.GetValueRefOrAddDefault(ids, k, out bool found);
                if (!found)
                {
                    token = Mix(k ^ pos);
                }
                sum += pos * token;
            }
        }
        return sum + (ulong)ids.Count;
    }

    private static void Main(string[] args)
    {
        int keys = int.Parse(args[0], CultureInfo.InvariantCulture);
        int passes = int.Parse(args[1], CultureInfo.InvariantCulture);
        int rounds = int.Parse(args[2], CultureInfo.InvariantCulture);
        ulong seed = ulong.Parse(args[3], CultureInfo.InvariantCulture);
        ulong total = 0;
        for (int i = 0; i < rounds; i++)
        {
            total += Round(keys, passes, seed + (ulong)i);
        }
        Console.WriteLine(total);
    }
}
