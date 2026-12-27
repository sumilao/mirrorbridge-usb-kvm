using System;
using System.Diagnostics;
using System.Drawing;
using System.Windows.Forms;
using System.Threading;
using Microsoft.Win32;
using System.Reflection;

[assembly: AssemblyTitle("镜桥 · Windows 助手")]
[assembly: AssemblyVersion("1.0.4.0")]
[assembly: AssemblyProduct("镜桥 KVM")]

namespace JingQiao
{
    internal sealed class Program : Form
    {
        readonly object gate = new object();
        readonly HidLink link = new HidLink();
        readonly TargetScreen screen = new TargetScreen();
        readonly Session session;
        readonly Stopwatch clock = Stopwatch.StartNew();
        readonly System.Windows.Forms.Timer display = new System.Windows.Forms.Timer();
        readonly System.Threading.Timer watchdog;
        readonly Label headline, details, device, reception;
        readonly Button pause;
        readonly NotifyIcon icon;
        readonly ToolStripMenuItem pauseMenu;
        string connection = "正在检测键鼠线";
        int received, packets;
        long lastProbe = -10000, lastRefresh = -10000;
        bool exiting;

        [STAThread]
        static void Main()
        {
            bool first;
            using (var mutex = new Mutex(true, @"Local\JingQiao.MouseHelper.1", out first))
            {
                if (!first)
                {
                    MessageBox.Show("助手已在运行。双击任务栏通知区域的镜桥图标可打开控制面板。", "镜桥 KVM");
                    return;
                }
                TargetScreen.EnableDpi();
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                using (var form = new Program()) Application.Run(form);
            }
        }
        Label Row(int y, int height, float size, Color color, bool bold)
        {
            var label = new Label { Left = 26, Top = y, Width = 460, Height = height, ForeColor = color,
                Font = new Font("Microsoft YaHei UI", size, bold ? FontStyle.Bold : FontStyle.Regular),
                TextAlign = ContentAlignment.MiddleLeft, AutoEllipsis = true };
            Controls.Add(label);
            return label;
        }
        Button MakeButton(int x, string text, EventHandler action)
        {
            var button = new Button { Left = x, Top = 235, Width = 138, Height = 39, Text = text,
                FlatStyle = FlatStyle.Flat, BackColor = Color.FromArgb(46,52,61), ForeColor = Color.White };
            button.FlatAppearance.BorderSize = 0;
            button.Click += action;
            Controls.Add(button);
            return button;
        }
        Program()
        {
            session = new Session(screen);
            Text = "镜桥 KVM  ·  Windows 助手 1.0.4";
            Font = new Font("Microsoft YaHei UI", 10);
            BackColor = Color.FromArgb(26,30,36);
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(512, 299);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            AutoScaleDimensions = new SizeF(96, 96);
            AutoScaleMode = AutoScaleMode.Dpi;
            headline = Row(18, 43, 16, Color.FromArgb(93,229,199), true);
            details = Row(68, 30, 10, Color.White, false);
            device = Row(99, 30, 10, Color.White, false);
            reception = Row(132, 33, 9, Color.Silver, false);
            Row(171, 51, 9, Color.Silver, false).Text =
                "仅通过 USB 键鼠线在采集屏定位。键盘仍由硬件处理。\n最小化可收至托盘。关闭窗口将停止助手并退出。";
            pause = MakeButton(26, "暂停助手", Toggle);
            MakeButton(184, "收至托盘", delegate { Hide(); });
            MakeButton(342, "退出", delegate { Close(); });
            var menu = new ContextMenuStrip();
            menu.Items.Add("打开镜桥助手", null, delegate { Restore(); });
            pauseMenu = new ToolStripMenuItem("暂停助手", null, Toggle);
            menu.Items.Add(pauseMenu);
            menu.Items.Add("退出", null, delegate { Close(); });
            icon = new NotifyIcon { Icon = SystemIcons.Application, Text = "镜桥 KVM", Visible = true, ContextMenuStrip = menu };
            icon.DoubleClick += delegate { Restore(); };
            Resize += delegate { if (WindowState == FormWindowState.Minimized) Hide(); };
            SystemEvents.SessionSwitch += Switched;
            SystemEvents.DisplaySettingsChanged += Changed;
            link.Status += delegate(string message) { lock (gate) connection = message; };
            link.Received += Receive;
            display.Interval = 250;
            display.Tick += delegate { UpdateView(); };
            Shown += delegate { link.Start(); UpdateView(); display.Start(); };
            watchdog = new System.Threading.Timer(Watch, null, 0, 50);
        }
        void Restore() { Show(); WindowState = FormWindowState.Normal; Activate(); }
        void Toggle(object sender, EventArgs e)
        {
            lock (gate)
            {
                session.Enabled = !session.Enabled;
                session.Stop();
                lastProbe = -10000;
            }
            UpdateView();
        }
        void Changed(object sender, EventArgs e) { InvalidateTarget(); }
        void Switched(object sender, SessionSwitchEventArgs e) { InvalidateTarget(); }
        void InvalidateTarget()
        {
            lock (gate)
            {
                if (exiting) return;
                session.Stop();
                lastRefresh = lastProbe = -10000;
            }
        }
        void Watch(object unused)
        {
            lock (gate)
            {
                if (exiting) return;
                long now = clock.ElapsedMilliseconds;
                session.Tick(now);
                if (!link.Connected) { if (session.Active) session.Stop(); lastProbe = -10000; }
                if (now - lastRefresh >= 1000)
                {
                    session.Refresh();
                    lastRefresh = now;
                }
            }
        }
        void Receive(byte[] payload)
        {
            lock (gate)
            {
                if (exiting) return;
                long now = clock.ElapsedMilliseconds;
                ++packets;
                var response = session.Receive(payload, now);
                if (response != null)
                {
                    if (link.Send(response))
                    {
                        ++received;
                        lastProbe = now;
                    }
                    else if (session.Active) session.Stop();
                }
            }
        }
        void UpdateView()
        {
            lock (gate)
            {
                string title = !session.Enabled ? "已暂停" : !link.Connected ? "等待 USB 键鼠线" :
                    !session.Ready ? "等待实体采集屏" : session.Active ? "正在接管采集屏" :
                    clock.ElapsedMilliseconds - lastProbe < 3000 ? "已连接 Mac" : "等待 Mac 开启助手";
                headline.Text = title;
                icon.Text = "镜桥 KVM · " + title;
                details.Text = screen.LastFault == null || !session.Ready ? screen.Description : "上次失败 · " + screen.LastFault;
                device.Text = connection;
                reception.Text = "USB 收到 " + packets + " · 已排队 " + received + "    ·    0.5 秒断联释放";
                pause.Text = pauseMenu.Text = session.Enabled ? "暂停助手" : "恢复助手";
            }
        }
        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            lock (gate) { exiting = true; session.Stop(); }
            display.Stop();
            watchdog.Dispose();
            SystemEvents.SessionSwitch -= Switched;
            SystemEvents.DisplaySettingsChanged -= Changed;
            icon.Visible = false;
            icon.Dispose();
            link.Dispose();
            base.OnFormClosing(e);
        }
    }
}
