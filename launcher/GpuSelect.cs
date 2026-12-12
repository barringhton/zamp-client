using System;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace Zamp
{
	// Which GPU runs the game on a machine with two (a laptop's integrated and
	// discrete ones). Windows keeps the choice per exe, as Settings > Display >
	// Graphics does: GpuPreference 0 lets Windows decide, 1 is its
	// power-saving adapter, 2 its high-performance one. On Intel's integrated
	// GPUs D3D9 goes through d3d9on12, which leaks under RealSkybox.
	public static class GpuSelect
	{
		const string Key = @"Software\Microsoft\DirectX\UserGpuPreferences";
		const int MinimumPower = 1, HighPerformance = 2;
		const uint SoftwareAdapter = 2;

		static readonly Guid Factory6 = new Guid("c1b6694f-ff09-44a9-b03c-77900a0a1d17");
		static readonly Guid Adapter1 = new Guid("29038f61-3839-4626-91fd-086879011a05");

		[DllImport("dxgi.dll")]
		static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);

		[UnmanagedFunctionPointer(CallingConvention.StdCall)]
		delegate uint ReleaseFn(IntPtr self);
		[UnmanagedFunctionPointer(CallingConvention.StdCall)]
		delegate int EnumByPreferenceFn(IntPtr self, uint index, int preference, ref Guid riid, out IntPtr adapter);
		[UnmanagedFunctionPointer(CallingConvention.StdCall)]
		delegate int GetDesc1Fn(IntPtr self, IntPtr desc);

		static T Method<T>(IntPtr obj, int slot) where T : class
		{
			IntPtr vtbl = Marshal.ReadIntPtr(obj);
			return Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vtbl, slot * IntPtr.Size), typeof(T)) as T;
		}

		static void Release(IntPtr obj)
		{
			Method<ReleaseFn>(obj, 2)(obj);
		}

		// IDXGIFactory6::EnumAdapterByGpuPreference is vtable slot 29,
		// IDXGIAdapter1::GetDesc1 slot 10.
		static string First(IntPtr factory, int preference)
		{
			var enumerate = Method<EnumByPreferenceFn>(factory, 29);
			IntPtr desc = Marshal.AllocHGlobal(512);
			try
			{
				for (uint i = 0; i < 8; i++)
				{
					Guid riid = Adapter1;
					IntPtr adapter;
					if (enumerate(factory, i, preference, ref riid, out adapter) < 0) return null;
					int hr = Method<GetDesc1Fn>(adapter, 10)(adapter, desc);
					Release(adapter);
					if (hr < 0) continue;
					// DXGI_ADAPTER_DESC1: Description[128], 4 UINTs, 3 SIZE_Ts, LUID, Flags
					uint flags = (uint)Marshal.ReadInt32(desc, 272 + 3 * IntPtr.Size + 8);
					if ((flags & SoftwareAdapter) != 0) continue;
					return Marshal.PtrToStringUni(desc, 128).TrimEnd('\0').Trim();
				}
				return null;
			}
			finally { Marshal.FreeHGlobal(desc); }
		}

		// The power-saving and high-performance adapters, or false when they
		// are the same one or Windows is too old to tell.
		public static bool Adapters(out string saving, out string fast)
		{
			saving = fast = null;
			try
			{
				Guid riid = Factory6;
				IntPtr factory;
				if (CreateDXGIFactory1(ref riid, out factory) < 0) return false;
				try
				{
					saving = First(factory, MinimumPower);
					fast = First(factory, HighPerformance);
				}
				finally { Release(factory); }
			}
			catch (Exception) { return false; }
			return saving != null && fast != null && saving != fast;
		}

		// -1 when the value is missing or one this launcher does not offer.
		public static int Get(string exe)
		{
			using (var k = Registry.CurrentUser.OpenSubKey(Key))
			{
				string v = k == null ? null : k.GetValue(exe) as string;
				if (v == null) return 0;
				var m = Regex.Match(v, @"GpuPreference=(\d+);");
				int pref;
				if (!m.Success || !int.TryParse(m.Groups[1].Value, out pref) || pref > HighPerformance) return -1;
				return pref;
			}
		}

		// Keeps whatever else Windows stored for the exe (SwapEffectUpgradeEnable=...).
		public static void Set(string exe, int pref)
		{
			using (var k = Registry.CurrentUser.CreateSubKey(Key))
			{
				string v = k.GetValue(exe) as string ?? "";
				string token = "GpuPreference=" + pref + ";";
				v = Regex.IsMatch(v, @"GpuPreference=\d+;") ? Regex.Replace(v, @"GpuPreference=\d+;", token) : v + token;
				k.SetValue(exe, v, RegistryValueKind.String);
			}
		}
	}
}