using System;
using System.Web.Script.Serialization;

namespace MantaMonitor
{
    /// <summary>
    /// JS -> C# call handling for the panel. Mirrors the Electron preload
    /// surface exactly (init / set / resize + pushed events), so ui/panel.js
    /// runs unmodified against either host.
    /// </summary>
    public class Bridge
    {
        private readonly JavaScriptSerializer _js = new JavaScriptSerializer();

        public Func<object> OnInit;
        public Func<string, object, object> OnSet;
        public Action<int> OnResize;
        public Action OnDrag;
        public Action<string> Send;     // raw JSON -> the page

        private class Msg
        {
            public int? id { get; set; }
            public string method { get; set; }
            public object[] args { get; set; }
        }

        public void Handle(string json)
        {
            Msg m;
            try { m = _js.Deserialize<Msg>(json); }
            catch (Exception e) { Log.Warn("bridge: bad message: " + e.Message); return; }
            if (m?.method == null) return;

            try
            {
                switch (m.method)
                {
                    case "init":
                        Reply(m.id, OnInit?.Invoke());
                        break;
                    case "set":
                        var key = m.args != null && m.args.Length > 0 ? m.args[0] as string : null;
                        var val = m.args != null && m.args.Length > 1 ? m.args[1] : null;
                        Reply(m.id, OnSet?.Invoke(key, val));
                        break;
                    case "resize":
                        if (m.args != null && m.args.Length > 0)
                            OnResize?.Invoke(Convert.ToInt32(m.args[0]));
                        break;
                    case "drag":
                        OnDrag?.Invoke();
                        break;
                    default:
                        Log.Warn("bridge: unknown method " + m.method);
                        break;
                }
            }
            catch (Exception e)
            {
                Log.Warn("bridge: " + m.method + " failed: " + e.Message);
            }
        }

        private void Reply(int? id, object result)
        {
            if (id == null) return;
            Send?.Invoke(_js.Serialize(new { id = id.Value, result }));
        }

        public void Emit(string ev, object payload)
        {
            Send?.Invoke(_js.Serialize(new { @event = ev, payload }));
        }

        public string ToJson(object o) => _js.Serialize(o);
    }
}
