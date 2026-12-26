using System;
using System.IO;

namespace Zamp
{
	// All offsets refer to 81.9e. Validate before installing the temporary
	// multiplayer script. A separate launcher process owns it until GTA exits.
	public static class ScmPatch
	{
		class Patch
		{
			public int At;
			public byte[] Orig, New;
			public Patch(int at, byte[] orig, byte[] now) { At = at; Orig = orig; New = now; }
		}

		// A native GXT operand occupies eight bytes including padding.
		static Patch TextKey(int at, string oldKey, string key) {
			if (oldKey.Length > 7 || key.Length > 7) throw Mismatch(at);
			// Sanny can leave arbitrary bytes after a short key or in
			// byte 8 of a full-length key. Check only the meaningful part.
			string expected = oldKey.Length < 7 ? oldKey+"\0" : oldKey;
			return new Patch(at, System.Text.Encoding.ASCII.GetBytes(expected),
				System.Text.Encoding.ASCII.GetBytes(key.PadRight(8,'\0')));
		}

		static byte[] Jump(int ip) {
			return new byte[]{2,0,1,(byte)ip,(byte)(ip>>8),(byte)(ip>>16),0};
		}

		static byte[] Call(int ip) {
			byte[] command=Jump(ip);
			command[0]=0x50;
			return command;
		}

		static Patch OpenCommon(int at) {
			return new Patch(at, new byte[]{4,0,2,0xb8,0xc2,4,0}, Call(NativeScript.ZMP_OPEN_COMMON));
		}

		static byte[] CreateThread(int ip) {
			// 004F with a label and the end-of-arguments marker.
			return new byte[]{0x4f,0,1,(byte)ip,(byte)(ip>>8),(byte)(ip>>16),(byte)(ip>>24),0};
		}

		// Replace a complete native command or a straight-line block.
		// Jump past all its arguments, even if the remaining length is odd.
		static Patch Redirect(int at, byte[] orig, int routine) {
			if (orig.Length < 14) throw Mismatch(at);
			byte[] ops = new byte[14];
			Call(routine).CopyTo(ops,0);
			Jump(at + orig.Length).CopyTo(ops,7);
			return new Patch(at,orig,ops);
		}

		static Patch Question(int at, string key, int routine) {
			var orig=new byte[]{0xbb,0,9,0,0,0,0,0,0,0,0,4,10,4,1};
			System.Text.Encoding.ASCII.GetBytes(key).CopyTo(orig,3);
			return Redirect(at,orig,routine);
		}

		static Patch ModelIndex(int at, string key, int routine) {
			var orig=new byte[]{0xfd,2,9,0,0,0,0,0,0,0,0,2,0x88,3,2,0xc8,3,1,0x7f,0x96,0x98,0,4,1};
			System.Text.Encoding.ASCII.GetBytes(key).CopyTo(orig,3);
			return Redirect(at,orig,routine);
		}

		static readonly Patch[] Patches = {
			// First start and new rounds both wait for the account before
			// starting any scene.
			new Patch(0x1137f,new byte[]{0xf0,10,14,14,115,97,118,101,115,47,90},Jump(NativeScript.ZMP_FIRST)),
			new Patch(0x426b8,new byte[]{4,0,2,0xd4,0xc9,4,1},Jump(NativeScript.ZMP_ROUND)),
			// The login handoff initializes this row before the map script.
			new Patch(0x4274f,new byte[]{4,0,2,0x1c,0xca,4,0},Jump(0x42756)),
			// RND_CAM also started ZOM_CRE. Keep that responsibility once
			// per game, without the menu camera or its background traffic.
			new Patch(0x42779,CreateThread(0x310bde),CreateThread(NativeScript.ZMP_ZOMBIES)),
			// PARK_C must use the same randomized parking plan on each client.
			new Patch(0x29d442,Call(0x29dc85),Call(NativeScript.ZMP_PARKING)),
			// CAMP (81.9e, Camp System.txt lines 1416, 1728, 1866, 1877,
			// 2062, 2070) reopens spawns every frame just outside a safe zone.
			// Consult the server role in that frame, before ZOMBSYS runs.
			OpenCommon(0x1b296a), OpenCommon(0x1b304e), OpenCommon(0x1b3342),
			OpenCommon(0x1b3369), OpenCommon(0x1b3780), OpenCommon(0x1b37a0),
			// Hold opens both switches when each new wave starts.
			OpenCommon(0xc32ee),
			new Patch(0xc32f5,new byte[]{4,0,2,0x18,0xd7,4,0},Call(NativeScript.ZMP_OPEN_SPECIAL)),
			Redirect(0x20beee,new byte[]{0x3c,8,2,0x60,0xbb,3,4,0,3,5,0,3,6,0},NativeScript.ZMP_TANK_IMPULSE),
			Redirect(0x20bf6d,new byte[]{0x3c,8,2,0x60,0xbb,3,4,0,3,5,0,3,6,0},NativeScript.ZMP_TANK_IMPULSE),
			new Patch(0x97532,new byte[]{0xd6,0,4,0,0x38,0,2,0x10,0xc3,4,1},Jump(0x97720)),
			new Patch(0x4604b,Call(0x6a918),Call(NativeScript.ZMP_WAR_CHOOSE)),
			// The server runs the original four-survivor mutation. Use the
			// setup below panel cleanup, including on a warm restart. The
			// offline restart flag would bypass the network setup next time.
			new Patch(0x462e7,Call(0x5833f),Call(0x586c4)),
			new Patch(0x46359,new byte[]{0xf1,10,4,1,14,14},new byte[]{0xf1,10,4,0,14,14}),
			new Patch(0x4599b,Call(0x464f7),Call(NativeScript.ZMP_START_SURVIVAL)),
			// The stock menu music was never opened in a network session.
			new Patch(0x4779b,new byte[]{0xad,10,2,0x2c,0xc3,4,2},Jump(0x477a2)),
			new Patch(0x48070,new byte[]{0xad,10,2,0x2c,0xc3,4,3},Jump(0x48077)),
			new Patch(0x48f7b,Call(0x4c499),Call(NativeScript.ZMP_CHARACTER_NAME)),
			new Patch(0x47f14,System.Text.Encoding.ASCII.GetBytes("GAME749"),System.Text.Encoding.ASCII.GetBytes("ZMYHELP")),
			Redirect(0x48678,new byte[]{0xc1,9,4,0,0x12,5,9,71,65,77,69,55,52,57,0},NativeScript.ZMP_SKINHELP),
			new Patch(0x4c63b,new byte[]{1,0,4,0,0xc1,9,4,0},Jump(NativeScript.ZMP_NAME_DRAW)),
			Question(0x492a3,"GAME752",NativeScript.ZMP_SKIN_YES),
			Question(0x492cb,"GAME949",NativeScript.ZMP_NPC_YES),
			Question(0x49553,"GAME942",NativeScript.ZMP_CREW_YES),
			Question(0x4982a,"GAME943",NativeScript.ZMP_CREW_MORE),
			new Patch(0x4a065,new byte[]{0xbb,0,9,71,65,77,69,57,57,49,0,4,10,4,1},Jump(NativeScript.ZMP_BODY)),
			new Patch(0x4a4c5,new byte[]{0xbb,0,9,71,77,69,49,48,50,48,0,4,10,4,1},Jump(NativeScript.ZMP_DISTRICT)),
			Question(0x4a98a,"GAME811",NativeScript.ZMP_SIDE),
			// The eleventh background used the tenth one's description in the side panel.
			TextKey(0x4b96a,"TX120R2","TX125R2"),
			// A model nickname is only relevant for editable NPCs.
			Redirect(0x4ff93,new byte[]{0x3e,3,6,0,0,0xb9,0x43,6,0,0,0xc4,0x43,0x10,0xd4,0xcb},NativeScript.ZMP_MODEL_NAME),
			ModelIndex(0x4ef80,"GAME750",NativeScript.ZMP_MODEL_TP),
			ModelIndex(0x4f1e8,"GAME753",NativeScript.ZMP_MODEL_NORMAL),
			Redirect(0x4feea,new byte[]{0xf0,3,4,1,0x49,3,4,2,0x42,3,4,1,
				0x40,3,5,255,0,5,255,0,5,255,0,5,255,0},NativeScript.ZMP_MODEL_COUNTER),
			new Patch(0xb7cb6,new byte[]{0x4f,0,1,0x90,0xad,0x0d,0,0},Jump(NativeScript.ZMP_PROLOGUE)),
			new Patch(0xb7cd7,new byte[]{0x4f,0,1,0xa6,0x3f,0x12,0,0},Jump(NativeScript.ZMP_FLYOVER)),
			// STR_TXT uses the server calendar on every network life.
			new Patch(0xdadab,new byte[]{0xd6,0,4,0,0x39,0,3,1,0,4,18},Jump(NativeScript.ZMP_WEEK)),
			TextKey(0xdb05b,"GMD_S83","ZMPDATE"),
			TextKey(0xdb0a9,"GMD_S83","ZMPDATE"),
			// The panel and the text-box check must refer to the same GXT key.
			TextKey(0x134078,"INV230","ZBANDS"),
			TextKey(0x1340c4,"INV226","ZFM"),
			TextKey(0x1340cd,"INV227","ZAM"),
			TextKey(0x1340d6,"INV228","ZSSB"),
			TextKey(0x134147,"INV226","ZFM"),
			TextKey(0x1341b5,"INV229","ZBANDHL"),
			TextKey(0x134243,"INV229","ZBANDHL"),
			TextKey(0x134255,"INV229","ZBANDHL"),
			TextKey(0x1343f3,"INV226","ZFM"),
			TextKey(0x1345de,"INV234","ZFMHELP"),
			TextKey(0x134623,"INV234","ZFMHELP"),
			TextKey(0x134635,"INV234","ZFMHELP"),
			TextKey(0x38ca7e,"GAME627","ZCARHDR"),
			TextKey(0x38cabb,"GAME628","ZCARSLO"),
			TextKey(0x38cb20,"GAME628","ZCARSLO"),
			TextKey(0x38cdc1,"GAME631","ZCARBRK"),
			TextKey(0x38cdfa,"GAME711","ZCARTYP"),
			TextKey(0x38c8f5,"GME1507","ZCARKET"),
			TextKey(0x38c772,"AME210","ZCARONE"),
			TextKey(0x38cd32,"AME210","ZCARONE"),
			TextKey(0x38d141,"AME212","ZCARCLR"),
			TextKey(0x38d158,"GAME212","ZCAROUT"),
			TextKey(0x38ca6c,"GAME629","ZCARHLP"),
			TextKey(0x38cbb6,"GAME629","ZCARHLP"),
			TextKey(0x38cbc8,"GAME629","ZCARHLP"),
			TextKey(0x38cd88,"GAME636","ZCARDUP"),
			TextKey(0x38ce8e,"INV344","ZCARDEL"),
			TextKey(0x38ceb6,"INV344B","ZCARDEB"),
			TextKey(0x38cecc,"INV344C","ZCARDEC"),
			TextKey(0x38c789,"GAME210","ZCARSAV"),
			TextKey(0x38cd49,"GAME210","ZCARSAV"),
			// Loop.txt no longer advances AFTERSAVE_TIME_COUNT. This is
			// independent of stamina, hunger and the multiplayer save clock.
			new Patch(0x986e9,new byte[]{8,0,2,0x2c,0xd2,4,3},Jump(0x986f0)),
			new Patch(0x249a84,Call(0x24d676),Call(NativeScript.ZMP_CRZ_FIRST)),
			new Patch(0x24a769,Call(0x24d676),Call(NativeScript.ZMP_CRZ_DEATH)),
			new Patch(0x24e0e8,Call(0x24d676),Call(NativeScript.ZMP_CRZ_DEATH)),
			new Patch(0x24a94a,Call(0x24d676),Call(NativeScript.ZMP_CRZ_NEXT)),
			new Patch(0xc8e92,new byte[]{9,2,4,0,5,0,0x7d,3,2,0},Jump(NativeScript.ZMP_VRS_FIRST)),
			new Patch(0x24ebae,Call(0x24f967),Call(NativeScript.ZMP_VRS_SWAP)),
			new Patch(0x24ebc4,Call(0x24ef62),Call(NativeScript.ZMP_VRS_NEXT)),
			// A failed node check in VS used to jump into the Survival script.
			new Patch(0x24f32a,new byte[]{0x4d,0,1,0x8b,0xac,0x0b,0},new byte[]{0x4d,0,1,0x62,0xef,0x24,0}),
			new Patch(0xb752c,Call(0xb8463),Call(NativeScript.ZMP_SQUAD)),
			new Patch(0xb8f5e,Call(0xb9587),Call(NativeScript.ZMP_CAR)),
			new Patch(0xb7df1,new byte[]{0x6a,1,5,0xe8,3,4,1},Call(NativeScript.ZMP_FADE)),
			new Patch(0x17338d,new byte[]{4,0,2,0xe8,0xd4,5,0x5e,1},Jump(NativeScript.ZMP_RECRUIT)),
			new Patch(0xb4c67,new byte[]{0xc8,14,2,0x60,0xbb,3,2,0},Jump(NativeScript.ZMP_SPAWN)),
			// The Gunpowder Base check must use the spawning actor like all
			// other zones. The traffic spawner's temporary object may be nil.
			new Patch(0xbb6ff,new byte[]{0xea,4,2,0x4c,0xd5,6,0x5d,0xba},new byte[]{0xa4,0,2,0x60,0xbb}),
			// Remove both variants of the STS0_1 "minutes out of 60" row.
			new Patch(0x23ac20,new byte[]{0xd6,0,4,0,0x38,0,2,0xb8,0xf0,4,0},Jump(0x23ace5)),
			new Patch(0x42b4f,new byte[]{0xd6,0,4,2,0x38,0,2,0x80,0xbb,4,0x63},Jump(0x4332d)),
			// SELECT_GAMEMODE sets FP_ON and FREEMODE.
			// Branch before 0512/08D4 so no text box or menu panel is created.
			new Patch(0x43f74,new byte[]{4,0,2,0x10,0xc3,4,1,0xc1,9,4,0,0x12,5,9},new byte[]{6,0,3,25,0,4,1}),
			// Mutation also initializes three strings before its panel cleanup.
			new Patch(0x46279,new byte[]{0xe6,3,0xda,8,2,0x78,0xca,0xbe,0},Jump(0x46282)),
			new Patch(0x44f83,new byte[]{1,0,5,0xe8,3},new byte[]{1,0,5,0,0}),
			new Patch(0x310924,new byte[]{0xd6,0,4,0,0x38,0,2},new byte[]{0x4e,0}),
			new Patch(0x6b929,new byte[]{0xd6,0,4,0,0x38,0x80,2},Jump(0x6b979)),
			new Patch(0x6b98f,new byte[]{0xd6,0,4,0,0x38,0x80,2},Jump(0x6b9c4)),
			// FREEMODE_SETTINGS, use the native default settings block.
			new Patch(0x66ee9,new byte[]{0xd6,0,4,0,0x38,0,2},Jump(0x5e42d)),
			// SALVAT must follow the group clock even in water or outside the perimeter.
			new Patch(0x17046b,new byte[]{1,0,4,0,0xd6,0,4,0,0xad,4,2,0x60,0xbb},Jump(0x16dea5)),
			new Patch(0x170557,new byte[]{0x96,3,4,1,0xbc,0,9,73,78,86,53,50},Jump(NativeScript.ZMP_CHECK_ZONE)),
			new Patch(0x16d63d,new byte[]{0xac,10,14,22,65,85,68,73},Jump(NativeScript.ZMP_RADIO)),
			new Patch(0x16f51f,new byte[]{0xd6,0,4,1,0xb0,0x0a,2,0xd8,0xca,0x38,0,2,0xac,0xbb},Jump(NativeScript.ZMP_DOCK)),
			new Patch(0x38c843,new byte[]{0xd6,0,4,5,0x3d,14,4,0x4c,0x38,0,2,0x18,0xc3},Jump(NativeScript.ZMP_CARS)),
			new Patch(0x182c36,new byte[]{0xd6,0,4,7,0x38,0,2,0xb8,0xc6,4,0,0x38,0,2,0x24,0xc0},Jump(NativeScript.ZMP_COMPANION)),
			// The nearest teammate is already selected. Frame staggering
			// here swallowed short E taps on slots two through five.
			// Keep the checks for movement, incapacitation and animations.
			new Patch(0x182cbe,new byte[]{0xd6,0,4,1,0x39,0,3,0x12,0,4,1,0x45,0x8e,4,2},Jump(0x182d32)),
			// First instruction in ZMP_EV after its thread name.
			new Patch(0x172dba,new byte[]{6,0,3,0,0,4,0},Jump(NativeScript.ZMP_EVAC_HUD)),
			// SURV_DIFFICULTY_SELECT -> set selected and call DIFFUCLITY_EASY_SELECT.
			new Patch(0x45e0c, new byte[]{4,0,2,0xe0,0xca,4,0,0x50,0,1,0xc9,0xad,6,0},
				new byte[]{4,0,2,0xe0,0xca,4,1,0x50,0,1,0x12,0x5b,2,0})
		};
		// NativeScript is compiled against exactly this MAIN boundary. Retain
		// the original mission data and advance all 115 entries and Sanny's
		// symbol-table pointer. Existing game code and globals keep their IPs.
		static byte[] AddSession(byte[] src) {
			int at=NativeScript.Start, extra=NativeScript.Reserve;
			if (src.Length!=7968232 || BitConverter.ToInt32(src,0x10a50)!=at ||
				BitConverter.ToInt32(src,0x10a58)!=115 || BitConverter.ToInt32(src,0x10a60)!=at ||
				BitConverter.ToInt32(src,src.Length-12)!=0x784c46 ||
				NativeScript.Code.Length>extra) throw Mismatch(0x10a50);
			// A continuation may not land in the middle of an installed
			// seven-byte detour (e.g. after a four-byte WAIT).
			byte[] code=NativeScript.Code;
			for(int i=0;i+7<=code.Length;i++) {
				if((code[i]!=2 && code[i]!=0x4d && code[i]!=0x50) ||
					code[i+1]!=0 || code[i+2]!=1) continue;
				int dest=BitConverter.ToInt32(code,i+3);
				if(dest<7 || dest>=at) continue;
				for(int j=dest-6;j<dest;j++) {
					if((src[j]!=2 && src[j]!=0x50) || src[j+1]!=0 || src[j+2]!=1) continue;
					int entry=BitConverter.ToInt32(src,j+3);
					if(entry>=at && entry<at+code.Length) throw Mismatch(dest);
				}
			}
			byte[] dst=new byte[src.Length+extra];
			Array.Copy(src,dst,at);
			Array.Copy(NativeScript.Code,0,dst,at,NativeScript.Code.Length);
			Array.Copy(src,at,dst,at+extra,src.Length-at);
			Advance(dst,0x10a50,extra);
			for (int i=0;i<115;i++) Advance(dst,0x10a60+4*i,extra);
			Advance(dst,dst.Length-12,extra);
			return dst;
		}

		static void Advance(byte[] dst,int at,int delta) {
			int old=BitConverter.ToInt32(dst,at);
			if (old<NativeScript.Start || old>=dst.Length-delta) throw Mismatch(at);
			Array.Copy(BitConverter.GetBytes(old+delta),0,dst,at,4);
		}

		// The server calls the open-world mode Survival and the timed one
		// Escape. These are SURVIVAL_SELECT_2_R and ESCAPE_SELECT in ZA.
		static readonly int[] Start = {0x45fdd,0x45870,0x45cda,0x44eaa,0x45112,0x5a309,0x4624f};

		// Numeric script variables still used by mission setup.
		const int ModeAt = 0x426C5, ParamAt = 0x426CC;
		static readonly byte[] ModeHead = { 0x04, 0x00, 0x02, 0xD8, 0xC9, 0x04 };
		static readonly byte[] ParamHead = { 0x04, 0x00, 0x02, 0xDC, 0xC9, 0x04 };

		// The labels below assign MAP_SELECTED and load the correct object group.
		static string Fingerprint(byte[] data) {
			using (var sha=System.Security.Cryptography.SHA256.Create())
				return Convert.ToBase64String(sha.ComputeHash(data));
		}

		public static void Restore(string game) {
			string path=Path.Combine(game,@"data\script\main.scm");
			string original=path+".zamp-original", stamp=path+".zamp-hash";
			if (!File.Exists(original)) return;
			if (!File.Exists(stamp) || (File.Exists(path) && File.ReadAllText(stamp)!=Fingerprint(File.ReadAllBytes(path))))
				throw new Exception(Launcher.T("main.scm был изменён. Исходная копия сохранена в ", "main.scm has changed. The original was saved to ") + original);
			if (File.Exists(path)) File.Replace(original,path,null);
			else File.Move(original,path);
			File.Delete(stamp);
		}

		public static void Apply(string game, string map, int mode, int modeParam)
		{
			string path = Path.Combine(game, @"data\script\main.scm");
			Restore(game);
			if (!File.Exists(path)) throw new Exception(Launcher.T("Не найден data\\script\\main.scm", "Could not find data\\script\\main.scm"));
			byte[] scm = File.ReadAllBytes(path);
			if (scm.Length != 7968232) throw Mismatch(0);
			// Center the model name and every party slot below the model.
			foreach(int pos in new int[]{0x50007,0x50040,0x5005c,0x50083,0x500aa}) {
				if(!At(scm,pos-2,new byte[]{0x3e,3,6,0,0,0xb9,0x43,6})) throw Mismatch(pos);
				Array.Copy(BitConverter.GetBytes(320f),0,scm,pos+1,4);
			}
			// Leave room for "200%" and align the native team list with
			// the right edge of the armour bar. SCM measures long names.
			if (!At(scm,0x10dea4,new byte[]{5,0,2,0x7c,0xdc,6,0,0x80,6,0x44}) ||
				!At(scm,0x10debf,new byte[]{5,0,2,0x7c,0xdc,6,0,0x80,5,0x44})) throw Mismatch(0x10dea4);
			Array.Copy(BitConverter.GetBytes(517f),0,scm,0x10deaa,4);
			Array.Copy(BitConverter.GetBytes(513f),0,scm,0x10dec5,4);
			// A local PIT value toggles the side for one installation, so
			// two fresh clients both started infected. Use the same native
			// setup and change sides only at round boundaries.
			if (!At(scm,0xc8b5e,new byte[]{1,0,4,0,0xf0,10,14,14,115,97,118,101,115,47}) ||
				!At(scm,0xc8bca,new byte[]{4,0,2,0x60,0xbd,4,50})) throw Mismatch(0xc8b5e);
			Array.Copy(Call(NativeScript.ZMP_VRS_FIRST_SIDE),0,scm,0xc8b5e,7);
			Array.Copy(Jump(0xc8bca),0,scm,0xc8b65,7);
			// All multiplayer branches of WAVES and INF_WVS end with a
			// jump past the single-player random-spawn loop. Keep it.
			foreach (int pos in new int[] {0x24d7db,0x24f0c0,0x2510ef,0x2524f2}) {
				if (!At(scm,pos-14,new byte[]{0x38,0,2,0x40,0xe7,4,1,0x4d,0,1}) ||
					BitConverter.ToInt32(scm,pos-4)!=pos+200 ||
					!At(scm,pos,new byte[]{8,2,6,0,0,0x20,0xc1,6,0,0,0x20,0x41,3,20,0}) ||
					!At(scm,pos+193,new byte[]{2,0,1})) throw Mismatch(pos);
				Array.Copy(Call(NativeScript.ZMP_ARENA_POINT),0,scm,pos,7);
				Array.Copy(Jump(pos+193),0,scm,pos+7,7);
			}
			// War has no parent mode panel. Replace only this panel's help
			// and its two visibility checks. Other uses of GAME89 keep Back.
			if(mode==0) foreach(int ip in new[]{0x6a91f,0x6aa6a,0x6aa80}) {
				if(!At(scm,ip,System.Text.Encoding.ASCII.GetBytes("GAME89"))) throw Mismatch(ip);
				Array.Copy(System.Text.Encoding.ASCII.GetBytes("ZWHELP"),0,scm,ip,6);
			}
			// A late join can have much less than the nominal wave duration.
			if (!At(scm,0x24a613,System.Text.Encoding.ASCII.GetBytes("GMD_CR0"))) throw Mismatch(0x24a613);
			Array.Copy(System.Text.Encoding.ASCII.GetBytes("ZCRZOBJ"),0,scm,0x24a613,7);
			// INV_SYS caches a random character name before the network
			// nickname is bound. Use the same GXT key as the squad HUD.
			if (!At(scm,0x130591,new byte[]{0xd6,0,4,0,0x38,0,2,8,0xcb,4,1,0x4d,0,1,0xb0,5,0x13,0}) ||
				!At(scm,0x1305a3,new byte[]{0xd1,6,0x10,0xd4,0xcb,0x0e,6}) ||
				!At(scm,0x1305aa,System.Text.Encoding.ASCII.GetBytes("F_NAME"))) throw Mismatch(0x130591);
			Array.Copy(Jump(0x1305a3),0,scm,0x130591,7);
			Array.Copy(System.Text.Encoding.ASCII.GetBytes("ZPNICK"),0,scm,0x1305aa,6);
			if(mode==2 || mode==6 || mode==9) {
				// Some Escape backstories occupy two lines and cover the
				// nickname. Keep the story itself and use the native bag
				// artwork for this panel. The literal is six bytes longer
				// than PLAYER_ORIGIN_NAME, so reuse the skipped IF space.
				if (!At(scm,0x1305b0,new byte[]{4,0,2,0x84,0xe3,4,0,0xd4,8,10,0x54,0xd0,6}))
					throw Mismatch(0x1305b0);
				Array.Copy(Jump(0x13059d),0,scm,0x130591,7);
				Array.Copy(scm,0x1305a3,scm,0x13059d,0x1305b9-0x1305a3);
				Array.Copy(System.Text.Encoding.ASCII.GetBytes("\tZMPBAG\0\0"),0,scm,0x1305b3,9);
			}
			// HUNGER lines 144..233 are the single-player sleep mechanic.
			// The three warnings, tiredness bonus, escalating HP damage and
			// forced death are all in this one block. Continue with hunger.
			const int sleep=0x31a70d, hunger=0x31a8e0;
			if (!At(scm,sleep,new byte[]{0xd6,0,4,6,0x38,0,2,0xb4,0xbb,4,0}) ||
				!At(scm,0x31a742,new byte[]{0x4d,0,1,0xe0,0xa8,0x31,0}) ||
				!At(scm,hunger,new byte[]{0xd6,0,4,0,0x38,0,2,0x9c,0xd2})) throw Mismatch(sleep);
			Array.Clear(scm,sleep,hunger-sleep);
			Array.Copy(Jump(hunger),0,scm,sleep,7);
			if(mode==1) {
				// Free Survival also gets the radio and the extraction sites.
				if (!At(scm,0xb6cab,new byte[]{0xd6,0,4,0,0x38,0,2,0x2c,0xc0,4,0})) throw Mismatch(0xb6cab);
				Array.Copy(Jump(0xb6cbd),0,scm,0xb6cab,7);
				// Every map marker has an additional FREEMODE guard inside
				// GMD_SRV. Retain the native map and story restrictions.
				foreach(int at in new[]{0xb6d78,0xb6df0,0xb6e68,0xb6ee0,0xb6f58,0xb6fd0,
					0xb7048,0xb70c0,0xb7138,0xb71e1,0xb7276,0xb72be,0xb72f7,0xb7337,0xb7370}) {
					if(!At(scm,at+4,new byte[]{0x38,0,2,0x2c,0xc0,4,0,0x4d,0,1}) ||
						!At(scm,at+18,new byte[]{0x70,5,6})) throw Mismatch(at);
					scm[at+10]=1;
				}
				// Free Survival also offers rescue as the second FM row.
				if(!At(scm,0x1346d2,new byte[]{0x38,0,2,0xd4,0xe3,4,0,0x38,0,2,0x2c,0xc0,4,0}))
					throw Mismatch(0x1346d2);
				scm[0x1346d8]=1;
				scm[0x1346df]=1;
			}
			if(mode==1 || mode==2 || mode==6 || mode==9) {
				if (!At(scm,0x16d30f,new byte[]{1,0,4,0,0xd6,0,4,0,0x38,0,2,0x24,0x1a,4,1}))
					throw Mismatch(0x16d30f);
				// Redirect incoming jumps, including the custom map path. The WAIT
				// at RADIO_SAVE_START is just four bytes and the continuation
				// immediately follows it. A seven-byte detour there breaks IF.
				byte[] signal = Jump(0x16d30f), reserve = Jump(NativeScript.ZMP_RESERVE);
				foreach (int ip in new int[]{0x16c2d7,0x16c403,0x16c58c,0x16c6d6,
					0x16c81d,0x16c963,0x16ca77,0x16cba9,0x16ccd1,0x16ce17,0x16cf84,
					0x16d0ac,0x16d1de,0x16d308,0x305727}) {
					if(!At(scm,ip,signal)) throw Mismatch(ip);
					Array.Copy(reserve,0,scm,ip,reserve.Length);
				}
				// A pending supply drop only disables its own row. The same
				// group waypoint action is available on both kinds of radio.
				if (!At(scm,0x1341cd,new byte[]{0xd6,0,4,0x16,0x38,0,2,0x70,0xd2,4,1}) ||
					!At(scm,0x134447,new byte[]{0xdb,8,3,4,0,4,0}) ||
					!At(scm,0x1344dc,new byte[]{0xdb,8,3,4,0,4,0}) ||
					!At(scm,0x13463d,new byte[]{0xd7,8,3,4,0,2,0xd4,0xe3}))
					throw Mismatch(0x134447);
				Array.Copy(Jump(0x1341f6),0,scm,0x1341cd,7);
				Array.Copy(Jump(NativeScript.ZMP_FM),0,scm,0x134447,7);
				Array.Copy(Jump(NativeScript.ZMP_FM),0,scm,0x1344dc,7);
				Array.Copy(Jump(NativeScript.ZMP_FM_INPUT),0,scm,0x13463d,7);
				if(!At(scm,0x12f73f,new byte[]{0xd6,0,4,7,0x3d,14,2,0xc0,0xcf})) throw Mismatch(0x12f73f);
				Array.Copy(Jump(NativeScript.ZMP_PACK),0,scm,0x12f73f,7);
				if(!At(scm,0x12f932,new byte[]{0xd6,0,4,7,0x3d,14,2,0xe0,0xcf}) ||
					!At(scm,0x12faab,new byte[]{0xd6,0,4,6,0x3d,14,2,0xe4,0xcf})) throw Mismatch(0x12f932);
				Array.Copy(Jump(NativeScript.ZMP_FOOD),0,scm,0x12f932,7);
				Array.Copy(Jump(NativeScript.ZMP_CAR_FOOD),0,scm,0x12faab,7);
			}
			if (mode==4 || mode==5) {
				// Random Survivors Versus.txt, PEOPLE_SPAWN_CHECK. In both arenas
				// every client runs the same PEPL_S slots. PANEL7 combines
				// the original survivor check with the server role. Keep
				// SAVESTATUS and the native WAIT loop intact.
				const int people=0x312a5e;
				if(!At(scm,people,new byte[]{0x42,0x80,2,8,0xc5,6,0,0,0,0,0x4d,0,1,0x4f,0x2a,0x31,0})) throw Mismatch(people);
				Array.Copy(new byte[]{0x38,0,2,0x10,0xca,1,0,0,0,0},0,scm,people,10);
				if (mode==4) {
					// The native distance check fails while Versus places the
					// respawning player in the sky, away from the arena.
					const int far=0x314b73;
					if (!At(scm,far,new byte[]{0x4d,0,1,5,0x6e,0x31,0})) throw Mismatch(far);
					Array.Copy(BitConverter.GetBytes(NativeScript.ZMP_VRS_LIFE),0,scm,far+3,4);
				}
			}
			if (mode==3) {
				if (!At(scm,0x52043,new byte[]{0xc1,9,4,0,0x12,5,9})) throw Mismatch(0x52043);
				Array.Copy(Jump(NativeScript.ZMP_HOLD),0,scm,0x52043,7);
				// Single-player GMD_HLD pauses the timer and waits inside the
				// warning loop. Show GAME103 and run its pickup/death checks,
				// then recheck the boundary on the next normal game tick.
				// One player outside the base cannot stall the team deadline.
				foreach (int key in new int[]{0xc2fb7,0xc305f,0xc310e,0xc31c4,
					0xc37ad,0xc3855,0xc3904,0xc39ba}) {
					int loop=key+44;
					int start=BitConverter.ToInt32(scm,loop+3);
					if (start<key-48 || start>=key || !At(scm,key,System.Text.Encoding.ASCII.GetBytes("GAME103"))
						|| !At(scm,start-4,new byte[]{0x96,3,4,1}) || !At(scm,loop,Jump(start))
						|| !At(scm,loop+7,new byte[]{0x96,3,4,0,0xbe,0})) throw Mismatch(key);
					scm[start-1]=0;
					Array.Copy(Jump(loop+13),0,scm,loop,7);
				}
			}
			// Match SALVAT's radio speech to its real eight-minute deadline.
			for(int i=0x16d7a0;i<0x16d880;i++)
				if(At(scm,i,new byte[]{4,0,2,0x18,0xe7,4}) && scm[i+6]>=3 && scm[i+6]<=6) scm[i+6]=8;
			if (mode < 0 || (mode >= Start.Length && mode != 9)) throw new Exception(Launcher.T("Неизвестный режим", "Unknown game mode"));
			int index=mode==9 ? 6 : mode;
			int target=Start[index];
			if (index!=6) {
				if (!At(scm,target,new byte[]{0xe6,3,0xda,8,2,0x78,0xca,0xbe,0})) throw Mismatch(target);
				target+=9;
			}
			// 06D2 uses a length-prefixed 7-byte string, with no padding before the next opcode.
			foreach (int pos in new int[]{0x38c981,0x38c98f,0x38c99d,0x38c9ab,0x38c9b9}) {
				if (!At(scm,pos-2,System.Text.Encoding.ASCII.GetBytes("\x0e\x07GAME630"))) throw Mismatch(pos);
				Array.Copy(System.Text.Encoding.ASCII.GetBytes("ZEMPTY0"),0,scm,pos,7);
			}
			foreach (Patch p in Patches)
			{
				if (At(scm, p.At, p.New)) continue;
				if (!At(scm, p.At, p.Orig)) throw Mismatch(p.At);
				Array.Copy(p.New, 0, scm, p.At, p.New.Length);

			}
			// 25@ tells the native setup to use the server's defaults.
			Array.Copy(Jump(target),0,scm,0x43f7b,7);
			if (ModeAt >= scm.Length || !At(scm, ModeAt - ModeHead.Length, ModeHead)) throw Mismatch(ModeAt);
			if (ParamAt >= scm.Length || !At(scm, ParamAt - ParamHead.Length, ParamHead)) throw Mismatch(ParamAt);
			byte number = (byte)(mode==1 ? 2 : mode==2 ? 1 : mode);
			byte param = modeParam != -128
				? (byte)(sbyte)Math.Max(-127, Math.Min(127, modeParam))
				: (byte)(number == 0 || number == 1 ? 0xFF : 0);
			if (scm[ModeAt] != number || scm[ParamAt] != param)
			{
				scm[ModeAt] = number;
				scm[ParamAt] = param;

			}
			// Isolate all SCM writes from single-player settings. Server progress
			// uses ZAMP.set, the game's per-session settings use ZAMS.set.
			var ascii = System.Text.Encoding.ASCII;
			string source = ascii.GetString(scm);
			var paths = System.Text.RegularExpressions.Regex.Matches(source, @"(?i)saves[/\\]ZACM\.set");
			var counter = new System.Text.RegularExpressions.Regex(
				@"(?i)\G\x0e\x03SCR\x0e[\s\S](?:STATS_|ACHIEVEMENT[0-9]+_GOT|SALVATION_POINT|MUTATION(?:\d+)?_GOT|LORE_TAPE\d+_GOT|PACKAGES_\w+_GOT|TOTAL_SPAWNS)");
			foreach (System.Text.RegularExpressions.Match m in paths) {
				string name=counter.IsMatch(source,m.Index+m.Length) ? "ZAMP" : "ZAMS";
				Array.Copy(ascii.GetBytes(name),0,scm,m.Index+6,4);
			}
			// A native round also deletes and recreates these temporary saves.
			// Preserve byte lengths, otherwise SCM label addresses would move.
			foreach (System.Text.RegularExpressions.Match m in System.Text.RegularExpressions.Regex.Matches(
				source,@"(?i)(?:data|saves)[/\\](survival\.set|survsettings\.temp|GTAZAsf[0-9]\.c)")) {
				string name=m.Groups[1].Value;
				// Separate the network session from all single-player save slots.
				string dest=name.StartsWith("GTA",StringComparison.OrdinalIgnoreCase) ? "ZMP" + name.Substring(3)
					: name.StartsWith("survival",StringComparison.OrdinalIgnoreCase) ? "zamp_sur.set" : "zampsettings.temp";
				if(name.Length!=dest.Length) throw Mismatch(m.Index);
				Array.Copy(ascii.GetBytes(dest),0,scm,m.Groups[1].Index,dest.Length);
			}
			scm=AddSession(scm);
			string temp=path+".zamp-next";
			File.WriteAllBytes(temp,scm);
			File.WriteAllText(path+".zamp-hash",Fingerprint(scm));
			File.Replace(temp,path,path+".zamp-original");
		}

		static Exception Mismatch(int at)
		{
			return new Exception(string.Format(
				Launcher.T("main.scm другой версии (байты на 0x{0:X} не совпадают). Нужна та же сборка Zombie Andreas Complete, что у хоста.", "Incompatible main.scm at 0x{0:X}. Use the same build of Zombie Andreas Complete as the server host."), at));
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
