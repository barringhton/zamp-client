using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Threading.Tasks;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Web.Script.Serialization;

[assembly: System.Reflection.AssemblyTitle("ZAMP Launcher")]
[assembly: System.Reflection.AssemblyProduct("Zombie Andreas Multiplayer")]
[assembly: System.Reflection.AssemblyVersion(Zamp.Launcher.Release + ".0")]
[assembly: System.Reflection.AssemblyFileVersion(Zamp.Launcher.Release + ".0")]
[assembly: System.Reflection.AssemblyInformationalVersion(Zamp.Launcher.Release)]

namespace Zamp
{
	public class Fav
	{
		public string Address;
		[ScriptIgnore] public Info Response;
		[ScriptIgnore] public bool Pending = true;
		public override string ToString() { return Address; }
	}

	public class Info
	{
		public string Name;
		public string Mode;
		public string Map;
		public int Players;
		public int Max;
		public int ModeId;
		public int Protocol;
		public int Param;
		public long Ping;
	}

	public class Launcher : Form
	{
		internal const string Release = "1.1.1";
		const string CLIENT_VERSION = "v" + Release;
		const int PROTOCOL = 4;
		static bool ValidNick(string name)
		{
			return System.Text.RegularExpressions.Regex.IsMatch(name ?? "", @"^[A-Za-z0-9_]{1,24}\z");
		}
		const string GITHUB_REPO = "barringhton/zamp-client";
		readonly ListBox list = new ListBox();
		readonly TextBox nick = new TextBox();
		readonly TextBox address = new TextBox();
		readonly Label status = new Label();
		readonly ComboBox gpu = new ComboBox();
		bool gpuChanged;
		readonly string root;
		readonly string game;
		readonly string favPath;
		List<Fav> favs = new List<Fav>();

		static readonly Color Ink = Color.FromArgb(245, 240, 233);
		static readonly Color Paper = Color.FromArgb(30, 29, 28);
		static readonly Color Red = Color.FromArgb(156, 31, 26);
		static readonly Color Rule = Color.FromArgb(93, 88, 82);
		static readonly Color Gray = Color.FromArgb(201, 196, 187);
		const int FormWidth = 720;
		const int MarginX = 18;
		const int TableTop = 137;
		const int TableWidth = FormWidth - 2*MarginX;
		const int ButtonWidth = 144, ButtonHeight = 32, Gap = 12;
		const int ActionLeft = FormWidth - MarginX - ButtonWidth;
		readonly Label count = new Label();
		readonly Button play = new Button();
		readonly Button refresh = new Button();
		readonly Button add = new Button();
		readonly Button del = new Button();

		public Launcher(bool browser = true)
		{
			root = AppDomain.CurrentDomain.BaseDirectory;
			game = FindGame();
			favPath = Path.Combine(root, "favorites.json");
			Text = "Zombie Andreas Multiplayer";
			if (!browser) return;
			Icon = System.Drawing.Icon.ExtractAssociatedIcon(Application.ExecutablePath);
			SuspendLayout();
			DoubleBuffered = true;
			Font = new Font("Tahoma", 9.5F);
			AutoScaleMode = AutoScaleMode.None;
			ClientSize = new Size(FormWidth, 486);
			BackColor = Paper;
			ForeColor = Ink;
			FormBorderStyle = FormBorderStyle.FixedSingle;
			MaximizeBox = false;
			StartPosition = FormStartPosition.CenterScreen;
			KeyPreview = true;
			KeyDown += delegate(object sender, KeyEventArgs e) {
				if (e.KeyCode == Keys.F5) { RefreshAll(); e.Handled = true; }
			};
			Caption(T("Ник игрока", "Nickname"), 18, 68, 210);
			Caption(T("Адрес сервера", "Server address"), 246, 68, 300);
			nick.SetBounds(MarginX, 91, 216, 26);
			address.SetBounds(246, 91, ActionLeft - Gap - 246, 26);
			nick.MaxLength = 24;
			address.MaxLength = 259;
			nick.Font = address.Font = new Font("Consolas", 11.5F);
			nick.BackColor = address.BackColor = Color.FromArgb(16,16,15);
			nick.ForeColor = address.ForeColor = Ink;
			nick.BorderStyle = address.BorderStyle = BorderStyle.FixedSingle;
			nick.TabIndex = 0;
			address.TabIndex = 1;
			Controls.AddRange(new Control[]{ nick, address });
			MakeButton(add, T("В избранное", "Add to favorites"), ActionLeft, 87, AddFav);

			list.SetBounds(MarginX, TableTop+27, TableWidth, 192);
			list.ItemHeight = 48;
			list.IntegralHeight = false;
			list.BorderStyle = BorderStyle.None;
			list.BackColor = Color.FromArgb(15,15,14);
			list.DrawMode = DrawMode.OwnerDrawFixed;
			list.DrawItem += DrawServer;
			list.SelectedIndexChanged += delegate { Pick(); };
			list.MouseDoubleClick += delegate(object sender, MouseEventArgs e) {
				if (e.Button==MouseButtons.Left && list.IndexFromPoint(e.Location)>=0) { Pick(); Play(); }
			};
			list.KeyDown += delegate(object sender, KeyEventArgs e) {
				if (e.KeyCode == Keys.Delete) { DelFav(); e.Handled = true; }
			};
			Controls.Add(list);
			MakeButton(refresh, T("Обновить", "Refresh"), MarginX, 369, RefreshAll);
			MakeButton(del, T("Убрать из списка", "Remove"), MarginX + ButtonWidth + Gap, 369, DelFav);
			count.SetBounds(330, 369, 372, ButtonHeight);
			count.ForeColor = Gray;
			count.TextAlign = ContentAlignment.MiddleRight;
			Controls.Add(count);
			status.SetBounds(18, 452, TableWidth, 25);
			status.AutoEllipsis = true;
			status.UseMnemonic = false;
			status.ForeColor = Gray;
			status.Text = T("Введите ник и выберите сервер из списка или укажите адрес.", "Enter your nickname, then pick a server or enter its address.");
			nick.TextChanged += delegate { if (ValidNick(nick.Text)) status.Text = T("После подключения введите пароль в игре.", "Once connected, enter your password in the game."); };
			Controls.Add(status);
			AddGpuChoice();
			MakeButton(play, T("Играть", "Play"), ActionLeft, 413, Play);
			play.Font = new Font(Font.FontFamily, 11F, FontStyle.Bold);
			play.ForeColor = Color.White;
			play.BackColor = Red;
			play.FlatAppearance.BorderColor = Red;
			play.FlatAppearance.MouseOverBackColor = Color.FromArgb(200, 42, 33);
			AcceptButton = play;
			LoadFavs();
			ShowFavs(0);
			sessionWatch.Tick += delegate { CheckSession(); };
			FormClosing += delegate(object sender,FormClosingEventArgs e) {
				if(updating && e.CloseReason==CloseReason.UserClosing) e.Cancel=true;
			};
			FormClosed += delegate { sessionWatch.Dispose(); };
			Shown += delegate { nick.Focus(); CheckSession(); sessionWatch.Start(); RefreshAll(); CheckForUpdatesAsync(); };
			ResumeLayout();
		}

		void Caption(string text, int x, int y, int width)
		{
			Controls.Add(new Label { Left=x, Top=y, Width=width, Height=21,
				ForeColor=Gray, Text=text, UseMnemonic=false });
		}

		void MakeButton(Button b, string text, int x, int y, Action onClick)
		{
			b.SetBounds(x,y,ButtonWidth,ButtonHeight);
			b.Text = text;
			b.FlatStyle = FlatStyle.Flat;
			b.FlatAppearance.BorderColor = Rule;
			b.FlatAppearance.MouseOverBackColor = Color.FromArgb(85,78,69);
			b.FlatAppearance.MouseDownBackColor = Color.FromArgb(92,65,56);
			b.ForeColor=Ink;
			b.BackColor = Color.FromArgb(52,50,47);
			b.Click += delegate { onClick(); };
			Controls.Add(b);
		}

		static void Cell(Graphics g, string str, Font f, Color c, int x, int y, int w, int h, bool center=false)
		{
			TextRenderer.DrawText(g, str, f, new Rectangle(x,y,w,h), c, TextFormatFlags.NoPrefix |
				TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.VerticalCenter |
				(center ? TextFormatFlags.HorizontalCenter : TextFormatFlags.Left));
		}

		// Skyline drawn directly into the header at the launcher's client width.
		static void Masthead(Graphics g)
		{
			var state=g.Save();
			g.SmoothingMode=SmoothingMode.AntiAlias;
			using (var sky=new LinearGradientBrush(new Rectangle(0,0,FormWidth,59),
				Color.FromArgb(245,242,235),Color.FromArgb(185,180,167),90F))
			using (var tower=new SolidBrush(Color.FromArgb(107,106,100)))
			using (var haze=new SolidBrush(Color.FromArgb(158,157,150)))
			using (var cable=new Pen(Color.FromArgb(60,58,56),1.6f))
			using (var line=new Pen(Color.FromArgb(93,92,86),.85f))
			using (var deck=new SolidBrush(Color.FromArgb(45,43,41)))
			{
				g.FillRectangle(sky,0,0,FormWidth,60);
				int[] blocks={7,7,10,9,15,12,16,19,12,20,22,32,28,40,28,16,18,24,16,18,14,9,12,15,7,6,9,7,9,6,5,9};
				for(int j=0; j<blocks.Length; ++j) {
					int h=blocks[j], x=295+j*13;
					g.FillRectangle(haze,x,60-h,14,h);
					int near=blocks[(j+8)%blocks.Length]/2;
					g.FillRectangle(tower,x+28,60-near,14,near);
				}
				g.FillRectangle(tower,431,21,17,39);
				g.FillRectangle(tower,435,16,9,6);
				g.DrawLine(line,439,9,439,16);
				for (int x=415;x<720;x+=8) {
					float t=(x-505F)/137F;
					float y=t<0 ? 11-53*t : t>1 ? 11+53*(t-1) : 11+112*t*(1-t);
					if (y<48) g.DrawLine(line,x,y,x,48);
				}
				g.DrawBezier(cable,390,49,460,38,478,24,505,11);
				g.DrawBezier(cable,505,11,550,48,597,48,642,11);
				g.DrawBezier(cable,642,11,673,33,693,40,730,45);
				foreach (int x in new[]{505,642}) {
					g.FillRectangle(deck,x-3,7,6,53);
					g.FillRectangle(deck,x-5,10,10,3);
					g.FillRectangle(deck,x-5,20,10,3);
					g.FillRectangle(deck,x-6,43,12,5);
				}
				g.FillPolygon(deck,new[]{new Point(355,60),new Point(450,48),new Point(720,48),
					new Point(720,52),new Point(447,52),new Point(385,60)});
			}
			using (var logo=new Font("Impact",22F))
			using (var path=new GraphicsPath())
			using (var stroke=new Pen(Color.FromArgb(28,20,19),3.7F){LineJoin=LineJoin.Round})
			using (var paint=new SolidBrush(Color.FromArgb(167,20,17)))
			using (var sub=new Font("Tahoma",9.25F,FontStyle.Bold))
			{
				path.AddString("ZOMBIE ANDREAS",logo.FontFamily,0,32F,new Point(15,9),StringFormat.GenericTypographic);
				float next=path.GetBounds().Right+12;
				g.DrawPath(stroke,path);
				g.FillPath(paint,path);
				Cell(g,"MULTIPLAYER",sub,Paper,(int)next,18,135,31);
				Cell(g,CLIENT_VERSION,sub,Paper,657,2,63,20,true);
			}
			g.Restore(state);
		}

		protected override void OnPaint(PaintEventArgs e)
		{
			base.OnPaint(e);
			Graphics g=e.Graphics;
			Masthead(g);
			using (var bg=new SolidBrush(Color.FromArgb(56,53,49))) {
				g.FillRectangle(bg,MarginX,TableTop,TableWidth,27);
			}
			Columns(g,MarginX,TableTop,27,Ink,null,true);
		}

		void Columns(Graphics g, int x, int y, int height, Color fg, Info data, bool header)
		{
			if (header) Cell(g,T("Сервер / адрес", "Server / address"),Font,fg,x+14,y,250,height);
			Cell(g,header ? T("Режим", "Mode") : CultureInfo.InvariantCulture.TextInfo.ToTitleCase(data.Mode.Split('_')[0]),Font,fg,x+298,y,136,height);
			Cell(g,header ? T("Карта", "Map") : data.Map.ToUpperInvariant(),Font,fg,x+434,y,60,height,true);
			Cell(g,header ? T("Игроки", "Players") : data.Players + " / " + data.Max,Font,fg,x+497,y,84,height,true);
			Cell(g,header ? T("Пинг", "Ping") : (data.Ping == 0 ? "<1" : data.Ping.ToString()) + T(" мс", " ms"),Font,fg,x+587,y,76,height,true);
		}

		void DrawServer(object sender, DrawItemEventArgs e)
		{
			if (e.Index < 0 || e.Index >= list.Items.Count) return;
			Fav f = (Fav)list.Items[e.Index];
			Info data = f.Response;
			bool selected = (e.State & DrawItemState.Selected)!=0;
			bool online = data!=null && data.Protocol==PROTOCOL;
			Rectangle r=e.Bounds;
			Graphics g=e.Graphics;
			using (var bg=new SolidBrush(selected ? Color.FromArgb(85,68,55) : list.BackColor))
				g.FillRectangle(bg,r);
			using (var divider=new Pen(Color.FromArgb(55,51,48))) g.DrawLine(divider,r.X,r.Bottom-1,r.Right,r.Bottom-1);
			Color signal=online ? Color.FromArgb(140,193,111) : f.Pending ? Color.FromArgb(223,177,89) : Color.FromArgb(175,88,78);
			using (var bar=new SolidBrush(signal)) g.FillRectangle(bar,r.X+6,r.Y+8,4,32);
			string label=data!=null ? data.Name : f.Pending ? T("Проверка…", "Checking…") : T("Нет ответа", "No response");
			using (var bold=new Font(Font,FontStyle.Bold))
				Cell(g,label,bold,Ink,r.X+16,r.Y+4,274,20);
			Cell(g,f.Address,Font,Gray,r.X+16,r.Y+23,274,20);
			if (online) Columns(g,r.X,r.Y,r.Height,Ink,data,false);
			else if (data!=null) Cell(g,T("Другая версия ZAMP", "Incompatible ZAMP version"),Font,Gray,r.X+298,r.Y,300,48);
			if (list.Focused) e.DrawFocusRectangle();
		}

		static readonly bool RussianUI = IsRussianUI();

		internal static string T(string ru, string en)
		{
			return RussianUI ? ru : en;
		}

		static bool IsRussianUI()
		{
			// Share the choice made with /language. Fall back to the same Windows languages as the client.
			try {
				string path = Path.Combine(FindGame(), @"saves\zamp_lang.txt");
				if (File.Exists(path)) {
					string saved = File.ReadAllText(path).Trim().ToLowerInvariant();
					if (saved == "ru" || saved == "en") return saved == "ru";
				}
			}
			catch (IOException) { }
			catch (UnauthorizedAccessException) { }
			string n = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName.ToLowerInvariant();
			return n == "ru" || n == "uk" || n == "be" || n == "kk";
		}

		static Version ParseVer(string tag)
		{
			if (string.IsNullOrEmpty(tag)) return null;
			string s = tag.Trim().TrimStart('v', 'V');
			int dash = s.IndexOf('-');
			if (dash > 0) s = s.Substring(0, dash);
			Version v;
			return Version.TryParse(s, out v) ? v : null;
		}

		async void CheckForUpdatesAsync()
		{
			try {
				ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
				string json;
				using (var wc=new WebClient()) {
					wc.Headers.Add("User-Agent","ZAMP-Launcher/"+CLIENT_VERSION);
					wc.Headers.Add("Accept","application/vnd.github+json");
					json=await wc.DownloadStringTaskAsync(new Uri("https://api.github.com/repos/"+GITHUB_REPO+"/releases/latest"));
				}
				if (IsDisposed || joining || sessionActive) return;
				var data=new JavaScriptSerializer().Deserialize<Dictionary<string,object>>(json);
				string tag=Convert.ToString(data["tag_name"]);
				Version latest=ParseVer(tag);
				if(latest==null || latest<=ParseVer(CLIENT_VERSION) ||
					!System.Text.RegularExpressions.Regex.IsMatch(tag,@"^v?\d+(?:\.\d+){1,3}\z")) return;
				foreach (object obj in (System.Collections.IEnumerable)data["assets"]) {
					var item=obj as Dictionary<string,object>;
					if (item==null || !item.ContainsKey("digest")) continue;
					string file=Convert.ToString(item["name"]), digest=Convert.ToString(item["digest"]);
					if(!file.Equals("ZAMP-client.zip",StringComparison.OrdinalIgnoreCase) ||
						!System.Text.RegularExpressions.Regex.IsMatch(digest,@"^sha256:[0-9a-fA-F]{64}\z")) continue;
					long size=Convert.ToInt64(item["size"]);
					if (size<=0 || size>16*1024*1024) continue;
					var url=new Uri("https://github.com/"+GITHUB_REPO+"/releases/download/"+tag+"/"+file);
					if (url.AbsoluteUri!=Convert.ToString(item["browser_download_url"])) continue;
					DateTimeOffset published;
					if (!item.ContainsKey("updated_at") || !DateTimeOffset.TryParse(Convert.ToString(item["updated_at"]),
						CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal,out published)) published=DateTimeOffset.UtcNow;
					PromptAndUpdate(tag,url,digest.Substring(7),size,published.UtcDateTime);
					return;
				}
			} catch { /* Offline play and browsing do not depend on GitHub. */ }
		}

		static void CopyBounded(Stream from, Stream to, long length)
		{
			byte[] block=new byte[32768];
			int n;
			while ((n=from.Read(block,0,block.Length))!=0) {
				if(n>length) throw new InvalidDataException(T("Неверный размер файла.", "Unexpected file size."));
				to.Write(block,0,n);
				length-=n;
			}
			if(length!=0) throw new InvalidDataException(T("Загрузка прервалась.", "Download interrupted."));
		}

		// Target and temporary paths always come from our manifest. ZIP entries
		// supply only content and time, never an output path.
		sealed class UpdateFile
		{
			readonly string name, target, previous;
			readonly bool runningImage;
			public readonly string Pending;
			DateTime modifiedUtc, oldCreationUtc, oldModifiedUtc;
			bool existed, moved, installed;

			public UpdateFile(string stage, string entryName, string liveFile, bool running=false)
			{
				name=entryName;
				target=liveFile;
				runningImage=running;
				string leaf=Path.GetFileName(entryName);
				Pending=Path.Combine(stage,leaf+".pending");
				previous=Path.Combine(stage,leaf+".previous");
			}

			public void Extract(ZipArchive zip, DateTime publishedUtc)
			{
				var entry=zip.GetEntry(name) ?? zip.GetEntry(name.Replace('/','\\'));
				if (entry==null || entry.Length<1024 || entry.Length>32*1024*1024)
					throw new InvalidDataException(T("Отсутствует или повреждён файл ", "Missing or invalid file: ")+name);
				using (var src=entry.Open())
				using (var dst=new FileStream(Pending,FileMode.CreateNew,FileAccess.Write))
					CopyBounded(src,dst,entry.Length);
				// Old release ZIPs used the DOS epoch for every file.
				var stamp=entry.LastWriteTime;
				modifiedUtc=stamp.Year==1980 && stamp.Month==1 && stamp.Day==1 ? publishedUtc : stamp.UtcDateTime;
			}

			public void Install()
			{
				existed=File.Exists(target);
				if (existed) {
					oldCreationUtc=File.GetCreationTimeUtc(target);
					oldModifiedUtc=File.GetLastWriteTimeUtc(target);
				}
				if (runningImage) {
					File.Move(target,previous);
					moved=true;
					File.Move(Pending,target);
				} else if (existed) {
					File.Replace(Pending,target,previous);
				} else {
					File.Move(Pending,target);
				}
				installed=true;
				// ReplaceFile can inherit the old creation date. Apply the ZIP
				// timestamp to the final name after all write handles are closed.
				File.SetCreationTimeUtc(target,modifiedUtc);
				File.SetLastWriteTimeUtc(target,modifiedUtc);
			}

			public void Rollback()
			{
				if (!installed && !moved) return;
				if (moved) {
					if (installed) File.Move(target,Pending);
					File.Move(previous,target);
				} else if (existed) {
					File.Replace(previous,target,null);
				} else {
					File.Move(target,Pending);
				}
				if (existed) {
					File.SetCreationTimeUtc(target,oldCreationUtc);
					File.SetLastWriteTimeUtc(target,oldModifiedUtc);
				}
			}

			public void Commit() { DiscardUpdateFile(previous); }
		}

		// A mapped executable may still be locked during cleanup.
		static void DiscardUpdateFile(string path)
		{
			try { File.Delete(path); }
			catch(IOException) { }
			catch(UnauthorizedAccessException) { }
		}

		void InstallUpdate(Uri url,string expected,long size,string self,DateTime publishedUtc)
		{
			string stage=Path.Combine(game,".zamp-update-"+Guid.NewGuid().ToString("N"));
			var files=new[] {
				new UpdateFile(stage,"data/peds.ide",Path.Combine(game,@"data\peds.ide")),
				new UpdateFile(stage,"data/script/main.scm",Path.Combine(game,@"data\script\main.scm")),
				new UpdateFile(stage,"zamp.dll",Path.Combine(game,"zamp.dll")),
				new UpdateFile(stage,"zamp.exe",self,true)
			};
			Directory.CreateDirectory(stage);
			try {
				using (var zip=new MemoryStream((int)size)) {
					var request=(HttpWebRequest)WebRequest.Create(url);
					request.UserAgent="ZAMP-Launcher/"+CLIENT_VERSION;
					request.Timeout=20000;
					request.ReadWriteTimeout=20000;
					using(var reply=request.GetResponse())
					using(var src=reply.GetResponseStream()) CopyBounded(src,zip,size);
					zip.Position=0;
					using(var hash=System.Security.Cryptography.SHA256.Create()) {
						string digest=BitConverter.ToString(hash.ComputeHash(zip)).Replace("-","");
						if(!digest.Equals(expected,StringComparison.OrdinalIgnoreCase))
							throw new InvalidDataException(T("Контрольная сумма архива не совпала.", "The update checksum did not match."));
					}
					zip.Position=0;
					using(var archive=new ZipArchive(zip,ZipArchiveMode.Read)) {
						if (archive.Entries.Count!=files.Length)
							throw new InvalidDataException(T("Неверный состав обновления.", "Unexpected files in the update."));
						foreach (var file in files) file.Extract(archive,publishedUtc);
					}
				}
				using(var guard=LockGame(false)) {
					// Complete recovery from an interrupted game before replacing
					// the baseline. Do not mix the old session script with a new one.
					ScmPatch.Restore(game);
					try {
						foreach (var file in files) file.Install();
					} catch (Exception problem) {
						Exception failed=null;
						for (int i=files.Length-1;i>=0;i--) {
							try { files[i].Rollback(); }
							catch (Exception restoreError) { failed=restoreError; }
						}
						if (failed!=null)
							throw new IOException(T("Не удалось вернуть все файлы. Резервные копии в ", "Could not restore all files. Backups are in ")+stage,
								new AggregateException(problem,failed));
						throw;
					}
					foreach (var file in files) file.Commit();
				}
			} finally {
				foreach (var file in files) DiscardUpdateFile(file.Pending);
				try { Directory.Delete(stage); }
				catch(IOException) { }
				catch(UnauthorizedAccessException) { }
			}
		}

		async void PromptAndUpdate(string tag,Uri uri,string digest,long size,DateTime publishedUtc)
		{
			bool ru=RussianUI;
			string cap=ru ? "Обновление ZAMP" : "ZAMP update";
			string msg=ru ? "Вышла версия "+tag+". Обновить клиент и перезапустить лаунчер?" :
				"A new version ("+tag+") is available. Update and restart the launcher?";
			if(MessageBox.Show(this,msg,cap,MessageBoxButtons.YesNo,MessageBoxIcon.Information)!=DialogResult.Yes) return;
			status.Text=ru ? "Загрузка "+tag+"..." : "Downloading "+tag+"...";
			updating=true;
			Enabled=false;
			string self=Application.ExecutablePath;
			try {
				await Task.Run(()=>InstallUpdate(uri,digest,size,self,publishedUtc));
				Process.Start(new ProcessStartInfo(self){WorkingDirectory=game,UseShellExecute=false});
				updating=false;
				Application.Exit();
			} catch(Exception e) {
				updating=false;
				if(IsDisposed) return;
				Enabled=true;
				status.Text=ru ? "Не удалось обновить клиент." : "Update failed.";
				MessageBox.Show(this,e.Message,cap,MessageBoxButtons.OK,MessageBoxIcon.Warning);
			}
		}

		readonly System.Windows.Forms.Timer sessionWatch=new System.Windows.Forms.Timer{ Interval=900 };
		bool sessionActive, updating;

		static bool Locked(string path)
		{
			if(!File.Exists(path)) return false;
			try { using(File.Open(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite)) return false; }
			catch(IOException e) { int code=e.HResult & 0xFFFF; return code==32 || code==33; }
			catch(UnauthorizedAccessException) { return false; }
		}

		void SetAvailability()
		{
			bool enabled=!joining && !sessionActive;
			nick.Enabled=address.Enabled=list.Enabled=play.Enabled=add.Enabled=gpu.Enabled=enabled;
			del.Enabled=enabled && list.SelectedIndex>=0;
			play.Text=enabled ? T("Играть", "Play") : T("В игре", "In game");
		}

		void CheckSession()
		{
			if(joining || updating || IsDisposed) return;
			bool active=Locked(Path.Combine(game,@"data\script\main.scm.zamp-lock")) ||
				Locked(Path.Combine(game,@"data\script\main.scm.zamp-relaunch"));
			if (active==sessionActive) return;
			sessionActive=active;
			SetAvailability();
			status.Text=active ? T("Игра уже запущена из этой папки.", "The game is already running from this folder.") : T("Сеанс завершён.", "Session ended.");
			if(!active) RefreshAll();
		}

		// Only on machines with two GPUs; the items are GpuPreference 0, 1, 2.
		void AddGpuChoice()
		{
			string saving, fast;
			if (!GpuSelect.Adapters(out saving, out fast)) return;
			Caption(T("Видеокарта", "Graphics card"),18,420,96);
			gpu.SetBounds(115,415,ActionLeft - Gap - 115,28);
			gpu.DropDownStyle = ComboBoxStyle.DropDownList;
			gpu.FlatStyle = FlatStyle.Flat;
			gpu.BackColor = Color.FromArgb(52,50,47);
			gpu.ForeColor = Ink;
			gpu.ItemHeight = 21;
			gpu.DrawMode = DrawMode.OwnerDrawFixed;
			gpu.DrawItem += delegate(object sender,DrawItemEventArgs e) {
				if(e.Index<0) return;
				using(var brush=new SolidBrush((e.State & DrawItemState.Selected)!=0 ? Color.FromArgb(85,68,55) : gpu.BackColor))
					e.Graphics.FillRectangle(brush,e.Bounds);
				Cell(e.Graphics,gpu.Items[e.Index].ToString(),gpu.Font,Ink,e.Bounds.X+4,e.Bounds.Y,e.Bounds.Width-6,e.Bounds.Height);
			};
			gpu.Items.Add(T("По выбору Windows", "Let Windows choose"));
			gpu.Items.Add(saving + T(" (энергосбережение)", " (power saving)"));
			gpu.Items.Add(fast + T(" (дискретная)", " (dedicated)"));
			gpu.DropDownWidth=550;
			int pref = GpuSelect.Get(Path.Combine(game, "zombie_andreas.exe"));
			gpu.SelectedIndex = pref < 0 ? 0 : pref;
			gpu.SelectedIndexChanged += delegate { gpuChanged = true; };
			Controls.Add(gpu);
		}

		static string FindGame()
		{
			return AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
		}

		void LoadFavs()
		{
			if (!File.Exists(favPath)) { favs.Add(new Fav { Address="127.0.0.1:7777" }); return; }
			try
			{
				var saved = new JavaScriptSerializer().Deserialize<List<Fav>>(File.ReadAllText(favPath, Encoding.UTF8));
				var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
				if (saved != null) foreach (var f in saved) {
					string addr;
					if (f!=null && Normalize(f.Address,out addr) && seen.Add(addr)) favs.Add(new Fav{ Address = addr });
				}
			}
			catch (Exception) { status.Text = T("Не удалось прочитать favorites.json", "Could not read favorites.json."); }
		}

		void SaveFavs()
		{
			try {
				string tmp = favPath+"."+Guid.NewGuid().ToString("N")+".tmp";
				File.WriteAllText(tmp, new JavaScriptSerializer().Serialize(favs), Encoding.UTF8);
				if (File.Exists(favPath)) File.Replace(tmp,favPath,null);
				else File.Move(tmp,favPath);
			}
			catch (IOException) { status.Text=T("Не удалось записать избранное.", "Could not save your favorites."); }
			catch (UnauthorizedAccessException) { status.Text=T("Нет прав на запись favorites.json", "No permission to write favorites.json."); }
		}

		void ShowFavs(int selected)
		{
			list.BeginUpdate();
			list.Items.Clear();
			foreach (var f in favs) list.Items.Add(f);
			if (favs.Count > 0) list.SelectedIndex=Math.Min(selected,favs.Count-1);
			list.EndUpdate();
			UpdateCount();
		}

		void UpdateCount()
		{
			int active=0, pending=0;
			foreach (var f in favs) {
				if(f.Pending) pending++;
				else if (f.Response!=null && f.Response.Protocol==PROTOCOL) active++;
			}
			count.Text = favs.Count==0 ? T("Укажите адрес сервера", "Enter a server address") : pending>0 ?
				T("Проверяем серверы    ", "Checking servers    ") + (favs.Count-pending) + " / " + favs.Count :
				T("Доступно    ", "Online    ") + active + T(" из ", " of ") + favs.Count;
			del.Enabled=!joining && !sessionActive && list.SelectedIndex>=0;
		}

		void Pick()
		{
			var f = list.SelectedItem as Fav;
			if (f!=null) address.Text = f.Address;
			del.Enabled=!joining && !sessionActive && f!=null;
		}

		async void AddFav()
		{
			string addr;
			if (!Normalize(address.Text, out addr)) { BadAddress(); return; }
			for (int i=0; i<favs.Count; i++) {
				if (string.Equals(favs[i].Address, addr, StringComparison.OrdinalIgnoreCase)) {
					list.SelectedIndex=i;
					Pick();
					status.Text=T("Адрес уже есть в избранном.", "This server is already in your favorites.");
					return;
				}
			}
			var added=new Fav { Address=addr };
			favs.Add(added);
			SaveFavs();
			ShowFavs(favs.Count-1);
			await RefreshOne(added,generation);
		}

		void DelFav()
		{
			int i=list.SelectedIndex;
			if (i<0 || i>=favs.Count || joining) return;
			favs.RemoveAt(i);
			SaveFavs();
			ShowFavs(i);
		}

		void BadAddress()
		{
			status.Text=T("Введите адрес в формате 127.0.0.1:7777 или server.example.com", "Enter an address like 127.0.0.1:7777 or server.example.com.");
			address.Focus();
		}

		readonly SemaphoreSlim slots = new SemaphoreSlim(6);
		int generation;
		bool joining, polling;

		static Info Probe(string addr)
		{
			Info info;
			string err;
			return Query(addr, out info, out err) ? info : null;
		}

		async Task RefreshOne(Fav f, int batch)
		{
			await slots.WaitAsync();
			try
			{
				if (batch != generation || IsDisposed || !favs.Contains(f)) return;
				Info info = await Task.Run(() => Probe(f.Address));
				if (batch != generation || IsDisposed || !favs.Contains(f)) return;
				f.Response=info;
				f.Pending=false;
				list.Invalidate();
				UpdateCount();
			}
			finally { slots.Release(); }
		}

		async void RefreshAll()
		{
			if (polling) return;
			polling=true;
			refresh.Text=T("Проверка…", "Checking…");
			int batch = ++generation;
			var tasks = new List<Task>();
			foreach (var f in favs) {
				f.Pending=true;
				f.Response=null;
				tasks.Add(RefreshOne(f, batch));
			}
			UpdateCount();
			list.Invalidate();
			try { await Task.WhenAll(tasks); }
			finally { polling=false; if (!IsDisposed) refresh.Text=T("Обновить", "Refresh"); }
		}

		async void Play()
		{
			if (joining || sessionActive || updating) return;
			if (!ValidNick(nick.Text))
			{
				status.Text = T("Ник от 1 до 24 символов. Подойдут латинские буквы, цифры и подчёркивание.", "Enter a nickname using 1 to 24 letters (A-Z), numbers or underscores.");
				nick.Focus();
				return;
			}
			if (!File.Exists(Path.Combine(game, "zombie_andreas.exe")))
			{
				MessageBox.Show(T("Не найден zombie_andreas.exe. Поместите zamp.exe и zamp.dll в корень папки с игрой.", "Could not find zombie_andreas.exe. Put zamp.exe and zamp.dll in the main game folder."));
				return;
			}
			string addr;
			if (!Normalize(address.Text, out addr)) { BadAddress(); return; }
			joining = true;
			SetAvailability();
			play.Text=T("Проверка…", "Checking…");
			status.Text = T("Подключение к ", "Connecting to ") + addr;
			try
			{
				var info = await System.Threading.Tasks.Task.Run(() => Probe(addr));
				if (IsDisposed) return;
				if (info == null) { status.Text = T("Нет ответа от ", "No response from ") + addr; return; }
				if (info.Protocol!=PROTOCOL) { status.Text=T("Сервер другой версии. Нужен ZAMP 1.1.", "Incompatible server. A ZAMP 1.1 server is required."); return; }
				if (gpuChanged) GpuSelect.Set(Path.Combine(game, "zombie_andreas.exe"), gpu.SelectedIndex);
				status.Text = info.Name + "  " + info.Mode + " / " + info.Map;
				// The helper survives closing the server browser. It restores main.scm
				// on every normal exit and game crash.
				var psi = new ProcessStartInfo(Application.ExecutablePath, "--join \""+addr+"\" "+nick.Text);
				psi.WorkingDirectory=game;
				psi.UseShellExecute=false;
				using (var child=Process.Start(psi)) {
					play.Text=T("В игре", "In game");
					await Task.Run(() => child.WaitForExit());
					if (!IsDisposed) {
						play.Text=T("Играть", "Play");
						status.Text=child.ExitCode==0 ? T("Сеанс завершён.", "Session ended.") : T("Не удалось запустить игру.", "Could not start the game.");
						RefreshAll();
					}
				}
			}
			catch (Exception ex)
			{
				MessageBox.Show(ex.Message);
			}
			finally {
				joining = false;
				if (!IsDisposed) {
					CheckSession();
					SetAvailability();
					UpdateCount();
				}
			}
		}

		void Apply(Info info)
		{
			string profile, united, stories, lcvc;
			string which = null;
			switch ((info.Map ?? "").ToLowerInvariant())
			{
				case "sa": profile = "Default"; united = "0"; stories = "0"; lcvc = "0"; break;
				case "iii": profile = "United"; united = "1"; stories = "0"; lcvc = "0"; which = "iii"; break;
				case "vc": profile = "United"; united = "1"; stories = "0"; lcvc = "1"; which = "vc"; break;
				case "lcs": profile = "Stories"; united = "1"; stories = "1"; lcvc = "0"; which = "lcs"; break;
				case "vcs": profile = "Stories"; united = "1"; stories = "1"; lcvc = "1"; which = "vcs"; break;
				default: throw new Exception(T("Неизвестная карта сервера: ", "Unknown server map: ") + info.Map);
			}
			if (info.Protocol!=PROTOCOL) throw new Exception(T("Сервер другой версии. Нужен ZAMP 1.1.", "Incompatible server. A ZAMP 1.1 server is required."));
			ScmPatch.Apply(game, info.Map, info.ModeId, info.Param);
			MapSwitch.Apply(game, MapSwitch.Index(info.Map));
			string cfg = Path.Combine(game, "config.ini");
			SetIniBatch(cfg, "LAUNCHER", new[] {
				new KeyValuePair<string, string>("UNITED_MAP", united),
				new KeyValuePair<string, string>("STORIES_MAP", stories),
				new KeyValuePair<string, string>("LCVC_MAP_NUM", lcvc),
				new KeyValuePair<string, string>("RESTART_GAME", "0"),
				new KeyValuePair<string, string>("RESTART_INTO_GAMEMODE_IF_CRASHED", "0"),
				new KeyValuePair<string, string>("RESTART_GAM2", "0"),
				new KeyValuePair<string, string>("RESTART_CLASSIC", "0"),
				new KeyValuePair<string, string>("CLASSIC_CARMA", "0"),
				new KeyValuePair<string, string>("CLASSIC_ERA", "0"),
			});
			SetIni(cfg, "EXTRA", "SAVES_AUTOLOAD", "0");
			string ml = Path.Combine(game, "modloader", "modloader.ini");
			SetIni(ml, "Folder.Config", "Profile", profile);
			SetPriorities(ml, profile, which);
			string saves = "saves";
			if (which == "iii") saves = "saves\\saves2";
			else if (which == "vc") saves = "saves\\saves2b";
			else if (which == "lcs") saves = "saves\\saves3";
			else if (which == "vcs") saves = "saves\\saves3b";
			SetIni(Path.Combine(game, "scripts", "III.VC.SA.SaveLoader.ini"), "MAIN", "CustomUserFilesDirectoryInGameDir", saves);
			WriteSettings(info.ModeId);
		}

		void WriteSettings(int modeId)
		{
			string path = Path.Combine(game, "saves", "ZAMS.set");
			string settings = Path.Combine(game,"saves","ZACM.set");
			Directory.CreateDirectory(Path.GetDirectoryName(path));
			if (File.Exists(settings)) File.Copy(settings,path,true);
			else File.WriteAllText(path,"[SCR]\r\n");
			SetIni(path, "ZAMP", "NICK", nick.Text.Substring(0, Math.Min(15, nick.Text.Length)));
			int story = 0, surv = 0, war = 0, hold = 0, versus = 0, mut = 0, crazy = 0;
			if (modeId == 0) war = 1;
			else if (modeId == 1 || modeId == 2) surv = 1;
			else if (modeId == 3) hold = 1;
			else if (modeId == 4) versus = 1;
			else if (modeId == 5) crazy = 1;
			else if (modeId == 6 || modeId == 9) mut = 1;
			else surv = 1;
			// Reset stale single-player redirect, restart, carmageddon, and tutorial
			// flags in one write (main.scm checks them before the mode number at
			// +0x42B98, +0x43276, +0x43452, +0x43601, +0x438E2, +0x43A57).
			// Never touch DB_EB or CH_EB (ctrl_md anti-tamper trap).
			SetIniBatch(path, "SCR", new[] {
				// Ignore launch overrides left by old clients in the offline save.
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT", "-1"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_RESTART_WHOLE_GAME", "0"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_SPEED_UP_GAME", "0"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_TIMER", "0"),
				new KeyValuePair<string, string>("HOLD_MAP_FLAG", "0"),
				new KeyValuePair<string, string>("HOLD_EHE_MAP", "0"),
				new KeyValuePair<string, string>("MUTATION_MAP_FLAG", "0"),
				new KeyValuePair<string, string>("MUTATION_EHE_MAP", "0"),
				new KeyValuePair<string, string>("CARMAGEDDON_START", "0"),
				new KeyValuePair<string, string>("CARMAGEDDON_MODE", "-1"),
				new KeyValuePair<string, string>("CARMAGEDDON_SPECTATE", "-1"),
				new KeyValuePair<string, string>("CARMAGEDDON_TOURNAMENT", "0"),
				new KeyValuePair<string, string>("CARMAGEDDON_CARRER_FLAG", "0"),
				new KeyValuePair<string, string>("COMMUN_MISS_FLAG", "0"),
				new KeyValuePair<string, string>("COMMUN_MISS_MAP", "0"),
				new KeyValuePair<string, string>("DEV_RESTART_MCS_FLAG", "0"),
				new KeyValuePair<string, string>("DEV_RESTART_MIKE_SHIZA_FLAG", "0"),
				new KeyValuePair<string, string>("DEV_RESTART_CARL_STORY", "0"),
				// Skip blocking hybrid-controls and first-time mode tutorial prompts
				new KeyValuePair<string, string>("HYBRID_ASKED", "1"),
				new KeyValuePair<string, string>("USHER_TUT_ASKED", "-1"),
				new KeyValuePair<string, string>("WAR_TUTORIAL", "1"),
				new KeyValuePair<string, string>("SURV_TUTORIAL", "1"),
				new KeyValuePair<string, string>("SURV2_TUTORIAL", "1"),
				new KeyValuePair<string, string>("HOLD_TUTORIAL", "1"),
				new KeyValuePair<string, string>("VERSUS_TUTORIAL", "1"),
				new KeyValuePair<string, string>("CRAZY_TUTORIAL", "1"),
				new KeyValuePair<string, string>("MUT_TUTORIAL", "1"),
				new KeyValuePair<string, string>("ESCAPE_GAMEMODE_WARNING", "5"),
				new KeyValuePair<string, string>("GAMEMODE_STORY_ON", story.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_SURV_ON", surv.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_WAR_ON", war.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_HOLD_ON", hold.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_VERSUS_ON", versus.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_MUT_ON", mut.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_CRAZY_ON", crazy.ToString()),
			});
		}

		// Keep the original encoding of ZA configuration and save files.
		// Their values and comments can be either UTF-8 or Windows-1251.
		static List<string> LoadIni(string path, out Encoding encoding)
		{
			encoding = new UTF8Encoding(false, true);
			if (!File.Exists(path)) return new List<string>();
			for (;;)
			{
				try {
					using (var reader = new StreamReader(path, encoding, true)) {
						var lines = new List<string>();
						string line;
						while ((line = reader.ReadLine()) != null) lines.Add(line);
						encoding = reader.CurrentEncoding;
						return lines;
					}
				} catch (DecoderFallbackException) {
					if (encoding.CodePage != 65001) throw;
					encoding = Encoding.GetEncoding(1251);
				}
			}
		}

		static void SetPriorities(string path, string profile, string which)
		{
			string[] names = {
				"modloader united iii files",
				"modloader united vc files",
				"modloader united lcs files",
				"modloader united vcs files"
			};
			string section = "[Profiles." + profile + ".Priority]";
			Encoding encoding;
			var lines = LoadIni(path, out encoding);
			bool inside = false;
			for (int i = 0; i < lines.Count; i++)
			{
				string t = lines[i].Trim();
				if (t.StartsWith("["))
				{
					inside = string.Equals(t, section, StringComparison.OrdinalIgnoreCase);
					continue;
				}
				if (!inside) continue;
				foreach (string name in names)
				{
					int eq = t.IndexOf('=');
					if (eq < 0) continue;
					if (!t.Substring(0, eq).Trim().Equals(name, StringComparison.OrdinalIgnoreCase)) continue;
					string on = "0";
					if (which == "iii" && name.Contains(" iii ")) on = "90";
					if (which == "vc" && name.Contains(" vc ")) on = "90";
					if (which == "lcs" && name.Contains(" lcs ")) on = "90";
					if (which == "vcs" && name.Contains(" vcs ")) on = "90";
					lines[i] = name + " = " + on;
				}
			}
			File.WriteAllLines(path, lines.ToArray(), encoding);
		}

		static void SetIni(string path, string section, string key, string value)
		{
			SetIniBatch(path, section, new[] { new KeyValuePair<string, string>(key, value) });
		}

		static void SetIniBatch(string path, string section, KeyValuePair<string, string>[] pairs)
		{
			Encoding encoding;
			var lines = LoadIni(path, out encoding);
			string header = "[" + section + "]";
			int sec = -1;
			for (int i = 0; i < lines.Count; i++)
				if (StripComment(lines[i]).Equals(header, StringComparison.OrdinalIgnoreCase)) { sec = i; break; }
			if (sec < 0)
			{
				if (lines.Count > 0 && lines[lines.Count - 1].Length > 0) lines.Add("");
				lines.Add(header);
				foreach (var kv in pairs) lines.Add(kv.Key + "=" + kv.Value);
				File.WriteAllLines(path, lines.ToArray(), encoding);
				return;
			}
			int end = lines.Count;
			for (int i = sec + 1; i < lines.Count; i++)
				if (lines[i].Trim().StartsWith("[")) { end = i; break; }
			var done = new bool[pairs.Length];
			for (int i = sec + 1; i < end; i++)
			{
				int eq = lines[i].IndexOf('=');
				if (eq < 0) continue;
				string k = lines[i].Substring(0, eq).Trim();
				for (int j = 0; j < pairs.Length; j++)
				{
					if (!done[j] && k.Equals(pairs[j].Key, StringComparison.OrdinalIgnoreCase))
					{
						lines[i] = pairs[j].Key + "=" + pairs[j].Value;
						done[j] = true;
						break;
					}
				}
			}
			int insertAt = end;
			while (insertAt > sec + 1 && string.IsNullOrEmpty(lines[insertAt - 1].Trim())) insertAt--;
			for (int j = 0; j < pairs.Length; j++)
				if (!done[j]) lines.Insert(insertAt++, pairs[j].Key + "=" + pairs[j].Value);
			File.WriteAllLines(path, lines.ToArray(), encoding);
		}

		// "[MAIN] // all parameters are optional" is still the [MAIN] header
		static string StripComment(string line)
		{
			string t = line;
			int c = t.IndexOf("//", StringComparison.Ordinal);
			if (c >= 0) t = t.Substring(0, c);
			c = t.IndexOf(';');
			if (c >= 0) t = t.Substring(0, c);
			return t.Trim();
		}

		void EnableWindowed()
		{
			SetIni(Path.Combine(game, "config.ini"), "LAUNCHER", "WINDOWED_ON", "1");
			string asi = Path.Combine(game, "III.VC.SA.WindowedMode.asi");
			string off = asi + "1";
			if (File.Exists(off) && !File.Exists(asi)) File.Move(off, asi);
			string[] widescreen = {
				Path.Combine(game, "scripts", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za10", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za11", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za20", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za21", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za30", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za40", "ZA.WidescreenFix.ini"),
				Path.Combine(game, "za", "za41", "ZA.WidescreenFix.ini")
			};
			foreach (string ini in widescreen)
				if (File.Exists(ini)) SetIni(ini, "MAIN", "AllowAltTabbingWithoutPausing", "0");
		}

		void CopyClient()
		{
			string dll = Path.Combine(root, "zamp.dll");
			if (!File.Exists(dll))
				throw new Exception(T("Не найден zamp.dll рядом с zamp.exe.", "Could not find zamp.dll next to zamp.exe."));
			string dst = Path.Combine(game, "moonloader");
			Directory.CreateDirectory(dst);
			// Keep backups of legacy loose scripts outside the MoonLoader search pattern.
			string oldMain = Path.Combine(dst, "zamp.lua");
			if (File.Exists(oldMain)) File.Move(oldMain,oldMain+".backup-"+DateTime.UtcNow.Ticks);
			string sub = Path.Combine(dst, "zamp");
			if (Directory.Exists(sub))
			{
				foreach (string file in Directory.GetFiles(sub, "*.lua"))
				{
					File.Move(file,file+".backup-"+DateTime.UtcNow.Ticks);
				}
			}
			File.WriteAllBytes(Path.Combine(dst, "zamp.luac"), BootStub.Luac);
		}

		string SessionEnv(string addr, Info info)
		{
			string host; int port;
			Split(addr, out host, out port);
			string nickSafe = LuaSafe(nick.Text).Replace("|", "");
			if (nickSafe.Length == 0) throw new Exception(T("Укажите ник", "Enter a nickname."));
			if (nickSafe.Length > 24) nickSafe = nickSafe.Substring(0, 24);
			return LuaSafe(host).Replace("|", "") + "|" + port + "|" + nickSafe + "|" +
				LuaSafe(info.Mode).Replace("|", "") + "|" + LuaSafe(info.Map).Replace("|", "") + "|" +
				info.ModeId + "|" + info.Param;
		}

		static string LuaSafe(string s)
		{
			return (s ?? "").Trim().Replace("\\", "").Replace("\"", "").Replace("\r", "").Replace("\n", "");
		}

		// The client compares mode, map and numeric ID with the server's and restarts
		// the game through --relaunch when they differ.
		void WriteSession(string addr, Info info)
		{
			string host; int port;
			Split(addr, out host, out port);
			string nickSafe = LuaSafe(nick.Text);
			if (nickSafe.Length == 0) throw new Exception(T("Укажите ник", "Enter a nickname."));
			if (nickSafe.Length > 24) nickSafe = nickSafe.Substring(0, 24);
			string body = "return { host = \"" + LuaSafe(host) + "\", port = " + port + ", nick = \"" + nickSafe +
				"\", mode = \"" + LuaSafe(info.Mode) + "\", map = \"" + LuaSafe(info.Map) + "\", auto = " + info.ModeId +
				", param = " + info.Param + " }\n";
			string dir = Path.Combine(game, "moonloader", "zamp");
			Directory.CreateDirectory(dir);
			File.WriteAllText(Path.Combine(dir, "session.lua"), body, new UTF8Encoding(false));
		}

		static void Split(string addr, out string host, out int port)
		{
			port = 7777;
			host = (addr ?? "").Trim();
			int c = host.LastIndexOf(':');
			if (c > 0)
			{
				int p;
				if (int.TryParse(host.Substring(c + 1), out p) && p > 0 && p <= 65535) { port = p; host = host.Substring(0, c); }
			}
			if (host.Equals("localhost",StringComparison.OrdinalIgnoreCase)) host="127.0.0.1";
		}

		static bool Normalize(string value, out string address)
		{
			address=null;
			if (string.IsNullOrWhiteSpace(value)) return false;
			string host; int port;
			string addr=value.Trim();
			if (!System.Text.RegularExpressions.Regex.IsMatch(addr, @"^[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?\z")) return false;
			Split(addr, out host, out port);
			if (host.Contains(":") || host.StartsWith(".") || host.Contains("..") || host.StartsWith("-")) return false;
			address=host+":"+port;
			return true;
		}

		static bool Query(string addr, out Info info, out string err)
		{
			info = null;
			err = null;
			string host; int port;
			Split(addr, out host, out port);
			if (!System.Text.RegularExpressions.Regex.IsMatch(host, @"^[A-Za-z0-9.-]{1,253}\z"))
			{ err = T("Некорректный адрес", "Invalid address"); return false; }

			try
			{
				using (var udp = new UdpClient())
				{
					udp.Client.ReceiveTimeout = 1200;
					IPAddress ip;
					if (!IPAddress.TryParse(host, out ip))
					{
						var entry = Dns.GetHostEntry(host);
						ip = null;
						foreach (var a in entry.AddressList)
							if (a.AddressFamily == AddressFamily.InterNetwork) { ip = a; break; }
						if (ip == null) { err = T("нет IPv4", "no IPv4 address"); return false; }
					}
					byte[] pkt = new byte[12];
					pkt[0] = 0x5A; pkt[1] = 0x41; pkt[2] = 1; pkt[3] = 16; pkt[4] = 1;
					udp.Connect(ip, port);
					var watch=Stopwatch.StartNew();
					udp.Send(pkt, pkt.Length);
					IPEndPoint remote = new IPEndPoint(IPAddress.Any, 0);
					byte[] buf = udp.Receive(ref remote);
					long ms=watch.ElapsedMilliseconds;
					if (!ParseInfo(buf, out info, out err)) return false;
					info.Ping=ms;
					return true;
				}
			}
			catch (Exception ex) { err = ex.Message; return false; }
		}

		static bool ParseInfo(byte[] buf, out Info info, out string err)
		{
			info = null;
			err = T("короткий ответ", "incomplete response");
			if (buf == null || buf.Length < 14 || buf[0] != 0x5A || buf[1] != 0x41 || buf[3] != 17) return false;
			int i = 12;
			string name, mode, map;
			if (!ReadStr(buf, ref i, out name)) return false;
			if (!ReadStr(buf, ref i, out mode)) return false;
			if (!ReadStr(buf, ref i, out map)) return false;
			if (i + 4 > buf.Length) return false;
			if (!System.Text.RegularExpressions.Regex.IsMatch(mode, @"^[a-zA-Z0-9_-]{1,48}\z")) return false;
			int players = buf[i] | (buf[i + 1] << 8);
			int max = buf[i + 2] | (buf[i + 3] << 8);
			int modeId = (i + 5 <= buf.Length) ? buf[i + 4] : 1;
			int param = (i + 6 <= buf.Length) ? (sbyte)buf[i + 5] : (modeId == 0 || modeId == 1 ? -1 : 0);
			info = new Info { Name = name, Mode = mode, Map = map, Players = players, Max = max, ModeId = modeId, Param = param, Protocol = (i+8<=buf.Length ? buf[i+6] | buf[i+7]<<8 : 0) };
			err = null;
			return true;
		}

		static bool ReadStr(byte[] buf, ref int i, out string s)
		{
			s = "";
			if (i >= buf.Length) return false;
			int n = buf[i++];
			if (i + n > buf.Length) return false;
			s = Encoding.UTF8.GetString(buf, i, n);
			i += n;
			return true;
		}

		// Serialize preparation and recovery per installation. Two lab copies
		// have independent files and locks.
		FileStream LockGame(bool restarting)
		{
			string path=Path.Combine(game,@"data\script\main.scm.zamp-lock");
			var watch=Stopwatch.StartNew();
			while (true)
			{
				try { return File.Open(path,FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None); }
				catch (IOException e)
				{
					int code=e.HResult & 0xFFFF;
					if (code!=32 && code!=33) throw;
					// Waiting for the game PID alone leaves a race with the previous
					// launcher's cleanup. It releases this lock after restoring the script.
					if (!restarting || watch.ElapsedMilliseconds>=15000)
						throw new Exception(T("Игра из этой папки уже запущена или завершается.", "The game is running or still closing in this folder."));
					Thread.Sleep(100);
				}
			}
		}

		int RunSession(string addr,string name,Info info,bool start,FileStream handover=null)
		{
			using (var guard=LockGame(handover!=null))
			{
				// The session lock now protects the installation. Keeping both
				// handles through WaitForExit blocks the next mode switch.
				if(handover!=null) handover.Dispose();
				if(!ValidNick(name)) throw new Exception(T("Укажите ник", "Enter a nickname."));
				foreach (var p in Process.GetProcessesByName("zombie_andreas"))
					using (p)
						if (string.Equals(p.MainModule.FileName,Path.Combine(game,"zombie_andreas.exe"),StringComparison.OrdinalIgnoreCase))
							throw new Exception(T("Игра из этой папки уже запущена.", "The game is already running from this folder."));
				nick.Text=name;
				bool prepared=false;
				try {
					Apply(info);
					CopyClient();
					EnableWindowed();
					if (!start) {
						// Legacy developers start GTA separately. Only this path needs a
						// file. Bound its lifetime to this particular prepared game.
						WriteSession(addr,info);
						long stamp=File.GetLastWriteTimeUtc(SessionFile()).Ticks;
						var watcher=new ProcessStartInfo(Application.ExecutablePath,"--watch-prepared "+stamp);
						watcher.UseShellExecute=false;
						watcher.CreateNoWindow=true;
						using (Process.Start(watcher)) { }
						prepared=true;
						return 0;
					}
					var psi=new ProcessStartInfo(Path.Combine(game,"zombie_andreas.exe"));
					psi.WorkingDirectory=game;
					psi.UseShellExecute=false;
					psi.EnvironmentVariables["ZAMP_SESSION"]=SessionEnv(addr,info);
					using (var proc=Process.Start(psi)) proc.WaitForExit();
					return 0;
				}
				finally {
					if(!prepared) {
						ScmPatch.Restore(game);
						if(!start && File.Exists(SessionFile()) && SessionNick()==name) File.Delete(SessionFile());
					}
				}
			}
		}

		public int Prepare(string addr,string name,bool start)
		{
			try {
				Info info;
				string error;
				if(!Query(addr,out info,out error)) throw new Exception(T("Сервер не ответил. ", "No response from the server. ")+error);
				return RunSession(addr,name,info,start);
			}
			catch(Exception ex) {
				if(start) MessageBox.Show(ex.Message,Text);
				Console.Error.WriteLine(ex.Message);
				return 1;
			}
		}

		string SessionFile() { return Path.Combine(game,@"moonloader\zamp\session.lua"); }

		int WatchPrepared(long stamp)
		{
			try
			{
				using (var guard=LockGame(true))
				{
					string file=SessionFile();
					if (!File.Exists(file) || File.GetLastWriteTimeUtc(file).Ticks!=stamp) return 0;
					var watch=Stopwatch.StartNew();
					try
					{
						while(watch.ElapsedMilliseconds<90000) {
							foreach(var p in Process.GetProcessesByName("zombie_andreas"))
							using(p) {
								try {
									if (!string.Equals(p.MainModule.FileName,Path.Combine(game,"zombie_andreas.exe"),StringComparison.OrdinalIgnoreCase)) continue;
								} catch (InvalidOperationException) { continue; }
								p.WaitForExit();
								return 0;
							}
							Thread.Sleep(250);
						}
						return 0;
					}
					finally
					{
						ScmPatch.Restore(game);
						if (File.GetLastWriteTimeUtc(file).Ticks==stamp) File.Delete(file);
					}
				}
			}
			catch (Exception e) { Console.Error.WriteLine(e.Message); return 1; }
		}

		string SessionNick()
		{
			string path = Path.Combine(game, "moonloader", "zamp", "session.lua");
			if (!File.Exists(path)) return "";
			var m = System.Text.RegularExpressions.Regex.Match(File.ReadAllText(path, Encoding.UTF8), "nick = \"([^\"]*)\"");
			return m.Success && m.Groups[1].Value.Length > 0 ? m.Groups[1].Value : "";
		}

		// zamp.exe --relaunch pid host:port : started by the client when the
		// server runs another mode. Waits for that game to close, sets the game
		// up for the server's mode and starts it again with the same nick.
		public int Relaunch(int pid, string addr, string name)
		{
			try {
				using(var handover=File.Open(Path.Combine(game,@"data\script\main.scm.zamp-relaunch"),FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None))
					return SwitchMode(pid,addr,name,handover);
			} catch(IOException e) {
				MessageBox.Show(e.Message,Text);
				return 1;
			}
		}

		int SwitchMode(int pid, string addr, string name, FileStream handover)
		{
			if (!ValidNick(name)) name = SessionNick();
			try
			{
				using (var p = Process.GetProcessById(pid))
				{
					if (!p.WaitForExit(60000))
					{
						MessageBox.Show(T("Игра не закрылась за минуту, перезапустите её через лаунчер.", "The game did not close within a minute. Restart it from the launcher."), Text);
						return 1;
					}
				}
			}
			catch (ArgumentException) { }
			string err = null;
			for (int i = 0; i < 10; i++)
			{
				Info info;
				if (Query(addr, out info, out err))
				{
					try
					{
						return RunSession(addr,name,info,true,handover);
					}
					catch (Exception ex)
					{
						MessageBox.Show(T("Не удалось перенастроить игру: ", "Could not configure the game: ") + ex.Message, Text);
						return 1;
					}
				}
				System.Threading.Thread.Sleep(1000);
			}
			MessageBox.Show(T("Сервер не ответил: ", "No response from the server: ") + err, Text);
			return 1;
		}

		[STAThread]
		static int Main(string[] args)
		{
			if (args.Length >= 3 && (args[0] == "--prepare" || args[0]=="--join"))
				return new Launcher(false).Prepare(args[1],args[2],args[0]=="--join");
			long stamp;
			if (args.Length==2 && args[0]=="--watch-prepared" && long.TryParse(args[1],out stamp))
				return new Launcher(false).WatchPrepared(stamp);
			int pid;
			if (args.Length >= 3 && args[0] == "--relaunch" && int.TryParse(args[1], out pid))
				return new Launcher(false).Relaunch(pid, args[2], args.Length >= 4 ? args[3] : null);
			Application.EnableVisualStyles();
			Application.Run(new Launcher());
			return 0;
		}
	}
}
