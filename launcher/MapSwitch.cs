using System;
using System.IO;
using System.Threading;

namespace Zamp
{
	// Puts the game files in the state the official launcher.exe leaves them in
	// after its San Andreas, Liberty City or Vice City button (Stories ticked
	// for LCS and VCS), with its default options. Active files are overwritten
	// from their per-map copies, plugins are switched on and off by renaming,
	// and gta.dat rotates between gta_Andreas / gta_United / gta_United2 /
	// gta_Stories exactly like the launcher's check boxes do.
	public static class MapSwitch
	{
		public const int SA = 0, III = 1, VC = 2, LCS = 3, VCS = 4;
		static readonly string[] MapName = { "Andreas", "III", "VC", "LCS", "VCS" };
		static readonly string[] Family = { "Andreas", "United", "United", "Stories", "Stories" };

		// {M} map name, {F} family, {U} Andreas or United
		static readonly string[,] Copies = {
			{ @"models\rubbishSA.txd", @"models\rubbishSA_{M}.txd" },
			{ @"models\rubbishSA.ini", @"models\rubbishSA_{M}.ini" },
			{ @"models\fluffycloudsSA.txd", @"models\fluffycloudsSA_{F}.txd" },
			{ @"models\effectsPC.txd", @"models\effectsPC_{M}.txd" },
			{ @"models\effects.fxp", @"models\effects_{U}.fxp" },
			{ @"data\gtasa_vehicleAudioSettings.cfg", @"data\gtasa_vehicleAudioSettings_{F}.cfg" },
			{ @"data\model_special_features.dat", @"data\model_special_features_{F}.dat" },
			{ @"data\handling.cfg", @"data\handling_{F}.cfg" },
			{ @"data\carcols.dat", @"data\carcols_{F}.dat" },
			{ @"data\vehicles.ide", @"data\vehicles_{F}.ide" },
			{ @"data\timecyc_24h.dat", @"data\timecyc_24h_{F}.dat" },
			{ @"data\derby.ini", @"data\derby_{F}.ini" },
			{ @"data\ladders.ini", @"data\ladders_{F}.ini" },
			{ @"data\notes.ini", @"data\notes_{F}.ini" },
			{ @"data\nest.ini", @"data\nest_{F}.ini" },
			{ @"data\treasures.ini", @"data\treasures_{F}.ini" },
			{ @"data\cassettes.ini", @"data\cassettes_{F}.ini" },
			{ @"data\raid.ini", @"data\raid_{F}.ini" },
			{ @"data\skins.ini", @"data\skins_{F}.ini" },
			{ @"me\dat\objects.ini", @"me\dat\objects_{F}.ini" },
			{ @"me\dat\pickups.ini", @"me\dat\pickups_{F}.ini" },
			{ @"me\dat\weaps.ini", @"me\dat\weaps_{M}.ini" },
			{ @"scripts\EarShot\sounds\28_micro_uzi\shoot.wav", @"scripts\EarShot\sounds\28_micro_uzi\shoot_{U}.wav" },
			{ @"scripts\EarShot\sounds\70_m60\shoot.wav", @"scripts\EarShot\sounds\70_m60\shoot_{U}.wav" },
			{ @"scripts\GraphicsTweaker.SA.ini", @"scripts\GraphicsTweaker.SA_{M}.ini" },
			{ @"scripts\CParticleVC.ini", @"scripts\CParticleVC_{M}.ini" },
			{ @"scripts\models\particleVC.txd", @"scripts\models\particleVC_{M}.txd" },
			{ @"scripts\data\particle.cfg", @"scripts\data\particle_{M}.cfg" },
			{ @"scripts\MotionBlur.ini", @"scripts\MotionBlur_{U}.ini" },
			{ @"SALodLights.ini", @"SALodLights_{U}.ini" },
			{ @"imfx\lensflare.dat", @"imfx\lensflare_{U}.dat" },
			{ @"imfx\lensflare.txd", @"imfx\lensflare_{U}.txd" },
		};

		public static int Index(string map)
		{
			switch ((map ?? "").ToLowerInvariant())
			{
				case "sa": return SA;
				case "iii": return III;
				case "vc": return VC;
				case "lcs": return LCS;
				case "vcs": return VCS;
			}
			throw new Exception(Launcher.T("Неизвестная карта сервера: ", "Unknown server map: ") + map);
		}

		// The family gta.dat holds now, read from which copies are parked.
		public static string ActiveFamily(string game)
		{
			if (!File.Exists(P(game, @"data\gta_Andreas.dat"))) return "Andreas";
			return File.Exists(P(game, @"data\gta_United2.dat")) ? "Stories" : "United";
		}

		public static void Apply(string game, int map)
		{
			string lockPath = P(game, ".zamp_mapswitch.lock");
			for (int i = 0; i < 60 && File.Exists(lockPath) && DateTime.Now - File.GetLastWriteTime(lockPath) < TimeSpan.FromSeconds(60); i++)
				Thread.Sleep(500);
			File.WriteAllText(lockPath, DateTime.Now.ToString("o"));
			try
			{
				// gta.dat rotates last: it is what tells the next run which map
				// the files are in, so a switch cut short is redone in full.
				bool wasSA = ActiveFamily(game) == "Andreas";
				string m = MapName[map], f = Family[map], u = map == SA ? "Andreas" : "United";
				for (int i = 0; i < Copies.GetLength(0); i++)
					CopyOver(game, Copies[i, 0], Copies[i, 1].Replace("{M}", m).Replace("{F}", f).Replace("{U}", u));
				CopyOver(game, @"CLEO.asi", map == SA ? @"za\ZACM_Complete.dat" : @"za\ZACM_Complete_" + m + ".dat");
				CopyOver(game, @"scripts\skygfx1.ini", @"scripts\skygfx1_" + (map == SA ? "Andreas" : m) + (SkygfxOff(game) ? "_fxoff" : "") + ".ini");

				Toggle(game, @"scripts\CParticleVC.SA.asi", ".asi1", true);
				Toggle(game, @"scripts\FxsFuncs.asi", ".asi1", map == SA);
				if (map != SA || !wasSA)
				{
					Toggle(game, @"scripts\GTA3BulletTrails.asi", ".asi2", map == III);
					Toggle(game, @"scripts\VCBulletTrails.asi", ".asi1", map != III);
				}
				if (map == SA) Toggle(game, @"scripts\EarShot\sounds\149_vcma60\reload.wav", ".wav1", false);
				if (map == III || map == LCS) Toggle(game, @"scripts\EarShot\sounds\149_vcma60\reload.wav", ".wav1", true);
				// in San Andreas these two are the player's choice
				if (wasSA != (map == SA))
				{
					Toggle(game, @"scripts\RealSkybox.SA.asi", ".asi2", map == SA);
					Toggle(game, @"scripts\FluffyCloudsSA.asi", ".asi2", map != SA);
				}
				foreach (string d in new[] { "142_vczuzi", "149_vcma60" })
				{
					string on = P(game, @"scripts\EarSh0t\sounds\" + d), off = P(game, @"scripts\data\" + d);
					if (map == SA && Directory.Exists(on) && !Directory.Exists(off)) Retry(delegate { Directory.Move(on, off); });
					if (map != SA && Directory.Exists(off) && !Directory.Exists(on)) Retry(delegate { Directory.Move(off, on); });
				}
				RotateGtaDat(game, Family[map]);
			}
			finally
			{
				File.Delete(lockPath);
			}
		}

		// Andreas <-> United <-> Stories, one step at a time like the launcher.
		static void RotateGtaDat(string game, string want)
		{
			for (int step = 0; step < 2; step++)
			{
				string cur = ActiveFamily(game);
				if (cur == want) return;
				if (cur == "Andreas") Swap(game, "gta_Andreas.dat", "gta_United.dat");
				else if (cur == "Stories") Swap(game, "gta_Stories.dat", "gta_United2.dat");
				else if (want == "Andreas") Swap(game, "gta_United.dat", "gta_Andreas.dat");
				else Swap(game, "gta_United2.dat", "gta_Stories.dat");
			}
		}

		// gta.dat -> park, take -> gta.dat
		static void Swap(string game, string park, string take)
		{
			string active = P(game, @"data\gta.dat");
			if (!File.Exists(P(game, @"data\" + take))) throw new Exception(Launcher.T("нет data\\", "missing data\\") + take);
			Retry(delegate { File.Move(active, P(game, @"data\" + park)); });
			Retry(delegate { File.Move(P(game, @"data\" + take), active); });
		}

		static bool SkygfxOff(string game)
		{
			string cur = P(game, @"scripts\skygfx1.ini");
			if (!File.Exists(cur)) return false;
			byte[] now = File.ReadAllBytes(cur);
			foreach (string f in Directory.GetFiles(P(game, "scripts"), "skygfx1_*_fxoff.ini"))
				if (Same(now, File.ReadAllBytes(f))) return true;
			return false;
		}

		static void CopyOver(string game, string dst, string src)
		{
			string s = P(game, src), d = P(game, dst);
			if (!File.Exists(s)) return;
			if (File.Exists(d) && Same(File.ReadAllBytes(s), File.ReadAllBytes(d))) return;
			Retry(delegate { File.Copy(s, d, true); });
		}

		// A game that is still closing (or one in a Sandboxie box that maps
		// the real CLEO.asi) keeps loaded files locked for a while.
		static void Retry(Action op)
		{
			for (int i = 0; ; i++)
			{
				try { op(); return; }
				catch (IOException) { if (i >= 60) throw; }
				catch (UnauthorizedAccessException) { if (i >= 60) throw; }
				Thread.Sleep(500);
			}
		}

		// name is the plugin's live name; off is the extension it is parked under
		static void Toggle(string game, string name, string off, bool on)
		{
			string live = P(game, name);
			string parked = Path.ChangeExtension(live, off);
			if (on && File.Exists(parked) && !File.Exists(live)) Retry(delegate { File.Move(parked, live); });
			if (!on && File.Exists(live) && !File.Exists(parked)) Retry(delegate { File.Move(live, parked); });
		}

		static bool Same(byte[] a, byte[] b)
		{
			if (a.Length != b.Length) return false;
			for (int i = 0; i < a.Length; i++)
				if (a[i] != b[i]) return false;
			return true;
		}

		static string P(string game, string rel) { return Path.Combine(game, rel); }
	}
}
