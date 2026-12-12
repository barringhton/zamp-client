using System;
using System.IO;

namespace Zamp
{
	// The client expects these jumps in data\script\main.scm: without them the
	// start-up waits for questions or CLEO suspends main on a closed audio
	// stream. Each one is written only over the original bytes, so a different
	// build of Zombie Andreas is reported instead of corrupted.
	public static class ScmPatch
	{
		class Patch
		{
			public int At;
			public byte[] Orig, New;
			public Patch(int at, byte[] orig, byte[] now) { At = at; Orig = orig; New = now; }
		}

		// Build 81.9e main.scm is compiled natively from zombie-andreas-main with all
		// multiplayer patches (PG_CHEC 13 DLLs, MIS_CMP end_thread, SALVAT 08:00,
		// ZOMBSYS underground spawns, crazy all-4 specials, weather/menu skips) built in.
		// ScmPatch only sets the server's active mode & hold location bytes cleanly.
		static readonly Patch[] Patches = { };

		// 0004 $51672, <int8> and 0004 $51676, <int8>: GAMEMODE_AUTOSELECT_NUMBER / _PARAM
		const int ModeAt = 0x426C5, ParamAt = 0x426CC;
		static readonly byte[] ModeHead = { 0x04, 0x00, 0x02, 0xD8, 0xC9, 0x04 };
		static readonly byte[] ParamHead = { 0x04, 0x00, 0x02, 0xDC, 0xC9, 0x04 };

		public static void Apply(string game, int mode, int modeParam = -128)
		{
			string path = Path.Combine(game, @"data\script\main.scm");
			if (!File.Exists(path)) throw new Exception("Не найден data\\script\\main.scm");
			byte[] scm = File.ReadAllBytes(path);
			bool dirty = false;
			foreach (Patch p in Patches)
			{
				if (At(scm, p.At, p.New)) continue;
				if (!At(scm, p.At, p.Orig)) throw Mismatch(p.At);
				Array.Copy(p.New, 0, scm, p.At, p.New.Length);
				dirty = true;
			}
			if (ModeAt >= scm.Length || !At(scm, ModeAt - ModeHead.Length, ModeHead)) throw Mismatch(ModeAt);
			if (ParamAt >= scm.Length || !At(scm, ParamAt - ParamHead.Length, ParamHead)) throw Mismatch(ParamAt);
			byte number = (byte)Math.Max(0, Math.Min(127, mode));
			byte param = modeParam != -128
				? (byte)(sbyte)Math.Max(-127, Math.Min(127, modeParam))
				: (byte)(number == 0 || number == 1 ? 0xFF : 0);
			if (scm[ModeAt] != number || scm[ParamAt] != param)
			{
				scm[ModeAt] = number;
				scm[ParamAt] = param;
				dirty = true;
			}
			if (!dirty) return;
			File.WriteAllBytes(path, scm);
		}

		static Exception Mismatch(int at)
		{
			return new Exception(string.Format(
				"main.scm другой версии (байты на 0x{0:X} не совпадают). Нужна та же сборка Zombie Andreas Complete, что у хоста.", at));
		}

		static bool At(byte[] data, int at, byte[] want)
		{
			if (at < 0 || at + want.Length > data.Length) return false;
			for (int i = 0; i < want.Length; i++)
				if (data[at + i] != want[i]) return false;
			return true;
		}
	}
}