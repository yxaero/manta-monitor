using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace MantaMonitor
{
    /// <summary>
    /// Borderless panel hosting the shared web UI.
    ///
    /// The design is a rounded card with a notch pointing at the tray, sitting
    /// on nothing. WebView2's per-pixel alpha is unreliable, so the window is
    /// clipped to the card's silhouette with a GDI Region instead: no alpha
    /// blending, but exact, stable, and it costs no compositing.
    /// </summary>
    public class PanelForm : Form
    {
        // These mirror ui/panel.css exactly. .drop is 392px wide with
        // margin: 9px 12px 12px, border-radius 10px, and .notch is an 11px
        // square rotated 45deg sitting at top:-6px. The PAGE draws the card and
        // the notch; this class only clips the window to their silhouette, so
        // any drift between these numbers and the stylesheet shows up as
        // content sliced off an edge.
        public const int PanelWidth = 392;
        private const int SideMargin = 12;   // .drop margin left/right
        private const int TopMargin = 9;     // .drop margin-top (notch side)
        private const int BottomMargin = 12; // .drop margin-bottom
        private const int Radius = 10;       // .drop border-radius
        private const int NotchCss = 11;     // .notch width/height before rotation

        private readonly WebView2 _web = new WebView2();
        private Bridge _bridge;
        private int _notchX = PanelWidth / 2;
        private bool _notchTop = true;
        private int _contentHeight = 480;
        private int _contentHeightCss = 456;

        public event Action Deactivated2;

        /// <summary>Raised once the user finishes dragging the panel somewhere.</summary>
        public event Action Pinned;

        /// <summary>
        /// A pinned panel stays put: it does not hide when it loses focus, and
        /// it drops the notch because it is no longer pointing at the tray.
        /// </summary>
        public bool IsPinned { get; private set; }

        /// <summary>
        /// Device pixels per CSS pixel, as reported by the page itself.
        ///
        /// Do NOT use Form.DeviceDpi here. WinForms and WebView2 can disagree:
        /// on this machine DeviceDpi reported 96 while the WebView rendered at
        /// 125%, so a 416-device-pixel window gave the page a 334 CSS px
        /// viewport and quietly sliced 58px off a 392px card. window.devicePixelRatio
        /// is what the layout actually used, so it is the only safe source.
        /// </summary>
        private double _scale = 1.0;
        private double CssScale => _scale;

        private int Px(int css) => (int)Math.Round(css * _scale);

        /// <summary>Re-read the page's scale and resize to match.</summary>
        public async Task SyncScaleAsync()
        {
            try
            {
                var s = await _web.CoreWebView2.ExecuteScriptAsync("window.devicePixelRatio");
                if (double.TryParse(s, System.Globalization.NumberStyles.Float,
                                    System.Globalization.CultureInfo.InvariantCulture, out double dpr)
                    && dpr > 0.1 && dpr < 8)
                {
                    if (Math.Abs(dpr - _scale) > 0.001)
                    {
                        _scale = dpr;
                        Log.Info("panel scale -> " + dpr.ToString("0.###") + " (devicePixelRatio)");
                        Width = Px(PanelWidth + SideMargin * 2);
                        Height = Px((_contentHeightCss) + 24);
                        ApplyRegion();
                    }
                }
            }
            catch (Exception e) { Log.Warn("scale sync failed: " + e.Message); }
        }

        public PanelForm()
        {
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            TopMost = true;
            StartPosition = FormStartPosition.Manual;
            BackColor = Color.FromArgb(2, 29, 72);   // oceanic bg, behind the card
            Width = Px(PanelWidth + SideMargin * 2);
            Height = _contentHeight;
            KeyPreview = true;

            _web.Dock = DockStyle.Fill;
            Controls.Add(_web);
        }

        public async Task InitAsync(string uiRoot, Bridge bridge)
        {
            _bridge = bridge;

            // Keep the browser's user data beside the app so the whole thing
            // stays portable: nothing in %LOCALAPPDATA% unless the folder is
            // read-only, in which case fall back.
            string udf = AppPaths.InData("webview-data");
            try { Directory.CreateDirectory(udf); }
            catch { udf = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MantaMonitor", "webview-data"); }

            var env = await CoreWebView2Environment.CreateAsync(null, udf);
            await _web.EnsureCoreWebView2Async(env);

            var c = _web.CoreWebView2;
            c.Settings.AreDefaultContextMenusEnabled = false;
            c.Settings.AreDevToolsEnabled = false;
            c.Settings.IsStatusBarEnabled = false;
            c.Settings.IsZoomControlEnabled = false;
            c.Settings.AreBrowserAcceleratorKeysEnabled = false;

            // Serve ui/ from a virtual host rather than file:// so the page has
            // a normal web origin (localStorage works, no file:// quirks).
            //
            // Two ways to put files behind that origin. The folder mapping is
            // WebView2's own and is used whenever ui/ is on disk. The
            // single-file layout has no ui/ to point at, so there the same
            // origin is served out of the exe's resources instead - same URLs,
            // same origin, so nothing in the page can tell the difference.
            if (Bundle.Has("ui/index.html"))
            {
                c.AddWebResourceRequestedFilter("https://manta.ui/*", CoreWebView2WebResourceContext.All);
                c.WebResourceRequested += (s3, e3) => ServeEmbedded(env, e3);
            }
            else
            {
                c.SetVirtualHostNameToFolderMapping("manta.ui", uiRoot, CoreWebView2HostResourceAccessKind.Deny);
            }

            string shim = Payload.Text("Bridge.js");
            await c.AddScriptToExecuteOnDocumentCreatedAsync(shim);

            c.WebMessageReceived += (s, e) => _bridge.Handle(e.WebMessageAsJson);

            _web.DefaultBackgroundColor = Color.FromArgb(2, 29, 72);
            c.NavigationCompleted += async (s2, e2) => await SyncScaleAsync();
            c.Navigate("https://manta.ui/index.html");
        }

        /// <summary>
        /// Answer one https://manta.ui/... request out of the embedded payload.
        ///
        /// The path is taken from the URL and looked up verbatim, so there is no
        /// filesystem to traverse out of; anything not shipped is a plain 404.
        /// </summary>
        private static void ServeEmbedded(CoreWebView2Environment env, CoreWebView2WebResourceRequestedEventArgs e)
        {
            string rel;
            try
            {
                var uri = new Uri(e.Request.Uri);
                rel = "ui" + uri.AbsolutePath;                 // AbsolutePath keeps the leading /
                rel = Uri.UnescapeDataString(rel);
            }
            catch { return; }

            var bytes = Payload.Bytes(rel);
            if (bytes == null)
            {
                Log.Warn("panel: 404 " + rel);
                e.Response = env.CreateWebResourceResponse(null, 404, "Not Found", string.Empty);
                return;
            }

            e.Response = env.CreateWebResourceResponse(
                new MemoryStream(bytes), 200, "OK",
                "Content-Type: " + Payload.Mime(rel) + "\r\nCache-Control: no-cache");
        }

        public void Post(string json) => _web.CoreWebView2?.PostWebMessageAsJson(json);

        public Task<string> EvalAsync(string js) => _web.CoreWebView2.ExecuteScriptAsync(js);

        /// <summary>Content asked for a new height (ui/panel.js reportHeight).</summary>
        public void SetContentHeight(int cssHeight)
        {
            // What panel.js reports is already the WHOLE window: its formula is
            // 9 + head + view + foot + 14, which is the card plus both of
            // .drop's margins. Adding anything on top made the window taller
            // than the card the page paints, and the clip region then exposed
            // that strip as a bare white box hanging under the panel.
            _contentHeightCss = Math.Max(120, Math.Min(720, cssHeight));
            int h = Px(_contentHeightCss);
            if (h == Height) return;
            _contentHeight = h;
            Height = h;
            ApplyRegion();
        }

        public void PlaceNear(Rectangle trayBounds, Rectangle workArea)
        {
            // A pinned panel keeps the position the user put it in; reopening it
            // from the tray must not yank it back down to the corner.
            if (IsPinned) { PostPlacement(); return; }

            int cx = trayBounds.X + trayBounds.Width / 2;
            int x = Math.Max(workArea.Left, Math.Min(cx - Width + Px(60), workArea.Right - Width));
            _notchTop = trayBounds.Y < workArea.Y + workArea.Height / 2;
            int y = _notchTop ? trayBounds.Bottom - Px(TopMargin) : trayBounds.Top - Height + Px(BottomMargin);
            Location = new Point(x, Math.Max(workArea.Top, y));
            _notchX = Math.Max(Px(SideMargin + 20), Math.Min(Width - Px(SideMargin + 20), cx - x));
            ApplyRegion();
            PostPlacement();
        }

        /// <summary>
        /// Clip the window to the card the page draws, plus a small box where
        /// the CSS notch pokes out. Note this trades away .drop's soft
        /// box-shadow: a GDI region is 1-bit, so the edge is hard.
        /// </summary>
        private void ApplyRegion()
        {
            // .drop's margin is "9px 12px 12px" in the stylesheet and does NOT
            // swap when the notch flips, so the card always starts TopMargin
            // down. Deriving the top from the notch side instead put the region
            // 3px out whenever the panel opened ABOVE the tray - which is every
            // ordinary Windows setup, the taskbar being at the bottom.
            int cardH = Height - Px(TopMargin) - Px(BottomMargin);
            if (cardH < 40) return;
            var card = new Rectangle(Px(SideMargin), Px(TopMargin), Px(PanelWidth), cardH);

            using (var gp = new GraphicsPath())
            {
                // Winding, NOT the default Alternate.
                //
                // The notch overlaps the card, and under Alternate two
                // overlapping subpaths cancel each other: the overlap became a
                // HOLE punched clean through the panel, showing the desktop
                // behind it. That is the stray box people kept seeing - the top
                // half was the notch legitimately sticking out, the bottom half
                // was a window straight through the card. It followed the notch
                // around because it WAS the notch.
                gp.FillMode = FillMode.Winding;
                int d = Px(Radius) * 2;
                gp.AddArc(card.Left, card.Top, d, d, 180, 90);
                gp.AddArc(card.Right - d, card.Top, d, d, 270, 90);
                gp.AddArc(card.Right - d, card.Bottom - d, d, d, 0, 90);
                gp.AddArc(card.Left, card.Bottom - d, d, d, 90, 90);
                gp.CloseFigure();

                // Let the page's notch show through - as a DIAMOND, matching
                // what the stylesheet actually paints.
                //
                // This used to add a 16px square. The page draws an 11px square
                // rotated 45 degrees, so the square's four corners fell outside
                // the diamond: region said "show these pixels", the page painted
                // nothing there, and WebView2's own background colour came
                // through instead of --panel. That is the stray box hanging off
                // the panel edge, and it moved with the notch because it WAS the
                // notch's bounding square.
                //
                // .notch is 11x11 at top/bottom -6px, rotated about its centre,
                // which puts the centre half a pixel outside the card edge and
                // gives a half-diagonal of 11*sqrt(2)/2.
                if (!IsPinned)
                {
                    double half = NotchCss * Math.Sqrt(2) / 2;
                    int hd = (int)Math.Round(half * CssScale);
                    int cxN = _notchX;
                    int cyN = _notchTop
                        ? card.Top - (int)Math.Round(0.5 * CssScale)
                        : card.Bottom + (int)Math.Round(0.5 * CssScale);
                    gp.AddPolygon(new[]
                    {
                        new Point(cxN - hd, cyN),
                        new Point(cxN, cyN - hd),
                        new Point(cxN + hd, cyN),
                        new Point(cxN, cyN + hd),
                    });
                }

                Region?.Dispose();
                Region = new Region(gp);
            }
        }

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern bool ReleaseCapture();

        [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
        private static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);

        private const int WM_NCLBUTTONDOWN  = 0x00A1;
        private const int WM_ENTERSIZEMOVE   = 0x0231;
        private const int WM_EXITSIZEMOVE    = 0x0232;
        private const int HTCAPTION          = 0x0002;

        /// <summary>
        /// True for the duration of a drag. The sampler uses it to stop doing
        /// per-second work while the window is being moved - a redrawn tray icon
        /// and a DOM update land in the middle of the modal move loop otherwise.
        /// </summary>
        public bool IsMoving { get; private set; }

        /// <summary>
        /// Hand the drag to Windows.
        ///
        /// The window is borderless and its content is a WebView, so there is no
        /// title bar to grab. The page reports a press on its header and we tell
        /// Windows to treat it as one - which gets the real drag loop, snapping
        /// and multi-monitor handling for free, rather than a hand-rolled
        /// mouse-move chase that stutters behind the cursor.
        /// </summary>
        public void BeginDrag()
        {
            try
            {
                _dragFrom = Location;
                ReleaseCapture();
                SendMessage(Handle, WM_NCLBUTTONDOWN, (IntPtr)HTCAPTION, IntPtr.Zero);
            }
            catch (Exception e) { Log.Warn("drag: " + e.Message); }
        }

        private Point? _dragFrom;

        /// <summary>
        /// Did that move loop actually move anything?
        ///
        /// A plain click on the header enters and leaves the modal loop just
        /// like a drag does, so without this a click would pin the panel. The
        /// few pixels of slack cover a click with an unsteady hand.
        /// </summary>
        private bool MovedFar()
        {
            if (_dragFrom == null) return false;
            var d = _dragFrom.Value;
            return Math.Abs(Location.X - d.X) + Math.Abs(Location.Y - d.Y) > 4;
        }

        /// <summary>
        /// Keep the window somewhere it can be grabbed again.
        ///
        /// It has no title bar, so its own header is the only drag handle. Let
        /// that go off the top of the screen and there is no way to get the
        /// panel back - a real drag test left it at y = -1.
        /// </summary>
        private void ClampToScreen()
        {
            var wa = Screen.FromHandle(Handle).WorkingArea;
            int x = Location.X, y = Location.Y;
            x = Width  <= wa.Width  ? Math.Max(wa.Left, Math.Min(x, wa.Right  - Width))  : wa.Left;
            y = Height <= wa.Height ? Math.Max(wa.Top,  Math.Min(y, wa.Bottom - Height)) : wa.Top;
            if (x != Location.X || y != Location.Y) Location = new Point(x, y);
        }

        /// <summary>Reopen pinned, at the spot the user left it.</summary>
        public void RestorePinned(Point at)
        {
            IsPinned = true;
            Location = at;
            ClampToScreen();        // the saved spot may predate a display change
            ApplyRegion();
            PostPlacement();
        }

        /// <summary>Back to being a dropdown that points at the tray.</summary>
        public void Unpin()
        {
            if (!IsPinned) return;
            IsPinned = false;
            ApplyRegion();
            PostPlacement();
        }

        protected override void WndProc(ref Message m)
        {
            base.WndProc(ref m);

            if (m.Msg == WM_ENTERSIZEMOVE) { IsMoving = true; return; }

            // Fires once when the drag finishes, unlike OnMove which fires all
            // the way through it.
            if (m.Msg != WM_EXITSIZEMOVE) return;
            IsMoving = false;

            bool moved = MovedFar();
            _dragFrom = null;
            if (!moved) return;         // a click on the header, not a drag

            ClampToScreen();
            if (!IsPinned)
            {
                IsPinned = true;
                ApplyRegion();
                PostPlacement();
            }
            Pinned?.Invoke();           // save wherever it landed
        }

        /// <summary>
        /// Current placement, for BuildInit.
        ///
        /// Posting it is not enough on startup: InitAsync returns as soon as
        /// Navigate is called, so a restored pinned panel posted its placement
        /// into a document that did not exist yet, and the page came up showing
        /// a notch and no close button despite being pinned. Handing it over
        /// with init instead removes the race entirely.
        /// </summary>
        public object Placement() => new
        {
            notch = IsPinned ? "none" : (_notchTop ? "top" : "bottom"),
            notchX = (int)Math.Round(_notchX / CssScale),
            pinned = IsPinned,
        };

        private void PostPlacement() =>
            Post("{\"event\":\"placement\",\"payload\":{\"notch\":\"" +
                 (IsPinned ? "none" : (_notchTop ? "top" : "bottom")) +
                 "\",\"notchX\":" + (int)Math.Round(_notchX / CssScale) +
                 ",\"pinned\":" + (IsPinned ? "true" : "false") + "}}");

        protected override void OnDpiChangedAfterParent(EventArgs e)
        {
            base.OnDpiChangedAfterParent(e);
            Log.Info("monitor dpi changed -> " + DeviceDpi);
            _ = SyncScaleAsync();
        }

        protected override void OnDeactivate(EventArgs e)
        {
            base.OnDeactivate(e);
            Deactivated2?.Invoke();
        }

        protected override bool ShowWithoutActivation => false;
    }
}
