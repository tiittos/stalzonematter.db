<#
  Stalzone Matter DB - builds / updates the local database (EU region)

  Data source: EXBO's official public database on GitHub
  https://github.com/EXBO-Studio/stalzone-database  (the "global" folder)

  Run: double-click update.cmd (or: powershell -File update.ps1)
  Optional: -SourceDir <an already downloaded "global" folder>  (skips the download)
            -ZipPath <a manually downloaded .zip of the repo>    (skips the download)
            -PricesFile <an already downloaded pricing-index.json> (skips that download)

  EU artefact prices: https://github.com/mzmrk/stalzone-market-history, a public
  archive of completed auction sales from EXBO's official API. If it can't be
  reached, the prices saved by the last update are kept.
  With your own EXBO API access, the sales of the last 14 days are read from
  https://eapi.stalzone.com too. prices.cmd (-PricesOnly) asks for it once and
  keeps it, encrypted by Windows, in exbo-key.xml. Besides the artefacts it reads
  the items in price-items.txt: the list made on the app's Prices page, which
  arrives through the clipboard ("Copy my list"), or typed by hand.

  Also reads, next to this script:
    appearance-fixes.txt  style/motif/paint lists checked in the game
    barter-offers.txt     barter offers seen in the game that the public data does not have
    cases.txt             cases and crates by season, with their items and drop chances
    price-items.txt       items to fetch EU prices for, besides the artefacts
#>
param(
    [string]$SourceDir = "",
    [string]$ZipPath = "",
    [string]$PricesFile = "",
    [switch]$PricesOnly,
    [string]$OutDir = $PSScriptRoot,
    [string]$KeyFile = (Join-Path $PSScriptRoot 'exbo-key.xml'),
    [string]$ListFile = (Join-Path $PSScriptRoot 'price-items.txt'),
    [string]$ListText = "",
    [string]$ApiBase = 'https://eapi.stalzone.com',
    [int]$PauseMs = 400,
    [string]$SalesFile = "",      # keeps the artefact sales between runs, so the next run only asks for the new ones
    [int]$Ahead = 4,              # requests on the way at the same time: EXBO needs seconds for each answer
    [string]$MarketFile = "",     # GitHub only: the prices of all other items that can be sold, read in turns
    [string]$HistoryDir = "",     # GitHub only: one small file per item with its typical price of each day
    [string]$EmissionFile = "",   # GitHub only: the emissions on the EU server, with their times
    [int]$MarketCount = 600,      # at most this many of those items in one run
    [double]$MaxMinutes = 0,      # stop asking EXBO after this long and save what was read (0 = no limit)
    [switch]$Unattended           # for the automatic updates: asks nothing, takes the key from EXBO_CLIENT_ID and EXBO_CLIENT_SECRET
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$started = Get-Date
$slowed = 0                       # how often EXBO answered "too many requests"
$limits = ''                      # what EXBO says about its limits, if it does
function Test-Time([double]$part = 1) { return $MaxMinutes -le 0 -or ((Get-Date) - $started).TotalMinutes -lt $MaxMinutes * $part }

$repo = 'EXBO-Studio/stalzone-database'

# The game's old international name is not used anywhere in the app: texts from the game data say STALZONE instead.
function Set-GameName([string]$text) {
    return [regex]::Replace($text, '(?i)stal[\s-]*craft', {
        param($m)
        if ($m.Value -cmatch '^[A-Z\s-]+$') { 'STALZONE' } elseif ($m.Value -cmatch '^[A-Z]') { 'Stalzone' } else { 'stalzone' }
    })
}
function Set-GameNameInData([string]$dir) {
    $plain = New-Object Text.UTF8Encoding $false
    $n = 0
    foreach ($f in [IO.Directory]::GetFiles($dir, '*.js', 'AllDirectories')) {
        $was = [IO.File]::ReadAllText($f, $plain)
        $now = Set-GameName $was
        if ($now -cne $was) { [IO.File]::WriteAllText($f, $now, $plain); $n++ }
    }
    if ($n) { Write-Host "The game's old name was replaced in $n file(s)." }
}

$priceUrl = 'https://raw.githubusercontent.com/mzmrk/stalzone-market-history/main/data/pricing-index.json'

Add-Type -AssemblyName System.Web.Extensions
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

if (-not ([System.Management.Automation.PSTypeName]'SzBuilder').Type) {
$code = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;

public static class SzBuilder
{
    static readonly HashSet<string> Langs = new HashSet<string> { "ru", "en", "es", "fr", "ko" };
    static readonly Regex SafeId = new Regex("^[A-Za-z0-9_-]+$");
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);

    static JavaScriptSerializer Ser()
    {
        var s = new JavaScriptSerializer();
        s.MaxJsonLength = int.MaxValue;
        s.RecursionLimit = 1000;
        return s;
    }

    static object ReadJson(string path)
    {
        return Ser().DeserializeObject(File.ReadAllText(path, Encoding.UTF8));
    }

    static string PickLang(Dictionary<string, object> lines)
    {
        if (lines == null) return null;
        object v;
        if (lines.TryGetValue("en", out v) && v is string) return (string)v;
        if (lines.TryGetValue("ru", out v) && v is string) return (string)v;
        foreach (var kv in lines) if (kv.Value is string) return (string)kv.Value;
        return null;
    }

    // Translation key of a field such as "name" or "title", if it is a translation.
    static string KeyOf(Dictionary<string, object> d, string field)
    {
        object v;
        if (d == null || !d.TryGetValue(field, out v)) return null;
        var t = v as Dictionary<string, object>;
        if (t == null || (t.ContainsKey("type") && (t["type"] as string) != "translation")) return null;
        return t.ContainsKey("key") ? t["key"] as string : null;
    }

    static double ToD(object v)
    {
        if (v == null) return 0;
        try { return Convert.ToDouble(v, System.Globalization.CultureInfo.InvariantCulture); } catch { return 0; }
    }

    // Flattens info blocks (including the detailed half of "grouped" blocks) into (block title key, element) pairs.
    static void Walk(object blocks, List<KeyValuePair<string, Dictionary<string, object>>> outp)
    {
        var l = blocks as IList;
        if (l == null) return;
        foreach (var b in l)
        {
            var bd = b as Dictionary<string, object>;
            if (bd == null) continue;
            if ((bd.ContainsKey("type") ? bd["type"] as string : null) == "grouped")
            {
                object det;
                if (!bd.TryGetValue("detailed", out det)) bd.TryGetValue("compact", out det);
                Walk(det, outp);
                continue;
            }
            object els;
            if (!bd.TryGetValue("elements", out els) || !(els is IList)) continue;
            string tk = KeyOf(bd, "title");
            foreach (var e in (IList)els)
            {
                var ed = e as Dictionary<string, object>;
                if (ed != null) outp.Add(new KeyValuePair<string, Dictionary<string, object>>(tk, ed));
            }
        }
    }

    // Reads what an attachment changes on a weapon: weight, stat modifiers (%), magazine values, zoom
    // and the names of the weapons it fits.
    static Dictionary<string, object> ReadMod(Dictionary<string, object> it, string slot, List<string> suitNames,
        Dictionary<string, Dictionary<string, object>> factorMeta)
    {
        var els = new List<KeyValuePair<string, Dictionary<string, object>>>();
        object blocks;
        it.TryGetValue("infoBlocks", out blocks);
        Walk(blocks, els);
        var mod = new Dictionary<string, object>();
        var f = new Dictionary<string, object>();
        mod["slot"] = slot;
        foreach (var kv in els)
        {
            var e = kv.Value;
            string et = e.ContainsKey("type") ? e["type"] as string : null;
            if (kv.Key == "weapon.lore.attachment.all_suitable_targets")
            {
                if (et == "item") { var nm = Simplify(e["name"]) as string; if (nm != null) suitNames.Add(nm); }
                continue;
            }
            string k = et == "key-value" ? KeyOf(e, "key") : KeyOf(e, "name");
            if (k == null) continue;
            object val;
            e.TryGetValue("value", out val);
            double v = ToD(val);
            if (k == "core.tooltip.info.weight") mod["w"] = v;
            else if (k == "weapon.tooltip.magazine.info.clip_size") mod["clip"] = v;
            else if (k == "weapon.tooltip.magazine.info.additive_clip_size") mod["addClip"] = v;
            else if (k == "weapon.tooltip.magazine.info.reload_time") mod["rl"] = v;
            else if (k == "weapon.tooltip.magazine.info.reload_time_tactical") mod["rlt"] = v;
            else if (k == "weapon.tooltip.sight.info.zoom") mod["zoom"] = Simplify(val);
            else if (et == "numeric" && k.StartsWith("weapon.stat_factor."))
            {
                f[k] = v;
                if (v != 0 && !factorMeta.ContainsKey(k))
                {
                    // How the game shows this modifier: its label, whether the shown sign is flipped
                    // (e.g. "Aim speed +20%" is stored as -20% aim time) and whether a positive raw value is good.
                    var fmt = e.ContainsKey("formatted") ? e["formatted"] as Dictionary<string, object> : null;
                    string shown = fmt != null ? Simplify(fmt["value"]) as string : null;
                    string color = fmt != null ? Get(fmt, "valueColor") : null;
                    if (shown != null && color != null)
                    {
                        bool shownNeg = shown.TrimStart().StartsWith("-");
                        bool green = string.Equals(color, "53C353", StringComparison.OrdinalIgnoreCase);
                        var m = new Dictionary<string, object>();
                        m["label"] = Simplify(e["name"]) as string ?? k;
                        m["inv"] = (v < 0) != shownNeg;
                        m["good"] = (v > 0) == green;
                        factorMeta[k] = m;
                    }
                }
            }
        }
        if (f.Count > 0) mod["f"] = f;
        return mod;
    }

    // The item's class from its tooltip ("core.handbook.category.weapon_style" -> "weapon_style").
    static string ClassOf(Dictionary<string, object> it)
    {
        var els = new List<KeyValuePair<string, Dictionary<string, object>>>();
        object blocks;
        it.TryGetValue("infoBlocks", out blocks);
        Walk(blocks, els);
        foreach (var kv in els)
        {
            var e = kv.Value;
            if ((e.ContainsKey("type") ? e["type"] as string : null) != "key-value" || KeyOf(e, "key") != "core.tooltip.info.category") continue;
            string c = KeyOf(e, "value");
            if (c != null && c.StartsWith("core.handbook.category.")) return c.Substring("core.handbook.category.".Length);
        }
        return null;
    }

    static List<string> SuitableNames(Dictionary<string, object> it)
    {
        var els = new List<KeyValuePair<string, Dictionary<string, object>>>();
        object blocks;
        it.TryGetValue("infoBlocks", out blocks);
        Walk(blocks, els);
        // "Suitable for:" is either the list's title or a text line inside the list, followed by the items
        var names = new List<string>();
        string lastTitle = null;
        bool on = false;
        foreach (var kv in els)
        {
            if (kv.Key != lastTitle) { lastTitle = kv.Key; on = false; }
            var e = kv.Value;
            string et = e.ContainsKey("type") ? e["type"] as string : null;
            if (et == "text") { string tk = KeyOf(e, "text"); on = tk == "weapon.lore.skin.all_suitable_targets" || tk == "weapon.lore.attachment.all_suitable_targets"; continue; }
            if (et != "item") continue;
            if (!on && kv.Key != "weapon.lore.skin.all_suitable_targets" && kv.Key != "weapon.lore.attachment.all_suitable_targets") continue;
            var nm = Simplify(e["name"]) as string;
            if (nm != null) names.Add(nm);
        }
        return names;
    }

    static readonly Regex StyleKey = new Regex(@"^item\.(?:style|motif)\.(wpn|arm|melee)\.(.+)\.name$");
    static readonly Regex UniqueKey = new Regex(@"^item\.camo\.unique_(wpn|arm)\.(.+)\.name$");
    static readonly Regex OwnKey = new Regex(@"^item\.(wpn|arm|melee)\.(.+)\.name$");
    // Internal codes that differ between a style and the item it is made for.
    // A target starting with "=" is the item's English name (for items whose internal name is only a number).
    // glock -> Glock 18X: every Glock style picture shows the 18X (optic-cut slide, extended magazine).
    static readonly string[][] CodeAlias = {
        new[] { "arm", "exomod", "exo_mod" }, new[] { "arm", "heavy", "albatros_heavy" },
        new[] { "wpn", "oldfal", "fal_old" }, new[] { "wpn", "m1014b", "m1014_breacher" },
        new[] { "wpn", "otl03", "otl" }, new[] { "wpn", "mr155", "mr155_ultima" }, new[] { "wpn", "glock", "glock18x" },
        new[] { "melee", "6x4", "=Object 6x4" }, new[] { "melee", "jagd", "=Jagdkommando" }, new[] { "melee", "iceaxe", "iceaxe_f" },
    };

    // Styles and motifs list no compatible items; their internal name holds the item's code
    // (item.style.wpn.famas_winter25 -> the weapon item.wpn.famas). Finds that item.
    static List<string> ResolveByCode(string kind, string code, Dictionary<string, List<string>> codes, Dictionary<string, List<string>> idsByName)
    {
        foreach (var a in CodeAlias)
            if (a[0] == kind && (code == a[1] || code.StartsWith(a[1] + "_")))
            {
                if (a[2].StartsWith("="))
                {
                    List<string> byName;
                    return idsByName.TryGetValue(a[2].Substring(1), out byName) ? new List<string>(byName) : new List<string>();
                }
                code = a[2] + code.Substring(a[1].Length);
                break;
            }
        string best = null;
        foreach (var c in codes.Keys)
        {
            int s = c.IndexOf(':');
            if (c.Substring(0, s) != kind) continue;
            string cc = c.Substring(s + 1);
            if ((code == cc || code.StartsWith(cc + "_")) && (best == null || c.Length > best.Length)) best = c;
        }
        if (best == null)
            foreach (var c in codes.Keys)
            {
                int s = c.IndexOf(':');
                if (c.Substring(0, s) == kind && code.EndsWith("_" + c.Substring(s + 1)) && (best == null || c.Length > best.Length)) best = c;
            }
        return best != null ? new List<string>(codes[best]) : new List<string>();
    }

    // ---- appearance-fixes.txt: the style/motif/paint lists the game itself shows for an item ----
    public static readonly List<string> Warnings = new List<string>();

    static string NormName(string s)
    {
        s = (s ?? "").Trim().ToLowerInvariant().Replace((char)0x2019, '\'').Replace((char)0x2018, '\'');   // curly apostrophes
        return Regex.Replace(s, @"\s+", " ");
    }

    static readonly Regex FixLine = new Regex(@"^(style|motif|paint)\s*(\+?=)\s*(.*)$", RegexOptions.IgnoreCase);

    // A look by id or in-game name; between looks of the same name, the one for this kind of item and slot.
    static string ResolveLook(string text, string slot, string kind, Dictionary<string, Dictionary<string, object>> cosm,
        Dictionary<string, List<string>> lookIds, out string error)
    {
        error = null;
        if (cosm.ContainsKey(text)) return text;
        List<string> ids;
        if (!lookIds.TryGetValue(NormName(text), out ids)) { error = "no style, motif or paint named \"" + text + "\""; return null; }
        var pick = ids;
        foreach (var test in new Func<string, bool>[] {
            id => (cosm[id]["kind"] as string) == kind,
            id => (cosm[id]["slot"] as string) == slot })
        {
            if (pick.Count == 1) break;
            var narrower = pick.FindAll(id => test(id));
            if (narrower.Count > 0) pick = narrower;
        }
        if (pick.Count == 1) return pick[0];
        error = "\"" + text + "\" is " + pick.Count + " different looks (" + string.Join(", ", pick.ToArray()) + "): write the id instead";
        return null;
    }

    // Applies the fixes on top of the fits found from the game data. Returns how many lists were applied.
    static int ApplyFixes(string path, Dictionary<string, Dictionary<string, object>> cosm, Dictionary<string, string> nameOf,
        Dictionary<string, string> kindOf, Dictionary<string, List<string>> checkedSlots)
    {
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return 0;
        string file = Path.GetFileName(path);
        var lookIds = new Dictionary<string, List<string>>();
        foreach (var id in cosm.Keys)
        {
            string n = NormName(nameOf.ContainsKey(id) ? nameOf[id] : id);
            List<string> l;
            if (!lookIds.TryGetValue(n, out l)) lookIds[n] = l = new List<string>();
            l.Add(id);
        }
        var targetIds = new Dictionary<string, List<string>>();
        foreach (var id in kindOf.Keys)
        {
            string n = NormName(nameOf[id]);
            List<string> l;
            if (!targetIds.TryGetValue(n, out l)) targetIds[n] = l = new List<string>();
            l.Add(id);
        }

        List<string> targets = null;
        int lineNo = 0, applied = 0;
        foreach (var raw in File.ReadAllLines(path, Encoding.UTF8))
        {
            lineNo++;
            string line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("#")) continue;
            string where = file + " line " + lineNo + ": ";
            if (line.StartsWith("[") && line.EndsWith("]"))
            {
                string name = line.Substring(1, line.Length - 2).Trim();
                targets = null;
                List<string> t;
                if (kindOf.ContainsKey(name)) targets = new List<string> { name };
                else if (targetIds.TryGetValue(NormName(name), out t)) targets = t;
                if (targets == null) Warnings.Add(where + "no weapon or armor named \"" + name + "\"");
                else if (targets.Count > 1)
                    Warnings.Add(where + "\"" + name + "\" is " + targets.Count + " items (" + string.Join(", ", targets.ToArray()) + "), fixed all of them; write [id] to pick one");
                continue;
            }
            var m = FixLine.Match(line);
            if (!m.Success) { Warnings.Add(where + "not understood: " + line); continue; }
            if (targets == null) continue;   // its [item] line was already reported
            string slot = m.Groups[1].Value.ToLowerInvariant();
            bool add = m.Groups[2].Value == "+=";
            var looks = new List<string>();
            foreach (var part in m.Groups[3].Value.Split(','))
            {
                string text = part.Trim();
                if (text.Length == 0) continue;
                string error;
                string id = ResolveLook(text, slot, kindOf[targets[0]], cosm, lookIds, out error);
                if (id == null) { Warnings.Add(where + error); continue; }
                if ((cosm[id]["slot"] as string) != slot)
                {
                    // the game is right: the look belongs to the slot it is shown in
                    Warnings.Add(where + "\"" + text + "\" was a " + cosm[id]["slot"] + ", now a " + slot + " (as listed here)");
                    cosm[id]["slot"] = slot;
                }
                if (!looks.Contains(id)) looks.Add(id);
            }
            foreach (var t in targets)
            {
                if (!add) foreach (var c in cosm.Values) if ((c["slot"] as string) == slot) ((List<string>)c["suit"]).Remove(t);
                foreach (var id in looks) { var s = (List<string>)cosm[id]["suit"]; if (!s.Contains(t)) s.Add(t); }
                List<string> cs;
                if (!checkedSlots.TryGetValue(t, out cs)) checkedSlots[t] = cs = new List<string>();
                if (!cs.Contains(slot)) cs.Add(slot);
            }
            applied++;
        }
        return applied;
    }

    // ---- barter-offers.txt: offers seen in the game that the public data does not have ----
    static readonly Regex OfferLine = new Regex(@"^(offer|money)\s*=\s*(.*)$", RegexOptions.IgnoreCase);
    static readonly Regex OfferPart = new Regex(@"\G\s*(.+?)\s+x\s*(\d+)\s*(?:,|$)", RegexOptions.IgnoreCase);   // "Name x5" (names may hold commas)

    // Finds an item by its id or its English name: resolve(text, where) -> id, or null and a warning.
    static Func<string, string, string> ItemFinder(Dictionary<string, string> nameOf, Dictionary<string, string> kindOf)
    {
        var idsByName = new Dictionary<string, List<string>>();
        foreach (var kv in nameOf)
        {
            List<string> l;
            string n = NormName(kv.Value);
            if (!idsByName.TryGetValue(n, out l)) idsByName[n] = l = new List<string>();
            l.Add(kv.Key);
        }
        return (text, where) =>
        {
            if (nameOf.ContainsKey(text)) return text;
            List<string> ids;
            if (!idsByName.TryGetValue(NormName(text), out ids)) { Warnings.Add(where + "no item named \"" + text + "\""); return null; }
            if (ids.Count > 1) { var main = ids.FindAll(x => kindOf.ContainsKey(x)); if (main.Count > 0) ids = main; }
            if (ids.Count == 1) return ids[0];
            Warnings.Add(where + "\"" + text + "\" is " + ids.Count + " different items (" + string.Join(", ", ids.ToArray()) + "): write the id instead");
            return null;
        };
    }

    // Returns item id -> its offers, in the same shape as the offers of the game data.
    static Dictionary<string, object> ReadOffers(string path, Func<string, string, string> resolve)
    {
        var found = new Dictionary<string, object>();
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return found;
        string file = Path.GetFileName(path);

        string target = null;
        bool inItem = false;
        Dictionary<string, object> last = null;
        int lineNo = 0;
        foreach (var raw in File.ReadAllLines(path, Encoding.UTF8))
        {
            lineNo++;
            string line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("#")) continue;
            string where = file + " line " + lineNo + ": ";
            if (line.StartsWith("[") && line.EndsWith("]"))
            {
                target = resolve(line.Substring(1, line.Length - 2).Trim(), where);
                inItem = true;
                last = null;
                continue;
            }
            var m = OfferLine.Match(line);
            if (!m.Success) { Warnings.Add(where + "not understood: " + line); continue; }
            if (!inItem) { Warnings.Add(where + "write the [Item name] line first"); continue; }
            if (target == null) continue;   // its [item] line was already reported
            string text2 = m.Groups[2].Value.Trim();
            if (m.Groups[1].Value.ToLowerInvariant() == "money")
            {
                long cost;
                if (last == null) Warnings.Add(where + "\"money\" belongs under a (correct) \"offer\" line");
                else if (!long.TryParse(Regex.Replace(text2, @"[\s,.]", ""), out cost)) Warnings.Add(where + "not a number: " + text2);
                else { last["cost"] = cost; last["currency"] = "money"; }
                continue;
            }
            // an offer with a mistake in it is left out completely: half an offer would be misleading
            last = null;
            var need = new List<object>();
            int end = 0;
            bool ok = true;
            foreach (Match p in OfferPart.Matches(text2))
            {
                end = p.Index + p.Length;
                string id = resolve(p.Groups[1].Value.Trim(), where);
                int amount;
                if (id == null || !int.TryParse(p.Groups[2].Value, out amount)) { ok = false; continue; }
                need.Add(new Dictionary<string, object> { { "item", id }, { "amount", amount } });
            }
            if (end < text2.Length) { Warnings.Add(where + "not understood: \"" + text2.Substring(end).Trim() + "\" (write it as: Name x5)"); ok = false; }
            if (need.Count == 0 || !ok) { Warnings.Add(where + "this offer was left out"); continue; }
            last = new Dictionary<string, object> { { "requiredItems", need } };
            object have;
            if (!found.TryGetValue(target, out have)) found[target] = have = new List<object>();
            ((List<object>)have).Add(last);
        }
        return found;
    }

    // ---- cases.txt: cases and crates by season (the public data has neither contents nor odds) ----
    static readonly Regex CaseWord = new Regex(@"^(RULE|SEASON|CASE|LIST|RULES|POST|NOTE)\s+(.+)$");
    static readonly Regex CaseTier = new Regex(@"^([^=]+?)\s*(?:\(([^)=]+)\))?\s*=\s*(.+)$");
    static readonly Regex CaseAmount = new Regex(@"\s+x(\d[\d-]*\+?)$");

    static Dictionary<string, object> ReadCases(string path, Func<string, string, string> resolve, out int nCases)
    {
        nCases = 0;
        var rules = new Dictionary<string, object>();
        var seasons = new List<object>();
        var result = new Dictionary<string, object> { { "rules", rules }, { "seasons", seasons } };
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return result;
        string file = Path.GetFileName(path);

        Action<string, List<object>, string> addItems = (text, items, where) =>
        {
            foreach (var part in text.Split('|'))
            {
                string s = part.Trim();
                if (s.Length == 0) continue;
                var it = new Dictionary<string, object>();
                if (s.EndsWith("?")) { it["unsure"] = true; s = s.Substring(0, s.Length - 1).Trim(); }
                int at = s.IndexOf(" @");
                if (at > 0) { it["odds"] = s.Substring(at + 2).Trim(); s = s.Substring(0, at).Trim(); }
                var am = CaseAmount.Match(s);
                if (am.Success) { it["x"] = am.Groups[1].Value; s = s.Substring(0, am.Index).Trim(); }
                if (s.StartsWith("*")) it["text"] = s.Substring(1).Trim();
                else
                {
                    string id = resolve(s.StartsWith("#") ? s.Substring(1) : s, where);
                    if (id != null) it["id"] = id; else it["text"] = s;   // reported, but never dropped from the list
                }
                items.Add(it);
            }
        };

        List<object> cases = null, tiers = null, lastItems = null;
        Dictionary<string, object> cur = null;
        int lineNo = 0;
        foreach (var raw in File.ReadAllLines(path, Encoding.UTF8))
        {
            lineNo++;
            string line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("#")) continue;
            string where = file + " line " + lineNo + ": ";
            var m = CaseWord.Match(line);
            if (m.Success)
            {
                string word = m.Groups[1].Value;
                string rest = m.Groups[2].Value.Trim();
                var f = new List<string>();
                foreach (var p in rest.Split('|')) f.Add(p.Trim());
                if (word == "RULE")
                {
                    if (f.Count < 2) { Warnings.Add(where + "write it as: RULE id | text"); continue; }
                    object l;
                    if (!rules.TryGetValue(f[0], out l)) rules[f[0]] = l = new List<object>();
                    ((List<object>)l).Add(f[1]);
                    continue;
                }
                if (word == "SEASON")
                {
                    cases = new List<object>();
                    seasons.Add(new Dictionary<string, object> { { "n", f[0] }, { "when", f.Count > 1 ? f[1] : "" }, { "cases", cases } });
                    cur = null; lastItems = null;
                    continue;
                }
                if (word == "CASE")
                {
                    if (cases == null) { Warnings.Add(where + "write a SEASON line first"); continue; }
                    tiers = new List<object>();
                    cur = new Dictionary<string, object> { { "n", f[0] }, { "kind", f.Count > 1 ? f[1] : "event" }, { "date", f.Count > 2 ? f[2] : "" },
                        { "price", f.Count > 3 ? f[3] : "" }, { "list", "partial" }, { "notes", new List<object>() }, { "tiers", tiers } };
                    cases.Add(cur);
                    lastItems = null;
                    nCases++;
                    continue;
                }
                if (cur == null) { Warnings.Add(where + "write a CASE line first"); continue; }
                if (word == "NOTE") ((List<object>)cur["notes"]).Add(rest);
                else if (word == "POST") cur["post"] = rest;
                else if (word == "LIST")
                {
                    if (rest != "complete" && rest != "partial" && rest != "none") Warnings.Add(where + "LIST is complete, partial or none");
                    else cur["list"] = rest;
                }
                else
                {
                    if (!rules.ContainsKey(rest)) Warnings.Add(where + "no RULE named \"" + rest + "\"");
                    else cur["rules"] = rest;
                }
                continue;
            }
            if (cur == null) { Warnings.Add(where + "write a CASE line first"); continue; }
            if (line.StartsWith("+"))
            {
                if (lastItems == null) Warnings.Add(where + "a line with + continues a tier, but there is none above it");
                else addItems(line.Substring(1), lastItems, where);
                continue;
            }
            m = CaseTier.Match(line);
            if (!m.Success) { Warnings.Add(where + "not understood: " + line); continue; }
            lastItems = new List<object>();
            var tier = new Dictionary<string, object> { { "n", m.Groups[1].Value.Trim() }, { "items", lastItems } };
            if (m.Groups[2].Success) tier["odds"] = m.Groups[2].Value.Trim();
            tiers.Add(tier);
            addItems(m.Groups[3].Value, lastItems, where);
        }
        return result;
    }

    static bool AllLangKeys(Dictionary<string, object> d)
    {
        if (d.Count == 0) return false;
        foreach (var k in d.Keys) if (!Langs.Contains(k)) return false;
        return true;
    }

    // Turns the multi-language game JSON into a compact English-only tree.
    public static object Simplify(object n)
    {
        var d = n as Dictionary<string, object>;
        if (d != null)
        {
            if (d.Count == 0) return null;
            object t;
            d.TryGetValue("type", out t);
            string type = t as string;

            if (type == "translation")
            {
                object lines;
                string s = null;
                if (d.TryGetValue("lines", out lines)) s = PickLang(lines as Dictionary<string, object>);
                if (s == null && d.ContainsKey("key")) s = d["key"] as string;
                return s ?? "";
            }
            if (type == "text" && d.Count == 2 && d.ContainsKey("text") && d["text"] is string) return d["text"];
            if (type == "show-all-toggle") return null;
            if (AllLangKeys(d)) return PickLang(d);

            // The game's internal stat keys are kept ("k" on stats, "tk" on list titles):
            // the Workshop uses them to apply attachment modifiers to the right stats.
            string statKey = (type == "numeric" || type == "range") ? KeyOf(d, "name") : type == "key-value" ? KeyOf(d, "key") : null;
            string titleKey = type == "list" ? KeyOf(d, "title") : null;

            var r = new Dictionary<string, object>();
            foreach (var kv in d)
            {
                if (kv.Key == "args") continue;
                var v = Simplify(kv.Value);
                if (v == null) continue;
                if (kv.Key == "title" && (v as string) == "") continue;
                r[kv.Key] = v;
            }
            if (type == "list")
            {
                object el;
                if (!r.TryGetValue("elements", out el) || ((IList)el).Count == 0) return null;
            }
            if (statKey != null) r["k"] = statKey;
            if (titleKey != null) r["tk"] = titleKey;
            return r.Count == 0 ? null : r;
        }

        var l = n as IList;
        if (l != null && !(n is string))
        {
            var r = new List<object>();
            foreach (var x in l)
            {
                var xd = x as Dictionary<string, object>;
                if (xd != null && (xd.ContainsKey("type") && (xd["type"] as string) == "grouped"))
                {
                    // grouped = compact + detailed view of the same stats: keep the detailed one
                    object src;
                    if (!xd.TryGetValue("detailed", out src)) xd.TryGetValue("compact", out src);
                    var inner = Simplify(src) as IList;
                    if (inner != null) foreach (var y in inner) r.Add(y);
                    continue;
                }
                var v = Simplify(x);
                if (v != null) r.Add(v);
            }
            return r;
        }
        return n;
    }

    // Records leaf differences between base and variant; false if the shapes differ.
    static bool Diff(object a, object b, string path, List<object> outp)
    {
        var da = a as Dictionary<string, object>;
        var db = b as Dictionary<string, object>;
        if (da != null || db != null)
        {
            if (da == null || db == null || da.Count != db.Count) return false;
            foreach (var kv in da)
            {
                object bv;
                if (!db.TryGetValue(kv.Key, out bv)) return false;
                if (!Diff(kv.Value, bv, path + "." + kv.Key, outp)) return false;
            }
            return true;
        }
        var la = a as IList;
        var lb = b as IList;
        if ((la != null && !(a is string)) || (lb != null && !(b is string)))
        {
            if (la == null || lb == null || la.Count != lb.Count) return false;
            for (int i = 0; i < la.Count; i++)
                if (!Diff(la[i], lb[i], path + "." + i, outp)) return false;
            return true;
        }
        if (!Equals(a, b)) outp.Add(new object[] { path.TrimStart('.'), b });
        return true;
    }

    static string SafeJoin(string root, string rel)
    {
        rel = rel.Replace('\\', '/').TrimStart('/');
        if (rel.Contains("..") || rel.Contains(":")) throw new Exception("Unsafe path: " + rel);
        return Path.Combine(root, rel.Replace('/', Path.DirectorySeparatorChar));
    }

    static string Get(Dictionary<string, object> d, string k)
    {
        object v;
        return d != null && d.TryGetValue(k, out v) ? v as string : null;
    }

    public static void ExtractGlobal(string zipPath, string dest)
    {
        using (var z = ZipFile.OpenRead(zipPath))
        {
            foreach (var e in z.Entries)
            {
                var full = e.FullName.Replace('\\', '/');
                int s = full.IndexOf('/');
                if (s < 0) continue;
                var rest = full.Substring(s + 1);
                if (!rest.StartsWith("global/")) continue;
                rest = rest.Substring(7);
                if (rest.Length == 0 || rest.EndsWith("/")) continue;
                var target = SafeJoin(dest, rest);
                Directory.CreateDirectory(Path.GetDirectoryName(target));
                e.ExtractToFile(target, true);
            }
        }
    }

    public static string Build(string g, string outDir, string sourceInfo, string fixesPath, string offersPath, string casesPath)
    {
        var ser = Ser();
        string dataDir = Path.Combine(outDir, "data");
        string itemsDir = Path.Combine(dataDir, "items");
        string iconsOut = Path.Combine(outDir, "icons");
        if (Directory.Exists(itemsDir)) Directory.Delete(itemsDir, true);
        if (Directory.Exists(iconsOut)) Directory.Delete(iconsOut, true);
        Directory.CreateDirectory(itemsDir);

        var listing = (IList)ReadJson(Path.Combine(g, "listing.json"));
        var rows = new List<object>();
        int nVariants = 0, nIcons = 0, nFull = 0;

        // Workshop data: attachments, what they fit, and how their modifiers are shown
        var mods = new Dictionary<string, object>();
        var modSuitNames = new Dictionary<string, List<string>>();
        var weaponIdsByName = new Dictionary<string, List<string>>();
        var factorMeta = new Dictionary<string, Dictionary<string, object>>();
        // Appearance: styles, motifs and paints for weapons and armor
        var targetIdsByName = new Dictionary<string, List<string>>();   // weapons + armor
        var codes = new Dictionary<string, List<string>>();             // "wpn:famas" -> ids
        var cosm = new Dictionary<string, Dictionary<string, object>>();
        var cosmSuitNames = new Dictionary<string, List<string>>();
        var cosmCode = new Dictionary<string, string[]>();
        var kindOf = new Dictionary<string, string>();
        var nameOf = new Dictionary<string, string>();

        foreach (var o in listing)
        {
            var e = (Dictionary<string, object>)o;
            string data = Get(e, "data");
            if (data == null) continue;
            string itemPath = SafeJoin(g, data);
            if (!File.Exists(itemPath)) continue;

            var it = (Dictionary<string, object>)ReadJson(itemPath);
            string id = Get(it, "id");
            if (id == null || !SafeId.IsMatch(id)) continue;

            string cat = Get(it, "category") ?? "";
            string name = Simplify(it["name"]) as string ?? id;
            string color = Get(it, "color") ?? "DEFAULT";
            nameOf[id] = name;
            object st;
            string state = it.TryGetValue("status", out st) ? Get(st as Dictionary<string, object>, "state") : null;

            string iconRel = null;
            string icon = Get(e, "icon");
            if (icon != null)
            {
                string src = SafeJoin(g, icon);
                if (File.Exists(src))
                {
                    iconRel = icon.Replace('\\', '/').TrimStart('/');
                    string dst = SafeJoin(outDir, iconRel);
                    Directory.CreateDirectory(Path.GetDirectoryName(dst));
                    File.Copy(src, dst, true);
                    nIcons++;
                }
            }

            string nameKey = KeyOf(it, "name") ?? "";
            if (cat.StartsWith("weapon/") || cat.StartsWith("armor/"))
            {
                List<string> ids;
                if (cat.StartsWith("weapon/"))
                {
                    if (!weaponIdsByName.TryGetValue(name, out ids)) weaponIdsByName[name] = ids = new List<string>();
                    ids.Add(id);
                }
                if (!targetIdsByName.TryGetValue(name, out ids)) targetIdsByName[name] = ids = new List<string>();
                ids.Add(id);
                kindOf[id] = cat.StartsWith("armor/") ? "arm" : cat == "weapon/melee" ? "melee" : "wpn";
                var om = OwnKey.Match(nameKey);
                if (om.Success)
                {
                    string ck = om.Groups[1].Value + ":" + om.Groups[2].Value;
                    if (!codes.TryGetValue(ck, out ids)) codes[ck] = ids = new List<string>();
                    ids.Add(id);
                }
            }
            else if (cat.StartsWith("other"))
            {
                string cls = ClassOf(it) ?? "";
                string slot = null, kind = null;
                if (cls == "weapon_style" || cls == "armor_style" || cls == "melee_style") slot = "style";
                else if (cls == "weapon_motif" || cls == "armor_motif" || cls == "melee_motif") slot = "motif";
                else if (cls == "skins") slot = nameKey.StartsWith("item.style.") ? "style" : "paint";
                if (slot != null)
                {
                    if (cls.StartsWith("weapon_")) kind = "wpn";
                    else if (cls.StartsWith("armor_")) kind = "arm";
                    else if (cls.StartsWith("melee_")) kind = "melee";
                    var sm = StyleKey.Match(nameKey);
                    if (!sm.Success) sm = UniqueKey.Match(nameKey);
                    if (!sm.Success) sm = OwnKey.Match(nameKey);   // e.g. item.wpn.aksu_main, a look for item.wpn.aksu
                    if (sm.Success)
                    {
                        if (kind == null) kind = sm.Groups[1].Value;
                        cosmCode[id] = new[] { sm.Groups[1].Value, sm.Groups[2].Value };
                    }
                    var c = new Dictionary<string, object>();
                    c["slot"] = slot;
                    if (kind != null) c["kind"] = kind;
                    // style and motif pictures show the customized item itself
                    if (nameKey.StartsWith("item.style.") || nameKey.StartsWith("item.motif.") || nameKey.StartsWith("item.mtl.")) c["pic"] = true;
                    cosm[id] = c;
                    cosmSuitNames[id] = SuitableNames(it);
                }
            }
            else if (cat.StartsWith("attachment/"))
            {
                var names = new List<string>();
                mods[id] = ReadMod(it, cat.Substring("attachment/".Length), names, factorMeta);
                modSuitNames[id] = names;
            }

            object blocks = Simplify(it.ContainsKey("infoBlocks") ? it["infoBlocks"] : new object[0]);
            var item = new Dictionary<string, object>();
            item["id"] = id;
            item["name"] = name;
            item["cat"] = cat;
            item["color"] = color;
            item["state"] = state;
            item["icon"] = iconRel;
            item["blocks"] = blocks;

            string vdir = Path.Combine(Path.Combine(Path.GetDirectoryName(itemPath), "_variants"), id);
            if (Directory.Exists(vdir))
            {
                var files = new List<KeyValuePair<int, string>>();
                foreach (var f in Directory.GetFiles(vdir, "*.json"))
                {
                    int num;
                    if (int.TryParse(Path.GetFileNameWithoutExtension(f), out num)) files.Add(new KeyValuePair<int, string>(num, f));
                }
                files.Sort((x, y) => x.Key.CompareTo(y.Key));
                // Each variant is stored as the changes from the previous level (base -> +1 -> +2 ...)
                var variants = new List<object>();
                object prev = blocks;
                foreach (var f in files)
                {
                    var vj = (Dictionary<string, object>)ReadJson(f.Value);
                    object vb = Simplify(vj.ContainsKey("infoBlocks") ? vj["infoBlocks"] : new object[0]);
                    var diffs = new List<object>();
                    var v = new Dictionary<string, object>();
                    v["n"] = f.Key;
                    if (Diff(prev, vb, "", diffs)) v["d"] = diffs;
                    else { v["full"] = vb; nFull++; }
                    prev = vb;
                    variants.Add(v);
                    nVariants++;
                }
                if (variants.Count > 0) item["variants"] = variants;
            }

            File.WriteAllText(Path.Combine(itemsDir, id + ".js"), "SZ_ITEM(" + ser.Serialize(item) + ");", Utf8);
            rows.Add(new object[] { id, name, cat, color, state, iconRel });
        }

        var core = new Dictionary<string, object>();
        var meta = new Dictionary<string, object>();
        meta["built"] = DateTime.Now.ToString("yyyy-MM-dd HH:mm");
        meta["source"] = sourceInfo;
        meta["items"] = rows.Count;
        core["meta"] = meta;
        core["listing"] = rows;
        foreach (var pair in new[] { new[] { "barter", "barter_recipes.json" }, new[] { "hideout", "hideout_recipes.json" }, new[] { "achievements", "achievements.json" } })
        {
            string p = Path.Combine(g, pair[1]);
            core[pair[0]] = File.Exists(p) ? Simplify(ReadJson(p)) : null;
        }
        var findItem = ItemFinder(nameOf, kindOf);
        var handOffers = ReadOffers(offersPath, findItem);
        core["handOffers"] = handOffers;
        Directory.CreateDirectory(dataDir);
        File.WriteAllText(Path.Combine(dataDir, "core.js"), "var SZ_CORE = " + ser.Serialize(core) + ";", Utf8);
        int nCases;
        var caseData = ReadCases(casesPath, findItem, out nCases);
        File.WriteAllText(Path.Combine(dataDir, "cases.js"), "var SZ_CASES = " + ser.Serialize(caseData) + ";", Utf8);

        // Attachments only list the weapons they fit by name: turn those names into weapon ids.
        int nLinks = 0;
        foreach (var kv in modSuitNames)
        {
            var ids = new List<string>();
            foreach (var n in kv.Value)
            {
                List<string> wids;
                if (weaponIdsByName.TryGetValue(n, out wids)) foreach (var w in wids) if (!ids.Contains(w)) ids.Add(w);
            }
            ((Dictionary<string, object>)mods[kv.Key])["suit"] = ids;
            nLinks += ids.Count;
        }
        // Appearance items: paints list what they fit by name; styles and motifs are matched by internal code.
        int nCosmFit = 0;
        foreach (var kv in cosm)
        {
            var ids = new List<string>();
            foreach (var n in cosmSuitNames[kv.Key])
            {
                List<string> tids;
                if (targetIdsByName.TryGetValue(n, out tids)) foreach (var t in tids) if (!ids.Contains(t)) ids.Add(t);
            }
            bool byCode = false;
            string[] cc;
            if (ids.Count == 0 && cosmCode.TryGetValue(kv.Key, out cc)) { ids = ResolveByCode(cc[0], cc[1], codes, targetIdsByName); byCode = ids.Count > 0; }
            if (!kv.Value.ContainsKey("kind"))
            {
                // paints: weapon or armor, from what they fit
                foreach (var t in ids) { string k; if (kindOf.TryGetValue(t, out k)) { kv.Value["kind"] = k; break; } }
            }
            if (!kv.Value.ContainsKey("kind")) kv.Value["kind"] = "wpn";
            kv.Value["suit"] = ids;
            if (byCode) kv.Value["guess"] = true;
        }
        // Then what was checked in the game itself (appearance-fixes.txt) replaces the guesses.
        var checkedSlots = new Dictionary<string, List<string>>();
        int nFixes = ApplyFixes(fixesPath, cosm, nameOf, kindOf, checkedSlots);
        foreach (var v in cosm.Values) if (((List<string>)v["suit"]).Count > 0) nCosmFit++;

        // Many paints and attachments fit the same long list of items: store each such list once
        // and refer to it by its number.
        var lists = new List<object>();
        var listIndex = new Dictionary<string, int>();
        Action<Dictionary<string, object>> share = d =>
        {
            var ids = d["suit"] as List<string>;
            if (ids == null || ids.Count < 8) return;
            string key = string.Join(",", ids.ToArray());
            int n;
            if (!listIndex.TryGetValue(key, out n)) { n = lists.Count; listIndex[key] = n; lists.Add(ids); }
            d["suit"] = n;
        };
        foreach (var v in mods.Values) share((Dictionary<string, object>)v);
        foreach (var v in cosm.Values) share(v);

        var modsOut = new Dictionary<string, object>();
        modsOut["mods"] = mods;
        modsOut["factors"] = factorMeta;
        modsOut["cosm"] = cosm;
        modsOut["lists"] = lists;
        modsOut["checked"] = checkedSlots;   // item id -> slots whose list was checked in the game
        File.WriteAllText(Path.Combine(dataDir, "mods.js"), "var SZ_MODS = " + ser.Serialize(modsOut) + ";", Utf8);

        return string.Format("{0} items, {1} images, {2} upgrade variants (+1..+15), {3} stored in full, {4} attachments ({5} weapon fits), " +
            "{6} styles/motifs/paints ({7} with a known fit), {8} lists from appearance-fixes.txt ({9} items), " +
            "offers for {10} items from barter-offers.txt, {11} cases from cases.txt",
            rows.Count, nIcons, nVariants, nFull, mods.Count, nLinks, cosm.Count, nCosmFit, nFixes, checkedSlots.Count, handOffers.Count, nCases);
    }

    static Dictionary<string, object> Sub(Dictionary<string, object> d, string k)
    {
        object v;
        return d != null && d.TryGetValue(k, out v) ? v as Dictionary<string, object> : null;
    }

    const int OwnDays = 7;                                  // the same rule as OWN_DAYS in index.html
    static Dictionary<string, object> archiveItems;         // the archive as read in this run, without the user's own sales

    static string PricesPath(string outDir) { return Path.Combine(Path.Combine(outDir, "data"), "prices.js"); }
    static Dictionary<string, object> ReadPrices(string outDir)
    {
        try { return File.Exists(PricesPath(outDir)) ? ReadJsVar(PricesPath(outDir)) : null; }
        catch (Exception) { return null; }
    }
    static void SavePrices(string outDir, Dictionary<string, object> book)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(PricesPath(outDir)));
        string tmp = PricesPath(outDir) + ".new";
        File.WriteAllText(tmp, "var SZ_PRICES = " + Ser().Serialize(book) + ";", Utf8);
        File.Copy(tmp, PricesPath(outDir), true);
        File.Delete(tmp);
    }
    static bool TryTime(string s, out DateTime when)
    {
        return DateTime.TryParse(s, System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.AdjustToUniversal | System.Globalization.DateTimeStyles.AssumeUniversal, out when);
    }
    static string Iso(DateTime t) { return t.ToString("yyyy-MM-ddTHH:mm:ss.fffZ", System.Globalization.CultureInfo.InvariantCulture); }

    // A new archive keeps the user's own prices: those of chosen items always, those of artefacts for OwnDays (or until the
    // archive is newer). So closing prices.cmd halfway loses nothing.
    static void KeepOwnPrices(Dictionary<string, object> book, DateTime archiveTime, string outDir)
    {
        var old = ReadPrices(outDir);
        if (old == null) return;
        foreach (var k in new[] { "others", "othersAt", "perPiece", "watch", "watchAt", "recent" }) if (old.ContainsKey(k)) book[k] = old[k];
        DateTime fresh;
        var mine = Sub(old, "items");
        if (mine == null || !TryTime(Get(old, "fresh"), out fresh)) return;
        if (archiveTime > fresh && (DateTime.UtcNow - fresh).TotalDays >= OwnDays) return;
        var items = new Dictionary<string, object>((Dictionary<string, object>)book["items"]);
        foreach (var kv in mine)
        {
            var own = kv.Value as IList;
            object o;
            var arch = items.TryGetValue(kv.Key, out o) ? o as IList : null;
            if (own == null) continue;
            var line = new object[6];
            bool any = false;
            for (int g = 0; g < 6; g++)
            {
                var a = arch != null && arch.Count > g ? arch[g] as IList : null;
                var m = own.Count > g ? own[g] as IList : null;
                string mc = m == null ? "" : (string)m[2];
                bool keep = mc == "n" || (mc == "s" && (a == null || (string)a[2] == "e"));
                line[g] = keep ? m : a;
                if (line[g] != null) any = true;
            }
            if (any) items[kv.Key] = line;
        }
        book["items"] = items;
        book["fresh"] = old["fresh"];
        if (old.ContainsKey("days")) book["days"] = old["days"];
    }

    // EU artefact prices. data/prices.js keeps, for each artefact, [price, sales, confidence letter] for the
    // grades Common..Legendary (0-5). index.html reads the same file the same way (compactPrices).
    public static string BuildPrices(string jsonPath, string outDir)
    {
        var eu = Sub(Sub(ReadJson(jsonPath) as Dictionary<string, object>, "regions"), "eu");
        var arts = Sub(eu, "artifacts");
        string at = Get(eu, "generatedAt");
        DateTime when;
        if (arts == null || !DateTime.TryParse(at, System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.AdjustToUniversal, out when))
            throw new Exception("the price file has an unknown format");
        var list = new Dictionary<string, object>();
        int nPrices = 0;
        foreach (var a in arts)
        {
            var byGrade = a.Value as Dictionary<string, object>;
            var line = new object[6];
            bool any = false;
            for (int g = 0; g < 6; g++)
            {
                var q = Sub(byGrade, g.ToString());
                object m, s;
                if (q == null || !q.TryGetValue("median", out m) || m == null) continue;
                long price = (long)Math.Round(ToD(m), MidpointRounding.AwayFromZero);
                if (price <= 0) continue;
                long sales = q.TryGetValue("samples", out s) && s != null ? (long)ToD(s) : 0;
                string conf = Get(q, "confidence") ?? "";
                line[g] = new object[] { price, sales, conf.Length > 0 ? conf.Substring(0, 1) : "" };
                any = true;
                nPrices++;
            }
            if (any) list[a.Key] = line;
        }
        if (list.Count == 0) throw new Exception("the price file has no EU prices");
        archiveItems = list;
        var o = new Dictionary<string, object>();
        o["at"] = at;
        o["items"] = list;
        KeepOwnPrices(o, when, outDir);
        SavePrices(outDir, o);
        return string.Format("EU prices from {0:yyyy-MM-dd}: {1} artefacts, {2} prices", when, list.Count, nPrices);
    }

    // ---- newest sales from EXBO's own API (only with the user's own API access) ----
    sealed class ArtSale { public DateTime When; public int Grade; public long Price; }
    sealed class ArtSales
    {
        public DateTime Read;                               // when EXBO was asked
        public DateTime Newest = DateTime.MinValue;         // of all sales EXBO gave, also those that are not counted
        public DateTime Oldest = DateTime.MaxValue;
        public List<ArtSale> List = new List<ArtSale>();    // the counted ones, newest first
    }
    static readonly Dictionary<string, ArtSales> known = new Dictionary<string, ArtSales>();      // complete, per artefact
    static readonly Dictionary<string, ArtSales> reading = new Dictionary<string, ArtSales>();    // not all pages are in yet
    static string Num(long n) { return n.ToString(System.Globalization.CultureInfo.InvariantCulture); }
    static long Unix(DateTime t) { return (t.Ticks - new DateTime(1970, 1, 1).Ticks) / TimeSpan.TicksPerSecond; }

    // The sales file: one line per artefact, with tabs between id, time read, newest sale and the sales "time:grade:price".
    static void LoadSales(string path)
    {
        foreach (var line in File.ReadAllLines(path, Encoding.UTF8))
        {
            var p = line.Split('\t');
            if (p.Length != 4) continue;
            var a = new ArtSales { Read = new DateTime(long.Parse(p[1]), DateTimeKind.Utc), Newest = new DateTime(long.Parse(p[2]), DateTimeKind.Utc) };
            foreach (var one in p[3].Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries))
            {
                var q = one.Split(':');
                a.List.Add(new ArtSale { When = new DateTime(long.Parse(q[0]), DateTimeKind.Utc), Grade = int.Parse(q[1]), Price = long.Parse(q[2]) });
            }
            known[p[0]] = a;
        }
    }
    public static void SaveSales(string path, int days)
    {
        var since = DateTime.UtcNow.AddDays(-days);
        var sb = new StringBuilder();
        foreach (var kv in known)
        {
            sb.Append(kv.Key).Append('\t').Append(Num(kv.Value.Read.Ticks)).Append('\t').Append(Num(kv.Value.Newest.Ticks)).Append('\t');
            foreach (var s in kv.Value.List)
                if (s.When >= since) sb.Append(Num(s.When.Ticks)).Append(':').Append(s.Grade).Append(':').Append(Num(s.Price)).Append(' ');
            sb.Append('\n');
        }
        File.WriteAllText(path + ".new", sb.ToString(), Utf8);
        File.Copy(path + ".new", path, true);
        File.Delete(path + ".new");
    }

    static Dictionary<string, object> ReadJsVar(string path)
    {
        string t = File.ReadAllText(path, Encoding.UTF8);
        int a = t.IndexOf('{'), b = t.LastIndexOf('}');
        return Ser().DeserializeObject(t.Substring(a, b - a + 1)) as Dictionary<string, object>;
    }

    // With a sales file: the artefacts that were read longest ago come first, so a run that breaks off is made up for next time.
    public static string[] ArtefactIds(string outDir, string salesPath)
    {
        known.Clear();
        reading.Clear();
        if (!string.IsNullOrEmpty(salesPath) && File.Exists(salesPath))
        {
            try { LoadSales(salesPath); }
            catch (Exception) { known.Clear(); Warnings.Add("The saved sales can't be read, so all of them are read again"); }
        }
        var ids = new List<string>();
        foreach (var r in (IList)ReadJsVar(Path.Combine(Path.Combine(outDir, "data"), "core.js"))["listing"])
        {
            var row = (IList)r;
            if (((row[2] as string) ?? "").StartsWith("artefact/")) ids.Add((string)row[0]);
        }
        var order = new Dictionary<string, long>();
        for (int i = 0; i < ids.Count; i++)
        {
            ArtSales a;
            order[ids[i]] = known.TryGetValue(ids[i], out a) ? a.Read.Ticks : i;
        }
        ids.Sort((x, y) => order[x].CompareTo(order[y]));
        return ids.ToArray();
    }

    // One page of an artefact's sales, newest first. Returns true when the next page is needed too: it may still hold sales
    // after "since" that are not known from an earlier run. EndSales comes after the last page.
    // Counted: single artefacts at +0, without bonus stats and with full maximum charge (the same rule as the archive).
    public static bool AddSales(string id, string json, int pageSize, DateTime since)
    {
        var page = Sub2(Ser().DeserializeObject(json) as Dictionary<string, object>, "prices");
        if (page == null) throw new Exception("unexpected answer from the EXBO API");
        ArtSales mine, before;
        if (!reading.TryGetValue(id, out mine)) reading[id] = mine = new ArtSales();
        DateTime seen = mine.Oldest;        // a sale made between two requests moves the pages: skip what the last page already had
        foreach (var o in page)
        {
            var s = o as Dictionary<string, object>;
            DateTime when;
            if (s == null || !DateTime.TryParse(Get(s, "time"), System.Globalization.CultureInfo.InvariantCulture,
                System.Globalization.DateTimeStyles.AdjustToUniversal | System.Globalization.DateTimeStyles.AssumeUniversal, out when)) continue;
            if (when > seen) continue;
            if (when > mine.Newest) mine.Newest = when;
            if (when < mine.Oldest) mine.Oldest = when;
            if (when < since) return false;
            var add = Sub(s, "additional") ?? new Dictionary<string, object>();
            object v;
            double amount = s.TryGetValue("amount", out v) ? ToD(v) : 0;
            double price = s.TryGetValue("price", out v) ? ToD(v) : 0;
            double grade = add.TryGetValue("qlt", out v) ? ToD(v) : 0;
            double level = add.TryGetValue("ptn", out v) ? ToD(v) : 0;
            double worn = add.TryGetValue("md_k", out v) ? ToD(v) : 0;
            var bonus = add.TryGetValue("bonus_properties", out v) ? v as IList : null;
            if (amount != 1 || price <= 0 || level != 0 || worn > 1e-6 || (bonus != null && bonus.Count > 0)) continue;
            if (grade < 0 || grade > 5 || grade != Math.Floor(grade)) continue;
            mine.List.Add(new ArtSale { When = when, Grade = (int)grade, Price = (long)price });
        }
        return page.Count >= pageSize && !(known.TryGetValue(id, out before) && mine.Oldest <= before.Newest);
    }

    // Joins the pages just read to the sales known from earlier runs, if they connect.
    public static void EndSales(string id)
    {
        var mine = reading[id];
        ArtSales before;
        reading.Remove(id);
        if (known.TryGetValue(id, out before) && before.List.Count > 0)
        {
            if (mine.Oldest == DateTime.MaxValue) mine = before;        // an empty answer: what was known still holds
            else if (mine.Oldest <= before.Newest)
            {
                var edge = before.List.FindAll(s => s.When == mine.Oldest);      // a page can end between sales of the same moment
                if (edge.Count > mine.List.FindAll(s => s.When == mine.Oldest).Count)
                {
                    mine.List.RemoveAll(s => s.When == mine.Oldest);
                    mine.List.AddRange(edge);
                }
                mine.List.AddRange(before.List.FindAll(s => s.When < mine.Oldest));
            }
        }
        mine.Read = DateTime.UtcNow;
        known[id] = mine;
    }
    static IList Sub2(Dictionary<string, object> d, string k)
    {
        object v;
        return d != null && d.TryGetValue(k, out v) ? v as IList : null;
    }

    static long Median(List<long> l)
    {
        l.Sort();
        int n = l.Count;
        return n % 2 == 1 ? l[n / 2] : (l[n / 2 - 1] + l[n / 2]) / 2;
    }

    // Puts the newest sales into data/prices.js: with 5 sales or more their median replaces the archive price ("n");
    // with fewer, only where the archive has no real sale of that grade ("s"). Everything else keeps the archive price.
    public static string FinishSales(string outDir, int days)
    {
        var book = ReadPrices(outDir) ?? new Dictionary<string, object>();
        var items = Sub(book, "items") ?? new Dictionary<string, object>();
        // { id: [[last price, its time, typical price of the last 24 hours, sales in them, time of the oldest counted sale]
        //   for each grade] }. The oldest one matters: of a busy artefact EXBO's newest 1000 sales may cover only a day.
        var recent = new Dictionary<string, object>();
        foreach (var kv in Sub(book, "recent") ?? new Dictionary<string, object>())
        {
            var l = kv.Value as IList;                      // from an earlier run: those 24 hours are over
            for (int g = 0; l != null && g < l.Count; g++) { var p = l[g] as IList; if (p != null) { p[2] = 0; p[3] = 0; } }
            if (l != null) recent[kv.Key] = l;
        }
        var sales = new Dictionary<string, List<long>[]>();
        DateTime since = DateTime.UtcNow.AddDays(-days);
        foreach (var kv in known)
        {
            if (kv.Value.Read < DateTime.UtcNow.AddDays(-1)) continue;       // could not be read for a day
            var all = new List<long>[6];
            var line = new object[6];
            bool any = false;
            for (int g = 0; g < 6; g++)
            {
                var l = kv.Value.List.FindAll(s => s.Grade == g && s.When >= since);
                all[g] = l.ConvertAll(s => s.Price);
                if (l.Count == 0) continue;
                ArtSale last = l[0], first = l[0];
                foreach (var s in l) { if (s.When > last.When) last = s; if (s.When < first.When) first = s; }
                var day = l.FindAll(s => s.When >= kv.Value.Read.AddDays(-1)).ConvertAll(s => s.Price);
                line[g] = new object[] { last.Price, Unix(last.When), day.Count == 0 ? 0 : Median(day), day.Count, Unix(first.When) };
                any = true;
            }
            sales[kv.Key] = all;
            if (any) recent[kv.Key] = line; else recent.Remove(kv.Key);
        }
        // artefacts that were not read this time (the run broke off): "fresh" below must not cover their older sales
        foreach (var id in new List<string>(items.Keys))
        {
            if (sales.ContainsKey(id)) continue;
            object a;
            if (archiveItems != null) { if (archiveItems.TryGetValue(id, out a)) items[id] = a; else items.Remove(id); continue; }
            var line = items[id] as IList;
            for (int g = 0; line != null && g < line.Count; g++)
            {
                var p = line[g] as IList;
                if (p != null && ((string)p[2] == "n" || (string)p[2] == "s")) p[2] = (string)p[2] == "n" ? "m" : "l";
            }
        }
        string now = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", System.Globalization.CultureInfo.InvariantCulture);
        int nNew = 0, nSales = 0;
        foreach (var kv in sales)
        {
            object old;
            var from = archiveItems ?? items;
            var was = from.TryGetValue(kv.Key, out old) ? old as IList : null;
            var line = new object[6];
            bool any = false;
            for (int g = 0; g < 6; g++)
            {
                var before = was != null && was.Count > g ? was[g] as IList : null;
                var l = kv.Value[g];
                nSales += l.Count;
                string conf = before == null ? "" : (string)before[2];
                bool noRealPrice = conf == "" || conf == "e";
                // left from an earlier run of this function (the archive could not be read now): no longer "the last days"
                if (conf == "n" || conf == "s") before = new object[] { before[0], before[1], conf == "n" ? "m" : "l" };
                if (l.Count >= 5 || (l.Count > 0 && noRealPrice))
                {
                    line[g] = new object[] { Median(l), l.Count, l.Count >= 5 ? "n" : "s" };
                    nNew++;
                }
                else line[g] = before;
                if (line[g] != null) any = true;
            }
            if (any) items[kv.Key] = line;
        }
        if (!book.ContainsKey("at")) book["at"] = now;
        book["fresh"] = now;
        book["days"] = days;
        book["items"] = items;
        book["recent"] = recent;
        SavePrices(outDir, book);
        return string.Format("{0} sales of the last {1} days read, {2} prices renewed", nSales, days, nNew);
    }

    // ---- EU prices of the items in price-items.txt ----
    sealed class Sale { public DateTime When; public double Price, Amount; public bool Used; }
    static readonly Dictionary<string, List<Sale>> otherSales = new Dictionary<string, List<Sale>>();
    static readonly HashSet<string> refused = new HashSet<string>();        // EXBO has no auction data for these
    public static void Refuse(string id) { refused.Add(id); }
    const string ListHead = "STALZONE MATTER DB PRICE LIST ";
    const int MaxList = 300;

    static Dictionary<string, string[]> ItemRows(string outDir)      // id -> name, category, state
    {
        var d = new Dictionary<string, string[]>();
        foreach (var o in (IList)ReadJsVar(Path.Combine(Path.Combine(outDir, "data"), "core.js"))["listing"])
        {
            var r = (IList)o;
            d[(string)r[0]] = new[] { (r[1] as string) ?? "", (r[2] as string) ?? "", (r[4] as string) ?? "" };
        }
        return d;
    }

    // The list copied on the app's Prices page. Returns what it did, or null when the text is something else or not newer
    // than the file. The file gets the time of the list, so the app knows it is the same one.
    public static string ImportList(string outDir, string listPath, string text)
    {
        if (text == null || !text.StartsWith(ListHead)) return null;
        var lines = text.Replace("\r", "").Split('\n');
        DateTime at;
        if (!TryTime(lines[0].Substring(ListHead.Length), out at)) return null;
        if (File.Exists(listPath) && at <= File.GetLastWriteTimeUtc(listPath).AddMilliseconds(1)) return null;
        var rows = ItemRows(outDir);
        var sb = new StringBuilder();
        sb.Append("# Items to fetch EU auction prices for (artefacts are always included).\r\n");
        sb.Append("# Made on the app's Prices page. You can also edit it: one item per line, its name or \"id = name\".\r\n\r\n");
        var seen = new HashSet<string>();
        for (int i = 1; i < lines.Length && seen.Count < MaxList; i++)
        {
            string id = lines[i].Split('=')[0].Trim();
            string[] r;
            if (rows.TryGetValue(id, out r) && seen.Add(id)) sb.Append(id + " = " + r[0] + "\r\n");
        }
        File.WriteAllText(listPath, sb.ToString(), Utf8);
        File.SetLastWriteTimeUtc(listPath, at);
        return "Your list from the app is saved in price-items.txt: " + seen.Count + (seen.Count == 1 ? " item." : " items.");
    }

    public static string[] ListIds(string outDir, string listPath)
    {
        otherSales.Clear();
        refused.Clear();
        var ids = new List<string>();
        if (!File.Exists(listPath)) return ids.ToArray();
        var rows = ItemRows(outDir);
        var byName = new Dictionary<string, List<string>>();
        foreach (var kv in rows)
        {
            List<string> l;
            string n = NormName(kv.Value[0]);
            if (!byName.TryGetValue(n, out l)) byName[n] = l = new List<string>();
            l.Add(kv.Key);
        }
        int no = 0;
        foreach (var raw in File.ReadAllLines(listPath, Encoding.UTF8))
        {
            no++;
            string line = raw.Trim().TrimStart('\uFEFF');
            if (line.Length == 0 || line[0] == '#') continue;
            string where = "price-items.txt line " + no + ": ";
            string key = line.Split('=')[0].Trim();
            List<string> found;
            if (rows.ContainsKey(key)) found = new List<string> { key };
            else if (!byName.TryGetValue(NormName(line), out found)) { Warnings.Add(where + "no item named \"" + line + "\""); continue; }
            foreach (var id in found)
            {
                var r = rows[id];
                if (r[1].StartsWith("artefact/")) { Warnings.Add(where + r[0] + " is an artefact, those are always included"); continue; }
                if (r[2].EndsWith("_ON_GET")) { Warnings.Add(where + r[0] + " can't be traded, so it has no price"); continue; }
                if (!ids.Contains(id)) ids.Add(id);
            }
        }
        if (ids.Count > MaxList)
        {
            Warnings.Add("price-items.txt has " + ids.Count + " items, only the first " + MaxList + " are read");
            ids.RemoveRange(MaxList, ids.Count - MaxList);
        }
        return ids.ToArray();
    }

    // The newest sales of one item (one page is enough). Upgraded and worn ones are kept apart.
    public static void AddOther(string id, string json)
    {
        var page = Sub2(Ser().DeserializeObject(json) as Dictionary<string, object>, "prices");
        if (page == null) throw new Exception("unexpected answer from the EXBO API");
        var l = otherSales[id] = new List<Sale>();
        foreach (var o in page)
        {
            var s = o as Dictionary<string, object>;
            DateTime when;
            object v;
            if (s == null || !TryTime(Get(s, "time"), out when)) continue;
            double amount = s.TryGetValue("amount", out v) ? ToD(v) : 0, price = s.TryGetValue("price", out v) ? ToD(v) : 0;
            if (amount < 1 || price <= 0) continue;
            var add = Sub(s, "additional") ?? new Dictionary<string, object>();
            var bonus = add.TryGetValue("bonus_properties", out v) ? v as IList : null;
            bool used = (add.TryGetValue("ptn", out v) && ToD(v) > 0) || (add.TryGetValue("md_k", out v) && ToD(v) > 1e-6) || (bonus != null && bonus.Count > 0);
            l.Add(new Sale { When = when, Price = price, Amount = amount, Used = used });
        }
        l.Sort((x, y) => y.When.CompareTo(x.When));
    }

    static double MedianOf(List<double> l)
    {
        l.Sort();
        int n = l.Count;
        return n % 2 == 1 ? l[n / 2] : (l[n / 2 - 1] + l[n / 2]) / 2;
    }
    static double Spread(List<Sale> l, bool each)      // how far the prices are apart, in proportion
    {
        var v = new List<double>();
        foreach (var s in l) v.Add(Math.Log(each ? s.Price / s.Amount : s.Price));
        double mid = MedianOf(v);
        for (int i = 0; i < v.Count; i++) v[i] = Math.Abs(v[i] - mid);
        return MedianOf(v);
    }

    // EXBO does not say whether a sale's price is for the whole lot or for one piece, so the sales decide: in lots of
    // different sizes the right reading gives prices that are closer together. Without a clear answer: what an earlier run
    // found (before), and at first the whole lot.
    static bool PriceIsPerPiece(bool before, out string why)
    {
        int lot, piece;
        Votes(out lot, out piece);
        bool clear = piece > 2 * lot || lot > 2 * piece;
        bool r = clear ? piece > lot : before;
        why = clear ? Verdict(r, lot, piece) : null;
        return r;
    }
    static string Verdict(bool perPiece, int lot, int piece)
    {
        return string.Format("EXBO's prices are for {0} ({1} of {2} items sold in different lot sizes agree)",
            perPiece ? "one piece" : "the whole lot", perPiece ? piece : lot, lot + piece);
    }
    static void Votes(out int lot, out int piece)
    {
        lot = 0; piece = 0;
        foreach (var l in otherSales.Values)
        {
            var sizes = new HashSet<double>();
            foreach (var s in l) sizes.Add(s.Amount);
            if (l.Count < 8 || sizes.Count < 2) continue;
            double a = Spread(l, true), b = Spread(l, false);
            if (a < b) lot++; else if (b < a) piece++;
        }
    }

    // { p: typical price of one, n: sales behind it, a / z: the first and last of them, t: when it was read,
    //   few: fewer than 5 sales in the last days, used: only upgraded or worn ones were sold,
    //   wide: the prices are far apart, so the typical one says little, l / lt: price and time of the last sale,
    //   d / dn: typical price of the last 24 hours and the sales in them, more: there were more than EXBO shows }
    static Dictionary<string, object> Summary(List<Sale> all, bool perPiece, DateTime since, string now)
    {
        var d = new Dictionary<string, object>();
        d["t"] = now;
        var l = all.FindAll(s => !s.Used);
        if (l.Count == 0 && all.Count > 0) { l = all; d["used"] = 1; }
        var pick = l.FindAll(s => s.When >= since);
        if (pick.Count < 5)
        {
            pick = l.GetRange(0, Math.Min(5, l.Count));
            if (pick.Count > 0) d["few"] = 1;
        }
        d["n"] = pick.Count;
        if (pick.Count == 0) return d;
        Converter<Sale, double> each = s => perPiece ? s.Price : s.Price / s.Amount;
        d["p"] = Tidy(MedianOf(pick.ConvertAll(each)));
        if (pick.Count >= 5 && Spread(pick, !perPiece) > 0.5) d["wide"] = 1;        // half of them more than 1.65 times dearer or cheaper
        d["a"] = Iso(pick[pick.Count - 1].When);
        d["z"] = Iso(pick[0].When);
        d["l"] = Tidy(each(l[0]));
        d["lt"] = Unix(l[0].When);
        var day = l.FindAll(s => s.When >= DateTime.UtcNow.AddDays(-1));
        if (day.Count > 0) { d["d"] = Tidy(MedianOf(day.ConvertAll(each))); d["dn"] = day.Count; if (all.Count >= 195 && all[all.Count - 1].When >= DateTime.UtcNow.AddDays(-1)) d["more"] = 1; }
        return d;
    }
    static double Tidy(double p) { return p < 100 ? Math.Round(p, 2) : Math.Round(p); }

    public static string FinishOthers(string outDir, string listPath, string[] ids, int days)
    {
        var book = ReadPrices(outDir) ?? new Dictionary<string, object>();
        if (ids.Length == 0 && !File.Exists(listPath) && !book.ContainsKey("others")) return null;
        var old = Sub(book, "others") ?? new Dictionary<string, object>();
        var list = new Dictionary<string, object>();
        string now = Iso(DateTime.UtcNow);
        object was;
        string why;
        bool perPiece = PriceIsPerPiece(book.TryGetValue("perPiece", out was) && was is bool && (bool)was, out why);
        int n = 0, left = 0;
        foreach (var id in ids)
        {
            List<Sale> l;
            if (otherSales.TryGetValue(id, out l))
            {
                var s = Summary(l, perPiece, DateTime.UtcNow.AddDays(-days), now);
                list[id] = s;
                if (s.ContainsKey("p")) n++;
            }
            else
            {
                var was2 = Sub(old, id);        // not read this time: the last known price, with its date
                if (was2 != null) { list[id] = was2; if (was2.ContainsKey("p")) n++; }
                else if (refused.Contains(id)) list[id] = Summary(new List<Sale>(), perPiece, DateTime.UtcNow, now);
                if (!refused.Contains(id)) left++;
            }
        }
        if (!book.ContainsKey("items")) { book["items"] = new Dictionary<string, object>(); book["at"] = "2000-01-01T00:00:00.000Z"; }
        book["others"] = list;
        if (otherSales.Count > 0) { book["othersAt"] = now; book["perPiece"] = perPiece; }
        book["watch"] = ids;
        book["watchAt"] = Iso(File.Exists(listPath) ? File.GetLastWriteTimeUtc(listPath) : DateTime.UtcNow);
        SavePrices(outDir, book);
        return otherSales.Count == 0 ? null : string.Format("{0} of your {1} items have a price now", n, ids.Length) +
            (left == 0 ? "" : string.Format(". {0} could not be read this time, so they keep their last price, if they had one", left)) +
            (why == null ? "" : Environment.NewLine + why);
    }

    // ---- the market: all other items that can be sold. There are too many for one run, so GitHub reads them in turns. ----
    // market.json: { at, perPiece, items: { id: the same summary as above, or with no: 1 when EXBO has no auction for it } }
    static Dictionary<string, object> market = new Dictionary<string, object>();
    static Dictionary<string, object> marketItems = new Dictionary<string, object>();

    static double HoursGood(Dictionary<string, object> o)       // what sells a lot is read again first
    {
        return o.ContainsKey("no") ? 168 : !o.ContainsKey("p") ? 48 : o.ContainsKey("few") ? 12 : 3;
    }
    // The items whose price is too old, the most overdue first; those never read come before all others.
    public static string[] MarketIds(string outDir, string path, int most)
    {
        otherSales.Clear();
        refused.Clear();
        market = null;
        if (File.Exists(path))
        {
            try { market = Ser().DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>; }
            catch (Exception) { Warnings.Add("The saved market prices can't be read, so all of them are read again"); }
        }
        if (market == null) market = new Dictionary<string, object>();
        marketItems = new Dictionary<string, object>();
        var saved = Sub(market, "items");
        var due = new List<KeyValuePair<double, string>>();
        foreach (var kv in ItemRows(outDir))
        {
            if (kv.Value[1].StartsWith("artefact/") || kv.Value[2].EndsWith("_ON_GET")) continue;
            var o = Sub(saved, kv.Key);
            DateTime read;
            double late = 1e6 - due.Count * 1e-3;
            if (o != null && TryTime(Get(o, "t"), out read)) { marketItems[kv.Key] = o; late = (DateTime.UtcNow - read).TotalHours / HoursGood(o); }
            if (late >= 0.95) due.Add(new KeyValuePair<double, string>(late, kv.Key));
        }
        due.Sort((x, y) => y.Key.CompareTo(x.Key));
        if (due.Count > most) due.RemoveRange(most, due.Count - most);
        return due.ConvertAll(x => x.Value).ToArray();
    }
    public static int MarketSize() { return marketItems.Count; }

    // Saves what was read (also when the run broke off). Whether prices are per lot or per piece is decided once, by many items.
    public static string SaveMarket(string path, string historyDir, int days)
    {
        object was;
        int lot, piece;
        Votes(out lot, out piece);
        bool clear = lot + piece >= 5 && (piece > 2 * lot || lot > 2 * piece);
        bool known = market.TryGetValue("perPiece", out was) && was is bool;
        bool perPiece = known ? (bool)was : clear && piece > lot;
        string why = null;
        if (clear && !known) { market["perPiece"] = perPiece; known = true; why = Verdict(perPiece, lot, piece); }
        else if (clear && perPiece != piece > lot) Warnings.Add("The lot sizes say something else than before: " + Verdict(piece > lot, lot, piece) + ". The prices were not changed for it");
        string now = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", System.Globalization.CultureInfo.InvariantCulture);
        var since = DateTime.UtcNow.AddDays(-days);
        int n = 0;
        foreach (var kv in otherSales)
        {
            var s = Summary(kv.Value, perPiece, since, now);
            marketItems[kv.Key] = s;
            if (s.ContainsKey("p")) n++;
            if (!known || s.ContainsKey("used")) continue;
            var sales = new Dictionary<int, List<KeyValuePair<DateTime, double>>>();
            sales[0] = kv.Value.FindAll(x => !x.Used).ConvertAll(x => new KeyValuePair<DateTime, double>(x.When, perPiece ? x.Price : x.Price / x.Amount));
            AddHistory(historyDir, kv.Key, sales, false);
        }
        foreach (var id in refused) { var s = new Dictionary<string, object>(); s["t"] = now; s["n"] = 0; s["no"] = 1; marketItems[id] = s; }
        market["at"] = now;
        market["items"] = marketItems;
        File.WriteAllText(path + ".new", Ser().Serialize(market), Utf8);
        File.Copy(path + ".new", path, true);
        File.Delete(path + ".new");
        int priced = 0;
        foreach (var o in marketItems.Values) if (((Dictionary<string, object>)o).ContainsKey("p")) priced++;
        return string.Format("{0} of them were sold, {1} are not on the auction. Market: {2} items known, {3} with a price", n, refused.Count, marketItems.Count, priced) +
            (why == null ? "" : Environment.NewLine + why);
    }

    // ---- price history: history/<id>.json = { grade: [[day, typical price, sales], ...] }, oldest first ----
    // The day is counted from 1970, in UTC. Other items only have "0". back: 1 = the older sales were read too.
    const int HistoryDays = 365;
    static void AddHistory(string dir, string id, Dictionary<int, List<KeyValuePair<DateTime, double>>> sales, bool back)
    {
        if (string.IsNullOrEmpty(dir)) return;
        string path = Path.Combine(dir, id + ".json");
        Dictionary<string, object> book = null;
        if (File.Exists(path)) { try { book = Ser().DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>; } catch (Exception) { } }
        if (book == null) book = new Dictionary<string, object>();
        int first = (int)(Unix(DateTime.UtcNow) / 86400) - HistoryDays;
        bool changed = false;
        foreach (var g in sales)
        {
            var days = new SortedDictionary<int, object[]>();
            object old;
            if (book.TryGetValue(Num(g.Key), out old) && old is IList)
                foreach (var o in (IList)old) { var l = o as IList; if (l != null && l.Count == 3) days[(int)ToD(l[0])] = new object[] { (int)ToD(l[0]), l[1], (int)ToD(l[2]) }; }
            var add = new Dictionary<int, List<double>>();
            foreach (var s in g.Value)
            {
                int day = (int)(Unix(s.Key) / 86400);
                List<double> l;
                if (day < first) continue;
                if (!add.TryGetValue(day, out l)) add[day] = l = new List<double>();
                l.Add(s.Value);
            }
            bool mine = false;
            foreach (var a in add)
            {
                object[] was;
                double p = Tidy(MedianOf(a.Value));
                // EXBO shows only the newest sales, so a later look can see fewer of an old day: the fuller one stays
                if (days.TryGetValue(a.Key, out was) && (a.Value.Count < (int)was[2] || (a.Value.Count == (int)was[2] && ToD(was[1]) == p))) continue;
                days[a.Key] = new object[] { a.Key, p, a.Value.Count };
                mine = true;
            }
            if (!mine) continue;
            var line = new List<object>();
            foreach (var x in days) if (x.Key >= first) line.Add(x.Value);
            book[Num(g.Key)] = line;
            changed = true;
        }
        if (back && !book.ContainsKey("back")) { book["back"] = 1; changed = true; }
        if (!changed) return;
        Directory.CreateDirectory(dir);
        File.WriteAllText(path, Ser().Serialize(book), Utf8);
    }
    static Dictionary<int, List<KeyValuePair<DateTime, double>>> ByGrade(List<ArtSale> list)
    {
        var r = new Dictionary<int, List<KeyValuePair<DateTime, double>>>();
        foreach (var s in list)
        {
            List<KeyValuePair<DateTime, double>> l;
            if (!r.TryGetValue(s.Grade, out l)) r[s.Grade] = l = new List<KeyValuePair<DateTime, double>>();
            l.Add(new KeyValuePair<DateTime, double>(s.When, s.Price));
        }
        return r;
    }
    public static void SaveArtefactHistory(string dir)
    {
        foreach (var kv in known) if (kv.Value.Read > DateTime.UtcNow.AddHours(-1)) AddHistory(dir, kv.Key, ByGrade(kv.Value.List), false);
    }
    // Once per artefact the older sales are read as well, so its history doesn't start empty. Their pages are collected with
    // AddSales under another name, which knows no earlier sales.
    public static string[] BackIds(string dir)
    {
        var ids = new List<string>();
        foreach (var id in known.Keys)
        {
            string path = Path.Combine(dir, id + ".json");
            if (!File.Exists(path) || File.ReadAllText(path, Encoding.UTF8).IndexOf("\"back\":1") < 0) ids.Add(id);
        }
        return ids.ToArray();
    }
    public static void SaveBack(string dir, string id)
    {
        ArtSales a;
        if (reading.TryGetValue("back " + id, out a)) reading.Remove("back " + id);
        AddHistory(dir, id, ByGrade(a == null ? new List<ArtSale>() : a.List), true);
    }
}
'@
    $refs = @(
        [System.Web.Script.Serialization.JavaScriptSerializer].Assembly.Location,
        [System.IO.Compression.ZipArchive].Assembly.Location,
        [System.IO.Compression.ZipFile].Assembly.Location,
        [System.Text.RegularExpressions.Regex].Assembly.Location
    )
    Add-Type -TypeDefinition $code -ReferencedAssemblies $refs
}

# ---- EU artefact prices ----

# The public archive: every artefact and grade, about a week old at most.
function Update-ArchivePrices {
    $priceTmp = $null
    try {
        $file = $PricesFile
        if (-not $file) {
            $priceTmp = Join-Path $env:TEMP ("stalzonedb-prices-" + [guid]::NewGuid().ToString('N') + ".json")
            Write-Host "Downloading the EU artefact prices..."
            Invoke-WebRequest -Uri $priceUrl -OutFile $priceTmp -UseBasicParsing -TimeoutSec 60
            $file = $priceTmp
        }
        Write-Host ([SzBuilder]::BuildPrices((Resolve-Path $file).Path, $OutDir))
    } catch {
        Write-Warning "The price archive was not read, the saved prices are kept: $($_.Exception.Message)"
    } finally {
        if ($priceTmp -and (Test-Path $priceTmp)) { Remove-Item -Force $priceTmp }
    }
}

# The user's EXBO API access. Windows encrypts the key: the file only opens on this PC, in this Windows account.
function Read-ApiKey {
    if ($Unattended) {
        if (-not $env:EXBO_CLIENT_ID -or -not $env:EXBO_CLIENT_SECRET) { return $null }
        return New-Object pscredential($env:EXBO_CLIENT_ID.Trim(), (ConvertTo-SecureString $env:EXBO_CLIENT_SECRET.Trim() -AsPlainText -Force))
    }
    if (-not (Test-Path $KeyFile)) { return $null }
    try {
        $c = Import-Clixml $KeyFile
        if ($c -is [pscredential] -and $c.GetNetworkCredential().Password) { return $c }
    } catch { }
    Write-Warning "$KeyFile can't be opened here (made on another PC or Windows account?)."
    return $null
}
function Request-ApiKey {
    $c = Get-Credential -Message "EXBO API access. User name = your Client ID, Password = your Client Secret (the long key)."
    if (-not $c) { return $null }
    $id = $c.UserName.Trim().TrimStart('\')
    $key = $c.GetNetworkCredential().Password.Trim()
    if ($id -notmatch '^[A-Za-z0-9_-]+$' -or $key.Length -eq 0) {
        Write-Warning "Both the Client ID (the number the EXBO bot gave you) and the key are needed."
        return $null
    }
    return New-Object pscredential($id, (ConvertTo-SecureString $key -AsPlainText -Force))
}

# One request. The key goes only to $ApiBase, in the two headers EXBO asks for; redirects are not followed.
function Start-Api([string]$path, [pscredential]$cred) {
    $rq = [Net.HttpWebRequest]::Create("$ApiBase/$path")
    $rq.AllowAutoRedirect = $false
    $rq.UserAgent = 'StalzoneMatterDB'
    $rq.Accept = 'application/json'
    $rq.AutomaticDecompression = 'GZip, Deflate'
    $rq.Headers.Add('Client-Id', $cred.UserName)
    $rq.Headers.Add('Client-Secret', $cred.GetNetworkCredential().Password)
    return @{ rq = $rq; answer = $rq.GetResponseAsync() }
}

# The next few requests are sent while the current answer is still coming.
$sent = @{}
[Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(2, $Ahead + 1)
function Get-FirstPage([string]$id) { return "eu/auction/$id/history?limit=200&offset=0&additional=true" }
function Send-Ahead([string[]]$ids, [int]$from, [pscredential]$cred) {
    for ($k = $from; $k -lt $from + $Ahead -and $k -lt $ids.Count; $k++) {
        $path = Get-FirstPage $ids[$k]
        if (-not $sent.ContainsKey($path)) { $sent[$path] = Start-Api $path $cred }
    }
}
function Stop-Ahead { foreach ($one in @($sent.Values)) { try { $one.rq.Abort() } catch { } }; $sent.Clear() }

function Get-ApiText([string]$path, [pscredential]$cred) {
    for ($try = 1; ; $try++) {
        $rs = $null; $code = 0; $wait = 0
        try {
            $one = $sent[$path]; $sent.Remove($path)
            if (-not $one) { $one = Start-Api $path $cred }
            if (-not $one.answer.Wait(40000)) { $one.rq.Abort(); throw [TimeoutException]'no answer' }
            $rs = $one.answer.Result
            $code = [int]$rs.StatusCode
            if ($code -eq 200) {
                $rd = New-Object IO.StreamReader($rs.GetResponseStream(), [Text.Encoding]::UTF8)
                try { return $rd.ReadToEnd() } finally { $rd.Close() }
            }
        } catch {
            $we = $_.Exception
            while ($we -and $we -isnot [Net.WebException]) { $we = $we.InnerException }
            if ($we -and $we.Response) {
                $rs = $we.Response
                $code = [int]$rs.StatusCode
                $null = [int]::TryParse([string]$rs.Headers['Retry-After'], [ref]$wait)
            }
        } finally {
            if ($rs) {
                if (-not $script:limits -or $code -eq 429) { $script:limits = (@($rs.Headers.AllKeys | Where-Object { $_ -match 'rate|retry' } | ForEach-Object { "$_ $($rs.Headers[$_])" })) -join ', ' }
                $rs.Close()
            }
        }
        if ($code -eq 401 -or $code -eq 403) { throw [UnauthorizedAccessException]"EXBO did not accept this Client ID and key (answer $code)." }
        if ($code -eq 400 -or $code -eq 404) { throw [ArgumentException]"the EXBO API answered $code" }   # this item only
        if ($try -ge 4 -or ($code -ge 300 -and $code -lt 500 -and $code -ne 429)) {
            throw $(if ($code) { "the EXBO API answered $code" } else { "the EXBO API can't be reached" })
        }
        if ($code -eq 429) { $script:slowed++; $script:PauseMs = [Math]::Min(3000, [Math]::Max(400, $PauseMs * 2)); $script:Ahead = 1 }   # and slower from here on
        if ($wait -le 0) { $wait = $(if ($code -eq 429) { 20 * $try } else { 3 * $try }) }   # too many requests, or a hiccup
        Start-Sleep -Seconds ([Math]::Min($wait, 90))
    }
}

# The items in price-items.txt: one request each, so this comes before the artefacts. Returns how many were read.
function Update-OtherPrices([pscredential]$cred) {
    $days = 14; $n = 0; $refused = 0
    $ids = @([SzBuilder]::ListIds($OutDir, $ListFile))
    foreach ($w in [SzBuilder]::Warnings) { Write-Warning $w }
    [SzBuilder]::Warnings.Clear()
    try {
        foreach ($id in $ids) {
            if (-not (Test-Time 0.5)) { break }                 # leaves time for the artefacts
            Send-Ahead $ids $n $cred
            try {
                [SzBuilder]::AddOther($id, (Get-ApiText (Get-FirstPage $id) $cred))
            } catch [ArgumentException] { $refused++; [SzBuilder]::Refuse($id) }        # EXBO does not know this one on the auction
            $n++
            if (-not $Unattended) { Write-Host -NoNewline ("`rReading the EU sales of your items from EXBO: {0} of {1} " -f $n, $ids.Count) }
            Start-Sleep -Milliseconds $PauseMs
        }
    } finally {
        Stop-Ahead
        if ($n) { Write-Host '' }
        $done = [SzBuilder]::FinishOthers($OutDir, $ListFile, $ids, $days)
        if ($done) { Write-Host $done }
        if ($refused) { Write-Warning "EXBO had no auction data for $refused of them." }
    }
    return $n
}

# All other items that can be sold, as many as fit in this run. What was read is saved, also when it breaks off.
function Update-Market([pscredential]$cred) {
    $days = 14; $n = 0; $refused = 0; $from = Get-Date
    $ids = @([SzBuilder]::MarketIds($OutDir, $MarketFile, $MarketCount))
    $broke = $null
    try {
        foreach ($id in $ids) {
            if (-not (Test-Time 0.8)) { break }
            Send-Ahead $ids $n $cred
            try { [SzBuilder]::AddOther($id, (Get-ApiText (Get-FirstPage $id) $cred)) }
            catch [ArgumentException] {
                if (++$refused -eq 25 -and $n -eq 24) { throw "the first 25 items were all refused ($($_.Exception.Message))" }
                [SzBuilder]::Refuse($id)
            }
            $n++
            Start-Sleep -Milliseconds $PauseMs
        }
    } catch { $broke = $_.Exception } finally { Stop-Ahead }
    if ($refused -ge $n) { if ($broke) { throw $broke }; if ($n -ge 25) { return } }        # nothing worth saving
    if ($n) { Write-Host "$n other items read in $([Math]::Round(((Get-Date) - $from).TotalMinutes, 1)) minutes. $([SzBuilder]::SaveMarket($MarketFile, $HistoryDir, $days))" }
    foreach ($w in [SzBuilder]::Warnings) { Write-Warning $w }
    [SzBuilder]::Warnings.Clear()
    if ($broke) { throw $broke }
}

# The emissions on the EU server. EXBO tells the running one and the one before it; EmissionFile collects them:
# { at: when EXBO was asked, now: start of the running one or 0, list: [[start, end, gap], ...] }, newest first, in seconds
# since 1970. gap is 1 when nobody asked for so long before it that another one may be missing in between.
function Update-Emission([pscredential]$cred) {
    try {
        $answer = ConvertFrom-Json (Get-ApiText 'eu/emission' $cred)
        $at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $read = {
            param($text)
            $when = [DateTimeOffset]::MinValue
            if ($text -and [DateTimeOffset]::TryParse([string]$text, [Globalization.CultureInfo]::InvariantCulture, 'AssumeUniversal', [ref]$when)) { return $when.ToUnixTimeSeconds() }
            return [long]0
        }
        $start = & $read $answer.previousStart; $end = & $read $answer.previousEnd; $now = & $read $answer.currentStart
        if ($now -gt $at + 120 -or $now -lt $at - 10800) { $now = 0 }
        $old = $null
        if (Test-Path $EmissionFile) { try { $old = ConvertFrom-Json ([IO.File]::ReadAllText($EmissionFile)) } catch { Write-Warning 'The saved emissions could not be read, so the list starts again' } }
        $list = New-Object Collections.ArrayList
        if ($old) { foreach ($x in $old.list) { if (@($x).Count -ge 2 -and [long]$x[0] -gt 0) { $null = $list.Add(@([long]$x[0], [long]$x[1], $(if (@($x).Count -gt 2 -and $x[2]) { 1 } else { 0 }))) } } }
        $new = $false
        if ($start -gt 0 -and $end -gt $start -and $end -le $at + 120) {
            $known = @($list | Where-Object { [Math]::Abs($_[0] - $start) -lt 900 })
            if ($known.Count) { $known[0][0] = $start; $known[0][1] = $end }
            elseif (-not $list.Count -or $start -gt $list[0][0]) {
                $null = $list.Insert(0, @($start, $end, $(if ($old -and $start - [long]$old.at -gt 7200) { 1 } else { 0 })))
                $new = $true
            }
        }
        if (-not $list.Count -and -not $now) { throw 'the answer had no times in it' }
        while ($list.Count -gt 500) { $list.RemoveAt($list.Count - 1) }
        [IO.File]::WriteAllText($EmissionFile, "{`"at`":$at,`"now`":$now,`"list`":[$((@($list | ForEach-Object { "[$($_[0]),$($_[1]),$($_[2])]" })) -join ',')]}")
        Write-Host "Emission: $(if ($now) { 'one is running' } else { 'none running' }), $($list.Count) recorded$(if ($new) { ', 1 new' })"
    } catch { Write-Warning "The emission was not read: $($_.Exception.Message)" }
}

# The artefacts' older sales, once, for their price history: in the time that is left of a run.
function Update-Back([pscredential]$cred) {
    $size = 200; $n = 0; $asked = 0
    $since = [DateTime]::UtcNow.AddDays(-60)
    $ids = @([SzBuilder]::BackIds($HistoryDir))
    foreach ($id in $ids) {
        $whole = $false
        try {
            for ($page = 0; $page -lt 60; $page++) {
                if (-not (Test-Time)) { break }
                $text = Get-ApiText "eu/auction/$id/history?limit=$size&offset=$($page * $size)&additional=true" $cred
                $asked++
                $more = [SzBuilder]::AddSales("back $id", $text, $size, $since)
                Start-Sleep -Milliseconds $PauseMs
                if (-not $more) { $whole = $true; break }
            }
            if ($page -ge 60) { $whole = $true }
        } catch [ArgumentException] { $whole = $page -gt 0 }      # EXBO goes back no further
        if (-not $whole) { break }
        [SzBuilder]::SaveBack($HistoryDir, $id)
        $n++
    }
    if ($ids.Count) { Write-Host "Older sales for the price history: $n of $($ids.Count) artefacts, $asked requests" }
}

# The list copied in the app is recognised by its first line; any other clipboard text is ignored.
function Import-PriceList {
    $text = $ListText
    if (-not $text) { try { $text = [string](Get-Clipboard -Raw -ErrorAction Stop) } catch { return } }
    try {
        $done = [SzBuilder]::ImportList($OutDir, $ListFile, $text)
        if ($done) { Write-Host $done }
    } catch { Write-Warning "The copied list was not saved: $($_.Exception.Message)" }
}

function Update-ApiPrices([pscredential]$cred) {
    $days = 14; $size = 200; $maxPages = 5
    $since = [DateTime]::UtcNow.AddDays(-$days)
    $ids = [SzBuilder]::ArtefactIds($OutDir, $SalesFile)
    foreach ($w in [SzBuilder]::Warnings) { Write-Warning $w }
    [SzBuilder]::Warnings.Clear()
    $n = 0; $skipped = 0; $asked = 0
    try {
        foreach ($id in $ids) {
            if ($n -and -not (Test-Time)) { break }
            Send-Ahead $ids $n $cred
            try {
                for ($page = 0; $page -lt $maxPages; $page++) {
                    $text = Get-ApiText $(if ($page) { "eu/auction/$id/history?limit=$size&offset=$($page * $size)&additional=true" } else { Get-FirstPage $id }) $cred
                    $asked++
                    $more = [SzBuilder]::AddSales($id, $text, $size, $since)
                    Start-Sleep -Milliseconds $PauseMs     # go easy on the API
                    if (-not $more) { break }
                }
                [SzBuilder]::EndSales($id)
            } catch [ArgumentException] {
                $skipped++
                if ($skipped -eq 5 -and $n -eq 4) { throw "the first 5 artefacts were all refused ($($_.Exception.Message))" }
            }
            $n++
            if (-not $Unattended) { Write-Host -NoNewline ("`rReading the newest EU sales from EXBO: {0} of {1} artefacts " -f $n, $ids.Count) }
        }
        Write-Host $(if ($Unattended) { "$n of $($ids.Count) artefacts read with $asked requests in $([Math]::Round(((Get-Date) - $started).TotalMinutes, 1)) minutes" } else { '' })
        if ($n -lt $ids.Count) { Write-Host "The time is up: the other $($ids.Count - $n) artefacts come first in the next run." }
        if ($Unattended -and ($slowed -or $limits)) { Write-Host "EXBO asked to slow down $slowed times. Limits: $limits" }
        if ($skipped) { Write-Warning "EXBO had no answer for $skipped artefact(s): archive price kept." }
    } catch {
        if ($n) { Write-Host '' }
        if ($n -eq 0) { throw }
        Write-Warning "Stopped after $n of $($ids.Count) artefacts ($($_.Exception.Message)). The others keep their archive price."
    } finally { Stop-Ahead }
    Write-Host ([SzBuilder]::FinishSales($OutDir, $days))
    if ($SalesFile) { [SzBuilder]::SaveSales($SalesFile, $days) }
}

function Update-Prices([bool]$ask) {
    if (-not $Unattended) { Import-PriceList }
    Update-ArchivePrices
    $cred = Read-ApiKey
    $typed = $false
    if (-not $cred) {
        if ($Unattended) { throw 'EXBO_CLIENT_ID and EXBO_CLIENT_SECRET are not set' }
        if (-not $ask) { return }       # no API access saved: the archive prices are used
        $cred = Request-ApiKey
        $typed = $true
        if (-not $cred) { Write-Host "No API access given: using the archive prices."; return }
    }
    $saveKey = {
        $cred | Export-Clixml $KeyFile
        Write-Host "Your EXBO access is saved, encrypted, in $KeyFile. You won't be asked again."
    }
    try {
        if (Update-OtherPrices $cred) {
            if ($typed) { & $saveKey; $typed = $false }
            if (-not $Unattended) { Write-Host "Your items are saved. Next: all artefacts, up to 15 minutes. If you only wanted your items, you can close this window now." }
        }
        if ($EmissionFile) { Update-Emission $cred }            # now, in case the rest breaks off, and again at the end
        Update-ApiPrices $cred
        if ($typed) { & $saveKey }
        if ($HistoryDir) { [SzBuilder]::SaveArtefactHistory($HistoryDir) }
        if ($MarketFile) { Update-Market $cred }
        if ($HistoryDir) { Update-Back $cred }
        if ($EmissionFile) { Update-Emission $cred }
    } catch [UnauthorizedAccessException] {
        if ($Unattended) { throw }
        Write-Warning "$($_.Exception.Message) The saved prices are kept."
        if ($typed) { Write-Host "Nothing was saved. Run prices.cmd to try again." }
        else { Write-Host "If you changed the key, delete exbo-key.xml and run prices.cmd again." }
    } catch {
        if ($Unattended) { throw }
        Write-Warning "Not all sales were read: $($_.Exception.Message). The saved prices are kept."
        if ($typed) { Write-Host "Your key was not checked and not saved. Run prices.cmd to try again." }
    }
}

if ($PricesOnly) {
    if (-not (Test-Path (Join-Path $OutDir 'data\core.js'))) { throw "Run update.cmd first: there is no database in $OutDir yet." }
    Update-Prices $true
    if (-not $Unattended) { Write-Host "Refresh the page in your browser to see the prices." }
    return
}

# Latest data version info (optional, only if GitHub answers)
$sourceInfo = "github.com/$repo"
try {
    $c =Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/commits/main" -TimeoutSec 20
    $sourceInfo = "github.com/$repo @ $($c.sha.Substring(0,7)) ($(([datetime]$c.commit.committer.date).ToString('yyyy-MM-dd')))"
} catch { }

$tmp = $null
try {
    if (-not $SourceDir) {
        $tmp = Join-Path $env:TEMP ("stalzonedb-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp | Out-Null
        if ($ZipPath) {
            $zip = (Resolve-Path $ZipPath).Path
        } else {
            $zip = Join-Path $tmp 'repo.zip'
            Write-Host "Downloading the database from GitHub (~180 MB), this takes a moment..."
            Invoke-WebRequest -Uri "https://github.com/$repo/archive/refs/heads/main.zip" -OutFile $zip -UseBasicParsing
        }
        Write-Host "Extracting the EU data..."
        $SourceDir = Join-Path $tmp 'global'
        [SzBuilder]::ExtractGlobal($zip, $SourceDir)
    }
    if (-not (Test-Path (Join-Path $SourceDir 'listing.json'))) { throw "listing.json not found in $SourceDir" }

    Write-Host "Building the local database in $OutDir ..."
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $summary = [SzBuilder]::Build((Resolve-Path $SourceDir).Path, $OutDir, $sourceInfo,
        (Join-Path $PSScriptRoot 'appearance-fixes.txt'), (Join-Path $PSScriptRoot 'barter-offers.txt'), (Join-Path $PSScriptRoot 'cases.txt'))
    Set-GameNameInData (Join-Path $OutDir 'data')
    Write-Host "Done in $([int]$sw.Elapsed.TotalSeconds)s: $summary"
    foreach ($w in [SzBuilder]::Warnings) { Write-Warning $w }

    Update-Prices $false
    Write-Host "Open index.html to use the database."
}
finally {
    if ($tmp -and (Test-Path $tmp)) { Remove-Item -Recurse -Force $tmp }
}
