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

        /// <summary>
        /// How much shorter than the screen's work area the window stays, in
        /// CSS px - the same 40 the macOS (visibleFrame) and Linux (workarea)
        /// hosts leave.
        /// </summary>
        private const int ScreenGapCss = 40;

        private readonly WebView2 _web = new WebView2();
        private Bridge _bridge;
        private Color _backdrop = Color.FromArgb(0x04, 0x24, 0x4F);   // oceanic --panel, see SetBase
        private int _notchX = PanelWidth / 2;
        private bool _notchTop = true;

        /// <summary>What the page last asked for (CSS px), before the screen limit.</summary>
        private int _requestedCss = 480;
        /// <summary>The height actually applied (CSS px): the request, within the screen.</summary>
        private int _contentHeightCss = 480;

        // Where PlaceNear last anchored the panel, so a height or scale change
        // while it is open can re-anchor it instead of letting it grow off the
        // screen. Device px, like everything WinForms hands out here.
        private bool _anchored;
        private Rectangle _trayBounds, _trayWorkArea;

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
                        // Exactly the page's last height, rescaled - nothing
                        // added. This used to be _contentHeightCss + 24, which
                        // at any scale but 100% opened the window 24 CSS px
                        // taller than the card (814 device px for a 627 px
                        // compact view at 125%): the clip region then showed
                        // a dark strip under the card, and since the page only
                        // re-reports a height that moved, it stayed until a
                        // mode switch. See SetContentHeight.
                        ApplyHeight(true);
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
            BackColor = _backdrop;
            Width = Px(PanelWidth + SideMargin * 2);
            Height = Px(_contentHeightCss);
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

            _web.DefaultBackgroundColor = _backdrop;
            c.NavigationCompleted += async (s2, e2) =>
            {
                await SyncScaleAsync();
                // A region set before the page existed told it nothing, and
                // a scale that did not change re-applies nothing.
                PostCardHeight();
            };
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

        /// <summary>
        /// The colour behind the page, for the theme's base: its --panel.
        ///
        /// The region takes in a few pixels the page leaves bare - the half of
        /// the notch that pokes out past the card, and the anti-aliased rim of
        /// the rounded corners - and this is what fills them. The card has no
        /// border any more (its outline read as a light frame round the panel),
        /// so with the old fixed oceanic background those pixels drew a dark
        /// rim round a BLACK or WHITE card. In the card's own colour they are
        /// part of it.
        /// </summary>
        public void SetBase(string themeBase)
        {
            switch (themeBase)
            {
                case "black": _backdrop = Color.FromArgb(0x15, 0x15, 0x15); break;
                case "white": _backdrop = Color.FromArgb(0xE7, 0xE6, 0xE1); break;
                default:      _backdrop = Color.FromArgb(0x04, 0x24, 0x4F); break;
            }
            BackColor = _backdrop;
            if (_web.CoreWebView2 != null) _web.DefaultBackgroundColor = _backdrop;
        }

        public void Post(string json) => _web.CoreWebView2?.PostWebMessageAsJson(json);

        public Task<string> EvalAsync(string js) => _web.CoreWebView2.ExecuteScriptAsync(js);

        /// <summary>Content asked for a new height (ui/panel.js reportHeight).</summary>
        public void SetContentHeight(int cssHeight)
        {
            // What panel.js reports is already the WHOLE window: the card it
            // measures plus .drop's margins (9 + 12), read from the page's own
            // layout. Adding anything on top made the window taller
            // than the card the page paints, and the clip region then exposed
            // that strip as a bare white box hanging under the panel.
            _requestedCss = cssHeight;
            ApplyHeight(false);
        }

        /// <summary>
        /// The tallest the window may be, in CSS px: the work area less
        /// ScreenGapCss, as on macOS and Linux.
        ///
        /// This was a fixed 720. Milestone 2's GPU picker took Settings past
        /// it on any machine with two or more GPUs (751 px on a three-GPU box
        /// with the admin banner), so Settings scrolled and pushed SENSORS -
        /// the ENABLE button the banner points at - below the fold, while the
        /// other hosts, which clamp to the screen, showed it whole.
        /// </summary>
        private int MaxCssHeight(Rectangle workArea) =>
            Math.Max(120, (int)Math.Floor(workArea.Height / _scale) - ScreenGapCss);

        /// <summary>The work area the panel is (or, unpinned, will open) in.</summary>
        private Rectangle CurrentWorkArea()
        {
            if (_anchored && !IsPinned) return _trayWorkArea;
            try { return Screen.FromHandle(Handle).WorkingArea; }
            catch { return Screen.PrimaryScreen.WorkingArea; }
        }

        /// <summary>
        /// Size the window to the page's last request, within the screen, and
        /// keep an open panel where it belongs.
        ///
        /// The window used to grow and shrink from its top edge only. Opened
        /// above a bottom taskbar - every ordinary Windows setup - that pushed
        /// the card's bottom under the taskbar and off the screen whenever it
        /// grew while open: compact to full or to Settings, or the startup
        /// panel of --show-panel, which is placed before the page has reported
        /// a height (measured: placed at 480 px, then 814 px tall, its bottom
        /// at y = 2446 on a 2160 px screen). Now an unpinned panel is put back
        /// at the tray, so above it the bottom edge holds and below it the top
        /// does (the Linux host does the same), and a pinned one is kept on
        /// its screen.
        /// </summary>
        private void ApplyHeight(bool rescaled)
        {
            _contentHeightCss = Math.Max(120, Math.Min(MaxCssHeight(CurrentWorkArea()), _requestedCss));
            int h = Px(_contentHeightCss);
            // Same window, but the request may have crossed the screen limit,
            // which changes the card's max-height.
            if (h == Height && !rescaled) { PostCardHeight(); return; }
            Height = h;

            // Not mid-drag: the panel is following the cursor and is about to
            // be pinned wherever it lands.
            if (Visible && !IsPinned && _anchored && !IsMoving)
            {
                PlaceAtTray();
                // Only a new scale moves the notch in CSS terms; a height
                // change leaves x, and so the notch, where it was.
                if (rescaled) PostPlacement();
                return;
            }
            if (Visible && IsPinned) ClampToScreen();
            ApplyRegion();
        }

        public void PlaceNear(Rectangle trayBounds, Rectangle workArea)
        {
            // A pinned panel keeps the position the user put it in; reopening it
            // from the tray must not yank it back down to the corner.
            if (IsPinned) { PostPlacement(); return; }

            _trayBounds = trayBounds;
            _trayWorkArea = workArea;
            _anchored = true;
            // The limit is the screen it is opening on, which may not be the
            // one it was last on.
            _contentHeightCss = Math.Max(120, Math.Min(MaxCssHeight(workArea), _requestedCss));
            Height = Px(_contentHeightCss);
            PlaceAtTray();
            PostPlacement();
        }

        /// <summary>Position an unpinned panel against the tray it was last opened from.</summary>
        private void PlaceAtTray()
        {
            var trayBounds = _trayBounds;
            var workArea = _trayWorkArea;
            int cx = trayBounds.X + trayBounds.Width / 2;
            int x = Math.Max(workArea.Left, Math.Min(cx - Width + Px(60), workArea.Right - Width));
            _notchTop = trayBounds.Y < workArea.Y + workArea.Height / 2;
            int y = _notchTop ? trayBounds.Bottom - Px(TopMargin) : trayBounds.Top - Height + Px(BottomMargin);
            Location = new Point(x, Math.Max(workArea.Top, y));
            _notchX = Math.Max(Px(SideMargin + 20), Math.Min(Width - Px(SideMargin + 20), cx - x));
            ApplyRegion();
        }

        /// <summary>
        /// Clip the window to the card the page draws, plus a small box where
        /// the CSS notch pokes out. A GDI region is 1-bit, so the edge is
        /// hard; the card has no border or shadow for it to cut through.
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
            PostCardHeight();
        }

        /// <summary>
        /// Make the page's card end on the region's last card row.
        ///
        /// panel.js reportHeight() asks for whole CSS px, rounded up, and the
        /// card is laid out at fractional px, so a card left to its content
        /// stopped up to 1 CSS px short of the region. When its bottom fell in
        /// the upper part of a device pixel (Settings at 125 %: 735.5 CSS =
        /// row 919.375, snapped to 919) the region's last card row was bare
        /// page and showed the backdrop (SetBase): a 1-device-pixel line of
        /// --panel under the --panelHi footer, and 25-34 --panel pixels on
        /// each bottom corner, whose arcs sat above the region's.
        ///
        /// So the card gets a min-height that ends it exactly where the region
        /// does; .pbody (flex:1) takes the fraction, and reportHeight, which
        /// measures the parts and not the card, asks for the same height.
        /// The height comes from here rather than from 100vh in a host
        /// stylesheet: when the window's device height is not a whole number
        /// of CSS px, WebView2's viewport is a device pixel taller than the
        /// window (782 device px at 125 % lays out as 626.4 CSS, 783 px), and
        /// a card filling it ran one row past the region, into the notch.
        /// Capped by the screen, the card is taller than the window wants, so
        /// the same value is its max-height too (panel.css's 100vh - 21px has
        /// the same extra row). The minimum never exceeds 100vh - 21px, so a
        /// window that shrinks before this script lands does not push the
        /// footer off its bottom edge.
        /// </summary>
        private void PostCardHeight()
        {
            var c = _web.CoreWebView2;
            if (c == null) return;
            double css = (Height - Px(BottomMargin)) / _scale - TopMargin;
            if (css < 40) return;
            string v = css.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture) + "px";
            string min = "min(" + v + ", calc(100vh - " + (TopMargin + BottomMargin) + "px))";
            string max = _requestedCss > _contentHeightCss ? v : "";
            try
            {
                _ = c.ExecuteScriptAsync("(function () { var d = document.getElementById('drop'); if (!d) return;" +
                                         " d.style.minHeight = '" + min + "'; d.style.maxHeight = '" + max + "'; })()");
            }
            catch (Exception e) { Log.Warn("card height: " + e.Message); }
        }

        /// <summary>
        /// The card's last row inside the window region, between the bottom
        /// corners, in window (device) px: where --screenshot checks that the
        /// footer reaches the region's edge. A notch at the bottom would cross
        /// it, but --screenshot never places the panel at the tray.
        /// </summary>
        public Rectangle BottomCardRow()
        {
            int x0 = Px(SideMargin) + Px(Radius), x1 = Px(SideMargin) + Px(PanelWidth) - Px(Radius);
            return new Rectangle(x0, Height - Px(BottomMargin) - 1, x1 - x0, 1);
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
