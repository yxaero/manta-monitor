using System;
using System.Collections.Generic;

namespace MantaMonitor
{
    /// <summary>
    /// The "mantaGpu" setting: which GPU is sent to the pad. protocol/gpus.md.
    ///
    /// The panel lists every GPU, but the pad has exactly one GPU slot (bytes
    /// 4, 6 and 9 of the SYSMON frame), so one of them has to be chosen. null
    /// means Auto - the first GPU in system order, which on Windows is DXGI
    /// adapter 0, the one driving the main display.
    ///
    /// Both an id and a name are stored because neither is enough alone. The
    /// id (LibreHardwareMonitor's Identifier, e.g. /gpu-nvidia/1) separates two
    /// identical cards but can shift when a card moves slot; the name survives
    /// that but cannot separate identical cards. Resolve wants both to agree,
    /// then falls back to a unique name.
    ///
    /// Immutable, so the UI thread can swap it while a poll is reading it on
    /// the thread pool.
    /// </summary>
    public sealed class GpuChoice
    {
        public string Id { get; }
        public string Name { get; }

        private GpuChoice(string id, string name)
        {
            Id = id;
            Name = name;
        }

        /// <summary>
        /// Read the setting as stored or as sent by the panel. JavaScriptSerializer
        /// hands a JSON object over as Dictionary&lt;string, object&gt;; anything
        /// else, or an object with neither field, is Auto rather than a choice
        /// that can never match.
        /// </summary>
        public static GpuChoice From(object value)
        {
            if (!(value is Dictionary<string, object> d)) return null;
            string id = d.TryGetValue("id", out var i) ? i as string : null;
            string name = d.TryGetValue("name", out var n) ? n as string : null;
            if (string.IsNullOrEmpty(id) && string.IsNullOrEmpty(name)) return null;
            return new GpuChoice(id, name);
        }

        /// <summary>The shape persisted in settings.json.</summary>
        public Dictionary<string, object> ToSetting() => new Dictionary<string, object>
        {
            { "id", Id },
            { "name", Name },
        };

        public override string ToString() => (Id ?? "?") + " \"" + (Name ?? "?") + "\"";

        /// <summary>
        /// The five-step resolution of protocol/gpus.md, run on every poll by
        /// both the real and the simulated source so the two cannot disagree.
        ///
        /// A saved choice that matches nothing falls back to the first GPU but
        /// is NOT cleared: a driver reset or an unplugged eGPU makes a card
        /// vanish for a while, and it should be picked again by itself once it
        /// is back rather than leaving the user to re-select it. On Windows
        /// "back" means the next launch, as the GPU list is read at startup
        /// (HardwareMonitor).
        ///
        /// With no GPU at all, missing stays false like every other host: it
        /// means "fell back to gpus[0]", and there is no gpus[0] to fall to.
        /// </summary>
        public static GpuSelection Resolve(IList<string> ids, IList<string> names, GpuChoice choice)
        {
            bool auto = choice == null;
            if (ids.Count == 0) return new GpuSelection(-1, null, auto, false);
            if (auto) return new GpuSelection(0, ids[0], true, false);

            // The id counts only with the saved name: LHM Identifiers are
            // positional (/gpu-nvidia/N), so after the chosen card is removed
            // the next card inherits its id, and an id-only match would send
            // that card as if the user had picked it.
            if (!string.IsNullOrEmpty(choice.Id))
                for (int i = 0; i < ids.Count; i++)
                    if (string.Equals(ids[i], choice.Id, StringComparison.Ordinal)
                        && (string.IsNullOrEmpty(choice.Name) || string.Equals(names[i], choice.Name, StringComparison.Ordinal)))
                        return new GpuSelection(i, ids[i], false, false);

            // By name only when exactly one GPU has it. Two identical cards
            // would otherwise resolve to whichever enumerated first - a
            // guess dressed up as a match.
            if (!string.IsNullOrEmpty(choice.Name))
            {
                int hit = -1, count = 0;
                for (int i = 0; i < names.Count; i++)
                    if (string.Equals(names[i], choice.Name, StringComparison.Ordinal)) { hit = i; count++; }
                if (count == 1) return new GpuSelection(hit, ids[hit], false, false);
            }

            return new GpuSelection(0, ids[0], false, true);
        }
    }

    /// <summary>Which entry of gpus[] is sent: the snapshot's gpuSel.</summary>
    public sealed class GpuSelection
    {
        public int Index { get; }
        public string Id { get; }
        public bool Auto { get; }
        public bool Missing { get; }

        public GpuSelection(int index, string id, bool auto, bool missing)
        {
            Index = index;
            Id = id;
            Auto = auto;
            Missing = missing;
        }

        /// <summary>The wire shape, lower-case keys like the rest of the snapshot.</summary>
        public object Payload() => new { index = Index, id = Id, auto = Auto, missing = Missing };
    }
}
