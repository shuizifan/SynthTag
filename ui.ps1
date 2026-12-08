# Shared WinForms presentation. Windows PowerShell 5.1; no extra runtime.
if (-not ('SynthTag.ModernButton' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms,System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Windows.Forms;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;

namespace SynthTag {
    // All source I/O belongs to a killable child process; UI painting only reads small memory bitmaps.
    public sealed class ThumbnailCache : IDisposable {
        sealed class Entry { public Bitmap Image; public string State; public LinkedListNode<string> Node; }
        readonly object gate=new object(), processGate=new object();
        readonly Dictionary<string,Entry> cache=new Dictionary<string,Entry>(StringComparer.OrdinalIgnoreCase);
        readonly Dictionary<string,int> pending=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
        readonly LinkedList<string> order=new LinkedList<string>(), jobs=new LinkedList<string>();
        readonly Queue<string[]> warnings=new Queue<string[]>();
        readonly AutoResetEvent wake=new AutoResetEvent(false);
        readonly Control owner; readonly Thread thread;
        Process process; string tempDirectory; bool paused,disposed; int generation;
        public string WorkerScript { get; set; }
        public ThumbnailCache(Control control) { owner=control; thread=new Thread(Work); thread.IsBackground=true; thread.Name="SynthTag thumbnails"; thread.Start(); }
        public int Count { get { lock(gate) return cache.Count; } }
        public bool IsPaused { get { lock(gate) return paused; } }
        public string State(string path) { lock(gate) { Entry e; if(cache.TryGetValue(path,out e)) return e.State; return pending.ContainsKey(path)?"pending":"missing"; } }
        public Bitmap Copy(string path) { lock(gate) { Entry e; return cache.TryGetValue(path,out e)&&e.Image!=null?(Bitmap)e.Image.Clone():null; } }
        public string[][] DrainWarnings() { lock(gate) { var result=warnings.ToArray(); warnings.Clear(); return result; } }
        void Put(string path,Bitmap image,string state) {
            Entry old; if(cache.TryGetValue(path,out old)) { order.Remove(old.Node); if(old.Image!=null) old.Image.Dispose(); }
            cache[path]=new Entry { Image=image, State=state, Node=order.AddLast(path) };
            while(cache.Count>256) { string first=order.First.Value; Entry e=cache[first]; order.RemoveFirst(); cache.Remove(first); if(e.Image!=null)e.Image.Dispose(); }
        }
        public void Draw(Graphics graphics,string path,Rectangle bounds) {
            string state="missing";
            Bitmap bmp=null;
            lock(gate) {
                if(disposed) return;
                Entry e;
                if(cache.TryGetValue(path,out e)) {
                    order.Remove(e.Node); e.Node=order.AddLast(path); state=e.State;
                    bmp=e.Image;
                } else if(!pending.ContainsKey(path) && !paused) {
                    string ext=Path.GetExtension(path).ToLowerInvariant();
                    if(ext!=".png"&&ext!=".jpg"&&ext!=".jpeg"&&ext!=".tif"&&ext!=".tiff"&&ext!=".webp"&&ext!=".bmp"&&ext!=".gif") { Put(path,null,"unsupported"); state="unsupported"; }
                    else if(pending.Count<32) { pending[path]=generation; jobs.AddLast(path); wake.Set(); }
                }
            }
            var oldSmooth=graphics.SmoothingMode;
            graphics.SmoothingMode=SmoothingMode.AntiAlias;
            // A border keeps light images distinguishable from the list background.
            Color frameBg = bmp!=null ? Color.FromArgb(248,250,252) : (state=="failed" ? Color.FromArgb(254,242,242) : Color.FromArgb(241,245,249));
            Color frameBorder = bmp!=null ? Color.FromArgb(226,232,240) : (state=="failed" ? Color.FromArgb(254,202,202) : Color.FromArgb(226,232,240));
            using(var shape=UiDrawing.Rounded(bounds,7)) {
                using(var b=new SolidBrush(frameBg)) graphics.FillPath(b,shape);
                if(bmp!=null) {
                    var saved=graphics.Save();
                    try {
                        graphics.SetClip(shape);
                        graphics.DrawImageUnscaled(bmp,bounds.Location);
                    } finally { graphics.Restore(saved); }
                } else {
                    DrawPlaceholderGlyph(graphics,bounds,state);
                }
                using(var pen=new Pen(frameBorder,1f)) graphics.DrawPath(pen,shape);
            }
            graphics.SmoothingMode=oldSmooth;
        }
        static void DrawPlaceholderGlyph(Graphics g,Rectangle b,string state) {
            int cx=b.Left+b.Width/2, cy=b.Top+b.Height/2;
            if(state=="failed") {
                using(var pen=new Pen(Color.FromArgb(220,38,38),1.6f)) {
                    pen.StartCap=LineCap.Round; pen.EndCap=LineCap.Round;
                    g.DrawEllipse(pen,cx-8,cy-8,16,16);
                    g.DrawLine(pen,cx,cy-4,cx,cy+1);
                }
                using(var dot=new SolidBrush(Color.FromArgb(220,38,38))) g.FillEllipse(dot,cx-1.3f,cy+3.5f,2.6f,2.6f);
            } else if(state=="unsupported") {
                // Video play glyph
                using(var pen=new Pen(Color.FromArgb(100,116,139),1.4f)) g.DrawEllipse(pen,cx-9,cy-9,18,18);
                using(var brush=new SolidBrush(Color.FromArgb(100,116,139))) {
                    g.FillPolygon(brush,new PointF[]{ new PointF(cx-2.5f,cy-4.5f), new PointF(cx-2.5f,cy+4.5f), new PointF(cx+4.5f,cy) });
                }
            } else {
                // Minimal landscape image glyph
                using(var pen=new Pen(Color.FromArgb(148,163,184),1.4f)) {
                    pen.LineJoin=LineJoin.Round;
                    g.DrawRectangle(pen,cx-8,cy-6,16,12);
                    g.DrawLines(pen,new PointF[]{ new PointF(cx-6,cy+4), new PointF(cx-2,cy), new PointF(cx+2,cy+3), new PointF(cx+4,cy+1), new PointF(cx+6,cy+4) });
                }
                using(var sun=new SolidBrush(Color.FromArgb(148,163,184))) g.FillEllipse(sun,cx+2,cy-4,2.8f,2.8f);
            }
        }
        void Refresh() { try { if(owner.IsHandleCreated&&!owner.IsDisposed) owner.BeginInvoke(new Action(delegate { if(!owner.IsDisposed) owner.Invalidate(); })); } catch(InvalidOperationException) {} }
        Process GetProcess(int token) {
            lock(processGate) {
                lock(gate) { if(paused||disposed||token!=generation) return null; }
                if(process!=null&&!process.HasExited) return process;
                StopProcess();
                string root=Environment.GetEnvironmentVariable("LOCALAPPDATA");
                if(String.IsNullOrEmpty(root)) root=Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                tempDirectory=Path.Combine(root,"SynthTag","ThumbnailWork",Guid.NewGuid().ToString("N")); Directory.CreateDirectory(tempDirectory);
                var info=new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),@"WindowsPowerShell\v1.0\powershell.exe"));
                info.Arguments="-NoProfile -NonInteractive -ExecutionPolicy Bypass -STA -File \""+WorkerScript+"\" -Worker -TempDirectory \""+tempDirectory+"\"";
                info.UseShellExecute=false; info.CreateNoWindow=true; info.RedirectStandardInput=true; info.RedirectStandardOutput=true; info.RedirectStandardError=true;
                process=new Process(); process.StartInfo=info; process.Start(); process.ErrorDataReceived+=delegate {}; process.BeginErrorReadLine(); return process;
            }
        }
        bool StopProcess() {
            if(process!=null) {
                try { if(!process.HasExited) { process.Kill(); if(!process.WaitForExit(2000)) return false; } } catch(InvalidOperationException) {} catch { return false; }
                process.Dispose(); process=null;
            }
            if(tempDirectory!=null) {
                try {
                    if(Directory.Exists(tempDirectory) && (File.GetAttributes(tempDirectory)&FileAttributes.ReparsePoint)==0) {
                        foreach(string file in Directory.GetFiles(tempDirectory)) if((File.GetAttributes(file)&FileAttributes.ReparsePoint)==0) File.Delete(file);
                        Directory.Delete(tempDirectory,false);
                    }
                } catch(IOException) {} catch(UnauthorizedAccessException) {}
                tempDirectory=null;
            }
            return true;
        }
        void Work() {
            while(true) {
                string path=null; int token=0;
                lock(gate) { if(disposed) return; if(!paused&&jobs.Count>0) { path=jobs.Last.Value; jobs.RemoveLast(); token=pending[path]; } }
                if(path==null) { wake.WaitOne(); continue; }
                Bitmap result=null; string state="failed",error="缩略图不可用。";
                try {
                    Process child=GetProcess(token);
                    if(child!=null) {
                        child.StandardInput.WriteLine(Convert.ToBase64String(Encoding.UTF8.GetBytes(path))); child.StandardInput.Flush();
                        var response=child.StandardOutput.ReadLineAsync();
                        if(!response.Wait(8000)) { error="缩略图读取超时（8 秒）。"; lock(processGate) StopProcess(); }
                        else {
                            string line=response.Result;
                            if(line!=null&&line.StartsWith("ERROR|")&&line.Length<65536) error=Encoding.UTF8.GetString(Convert.FromBase64String(line.Substring(6)));
                            if(line!=null&&line.StartsWith("OK|")&&line.Length<65536) {
                                using(var stream=new MemoryStream(Convert.FromBase64String(line.Substring(3))))
                                using(var image=Image.FromStream(stream)) {
                                    if(image.Width>40||image.Height>40) throw new InvalidDataException("Oversized preview.");
                                    result=new Bitmap(image); state="ready";
                                }
                            }
                        }
                    }
                } catch(Exception ex) { error=ex.GetBaseException().Message; lock(processGate) StopProcess(); }
                lock(gate) {
                    int existing;
                    if(!disposed && token==generation && pending.TryGetValue(path,out existing)&&existing==token) {
                        pending.Remove(path); Put(path,result,state); result=null;
                        if(state=="failed") { if(warnings.Count==64)warnings.Dequeue(); warnings.Enqueue(new[]{path,error}); }
                    }
                }
                if(result!=null)result.Dispose(); Refresh();
            }
        }
        public bool Pause() {
            lock(processGate) {
                lock(gate) { paused=true; generation++; pending.Clear(); jobs.Clear(); }
                return StopProcess();
            }
        }
        public void Resume() { lock(gate) { if(disposed)return; paused=false; wake.Set(); } Refresh(); }
        public void Clear() {
            bool wasPaused; lock(gate) wasPaused=paused;
            Pause();
            lock(gate) { foreach(var e in cache.Values) if(e.Image!=null)e.Image.Dispose(); cache.Clear(); order.Clear(); warnings.Clear(); }
            if(!wasPaused)Resume();
        }
        public void Dispose() {
            lock(gate) { if(disposed)return; disposed=true; }
            Pause(); lock(gate) { foreach(var e in cache.Values)if(e.Image!=null)e.Image.Dispose(); cache.Clear(); order.Clear(); wake.Set(); }
        }
    }

    public static class UiDrawing {
        public static GraphicsPath Rounded(Rectangle r, int radius) {
            var p=new GraphicsPath();
            if(r.Width<=0 || r.Height<=0) { p.AddRectangle(new Rectangle(r.X,r.Y,1,1)); return p; }
            int d=Math.Min(radius*2,Math.Min(r.Width,r.Height));
            if(d<2) { p.AddRectangle(r); return p; }
            p.AddArc(r.Left,r.Top,d,d,180,90); p.AddArc(r.Right-d,r.Top,d,d,270,90);
            p.AddArc(r.Right-d,r.Bottom-d,d,d,0,90); p.AddArc(r.Left,r.Bottom-d,d,d,90,90); p.CloseFigure(); return p;
        }
        public static void DrawBrandSquircle(Graphics g, Rectangle bounds) {
            g.SmoothingMode=SmoothingMode.AntiAlias;
            int radius=Math.Max(6,bounds.Width/4);
            using(var path=Rounded(bounds,radius))
            using(var grad=new LinearGradientBrush(bounds,Color.FromArgb(58,160,255),Color.FromArgb(0,80,174),LinearGradientMode.ForwardDiagonal)) {
                g.FillPath(grad,path);
            }
            // Vector tag glyph + gold sparkle matching assets/icon.svg
            float sx=bounds.Width/38f, sy=bounds.Height/38f;
            float ox=bounds.Left, oy=bounds.Top;
            using(var tagPen=new Pen(Color.White,Math.Max(1.8f,2.1f*sx))) {
                tagPen.LineJoin=LineJoin.Round; tagPen.StartCap=LineCap.Round; tagPen.EndCap=LineCap.Round;
                var pts=new PointF[] {
                    new PointF(ox+8*sx, oy+10*sy),
                    new PointF(ox+17.5f*sx, oy+10*sy),
                    new PointF(ox+28.5f*sx, oy+21*sy),
                    new PointF(ox+19*sx, oy+30.5f*sy),
                    new PointF(ox+8*sx, oy+19.5f*sy),
                    new PointF(ox+8*sx, oy+10*sy)
                };
                g.DrawPolygon(tagPen,pts);
            }
            using(var hole=new SolidBrush(Color.White)) {
                g.FillEllipse(hole,ox+11.5f*sx,oy+13.5f*sy,3.2f*sx,3.2f*sy);
            }
            using(var star=new SolidBrush(Color.FromArgb(255,215,94))) {
                float cx=ox+28.5f*sx, cy=oy+9.5f*sy, rOuter=5.2f*sx, rInner=1.7f*sx;
                var sp=new PointF[] {
                    new PointF(cx, cy-rOuter), new PointF(cx+rInner, cy-rInner),
                    new PointF(cx+rOuter, cy), new PointF(cx+rInner, cy+rInner),
                    new PointF(cx, cy+rOuter), new PointF(cx-rInner, cy+rInner),
                    new PointF(cx-rOuter, cy), new PointF(cx-rInner, cy-rInner)
                };
                g.FillPolygon(star,sp);
            }
        }
    }

    public class ModernBrandLogo : Control {
        public ModernBrandLogo() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            Size=new Size(40,40); TabStop=false;
        }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            UiDrawing.DrawBrandSquircle(e.Graphics,new Rectangle(1,1,Width-3,Height-3));
        }
    }

    public class ModernBadgeLabel : Label {
        public Color PillBackColor { get; set; }
        public Color PillBorderColor { get; set; }
        public ModernBadgeLabel() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            PillBackColor=Color.FromArgb(239,246,255);
            PillBorderColor=Color.FromArgb(191,219,254);
            ForeColor=Color.FromArgb(29,78,216);
            AutoSize=false;
        }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            var r=new Rectangle(0,0,Width-1,Height-1);
            using(var p=UiDrawing.Rounded(r,Height/2)) {
                using(var b=new SolidBrush(PillBackColor)) e.Graphics.FillPath(b,p);
                using(var pen=new Pen(PillBorderColor,1f)) e.Graphics.DrawPath(pen,p);
            }
            TextRenderer.DrawText(e.Graphics,Text,Font,ClientRectangle,ForeColor,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPrefix);
        }
    }

    public class ModernButton : Button {
        bool hover, down;
        public bool Primary { get; set; }
        public ModernButton() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            FlatStyle=FlatStyle.Flat; FlatAppearance.BorderSize=0; Cursor=Cursors.Hand; Height=36;
        }
        protected override void OnMouseEnter(EventArgs e) { hover=true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hover=false; down=false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { down=true; Invalidate(); base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { down=false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            var rect=new Rectangle(1,1,Math.Max(4,Width-3),Math.Max(4,Height-3));
            Color fg = Primary ? Color.White : Color.FromArgb(30,41,59);
            Color borderColor = Primary ? Color.FromArgb(29,78,216) : Color.FromArgb(209,217,228);

            using(var p=UiDrawing.Rounded(rect,8)) {
                if(!Enabled) {
                    Color disBg = Primary ? Color.FromArgb(226,232,240) : Color.FromArgb(248,250,252);
                    Color disBorder = Primary ? Color.FromArgb(203,213,225) : Color.FromArgb(226,232,240);
                    fg = Color.FromArgb(148,163,184);
                    using(var b=new SolidBrush(disBg)) e.Graphics.FillPath(b,p);
                    using(var pen=new Pen(disBorder,1f)) e.Graphics.DrawPath(pen,p);
                } else if(Primary) {
                    Color top = down ? Color.FromArgb(30,64,175) : (hover ? Color.FromArgb(59,130,246) : Color.FromArgb(37,99,235));
                    Color bot = down ? Color.FromArgb(29,78,216) : (hover ? Color.FromArgb(37,99,235) : Color.FromArgb(29,78,216));
                    using(var grad=new LinearGradientBrush(rect,top,bot,LinearGradientMode.Vertical)) e.Graphics.FillPath(grad,p);
                    using(var pen=new Pen(Focused?Color.FromArgb(147,197,253):borderColor,Focused?1.6f:1f)) e.Graphics.DrawPath(pen,p);
                } else {
                    Color bg = down ? Color.FromArgb(236,241,248) : (hover ? Color.FromArgb(248,250,252) : Color.White);
                    if(hover) borderColor = Color.FromArgb(148,163,184);
                    using(var b=new SolidBrush(bg)) e.Graphics.FillPath(b,p);
                    using(var pen=new Pen(Focused?Color.FromArgb(59,130,246):borderColor,Focused?1.5f:1f)) e.Graphics.DrawPath(pen,p);
                }
            }
            TextRenderer.DrawText(e.Graphics,Text,Font,ClientRectangle,fg,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
        }
    }

    public class ModernCheckBox : CheckBox {
        bool hover;
        public ModernCheckBox() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            Cursor=Cursors.Hand;
        }
        protected override void OnMouseEnter(EventArgs e) { hover=true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hover=false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnCheckedChanged(EventArgs e) { Invalidate(); base.OnCheckedChanged(e); }
        protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
        public override Size GetPreferredSize(Size proposedSize) {
            Size textSize=TextRenderer.MeasureText(Text??"",Font,new Size(int.MaxValue,int.MaxValue),TextFormatFlags.SingleLine|TextFormatFlags.NoPrefix);
            return new Size(26+textSize.Width+4, Math.Max(24,textSize.Height+6));
        }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            int boxSize=17;
            int by=Math.Max(1,(Height-boxSize)/2);
            var box=new Rectangle(1,by,boxSize,boxSize);
            using(var path=UiDrawing.Rounded(box,5)) {
                if(!Enabled) {
                    using(var b=new SolidBrush(Color.FromArgb(241,245,249))) e.Graphics.FillPath(b,path);
                    using(var pen=new Pen(Color.FromArgb(203,213,225),1f)) e.Graphics.DrawPath(pen,path);
                    if(Checked) DrawCheck(e.Graphics,box,Color.FromArgb(148,163,184));
                } else if(Checked) {
                    Color fill=hover?Color.FromArgb(29,78,216):Color.FromArgb(37,99,235);
                    using(var b=new SolidBrush(fill)) e.Graphics.FillPath(b,path);
                    using(var pen=new Pen(fill,1f)) e.Graphics.DrawPath(pen,path);
                    DrawCheck(e.Graphics,box,Color.White);
                } else {
                    Color fill=hover?Color.FromArgb(239,246,255):Color.White;
                    Color border=hover||Focused?Color.FromArgb(59,130,246):Color.FromArgb(160,174,192);
                    using(var b=new SolidBrush(fill)) e.Graphics.FillPath(b,path);
                    using(var pen=new Pen(border,1.3f)) e.Graphics.DrawPath(pen,path);
                }
            }
            Color fg=Enabled?Color.FromArgb(51,65,85):Color.FromArgb(148,163,184);
            var textRect=new Rectangle(25,0,Math.Max(10,Width-25),Height);
            TextRenderer.DrawText(e.Graphics,Text,Font,textRect,fg,TextFormatFlags.Left|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
        }
        static void DrawCheck(Graphics g,Rectangle box,Color color) {
            using(var pen=new Pen(color,2f)) {
                pen.StartCap=LineCap.Round; pen.EndCap=LineCap.Round; pen.LineJoin=LineJoin.Round;
                g.DrawLines(pen,new PointF[] {
                    new PointF(box.Left+4.0f, box.Top+8.8f),
                    new PointF(box.Left+7.3f, box.Top+12.2f),
                    new PointF(box.Left+13.2f, box.Top+5.4f)
                });
            }
        }
    }

    public class ModernStatChip : Label {
        string kind="neutral";
        public string SemanticKind { get { return kind; } set { kind=value??"neutral"; Invalidate(); } }
        public ModernStatChip() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            AutoSize=false; Height=28;
        }
        protected override void OnTextChanged(EventArgs e) { Invalidate(); base.OnTextChanged(e); }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            string raw=(Text??"").Trim();
            string labelPart=raw, countPart="";
            int countVal=0;
            int idx=raw.LastIndexOf(' ');
            if(idx>0) {
                labelPart=raw.Substring(0,idx).Trim();
                countPart=raw.Substring(idx+1).Trim();
                int.TryParse(countPart,out countVal);
            }
            bool active = (kind=="neutral") ? (countVal>0) : (countVal>0);
            Color bg=Color.White, border=Color.FromArgb(226,232,240), dot=Color.FromArgb(148,163,184), labelFg=Color.FromArgb(100,116,139), numFg=Color.FromArgb(15,23,42);
            if(kind=="pending" && active) {
                bg=Color.FromArgb(239,246,255); border=Color.FromArgb(191,219,254); dot=Color.FromArgb(37,99,235); labelFg=Color.FromArgb(30,64,175); numFg=Color.FromArgb(29,78,216);
            } else if(kind=="tagged" && active) {
                bg=Color.FromArgb(236,253,245); border=Color.FromArgb(167,243,208); dot=Color.FromArgb(16,185,129); labelFg=Color.FromArgb(6,95,70); numFg=Color.FromArgb(4,120,87);
            } else if(kind=="issue" && active) {
                bg=Color.FromArgb(255,251,235); border=Color.FromArgb(253,230,138); dot=Color.FromArgb(245,158,11); labelFg=Color.FromArgb(146,64,14); numFg=Color.FromArgb(180,83,9);
            } else if(kind=="neutral" && active) {
                bg=Color.White; border=Color.FromArgb(203,213,225); dot=Color.FromArgb(71,85,105); labelFg=Color.FromArgb(71,85,105); numFg=Color.FromArgb(15,23,42);
            }
            var r=new Rectangle(0,1,Math.Max(10,Width-2),Math.Max(10,Height-3));
            using(var p=UiDrawing.Rounded(r,13)) {
                using(var b=new SolidBrush(bg)) e.Graphics.FillPath(b,p);
                using(var pen=new Pen(border,1f)) e.Graphics.DrawPath(pen,p);
            }
            using(var db=new SolidBrush(dot)) e.Graphics.FillEllipse(db,11,(Height-7)/2f,7,7);
            int lx=23;
            var labelRect=new Rectangle(lx,0,Width-lx-8,Height);
            if(String.IsNullOrEmpty(countPart)) {
                TextRenderer.DrawText(e.Graphics,labelPart,Font,labelRect,labelFg,TextFormatFlags.Left|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPrefix);
            } else {
                Size lsz=TextRenderer.MeasureText(e.Graphics,labelPart,Font,new Size(Width,Height),TextFormatFlags.NoPadding|TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(e.Graphics,labelPart,Font,new Rectangle(lx,0,lsz.Width+4,Height),labelFg,TextFormatFlags.Left|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPrefix);
                using(var boldFont=new Font(Font,FontStyle.Bold)) {
                    var numRect=new Rectangle(lx+lsz.Width+6,0,Math.Max(16,Width-(lx+lsz.Width+14)),Height);
                    TextRenderer.DrawText(e.Graphics,countPart,boldFont,numRect,numFg,TextFormatFlags.Right|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPrefix);
                }
            }
        }
    }

    public class ModernCard : Panel {
        public ModernCard() { DoubleBuffered=true; BackColor=Color.White; Padding=new Padding(1); }
        protected override void OnPaint(PaintEventArgs e) {
            base.OnPaint(e); e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            using(var p=UiDrawing.Rounded(new Rectangle(0,0,Width-1,Height-1),10))
            using(var pen=new Pen(Color.FromArgb(218,225,235),1f)) e.Graphics.DrawPath(pen,p);
        }
    }

    public class ModernDetailCard : Panel {
        string accent="neutral";
        public string AccentKind { get { return accent; } set { accent=value??"neutral"; Invalidate(); } }
        public ModernDetailCard() { DoubleBuffered=true; BackColor=Color.White; Padding=new Padding(16,8,12,8); }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            var outer=new Rectangle(0,0,Math.Max(8,Width-1),Math.Max(8,Height-1));
            Color stripe=Color.FromArgb(203,213,225);
            Color border=Color.FromArgb(218,225,235);
            if(accent=="info") { stripe=Color.FromArgb(59,130,246); border=Color.FromArgb(191,219,254); }
            else if(accent=="success") { stripe=Color.FromArgb(16,185,129); border=Color.FromArgb(167,243,208); }
            else if(accent=="warning") { stripe=Color.FromArgb(245,158,11); border=Color.FromArgb(253,230,138); }
            else if(accent=="error") { stripe=Color.FromArgb(239,68,68); border=Color.FromArgb(254,202,202); }
            using(var p=UiDrawing.Rounded(outer,10)) {
                using(var b=new SolidBrush(Color.White)) e.Graphics.FillPath(b,p);
                var saved=e.Graphics.Save();
                try {
                    e.Graphics.SetClip(p);
                    using(var sb=new SolidBrush(stripe)) e.Graphics.FillRectangle(sb,0,0,5,Height);
                } finally { e.Graphics.Restore(saved); }
                using(var pen=new Pen(border,1f)) e.Graphics.DrawPath(pen,p);
            }
        }
    }

    public class ModernEmptyState : Panel {
        bool dragActive;
        public ModernEmptyState() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            BackColor=Color.White; AllowDrop=true;
        }
        protected override void OnDragEnter(DragEventArgs drgevent) {
            base.OnDragEnter(drgevent);
            if(drgevent.Effect!=DragDropEffects.None) { dragActive=true; Invalidate(); }
        }
        protected override void OnDragLeave(EventArgs e) {
            base.OnDragLeave(e);
            if(dragActive) { dragActive=false; Invalidate(); }
        }
        protected override void OnDragDrop(DragEventArgs drgevent) {
            if(dragActive) { dragActive=false; Invalidate(); }
            base.OnDragDrop(drgevent);
        }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Color.White);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            float scale=e.Graphics.DpiY/96f;
            int inset=(int)Math.Round(16*scale);
            var zone=new Rectangle(inset,inset,Width-2*inset,Height-2*inset);
            if(zone.Width<8 || zone.Height<8) return;
            Color zoneFill=dragActive?Color.FromArgb(239,246,255):Color.FromArgb(250,251,253);
            Color zoneBorder=dragActive?Color.FromArgb(59,130,246):Color.FromArgb(209,217,228);
            using(var p=UiDrawing.Rounded(zone,12)) {
                using(var b=new SolidBrush(zoneFill)) e.Graphics.FillPath(b,p);
                using(var pen=new Pen(zoneBorder,1.5f)) {
                    pen.DashStyle=DashStyle.Dash;
                    pen.DashPattern=new float[]{ 5f, 4f };
                    e.Graphics.DrawPath(pen,p);
                }
            }
            using(var titleFont=new Font("Microsoft YaHei UI",11.5f,FontStyle.Bold))
            using(var subFont=new Font("Microsoft YaHei UI",9.2f,FontStyle.Regular))
            using(var pillFont=new Font("Segoe UI Semibold",8.2f,FontStyle.Bold)) {
                string title = dragActive ? "松开鼠标即可添加文件并自动检测标签" : "将图片、视频或文件夹拖到这里";
                string subtitle="也可点击上方按钮选择，或按 Ctrl + V 直接粘贴文件与路径";
                var centerText=TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.SingleLine|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix;
                int titleHeight=TextRenderer.MeasureText(e.Graphics,title,titleFont).Height;
                int subHeight=TextRenderer.MeasureText(e.Graphics,subtitle,subFont).Height;
                int gap=(int)Math.Round(8*scale);
                int haloSize=(int)Math.Round(56*scale);
                int iconSize=(int)Math.Round(34*scale);
                string[] formats=new[]{ "JPG / JPEG", "PNG", "TIFF", "WebP", "MP4 / MOV" };
                int pillHeight=TextRenderer.MeasureText(e.Graphics,formats[0],pillFont).Height+gap;
                int totalW=-gap;
                var widths=new int[formats.Length];
                for(int i=0;i<formats.Length;i++) {
                    widths[i]=TextRenderer.MeasureText(e.Graphics,formats[i],pillFont).Width+2*gap;
                    totalW+=widths[i]+gap;
                }
                int room=zone.Height-2*gap;
                int contentHeight=titleHeight;
                bool showSubtitle=contentHeight+gap+subHeight<=room;
                if(showSubtitle) contentHeight+=gap+subHeight;
                bool showIcon=contentHeight+2*gap+haloSize<=room;
                if(showIcon) contentHeight+=2*gap+haloSize;
                bool showFormats=showIcon && totalW<=zone.Width-2*gap && contentHeight+2*gap+pillHeight<=room;
                if(showFormats) contentHeight+=2*gap+pillHeight;
                int cx=zone.Left+zone.Width/2;
                int y=zone.Top+Math.Max(0,(zone.Height-contentHeight)/2);
                if(showIcon) {
                    var halo=new Rectangle(cx-haloSize/2,y,haloSize,haloSize);
                    using(var hb=new SolidBrush(Color.FromArgb(239,246,255))) e.Graphics.FillEllipse(hb,halo);
                    using(var hp=new Pen(Color.FromArgb(219,234,254),1f)) e.Graphics.DrawEllipse(hp,halo);
                    UiDrawing.DrawBrandSquircle(e.Graphics,new Rectangle(cx-iconSize/2,y+(haloSize-iconSize)/2,iconSize,iconSize));
                    y+=haloSize+2*gap;
                }
                var line=new Rectangle(zone.Left+gap,y,Math.Max(1,zone.Width-2*gap),titleHeight);
                TextRenderer.DrawText(e.Graphics,title,titleFont,line,Color.FromArgb(15,23,42),centerText);
                y+=titleHeight;
                if(showSubtitle) {
                    line.Y=y+gap;
                    line.Height=subHeight;
                    TextRenderer.DrawText(e.Graphics,subtitle,subFont,line,Color.FromArgb(100,116,139),centerText);
                    y+=gap+subHeight;
                }
                if(showFormats) {
                    int px=cx-totalW/2, py=y+2*gap;
                    for(int i=0;i<formats.Length;i++) {
                        var pr=new Rectangle(px,py,widths[i],pillHeight);
                        using(var pp=UiDrawing.Rounded(pr,pillHeight/2)) {
                            using(var pb=new SolidBrush(Color.White)) e.Graphics.FillPath(pb,pp);
                            using(var ppen=new Pen(Color.FromArgb(226,232,240),1f)) e.Graphics.DrawPath(ppen,pp);
                        }
                        TextRenderer.DrawText(e.Graphics,formats[i],pillFont,pr,Color.FromArgb(71,85,105),centerText);
                        px+=widths[i]+gap;
                    }
                }
            }
        }
    }

    public class ModernProgress : Control {
        int maximum=1, value;
        public event EventHandler ValueChanged;
        public int Maximum { get { return maximum; } set { maximum=Math.Max(1,value); this.value=Math.Min(this.value,maximum); Invalidate(); if(ValueChanged!=null) ValueChanged(this,EventArgs.Empty); } }
        public int Value { get { return value; } set { this.value=Math.Max(0,Math.Min(maximum,value)); Invalidate(); if(ValueChanged!=null) ValueChanged(this,EventArgs.Empty); } }
        public ModernProgress() {
            SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            Height=6; AccessibleRole=AccessibleRole.ProgressBar;
        }
        protected override void OnPaint(PaintEventArgs e) {
            e.Graphics.Clear(Parent==null?Color.White:Parent.BackColor);
            e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            var track=new Rectangle(0,0,Math.Max(4,Width-1),Math.Max(3,Height-1));
            using(var tp=UiDrawing.Rounded(track,3))
            using(var tb=new SolidBrush(Color.FromArgb(226,232,240))) e.Graphics.FillPath(tb,tp);
            int fillW=(int)Math.Round((Width-1)*(double)value/maximum);
            if(fillW>2) {
                var fillRect=new Rectangle(0,0,fillW,Math.Max(3,Height-1));
                using(var fp=UiDrawing.Rounded(fillRect,3))
                using(var fb=new SolidBrush(Color.FromArgb(37,99,235))) e.Graphics.FillPath(fb,fp);
            }
        }
    }

    public class ModernList : ListView {
        readonly ThumbnailCache thumbnails;
        Font headerFont, badgeFont;
        public string ThumbnailWorkerScript { get { return thumbnails.WorkerScript; } set { thumbnails.WorkerScript=value; } }
        public int CachedThumbnailCount { get { return thumbnails.Count; } }
        public string GetThumbnailState(string path) { return thumbnails.State(path); }
        public Bitmap GetThumbnailCopy(string path) { return thumbnails.Copy(path); }
        public string[][] DrainThumbnailWarnings() { return thumbnails.DrainWarnings(); }
        public bool PauseThumbnailLoading() { return thumbnails.Pause(); }
        public bool IsThumbnailLoadingPaused { get { return thumbnails.IsPaused; } }
        public void ResumeThumbnailLoading() { thumbnails.Resume(); }
        public void ClearThumbnails() { thumbnails.Clear(); }
        protected override void Dispose(bool disposing) {
            if(disposing) {
                thumbnails.Dispose();
                if(headerFont!=null) { headerFont.Dispose(); headerFont=null; }
                if(badgeFont!=null) { badgeFont.Dispose(); badgeFont=null; }
            }
            base.Dispose(disposing);
        }
        public int SortColumn { get; set; }
        public bool SortAscending { get; set; }
        public ModernList() {
            thumbnails=new ThumbnailCache(this);
            DoubleBuffered=true; OwnerDraw=true; View=View.Details; FullRowSelect=true;
            HideSelection=false; BorderStyle=BorderStyle.None; BackColor=Color.White;
            ShowItemToolTips=false; SortColumn=-1;
        }
        Font GetHeaderFont() {
            if(headerFont==null) headerFont=new Font(Font.FontFamily, 9.0f, FontStyle.Bold);
            return headerFont;
        }
        Font GetBadgeFont() {
            if(badgeFont==null) badgeFont=new Font(Font.FontFamily, 8.8f, FontStyle.Regular);
            return badgeFont;
        }
        protected override void OnDrawColumnHeader(DrawListViewColumnHeaderEventArgs e) {
            using(var bg=new SolidBrush(Color.FromArgb(248,250,252))) e.Graphics.FillRectangle(bg,e.Bounds);
            if(e.Bounds.Width<28 || e.Bounds.Height<1) return;
            using(var p=new Pen(Color.FromArgb(226,232,240))) e.Graphics.DrawLine(p,e.Bounds.Left,e.Bounds.Bottom-1,e.Bounds.Right,e.Bounds.Bottom-1);
            if(e.ColumnIndex>0) {
                using(var sep=new Pen(Color.FromArgb(236,240,246))) e.Graphics.DrawLine(sep,e.Bounds.Left,e.Bounds.Top+6,e.Bounds.Left,e.Bounds.Bottom-7);
            }
            var r=e.Bounds; r.X+=12; r.Width-=26;
            Color hdrFg = (e.ColumnIndex==SortColumn) ? Color.FromArgb(30,64,175) : Color.FromArgb(71,85,105);
            TextRenderer.DrawText(e.Graphics,e.Header.Text,GetHeaderFont(),r,hdrFg,TextFormatFlags.Left|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
            if(e.ColumnIndex==SortColumn) {
                e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
                int x=e.Bounds.Right-15,y=e.Bounds.Top+e.Bounds.Height/2;
                Point[] points=SortAscending?new[]{new Point(x-4,y+2),new Point(x+4,y+2),new Point(x,y-3)}:new[]{new Point(x-4,y-2),new Point(x+4,y-2),new Point(x,y+3)};
                using(var b=new SolidBrush(Color.FromArgb(37,99,235))) e.Graphics.FillPolygon(b,points);
            }
        }
        protected override void OnDrawItem(DrawListViewItemEventArgs e) { }
        protected override void OnDrawSubItem(DrawListViewSubItemEventArgs e) {
            bool sel=e.Item.Selected;
            Color bg=sel?Color.FromArgb(239,246,255):(e.ItemIndex%2==0?Color.White:Color.FromArgb(250,251,253));
            using(var b=new SolidBrush(bg)) e.Graphics.FillRectangle(b,e.Bounds);
            using(var rowLine=new Pen(sel?Color.FromArgb(219,234,254):Color.FromArgb(241,245,249))) {
                e.Graphics.DrawLine(rowLine,e.Bounds.Left,e.Bounds.Bottom-1,e.Bounds.Right,e.Bounds.Bottom-1);
            }
            if(sel && e.ColumnIndex==0) {
                using(var accent=new SolidBrush(Color.FromArgb(37,99,235))) {
                    e.Graphics.FillRectangle(accent,e.Bounds.Left,e.Bounds.Top+4,3,Math.Max(4,e.Bounds.Height-9));
                }
            }
            if(e.Bounds.Width<24 || e.Bounds.Height<1) return;
            if(e.ColumnIndex==2) {
                string state=e.SubItem.Tag as string;
                Color fg=Color.FromArgb(71,85,105), tint=Color.FromArgb(241,245,249), border=Color.FromArgb(203,213,225), dot=Color.FromArgb(100,116,139);
                if(state=="pending"||state=="untagged") {
                    fg=Color.FromArgb(29,78,216); tint=Color.FromArgb(239,246,255); border=Color.FromArgb(191,219,254); dot=Color.FromArgb(37,99,235);
                } else if(state=="added"||state=="fixed_duplicate"||state=="removed") {
                    fg=Color.FromArgb(4,120,87); tint=Color.FromArgb(236,253,245); border=Color.FromArgb(167,243,208); dot=Color.FromArgb(16,185,129);
                } else if(state=="duplicate"||state=="warning") {
                    fg=Color.FromArgb(180,83,9); tint=Color.FromArgb(255,251,235); border=Color.FromArgb(253,230,138); dot=Color.FromArgb(245,158,11);
                } else if(state=="failed"||state=="unreadable") {
                    fg=Color.FromArgb(185,28,28); tint=Color.FromArgb(254,242,242); border=Color.FromArgb(254,202,202); dot=Color.FromArgb(239,68,68);
                }
                Font bf=GetBadgeFont();
                int textW=TextRenderer.MeasureText(e.Graphics,e.SubItem.Text,bf).Width;
                int width=Math.Min(e.Bounds.Width-12, textW+32);
                var r=new Rectangle(e.Bounds.Left+8,e.Bounds.Top+(e.Bounds.Height-24)/2,Math.Max(24,width),24);
                e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
                using(var p=UiDrawing.Rounded(r,12)) {
                    using(var b=new SolidBrush(tint)) e.Graphics.FillPath(b,p);
                    using(var pen=new Pen(border,1f)) e.Graphics.DrawPath(pen,p);
                }
                if(r.Width>42) {
                    using(var db=new SolidBrush(dot)) e.Graphics.FillEllipse(db,r.Left+9,r.Top+(r.Height-6)/2f,6,6);
                    var tr=new Rectangle(r.Left+18,r.Top,Math.Max(8,r.Width-26),r.Height);
                    TextRenderer.DrawText(e.Graphics,e.SubItem.Text,bf,tr,fg,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
                } else {
                    TextRenderer.DrawText(e.Graphics,e.SubItem.Text,bf,r,fg,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
                }
            } else if(e.ColumnIndex==1) {
                var pill=new Rectangle(e.Bounds.Left+8,e.Bounds.Top+(e.Bounds.Height-22)/2,Math.Min(44,e.Bounds.Width-14),22);
                e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
                using(var p=UiDrawing.Rounded(pill,6))
                using(var b=new SolidBrush(Color.FromArgb(241,245,249))) e.Graphics.FillPath(b,p);
                TextRenderer.DrawText(e.Graphics,e.SubItem.Text,GetBadgeFont(),pill,Color.FromArgb(71,85,105),TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPrefix);
            } else {
                var r=e.Bounds; r.X+=12; r.Width-=20;
                if(e.ColumnIndex==0) {
                    string path=e.Item.Tag as string;
                    if(!String.IsNullOrEmpty(path)) thumbnails.Draw(e.Graphics,path,new Rectangle(e.Bounds.Left+12,e.Bounds.Top+(e.Bounds.Height-40)/2,40,40));
                    r.X+=54; r.Width=Math.Max(0,r.Width-54);
                }
                Color fg=e.ColumnIndex==0?Color.FromArgb(15,23,42):Color.FromArgb(100,116,139);
                // PathEllipsis preserves the drive root and leaf folder name.
                TextFormatFlags flags = TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix |
                    (e.ColumnIndex==3 ? TextFormatFlags.PathEllipsis : TextFormatFlags.EndEllipsis);
                TextRenderer.DrawText(e.Graphics,e.SubItem.Text,Font,r,fg,flags);
            }
        }
    }
}
'@
}

function New-UiButton([string]$Text,[int]$Width=100,[bool]$Primary=$false) {
    $button=New-Object SynthTag.ModernButton
    $button.Text=$Text; $button.Width=$Width; $button.Height=36; $button.Primary=$Primary
    $button.ForeColor=[Drawing.Color]::FromArgb(30,41,59)
    $button.Margin=New-Object Windows.Forms.Padding(0,0,8,0)
    return $button
}

function New-UiLabel([string]$Text,[single]$Size=9.5,[bool]$Bold=$false) {
    $label=New-Object Windows.Forms.Label
    $label.Text=$Text; $label.AutoSize=$false
    $style=if ($Bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }
    $label.Font=New-Object Drawing.Font('Microsoft YaHei UI',$Size,$style)
    $label.ForeColor=[Drawing.Color]::FromArgb(100,116,139)
    return $label
}

function Fit-UiWindowToScreen([Windows.Forms.Form]$Window) {
    $workArea=[Windows.Forms.Screen]::FromPoint([Windows.Forms.Cursor]::Position).WorkingArea
    if ($Window.Width -gt $workArea.Width -or $Window.Height -gt $workArea.Height) {
        $Window.Size=[Drawing.Size]::new([Math]::Min($Window.Width,$workArea.Width),[Math]::Min($Window.Height,$workArea.Height))
    }
}

function New-SynthTagWindow([string]$Version) {
    $form=New-Object Windows.Forms.Form
    $form.SuspendLayout()
    $form.AutoScaleDimensions=[Drawing.SizeF]::new(96,96)
    $form.AutoScaleMode='Dpi'
    $form.Text="SynthTag（打AI标签） v$Version"
    $form.ClientSize=New-Object Drawing.Size(1060,730)
    $form.StartPosition='CenterScreen'; $form.AllowDrop=$true
    $form.BackColor=[Drawing.Color]::FromArgb(244,246,250)
    $form.Font=New-Object Drawing.Font('Microsoft YaHei UI',9.5)

    $root=New-Object Windows.Forms.TableLayoutPanel
    $root.Dock='Fill'; $root.Padding=New-Object Windows.Forms.Padding(24,16,24,12)
    $root.ColumnCount=1; $root.RowCount=7
    $null=$root.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    foreach ($height in @(60,46,38,-1,118,54,54)) {
        $row=New-Object Windows.Forms.RowStyle
        if ($height -eq -1) { $row.SizeType='Percent'; $row.Height=100 } else { $row.SizeType='Absolute'; $row.Height=$height }
        $null=$root.RowStyles.Add($row)
    }
    $form.Controls.Add($root)

    # Row 0: Brand Header
    $header=New-Object Windows.Forms.TableLayoutPanel
    $header.Dock='Fill'; $header.Margin=New-Object Windows.Forms.Padding(0)
    $header.ColumnCount=2; $header.RowCount=1
    $null=$header.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    $null=$header.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::AutoSize))
    $identity=New-Object Windows.Forms.Panel
    $identity.Dock='Fill'; $identity.Margin=New-Object Windows.Forms.Padding(0)
    $logo=New-Object SynthTag.ModernBrandLogo; $logo.SetBounds(0,5,42,42)
    $brand=New-UiLabel 'SynthTag' 19 $true; $brand.ForeColor=[Drawing.Color]::FromArgb(15,23,42); $brand.SetBounds(50,1,134,32)
    $brand.Font=New-Object Drawing.Font('Segoe UI',19,[Drawing.FontStyle]::Bold)
    $versionLabel=New-Object SynthTag.ModernBadgeLabel
    $versionLabel.Text="v$Version"; $versionLabel.Font=New-Object Drawing.Font('Segoe UI Semibold',8.5,[Drawing.FontStyle]::Bold)
    $versionLabel.SetBounds(186,8,54,21)
    $tagBadge=New-Object SynthTag.ModernBadgeLabel
    $tagBadge.Text='XMP · contains-synthetic-performer'
    $tagBadge.Font=New-Object Drawing.Font('Consolas',8.3)
    $tagBadge.PillBackColor=[Drawing.Color]::FromArgb(241,245,249)
    $tagBadge.PillBorderColor=[Drawing.Color]::FromArgb(209,217,228)
    $tagBadge.ForeColor=[Drawing.Color]::FromArgb(71,85,105)
    $tagBadge.SetBounds(248,8,266,21)
    $description=New-UiLabel '批量添加、检查与移除图片和视频的 XMP 标签' 8.8; $description.SetBounds(52,35,580,20)
    $settings=New-UiButton '设置与诊断' 112
    $settings.Anchor='Top,Right'; $settings.Margin=New-Object Windows.Forms.Padding(0,8,0,0)
    $identity.Controls.AddRange(@($logo,$brand,$versionLabel,$tagBadge,$description))
    $header.Controls.Add($identity,0,0); $header.Controls.Add($settings,1,0); $root.Controls.Add($header,0,0)

    # Row 1: Import Toolbar
    $tools=New-Object Windows.Forms.TableLayoutPanel
    $tools.Dock='Fill'; $tools.Margin=New-Object Windows.Forms.Padding(0)
    $tools.ColumnCount=2; $tools.RowCount=1
    $null=$tools.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    $null=$tools.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::AutoSize))
    $importActions=New-Object Windows.Forms.FlowLayoutPanel
    $importActions.AutoSize=$true; $importActions.AutoSizeMode='GrowAndShrink'; $importActions.WrapContents=$false
    $importActions.Anchor='Left'; $importActions.Margin=New-Object Windows.Forms.Padding(0)
    $files=New-UiButton '+  添加文件' 114
    $folder=New-UiButton '添加文件夹' 112
    $paste=New-UiButton '粘贴路径' 98
    $clear=New-UiButton '清空列表' 98
    $clear.Anchor='Right'; $clear.Margin=New-Object Windows.Forms.Padding(0)
    $importActions.Controls.AddRange(@($files,$folder,$paste))
    $tools.Controls.Add($importActions,0,0); $tools.Controls.Add($clear,1,0); $root.Controls.Add($tools,0,1)

    # Row 2: Overview Stat Pills + Shortcut Hint
    $summaryBar=New-Object Windows.Forms.TableLayoutPanel
    $summaryBar.Dock='Fill'; $summaryBar.Margin=New-Object Windows.Forms.Padding(0)
    $summaryBar.ColumnCount=2; $summaryBar.RowCount=1
    $null=$summaryBar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::AutoSize))
    $null=$summaryBar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    $summary=New-Object Windows.Forms.FlowLayoutPanel
    $summary.AutoSize=$true; $summary.AutoSizeMode='GrowAndShrink'; $summary.Anchor='Left'
    $summary.Margin=New-Object Windows.Forms.Padding(0); $summary.WrapContents=$false
    $counts=@{}
    foreach ($entry in @(
        @('TotalCount','全部  0',116,'neutral'),
        @('PendingCount','待添加  0',132,'pending'),
        @('TaggedCount','已有标签  0',142,'tagged'),
        @('IssueCount','需关注  0',132,'issue')
    )) {
        $chip=New-Object SynthTag.ModernStatChip
        $chip.Text=$entry[1]; $chip.SemanticKind=$entry[3]
        $chip.Font=New-Object Drawing.Font('Microsoft YaHei UI',9)
        $chip.Size=New-Object Drawing.Size($entry[2],28); $chip.Margin=New-Object Windows.Forms.Padding(0,0,8,0)
        $summary.Controls.Add($chip); $counts[$entry[0]]=$chip
    }
    $shortcutHint=New-UiLabel '拖拽添加  ·  Ctrl+V 粘贴  ·  F5 刷新  ·  双击定位文件' 8.5
    $shortcutHint.TextAlign='MiddleRight'; $shortcutHint.ForeColor=[Drawing.Color]::FromArgb(100,116,139)
    $shortcutHint.Dock='Fill'; $shortcutHint.Margin=New-Object Windows.Forms.Padding(12,0,0,0)
    $summaryBar.Controls.Add($summary,0,0)
    $summaryBar.Controls.Add($shortcutHint,1,0)
    $summaryBar.Add_Layout({
        param($sender,$eventArgs)
        $chips = $sender.GetControlFromPosition(0,0)
        $hint = $sender.GetControlFromPosition(1,0)
        if (-not $chips -or -not $hint) { return }
        $required = $chips.PreferredSize.Width + $hint.PreferredWidth + $hint.Margin.Horizontal
        $fits = $sender.ClientSize.Width -ge $required
        if ($hint.Visible -ne $fits) { $hint.Visible = $fits }
    })
    $root.Controls.Add($summaryBar,0,2)

    # Row 3: Main File List Card & Empty Dropzone
    $card=New-Object SynthTag.ModernCard; $card.Dock='Fill'; $card.Margin=New-Object Windows.Forms.Padding(0,2,0,10); $card.Padding=New-Object Windows.Forms.Padding(1)
    $list=New-Object SynthTag.ModernList; $list.Dock='Fill'; $list.AllowDrop=$true
    $null=$list.Columns.Add('文件名',300); $null=$list.Columns.Add('类型',64); $null=$list.Columns.Add('处理状态',160); $null=$list.Columns.Add('所在文件夹',480)
    $list.ThumbnailWorkerScript=Join-Path $PSScriptRoot 'thumbnail-worker.ps1'
    $rowImages=New-Object Windows.Forms.ImageList; $rowImages.ImageSize=New-Object Drawing.Size(1,56); $list.SmallImageList=$rowImages
    $list.Add_Disposed({ if ($this.SmallImageList) { $this.SmallImageList.Dispose() } })
    $list.Add_ClientSizeChanged({
        param($sender,$eventArgs)
        if ($sender.Columns.Count -eq 4) {
            $available=$sender.ClientSize.Width-4
            if ($available -le 0) { return }
            $typeWidth=[Math]::Max(64,[Windows.Forms.TextRenderer]::MeasureText('类型',$sender.Font).Width+28)
            $statusWidth=[Math]::Max(160,[Windows.Forms.TextRenderer]::MeasureText('已完成 · 有警告',$sender.Font).Width+50)
            $nameWidth=[int]($available*0.32)
            $folderWidth=[Math]::Max(0,$available-$nameWidth-$typeWidth-$statusWidth)
            $widths=@($nameWidth,$typeWidth,$statusWidth,$folderWidth)
            for ($index=0; $index -lt $widths.Count; $index++) {
                if ($sender.Columns[$index].Width -ne $widths[$index]) { $sender.Columns[$index].Width=$widths[$index] }
            }
        }
    })
    $empty=New-Object SynthTag.ModernEmptyState; $empty.Dock='Fill'; $empty.AllowDrop=$true
    $emptyText=New-UiLabel '' 9; $emptyText.Visible=$false; $emptyText.AllowDrop=$true; $empty.Controls.Add($emptyText)
    $card.Controls.Add($list); $card.Controls.Add($empty); $empty.BringToFront(); $root.Controls.Add($card,0,3)

    # Row 4: Diagnostic File Inspector Card
    $detailCard=New-Object SynthTag.ModernDetailCard; $detailCard.Dock='Fill'; $detailCard.Margin=New-Object Windows.Forms.Padding(0,0,0,8)
    $detail=New-Object Windows.Forms.TableLayoutPanel; $detail.Dock='Fill'; $detail.BackColor=[Drawing.Color]::White; $detail.Margin=New-Object Windows.Forms.Padding(0)
    $detail.ColumnCount=2; $detail.RowCount=2
    $null=$detail.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent,100)))
    $null=$detail.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Absolute,108)))
    $null=$detail.RowStyles.Add((New-Object Windows.Forms.RowStyle([Windows.Forms.SizeType]::Absolute,22)))
    $null=$detail.RowStyles.Add((New-Object Windows.Forms.RowStyle([Windows.Forms.SizeType]::Percent,100)))
    $detailTitle=New-UiLabel '文件详情' 9.2 $true; $detailTitle.Dock='Fill'; $detailTitle.BackColor=[Drawing.Color]::White; $detailTitle.ForeColor=[Drawing.Color]::FromArgb(15,23,42); $detailTitle.Margin=New-Object Windows.Forms.Padding(0)
    $detailTitle.AutoEllipsis=$true; $detailTitle.UseMnemonic=$false
    $detailScroll=New-Object Windows.Forms.Panel
    $detailScroll.Dock='Fill'; $detailScroll.AutoScroll=$true; $detailScroll.TabStop=$false
    $detailScroll.Margin=New-Object Windows.Forms.Padding(1,3,12,0)
    $detailBody=New-UiLabel '添加文件后，选中一行查看完整路径和处理结果。' 9
    $detailBody.AutoSize=$true; $detailBody.UseMnemonic=$false
    $detailBody.ForeColor=[Drawing.Color]::FromArgb(71,85,105)
    $detailScroll.Controls.Add($detailBody)
    $detailScroll.Add_SizeChanged({
        param($sender,$eventArgs)
        $width=[Math]::Max(1,$sender.Width-[Windows.Forms.SystemInformation]::VerticalScrollBarWidth)
        $sender.Controls[0].MaximumSize=[Drawing.Size]::new($width,0)
    })
    $detailBody.Add_TextChanged({
        param($sender,$eventArgs)
        $sender.Parent.AutoScrollPosition=[Drawing.Point]::Empty
    })
    $copyDetails=New-UiButton '复制详情' 98; $copyDetails.Height=34; $copyDetails.Enabled=$false; $copyDetails.Anchor='Right'; $copyDetails.Margin=New-Object Windows.Forms.Padding(0,6,2,0)
    $detail.Controls.Add($detailTitle,0,0); $detail.Controls.Add($detailScroll,0,1); $detail.Controls.Add($copyDetails,1,0); $detail.SetRowSpan($copyDetails,2)
    $detailCard.Controls.Add($detail); $root.Controls.Add($detailCard,0,4)

    # Row 5: Bottom Action Bar
    $actions=New-Object Windows.Forms.TableLayoutPanel
    $actions.Dock='Fill'; $actions.Margin=New-Object Windows.Forms.Padding(0)
    $actions.ColumnCount=3; $actions.RowCount=1
    $null=$actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::AutoSize))
    $null=$actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    $null=$actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::AutoSize))
    $leftActions=New-Object Windows.Forms.FlowLayoutPanel
    $rightActions=New-Object Windows.Forms.FlowLayoutPanel
    foreach ($group in @($leftActions,$rightActions)) {
        $group.AutoSize=$true; $group.AutoSizeMode='GrowAndShrink'; $group.WrapContents=$false
        $group.Margin=New-Object Windows.Forms.Padding(0); $group.Anchor='Left'
    }
    $backup=New-Object SynthTag.ModernCheckBox
    $backup.Text='保留原始文件备份'; $backup.AutoSize=$true; $backup.Margin=New-Object Windows.Forms.Padding(2,6,22,0)
    $scan=New-UiButton '检查标签' 96
    $remove=New-UiButton '移除标签…' 106; $remove.Margin=New-Object Windows.Forms.Padding(0)
    $export=New-UiButton '导出问题清单' 124; $export.Margin=New-Object Windows.Forms.Padding(0,2,12,0)
    $add=New-UiButton '开始添加标签' 198 $true
    $add.Height=40; $add.Font=New-Object Drawing.Font('Microsoft YaHei UI',9.8,[Drawing.FontStyle]::Bold); $add.Margin=New-Object Windows.Forms.Padding(0)
    $leftActions.Controls.AddRange(@($backup,$scan,$remove))
    $rightActions.Controls.AddRange(@($export,$add))
    $actions.Controls.Add($leftActions,0,0); $actions.Controls.Add($rightActions,2,0)
    $root.Controls.Add($actions,0,5)

    # Row 6: Footer Status & Progress Strip
    $taskCard=New-Object SynthTag.ModernDetailCard
    $taskCard.Dock='Fill'; $taskCard.Margin=New-Object Windows.Forms.Padding(0)
    $taskCard.Padding=New-Object Windows.Forms.Padding(16,5,14,7)
    $footer=New-Object Windows.Forms.TableLayoutPanel; $footer.Dock='Fill'; $footer.Margin=New-Object Windows.Forms.Padding(0); $footer.ColumnCount=3; $footer.RowCount=2
    $null=$footer.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Absolute,130)))
    $null=$footer.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent,100)))
    $null=$footer.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::AutoSize)))
    $null=$footer.RowStyles.Add((New-Object Windows.Forms.RowStyle([Windows.Forms.SizeType]::Percent,100)))
    $null=$footer.RowStyles.Add((New-Object Windows.Forms.RowStyle([Windows.Forms.SizeType]::Absolute,5)))
    $taskState=New-Object SynthTag.ModernBadgeLabel
    $taskState.Size=[Drawing.Size]::new(116,30); $taskState.Anchor='Left'; $taskState.Margin=New-Object Windows.Forms.Padding(0)
    $taskState.Font=New-Object Drawing.Font('Microsoft YaHei UI',10,[Drawing.FontStyle]::Bold)
    $bar=New-Object SynthTag.ModernProgress; $bar.Dock='Fill'; $bar.Margin=New-Object Windows.Forms.Padding(0); $bar.Visible=$false
    $status=New-UiLabel '添加文件，然后开始打标签。' 9.5; $status.Dock='Fill'; $status.TextAlign='MiddleLeft'; $status.ForeColor=[Drawing.Color]::FromArgb(30,41,59); $status.Margin=New-Object Windows.Forms.Padding(0)
    $status.AutoEllipsis=$true
    $progressText=New-UiLabel '' 9.5 $true; $progressText.AutoSize=$true; $progressText.Anchor='Right'
    $progressText.ForeColor=[Drawing.Color]::FromArgb(29,78,216); $progressText.Margin=New-Object Windows.Forms.Padding(10,0,0,0); $progressText.Visible=$false
    $footer.Controls.Add($taskState,0,0); $footer.Controls.Add($status,1,0); $footer.Controls.Add($progressText,2,0)
    $footer.Controls.Add($bar,0,1); $footer.SetColumnSpan($bar,3)
    $taskCard.Controls.Add($footer); $root.Controls.Add($taskCard,0,6)

    # Context Menu & Tooltips
    $menu=New-Object Windows.Forms.ContextMenuStrip
    $menu.Font=New-Object Drawing.Font('Microsoft YaHei UI',9)
    $open=$menu.Items.Add('打开所在文件夹'); $copy=$menu.Items.Add('复制完整路径'); $null=$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
    $removeSel=$menu.Items.Add('从列表移出选中项    Delete'); $keep=$menu.Items.Add('仅保留选中项'); $null=$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
    $pasteMenu=$menu.Items.Add('粘贴文件或路径    Ctrl+V'); $selectAll=$menu.Items.Add('全选    Ctrl+A'); $list.ContextMenuStrip=$menu

    $tips=New-Object Windows.Forms.ToolTip
    $tips.SetToolTip($clear,'仅清空当前列表，不删除任何文件。')
    $tips.SetToolTip($backup,'勾选后，处理前的原图备份会保存在本机。')
    $tips.SetToolTip($scan,'重新检查标签和文件状态，不修改文件。')
    $tips.SetToolTip($counts.IssueCount,'包含重复、文件检查异常、处理失败或已完成但有警告的文件；可能与其他计数重叠。')
    $form.Tag=@{ ToolTip=$tips }
    $form.Add_Disposed({ if ($this.Tag.ToolTip) { $this.Tag.ToolTip.Dispose() } })

    $form.ResumeLayout($true)
    $dpi=$form.CurrentAutoScaleDimensions
    $form.MinimumSize=[Drawing.Size]::new([int][Math]::Round(860*$dpi.Width/96),[int][Math]::Round(640*$dpi.Height/96))
    Fit-UiWindowToScreen $form
    return [pscustomobject]@{
        Form=$form; List=$list; Files=$files; Folder=$folder; Paste=$paste; Clear=$clear; Settings=$settings; Add=$add; Scan=$scan; Remove=$remove; Export=$export; Backup=$backup; Bar=$bar; Status=$status; TaskCard=$taskCard; TaskState=$taskState
        DetailCard=$detailCard; DetailTitle=$detailTitle; DetailBody=$detailBody; CopyDetails=$copyDetails; EmptyPanel=$empty; EmptyText=$emptyText; TotalCount=$counts.TotalCount; PendingCount=$counts.PendingCount; TaggedCount=$counts.TaggedCount; IssueCount=$counts.IssueCount; ProgressText=$progressText; ShortcutHint=$shortcutHint
        Menu=$menu; OpenFolder=$open; CopyPath=$copy; RemoveSelected=$removeSel; KeepSelected=$keep; PasteMenu=$pasteMenu; SelectAll=$selectAll
    }
}

function New-SynthTagUpdateWindow {
    $window = New-Object Windows.Forms.Form
    $window.SuspendLayout()
    $window.AutoScaleDimensions=[Drawing.SizeF]::new(96,96)
    $window.AutoScaleMode='Dpi'
    $window.Name = 'SynthTagUpdateNotice'
    $window.Text = 'SynthTag 软件更新'
    $window.ClientSize = [Drawing.Size]::new(476,230)
    $window.StartPosition = 'CenterParent'
    $window.FormBorderStyle = 'FixedDialog'
    $window.MaximizeBox = $false
    $window.MinimizeBox = $false
    $window.ShowInTaskbar = $false
    $window.BackColor = [Drawing.Color]::FromArgb(244,246,250)

    $root = New-Object Windows.Forms.TableLayoutPanel
    $root.Dock = 'Top'; $root.Height = 230
    $root.MinimumSize = [Drawing.Size]::new(402,0)
    $root.Padding = [Windows.Forms.Padding]::new(24,18,24,16)
    $root.ColumnCount = 1; $root.RowCount = 6
    $null = $root.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    foreach ($height in @(42,30,36,14,26,46)) {
        $null = $root.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,$height))
    }
    $title = New-UiLabel '软件更新' 16.5 $true
    $versionLabel = New-UiLabel '' 9.5
    $status = New-UiLabel '' 10
    $restartNote = New-UiLabel '重启后需重新添加当前列表中的文件。' 9
    foreach ($label in @($title,$versionLabel,$status,$restartNote)) {
        $label.Dock = 'Fill'
        $label.TextAlign = 'MiddleLeft'
        $label.Margin = [Windows.Forms.Padding]::new(0)
    }
    $title.ForeColor = [Drawing.Color]::FromArgb(15,23,42)
    $status.ForeColor = [Drawing.Color]::FromArgb(30,41,59)
    $restartNote.Visible = $false
    $progress = New-Object Windows.Forms.ProgressBar
    $progress.Dock = 'Fill'; $progress.Margin = [Windows.Forms.Padding]::new(0,4,0,2)
    $progress.Style = 'Marquee'; $progress.MarqueeAnimationSpeed = 0; $progress.Visible = $false

    $footer = New-Object Windows.Forms.FlowLayoutPanel
    $footer.Dock = 'Fill'; $footer.Margin = [Windows.Forms.Padding]::new(0)
    $footer.FlowDirection = 'RightToLeft'; $footer.WrapContents = $false
    $primary = New-UiButton '检查更新' 136 $true
    $primary.Margin = [Windows.Forms.Padding]::new(0,6,0,0)
    $close = New-UiButton '关闭' 96
    $close.Margin = [Windows.Forms.Padding]::new(0,6,10,0)
    $close.DialogResult = 'Cancel'
    $footer.Controls.Add($primary); $footer.Controls.Add($close)
    $root.Controls.Add($title,0,0); $root.Controls.Add($versionLabel,0,1)
    $root.Controls.Add($status,0,2); $root.Controls.Add($progress,0,3)
    $root.Controls.Add($restartNote,0,4); $root.Controls.Add($footer,0,5)
    $viewport = New-Object Windows.Forms.Panel
    $viewport.Dock = 'Fill'; $viewport.AutoScroll = $true
    $viewport.Controls.Add($root); $window.Controls.Add($viewport)
    $window.AcceptButton = $primary
    $window.CancelButton = $close
    $window.ActiveControl = $close
    $window.ResumeLayout($true)
    Fit-UiWindowToScreen $window
    return [pscustomobject]@{ Form=$window; VersionLabel=$versionLabel; Status=$status; Progress=$progress; RestartNote=$restartNote; PrimaryAction=$primary; CloseButton=$close }
}

function New-SynthTagSettingsWindow([string]$Version,[string]$EngineVersion,[string]$LogDirectory,[bool]$Healthy,[string]$LogError) {
    $window=New-Object Windows.Forms.Form
    $window.SuspendLayout()
    $window.AutoScaleDimensions=[Drawing.SizeF]::new(96,96)
    $window.AutoScaleMode='Dpi'
    $window.Text="设置与诊断 · SynthTag v$Version"
    $window.ClientSize=New-Object Drawing.Size(620,522)
    $window.StartPosition='CenterParent'; $window.FormBorderStyle='FixedDialog'
    $window.MaximizeBox=$false; $window.MinimizeBox=$false
    $window.Font=New-Object Drawing.Font('Microsoft YaHei UI',9.5)
    $window.BackColor=[Drawing.Color]::FromArgb(244,246,250)

    $root=New-Object Windows.Forms.TableLayoutPanel
    $root.Dock='Top'; $root.Height=508
    $root.MinimumSize=[Drawing.Size]::new(604,0)
    $root.Padding=New-Object Windows.Forms.Padding(24,18,24,16)
    $root.ColumnCount=1; $root.RowCount=5
    $null=$root.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100))
    foreach ($height in @(62,174,74,112,52)) { $null=$root.RowStyles.Add((New-Object Windows.Forms.RowStyle([Windows.Forms.SizeType]::Absolute,$height))) }

    # Header with Brand Logo & Engine Info
    $hdr=New-Object Windows.Forms.Panel; $hdr.Dock='Fill'; $hdr.Margin=New-Object Windows.Forms.Padding(0,0,0,10)
    $logo=New-Object SynthTag.ModernBrandLogo; $logo.SetBounds(0,4,38,38)
    $title=New-UiLabel '设置与诊断' 15.5 $true; $title.ForeColor=[Drawing.Color]::FromArgb(15,23,42); $title.SetBounds(48,0,220,28)
    $about=New-UiLabel "SynthTag v$Version   ·   ExifTool $EngineVersion   ·   挂载/共享盘安全引擎" 8.8; $about.SetBounds(50,28,480,20)
    $hdr.Controls.AddRange(@($logo,$title,$about))
    $root.Controls.Add($hdr,0,0)

    # Card 1: Local Logs & Safety Backups
    $logs=New-Object SynthTag.ModernCard; $logs.Dock='Fill'; $logs.Margin=New-Object Windows.Forms.Padding(0,0,0,12)
    $logTitle=New-UiLabel '本地日志与原图安全备份' 10.2 $true; $logTitle.SetBounds(18,14,240,24); $logTitle.ForeColor=[Drawing.Color]::FromArgb(15,23,42)
    $logState=New-Object SynthTag.ModernBadgeLabel
    $logState.Text=if ($Healthy) { '● 记录正常' } else { '● 日志写入异常' }
    $logState.Font=New-Object Drawing.Font('Microsoft YaHei UI',8.5,[Drawing.FontStyle]::Bold)
    if ($Healthy) {
        $logState.PillBackColor=[Drawing.Color]::FromArgb(236,253,245); $logState.PillBorderColor=[Drawing.Color]::FromArgb(167,243,208); $logState.ForeColor=[Drawing.Color]::FromArgb(4,120,87)
    } else {
        $logState.PillBackColor=[Drawing.Color]::FromArgb(254,242,242); $logState.PillBorderColor=[Drawing.Color]::FromArgb(254,202,202); $logState.ForeColor=[Drawing.Color]::FromArgb(185,28,28)
    }
    $logState.SetBounds(444,14,110,23)
    $retention=New-UiLabel '分级日志保留近 30 天 · 原图备份和异常恢复文件保存在本机' 8.8; $retention.SetBounds(18,41,536,22)

    $pathFrame=New-Object Windows.Forms.Panel; $pathFrame.SetBounds(18,68,536,30); $pathFrame.BackColor=[Drawing.Color]::FromArgb(248,250,252)
    $pathFrame.Add_Paint({
        param($s,$e)
        $e.Graphics.SmoothingMode=[Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $p=[SynthTag.UiDrawing]::Rounded((New-Object Drawing.Rectangle(0,0,($s.Width-1),($s.Height-1))),6)
        $pen=New-Object Drawing.Pen([Drawing.Color]::FromArgb(226,232,240),1)
        try { $e.Graphics.DrawPath($pen,$p) } finally { $pen.Dispose(); $p.Dispose() }
    })
    $location=New-Object Windows.Forms.TextBox; $location.SetBounds(10,6,516,18); $location.ReadOnly=$true; $location.TabStop=$false; $location.BorderStyle='None'
    $location.BackColor=[Drawing.Color]::FromArgb(248,250,252); $location.ForeColor=[Drawing.Color]::FromArgb(71,85,105); $location.Font=New-Object Drawing.Font('Consolas',8.8)
    $location.Text=if ($Healthy) { $LogDirectory } else { $LogError+'  ·  '+$LogDirectory }
    $pathFrame.Controls.Add($location)

    $open=New-UiButton '打开日志文件夹' 142; $open.Height=34; $open.SetBounds(18,112,142,34)
    $openBackups=New-UiButton '打开原图备份' 132; $openBackups.SetBounds(168,112,132,34)
    $openRecovery=New-UiButton '打开异常恢复' 132; $openRecovery.SetBounds(308,112,132,34)
    $logs.Controls.AddRange(@($logTitle,$logState,$retention,$pathFrame,$open,$openBackups,$openRecovery))
    $root.Controls.Add($logs,0,1)

    $updates=New-Object SynthTag.ModernCard; $updates.Dock='Fill'; $updates.Margin=New-Object Windows.Forms.Padding(0,0,0,10)
    $updateTitle=New-UiLabel '软件更新' 10.2 $true; $updateTitle.SetBounds(18,21,240,24); $updateTitle.ForeColor=[Drawing.Color]::FromArgb(15,23,42)
    $checkUpdate=New-UiButton '检查更新' 116; $checkUpdate.SetBounds(438,14,116,35)
    $updates.Controls.AddRange(@($updateTitle,$checkUpdate))
    $root.Controls.Add($updates,0,2)

    # Troubleshooting & Privacy
    $diagnostics=New-Object SynthTag.ModernCard; $diagnostics.Dock='Fill'; $diagnostics.Margin=New-Object Windows.Forms.Padding(0,0,0,10)
    $diagTitle=New-UiLabel '问题排查与隐私保护' 10.2 $true; $diagTitle.SetBounds(18,14,260,24); $diagTitle.ForeColor=[Drawing.Color]::FromArgb(15,23,42)
    $privacy=New-UiLabel "· 诊断包汇总系统环境、软件版本、挂载盘类型、近 30 天日志与当前问题清单。`n· 不包含图片或恢复副本；本机用户名目录与敏感凭据字段会自动脱敏。`n· 分享诊断包前，请留意核对日志中保留的文件名与共享盘路径。" 9
    $privacy.SetBounds(18,37,536,62)
    $diagnostics.Controls.AddRange(@($diagTitle,$privacy)); $root.Controls.Add($diagnostics,0,3)

    # Footer
    $footer=New-Object Windows.Forms.FlowLayoutPanel; $footer.Dock='Fill'; $footer.FlowDirection='RightToLeft'; $footer.Margin=New-Object Windows.Forms.Padding(0); $footer.Padding=New-Object Windows.Forms.Padding(0,4,0,0)
    $export=New-UiButton '导出诊断压缩包' 172 $true; $export.Height=38; $export.Font=New-Object Drawing.Font('Microsoft YaHei UI',9.5,[Drawing.FontStyle]::Bold); $export.Margin=New-Object Windows.Forms.Padding(0)
    $close=New-UiButton '完成' 92; $close.Height=38; $close.Margin=New-Object Windows.Forms.Padding(0,0,10,0)
    $footer.Controls.Add($export); $footer.Controls.Add($close); $root.Controls.Add($footer,0,4)
    $viewport=New-Object Windows.Forms.Panel
    $viewport.Dock='Fill'; $viewport.AutoScroll=$true
    $viewport.Controls.Add($root); $window.Controls.Add($viewport)
    $window.CancelButton=$close
    $window.ActiveControl=$close
    $close.Add_Click({ param($sender,$eventArgs) $sender.FindForm().Close() })
    $window.ResumeLayout($true)
    Fit-UiWindowToScreen $window
    return [pscustomobject]@{ Form=$window; OpenLogs=$open; OpenBackups=$openBackups; OpenRecovery=$openRecovery; Export=$export; CheckUpdate=$checkUpdate }
}
