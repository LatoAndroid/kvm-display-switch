using System.Globalization;

namespace KvmDisplaySwitch.Core;

public sealed record CapabilitiesResult(string Status, ushort[] Inputs, string? Error = null)
{
    public static CapabilitiesResult Parse(string text)
    {
        var tokens = text.Replace("(", " ( ").Replace(")", " ) ")
            .Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        int root = tokens.FirstOrDefault() == "(" ? 1 : 0;
        int depth = root;
        bool inVcp = false;
        bool sawInputList = false;
        var inputs = new List<ushort>();
        var seen = new HashSet<ushort>();

        for (int index = root; index < tokens.Length && depth >= root; index++)
        {
            string token = tokens[index];
            bool opens = index + 1 < tokens.Length && tokens[index + 1] == "(";
            if (depth == root && token.Equals("vcp", StringComparison.OrdinalIgnoreCase) && opens)
            {
                inVcp = true;
                sawInputList = false;
            }
            else if (depth == root + 1 && inVcp && token == "60" && opens)
            {
                sawInputList = true;
                index += 2;
                int start = index;
                for (; index < tokens.Length && tokens[index] != ")"; index++)
                {
                    string value = tokens[index];
                    if (!value.All(char.IsAsciiHexDigit) ||
                        !ushort.TryParse(value, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out ushort code))
                        return Malformed();
                    if (seen.Add(code))
                        inputs.Add(code);
                }
                if (index == tokens.Length || index == start)
                    return Malformed();
            }
            else if (token == "(")
                depth++;
            else if (token == ")")
            {
                depth--;
                if (depth == root)
                    inVcp = false;
            }
        }

        if (inVcp && sawInputList)
            return Malformed();
        return new(inputs.Count == 0 ? "unsupported" : "ok", inputs.ToArray());
    }

    private static CapabilitiesResult Malformed() =>
        new("malformed", [], "The monitor returned an invalid VCP 0x60 input list.");
}
