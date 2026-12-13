using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Web.Script.Serialization;

namespace Zamp
{
	public class Fav
	{
		public string Address;
		public string Label;
	}

	public class Info
	{
		public string Name;
		public string Mode;
		public string Map;
		public int Players;
		public int Max;
		public int Autoselect;
		public int Param;
	}

	public class Launcher : Form
	{
		const string CLIENT_VERSION = "v1.0.2";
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

		public Launcher()
		{
			root = AppDomain.CurrentDomain.BaseDirectory;
			game = FindGame();
			favPath = Path.Combine(root, "favorites.json");
			Text = "Zombie Andreas Multiplayer (" + CLIENT_VERSION + ")";
			Width = 560;
			Height = 460;
			FormBorderStyle = FormBorderStyle.FixedDialog;
			MaximizeBox = false;
			StartPosition = FormStartPosition.CenterScreen;

			var nickL = new Label { Left = 12, Top = 14, Width = 40, Text = "Ник" };
			nick.Left = 56; nick.Top = 10; nick.Width = 180; nick.Text = "Survivor";
			var addrL = new Label { Left = 250, Top = 14, Width = 70, Text = "IP:порт" };
			address.Left = 320; address.Top = 10; address.Width = 210; address.Text = "127.0.0.1:7777";

			list.Left = 12; list.Top = 44; list.Width = 518; list.Height = 250;
			list.SelectedIndexChanged += delegate { Pick(); };

			var add = new Button { Left = 12, Top = 304, Width = 120, Text = "В избранное" };
			var del = new Button { Left = 140, Top = 304, Width = 100, Text = "Удалить" };
			var refresh = new Button { Left = 248, Top = 304, Width = 130, Text = "Обновить" };
			var play = new Button { Left = 386, Top = 304, Width = 144, Height = 32, Text = "Играть" };
			add.Click += delegate { AddFav(); };
			del.Click += delegate { DelFav(); };
			refresh.Click += delegate { RefreshAll(); };
			play.Click += delegate { Play(); };

			status.Left = 12; status.Top = 348; status.Width = 520; status.Height = 60;
			status.Text = "Игра: " + game;

			Controls.Add(nickL); Controls.Add(nick);
			Controls.Add(addrL); Controls.Add(address);
			Controls.Add(list); Controls.Add(add); Controls.Add(del); Controls.Add(refresh); Controls.Add(play);
			Controls.Add(status);
			AddGpuChoice();
			LoadFavs();
			ShowFavs();
			Shown += delegate { CheckForUpdatesAsync(); };
		}

		static bool IsRussianUI()
		{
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

		void CheckForUpdatesAsync()
		{
			var t = new Thread(delegate()
			{
				try
				{
					ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | SecurityProtocolType.Tls12;
					using (var wc = new WebClient())
					{
						wc.Headers.Add("User-Agent", "ZAMP-Launcher/" + CLIENT_VERSION);
						wc.Headers.Add("Accept", "application/vnd.github+json");
						string json = wc.DownloadString("https://api.github.com/repos/" + GITHUB_REPO + "/releases/latest");
						var ser = new JavaScriptSerializer();
						var obj = ser.DeserializeObject(json) as Dictionary<string, object>;
						if (obj == null || !obj.ContainsKey("tag_name")) return;
						string tag = Convert.ToString(obj["tag_name"]);
						var remoteV = ParseVer(tag);
						var localV = ParseVer(CLIENT_VERSION);
						if (remoteV == null || localV == null || remoteV <= localV) return;

						string zipUrl = null;
						object assetsObj;
						if (obj.TryGetValue("assets", out assetsObj))
						{
							var assets = assetsObj as object[];
							if (assets != null)
							{
								foreach (var aObj in assets)
								{
									var a = aObj as Dictionary<string, object>;
									if (a == null) continue;
									string nm = a.ContainsKey("name") ? Convert.ToString(a["name"]) : "";
									string url = a.ContainsKey("browser_download_url") ? Convert.ToString(a["browser_download_url"]) : "";
									if (nm.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(url))
									{
										zipUrl = url;
										if (nm.Equals("ZAMP-client.zip", StringComparison.OrdinalIgnoreCase)) break;
									}
								}
							}
						}
						if (string.IsNullOrEmpty(zipUrl)) return;
						if (IsDisposed) return;
						BeginInvoke(new Action(delegate() { PromptAndUpdate(tag, zipUrl); }));
					}
				}
				catch { }
			});
			t.IsBackground = true;
			t.Start();
		}

		void PromptAndUpdate(string newTag, string zipUrl)
		{
			bool ru = IsRussianUI();
			string msg = ru
				? "Доступна новая версия ZAMP: " + newTag + " (установлена " + CLIENT_VERSION + ").\n\nСкачать и обновить файлы клиента автоматически?"
				: "A new ZAMP client version is available: " + newTag + " (installed " + CLIENT_VERSION + ").\n\nDownload and update automatically?";
			string cap = ru ? "Обновление ZAMP" : "ZAMP Update";
			if (MessageBox.Show(this, msg, cap, MessageBoxButtons.YesNo, MessageBoxIcon.Information) != DialogResult.Yes)
				return;

			status.Text = ru ? ("Загрузка обновления " + newTag + "...") : ("Downloading update " + newTag + "...");
			Enabled = false;
			var t = new Thread(delegate()
			{
				try
				{
					ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | SecurityProtocolType.Tls12;
					string tmpZip = Path.Combine(Path.GetTempPath(), "zamp_update.zip");
					string tmpDir = Path.Combine(Path.GetTempPath(), "zamp_update_extract");
					if (File.Exists(tmpZip)) File.Delete(tmpZip);
					if (Directory.Exists(tmpDir)) Directory.Delete(tmpDir, true);
					using (var wc = new WebClient())
					{
						wc.Headers.Add("User-Agent", "ZAMP-Launcher/" + CLIENT_VERSION);
						wc.DownloadFile(zipUrl, tmpZip);
					}
					ZipFile.ExtractToDirectory(tmpZip, tmpDir);

					string newExePending = null;
					string selfExe = Process.GetCurrentProcess().MainModule.FileName;
					foreach (string srcFile in Directory.GetFiles(tmpDir, "*", SearchOption.AllDirectories))
					{
						string rel = srcFile.Substring(tmpDir.Length).TrimStart('\\', '/');
						string dst = Path.Combine(game, rel);
						string dir = Path.GetDirectoryName(dst);
						if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
						if (string.Equals(Path.GetFullPath(dst), Path.GetFullPath(selfExe), StringComparison.OrdinalIgnoreCase))
						{
							newExePending = dst + ".new";
							File.Copy(srcFile, newExePending, true);
						}
						else
						{
							File.Copy(srcFile, dst, true);
						}
					}
					try { File.Delete(tmpZip); } catch { }
					try { Directory.Delete(tmpDir, true); } catch { }

					if (!string.IsNullOrEmpty(newExePending))
					{
						string bat = Path.Combine(Path.GetTempPath(), "zamp_selfupd.cmd");
						string script =
							"@echo off\r\n" +
							"ping 127.0.0.1 -n 2 >nul\r\n" +
							"move /y \"" + newExePending + "\" \"" + selfExe + "\" >nul\r\n" +
							"start \"\" \"" + selfExe + "\"\r\n" +
							"del \"%~f0\"\r\n";
						File.WriteAllText(bat, script, Encoding.Default);
						Process.Start(new ProcessStartInfo
						{
							FileName = "cmd.exe",
							Arguments = "/c \"" + bat + "\"",
							WindowStyle = ProcessWindowStyle.Hidden,
							CreateNoWindow = true,
						});
						BeginInvoke(new Action(delegate() { Application.Exit(); }));
					}
					else
					{
						BeginInvoke(new Action(delegate()
						{
							Enabled = true;
							status.Text = ru ? ("Обновлено до " + newTag) : ("Updated to " + newTag);
							MessageBox.Show(this,
								ru ? ("Клиент обновлён до " + newTag + ".") : ("Client updated to " + newTag + "."),
								cap, MessageBoxButtons.OK, MessageBoxIcon.Information);
						}));
					}
				}
				catch (Exception ex)
				{
					BeginInvoke(new Action(delegate()
					{
						Enabled = true;
						status.Text = ru ? ("Ошибка обновления: " + ex.Message) : ("Update failed: " + ex.Message);
						MessageBox.Show(this,
							(ru ? "Не удалось установить обновление (закройте игру перед обновлением):\n" : "Update failed (close the game before updating):\n") + ex.Message,
							cap, MessageBoxButtons.OK, MessageBoxIcon.Warning);
					}));
				}
			});
			t.IsBackground = true;
			t.Start();
		}

		// Only on machines with two GPUs; the items are GpuPreference 0, 1, 2.
		void AddGpuChoice()
		{
			string saving, fast;
			if (!GpuSelect.Adapters(out saving, out fast)) return;
			var gpuL = new Label { Left = 12, Top = 352, Width = 76, Text = "Видеокарта" };
			gpu.Left = 90; gpu.Top = 348; gpu.Width = 440;
			gpu.DropDownStyle = ComboBoxStyle.DropDownList;
			gpu.Items.Add("Как решит Windows");
			gpu.Items.Add(saving + " (энергосбережение)");
			gpu.Items.Add(fast + " (высокая производительность)");
			int pref = GpuSelect.Get(Path.Combine(game, "zombie_andreas.exe"));
			gpu.SelectedIndex = pref < 0 ? 0 : pref;
			gpu.SelectedIndexChanged += delegate { gpuChanged = true; };
			status.Top = 380; status.Height = 40;
			Controls.Add(gpuL); Controls.Add(gpu);
		}

		static string FindGame()
		{
			return AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
		}

		void LoadFavs()
		{
			favs = new List<Fav>();
			if (!File.Exists(favPath))
			{
				favs.Add(new Fav { Address = "127.0.0.1:7777", Label = "локальный" });
				return;
			}
			try
			{
				var ser = new JavaScriptSerializer();
				favs = ser.Deserialize<List<Fav>>(File.ReadAllText(favPath, Encoding.UTF8)) ?? new List<Fav>();
			}
			catch { favs = new List<Fav>(); }
			if (favs.Count == 0) favs.Add(new Fav { Address = "127.0.0.1:7777", Label = "локальный" });
		}

		void SaveFavs()
		{
			var ser = new JavaScriptSerializer();
			File.WriteAllText(favPath, ser.Serialize(favs), Encoding.UTF8);
		}

		void ShowFavs()
		{
			list.Items.Clear();
			foreach (var f in favs) list.Items.Add(string.IsNullOrEmpty(f.Label) ? f.Address : f.Label + "  —  " + f.Address);
		}

		void Pick()
		{
			int i = list.SelectedIndex;
			if (i >= 0 && i < favs.Count) address.Text = favs[i].Address;
		}

		void AddFav()
		{
			string addr = address.Text.Trim();
			if (addr.IndexOf(':') < 0) addr += ":7777";
			foreach (var f in favs) if (string.Equals(f.Address, addr, StringComparison.OrdinalIgnoreCase)) return;
			favs.Add(new Fav { Address = addr, Label = addr });
			SaveFavs();
			ShowFavs();
		}

		void DelFav()
		{
			int i = list.SelectedIndex;
			if (i < 0 || i >= favs.Count) return;
			favs.RemoveAt(i);
			SaveFavs();
			ShowFavs();
		}

		void RefreshAll()
		{
			for (int i = 0; i < favs.Count; i++)
			{
				Info info;
				string err;
				if (Query(favs[i].Address, out info, out err))
					favs[i].Label = info.Name + "  " + info.Mode + "/" + info.Map + "  " + info.Players + "/" + info.Max;
				else
					favs[i].Label = "нет ответа";
			}
			SaveFavs();
			ShowFavs();
		}

		void Play()
		{
			if (!File.Exists(Path.Combine(game, "zombie_andreas.exe")))
			{
				MessageBox.Show("Не найден zombie_andreas.exe. Положи zamp.exe и zamp.dll в корень папки с игрой.");
				return;
			}
			foreach (var p in Process.GetProcessesByName("zombie_andreas"))
			{
				MessageBox.Show("Игра уже запущена. Закрой её и зайди снова, иначе режим карты не применится.");
				return;
			}
			string addr = address.Text.Trim();
			Info info;
			string err;
			if (!Query(addr, out info, out err))
			{
				MessageBox.Show("Сервер не ответил: " + err);
				return;
			}
			try
			{
				Apply(info);
				CopyClient();
				WriteSession(addr, info);
				EnableWindowed();
				if (gpuChanged) GpuSelect.Set(Path.Combine(game, "zombie_andreas.exe"), gpu.SelectedIndex);
				status.Text = info.Name + "  " + info.Mode + " / " + info.Map + "  (авторежим " + info.Autoselect + ")";
				var psi = new ProcessStartInfo(Path.Combine(game, "zombie_andreas.exe"));
				psi.WorkingDirectory = game;
				psi.UseShellExecute = false;
				psi.EnvironmentVariables["ZAMP_SESSION"] = SessionEnv(addr, info);
				Process.Start(psi);
			}
			catch (Exception ex)
			{
				MessageBox.Show(ex.Message);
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
				default: throw new Exception("Неизвестная карта сервера: " + info.Map);
			}
			ScmPatch.Apply(game, info.Autoselect, info.Param);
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
			WriteZacm(info.Autoselect, info.Param);
		}

		void WriteZacm(int auto, int param)
		{
			string path = Path.Combine(game, "saves", "ZACM.set");
			Directory.CreateDirectory(Path.GetDirectoryName(path));
			int story = 0, surv = 0, war = 0, hold = 0, versus = 0, mut = 0, crazy = 0;
			if (auto == 0) war = 1;
			else if (auto == 1 || auto == 2) surv = 1;
			else if (auto == 3) hold = 1;
			else if (auto == 4) versus = 1;
			else if (auto == 5) crazy = 1;
			else if (auto == 6 || auto == 9) mut = 1;
			else surv = 1;
			// Reset stale single-player redirect, restart, carmageddon, and tutorial
			// flags in one write (main.scm checks them before the mode number at
			// +0x42B98, +0x43276, +0x43452, +0x43601, +0x438E2, +0x43A57).
			// Never touch DB_EB or CH_EB (ctrl_md anti-tamper trap).
			SetIniBatch(path, "SCR", new[] {
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT", "1"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_NUMBER", auto.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_PARAM", param.ToString()),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_CRASH", "0"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_TIMER", "0"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_RESTART_WHOLE_GAME", "0"),
				new KeyValuePair<string, string>("GAMEMODE_AUTOSELECT_SPEED_UP_GAME", "0"),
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

		static void SetPriorities(string path, string profile, string which)
		{
			string[] names = {
				"modloader united iii files",
				"modloader united vc files",
				"modloader united lcs files",
				"modloader united vcs files"
			};
			string section = "[Profiles." + profile + ".Priority]";
			var lines = new List<string>(File.ReadAllLines(path));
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
			File.WriteAllLines(path, lines.ToArray());
		}

		static void SetIni(string path, string section, string key, string value)
		{
			SetIniBatch(path, section, new[] { new KeyValuePair<string, string>(key, value) });
		}

		static void SetIniBatch(string path, string section, KeyValuePair<string, string>[] pairs)
		{
			var lines = File.Exists(path) ? new List<string>(File.ReadAllLines(path)) : new List<string>();
			string header = "[" + section + "]";
			int sec = -1;
			for (int i = 0; i < lines.Count; i++)
				if (StripComment(lines[i]).Equals(header, StringComparison.OrdinalIgnoreCase)) { sec = i; break; }
			if (sec < 0)
			{
				if (lines.Count > 0 && lines[lines.Count - 1].Length > 0) lines.Add("");
				lines.Add(header);
				foreach (var kv in pairs) lines.Add(kv.Key + "=" + kv.Value);
				File.WriteAllLines(path, lines.ToArray());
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
			File.WriteAllLines(path, lines.ToArray());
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
				throw new Exception("Не найден zamp.dll рядом с zamp.exe.");
			string dst = Path.Combine(game, "moonloader");
			Directory.CreateDirectory(dst);
			// Remove any legacy .lua client source files so only compiled zamp.dll runs.
			string oldMain = Path.Combine(dst, "zamp.lua");
			if (File.Exists(oldMain)) File.Delete(oldMain);
			string sub = Path.Combine(dst, "zamp");
			if (Directory.Exists(sub))
			{
				foreach (string file in Directory.GetFiles(sub, "*.lua"))
				{
					if (!Path.GetFileName(file).Equals("session.lua", StringComparison.OrdinalIgnoreCase))
						File.Delete(file);
				}
			}
			File.WriteAllBytes(Path.Combine(dst, "zamp.luac"), BootStub.Luac);
		}

		string SessionEnv(string addr, Info info)
		{
			string host; int port;
			Split(addr, out host, out port);
			string nickSafe = LuaSafe(nick.Text).Replace("|", "");
			if (nickSafe.Length == 0) nickSafe = "Survivor";
			if (nickSafe.Length > 24) nickSafe = nickSafe.Substring(0, 24);
			return LuaSafe(host).Replace("|", "") + "|" + port + "|" + nickSafe + "|" +
				LuaSafe(info.Mode).Replace("|", "") + "|" + LuaSafe(info.Map).Replace("|", "") + "|" +
				info.Autoselect + "|" + info.Param;
		}

		static string LuaSafe(string s)
		{
			return (s ?? "").Trim().Replace("\\", "").Replace("\"", "").Replace("\r", "").Replace("\n", "");
		}

		// The client compares mode, map and auto with the server's and restarts
		// the game through --relaunch when they differ.
		void WriteSession(string addr, Info info)
		{
			string host; int port;
			Split(addr, out host, out port);
			string nickSafe = LuaSafe(nick.Text);
			if (nickSafe.Length == 0) nickSafe = "Survivor";
			if (nickSafe.Length > 24) nickSafe = nickSafe.Substring(0, 24);
			string body = "return { host = \"" + LuaSafe(host) + "\", port = " + port + ", nick = \"" + nickSafe +
				"\", mode = \"" + LuaSafe(info.Mode) + "\", map = \"" + LuaSafe(info.Map) + "\", auto = " + info.Autoselect +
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
		}

		static bool Query(string addr, out Info info, out string err)
		{
			info = null;
			err = null;
			string host; int port;
			Split(addr, out host, out port);
			if (host.Length == 0) { err = "пустой адрес"; return false; }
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
						if (ip == null) { err = "нет IPv4"; return false; }
					}
					byte[] pkt = new byte[12];
					pkt[0] = 0x5A; pkt[1] = 0x41; pkt[2] = 1; pkt[3] = 16; pkt[4] = 1;
					udp.Send(pkt, pkt.Length, new IPEndPoint(ip, port));
					IPEndPoint remote = new IPEndPoint(IPAddress.Any, 0);
					byte[] buf = udp.Receive(ref remote);
					return ParseInfo(buf, out info, out err);
				}
			}
			catch (Exception ex) { err = ex.Message; return false; }
		}

		static bool ParseInfo(byte[] buf, out Info info, out string err)
		{
			info = null;
			err = "короткий ответ";
			if (buf == null || buf.Length < 14 || buf[0] != 0x5A || buf[1] != 0x41 || buf[3] != 17) return false;
			int i = 12;
			string name, mode, map;
			if (!ReadStr(buf, ref i, out name)) return false;
			if (!ReadStr(buf, ref i, out mode)) return false;
			if (!ReadStr(buf, ref i, out map)) return false;
			if (i + 4 > buf.Length) return false;
			int players = buf[i] | (buf[i + 1] << 8);
			int max = buf[i + 2] | (buf[i + 3] << 8);
			int auto = (i + 5 <= buf.Length) ? buf[i + 4] : 1;
			int param = (i + 6 <= buf.Length) ? (sbyte)buf[i + 5] : (auto == 0 || auto == 1 ? -1 : 0);
			info = new Info { Name = name, Mode = mode, Map = map, Players = players, Max = max, Autoselect = auto, Param = param };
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

		// zamp.exe --prepare host:port nick : set up the game for that server
		// without starting it (used by tools\dev.ps1).
		public int Prepare(string addr, string name)
		{
			Info info;
			string err;
			if (!Query(addr, out info, out err))
			{
				Console.Error.WriteLine("server: " + err);
				return 1;
			}
			try
			{
				nick.Text = name;
				Apply(info);
				CopyClient();
				WriteSession(addr, info);
				EnableWindowed();
				Console.WriteLine(info.Mode + " " + info.Map + " auto " + info.Autoselect + " param " + info.Param);
				return 0;
			}
			catch (Exception ex)
			{
				Console.Error.WriteLine("prepare: " + ex.Message);
				return 1;
			}
		}

		string SessionNick()
		{
			string path = Path.Combine(game, "moonloader", "zamp", "session.lua");
			if (!File.Exists(path)) return "Survivor";
			var m = System.Text.RegularExpressions.Regex.Match(File.ReadAllText(path, Encoding.UTF8), "nick = \"([^\"]*)\"");
			return m.Success && m.Groups[1].Value.Length > 0 ? m.Groups[1].Value : "Survivor";
		}

		// zamp.exe --relaunch pid host:port : started by the client when the
		// server runs another mode. Waits for that game to close, sets the game
		// up for the server's mode and starts it again with the same nick.
		public int Relaunch(int pid, string addr)
		{
			string name = SessionNick();
			try
			{
				using (var p = Process.GetProcessById(pid))
				{
					if (!p.WaitForExit(60000))
					{
						MessageBox.Show("Игра не закрылась за минуту, перезапусти её через лаунчер.", Text);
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
						nick.Text = name;
						Apply(info);
						CopyClient();
						WriteSession(addr, info);
						EnableWindowed();
						var psi = new ProcessStartInfo(Path.Combine(game, "zombie_andreas.exe"));
						psi.WorkingDirectory = game;
						psi.UseShellExecute = false;
						psi.EnvironmentVariables["ZAMP_SESSION"] = SessionEnv(addr, info);
						Process.Start(psi);
						return 0;
					}
					catch (Exception ex)
					{
						MessageBox.Show("Не удалось перенастроить игру: " + ex.Message, Text);
						return 1;
					}
				}
				System.Threading.Thread.Sleep(1000);
			}
			MessageBox.Show("Сервер не ответил: " + err, Text);
			return 1;
		}

		[STAThread]
		static int Main(string[] args)
		{
			if (args.Length >= 3 && args[0] == "--prepare")
				return new Launcher().Prepare(args[1], args[2]);
			int pid;
			if (args.Length >= 3 && args[0] == "--relaunch" && int.TryParse(args[1], out pid))
				return new Launcher().Relaunch(pid, args[2]);
			Application.EnableVisualStyles();
			Application.Run(new Launcher());
			return 0;
		}
	}
}