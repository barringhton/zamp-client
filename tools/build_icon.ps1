# Rebuild the Windows icon from the original outlines. No external fonts or images.
param(
    [string]$Output = (Join-Path $PSScriptRoot '..\launcher\Zamp.ico'),
    [string]$Preview
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.IO;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Collections.Generic;

public static class ZampMark {
    static PointF[] Points(params int[] xy) {
        var result = new PointF[xy.Length/2];
        for (int i=0; i<result.Length; ++i) result[i] = new PointF(xy[2*i],xy[2*i+1]);
        return result;
    }
    static void Fill(Graphics g,int rgb,params int[] xy) {
        using (var ink = new SolidBrush(Color.FromArgb(255,Color.FromArgb(rgb))))
            g.FillPolygon(ink, Points(xy));
    }
    static void Outline(Graphics g,GraphicsPath path,int rgb,float width) {
        using (var line=new Pen(Color.FromArgb(255,Color.FromArgb(rgb)),width)) {
            line.LineJoin=LineJoin.Bevel;
            g.DrawPath(line,path);
        }
    }
    static Bitmap Draw(int size) {
        Bitmap image=new Bitmap(size,size,PixelFormat.Format32bppArgb);
        using (Graphics g=Graphics.FromImage(image))
        using (var z=new GraphicsPath())
        using (var a=new GraphicsPath()) {
            bool small=size<=24;
            g.SmoothingMode=SmoothingMode.AntiAlias;
            g.PixelOffsetMode=PixelOffsetMode.Half;
            g.ScaleTransform(size/256f,size/256f);
            // Both letters remain visible even in the 16-pixel caption icon.
            z.AddPolygon(small ? Points(48,32, 144,32, 136,80, 72,176, 112,176,
                104,224, 16,224, 24,176, 88,80, 40,80) :
                Points(50,39, 149,39, 141,79, 69,176, 115,176, 107,217,
                    16,217, 24,176, 94,79, 42,79));
            a.AddPolygon(small ? Points(120,224, 176,32, 232,32, 240,224, 200,224,
                199,180, 172,180, 159,224) : Points(119,217, 178,39, 233,39,
                    240,217, 198,217, 198,179, 171,179, 160,217));
            a.AddPolygon(small ? Points(175,144, 200,72, 201,144) :
                Points(178,143, 198,77, 198,143));
            foreach(var letter in new[]{z,a}) Outline(g,letter,0xF5EBDD,small ? 30 : 26);
            foreach(var letter in new[]{z,a}) Outline(g,letter,0x181415,small ? 20 : 19);
            using (var red=new LinearGradientBrush(new Point(120,32),new Point(150,225),
                    Color.FromArgb(255,79,56), Color.FromArgb(211,30,26))) {
                g.FillPath(red,z);
                g.FillPath(red,a);
            }
            if (!small) {
                Fill(g,0xA41819,17,211, 102,211, 115,176, 107,217, 16,217);
                Fill(g,0xA41819,69,176, 60,181, 139,74, 149,39, 141,79);
                Fill(g,0xA41819,121,211, 157,211, 171,179, 160,217, 119,217);
                Fill(g,0xA41819,198,211, 234,211, 233,39, 240,217, 198,217);
                Fill(g,0xFF9163,50,39, 149,39, 49,43);
                Fill(g,0xFF9163,178,39, 233,39, 177,43);
                // Small cuts in the paint are omitted from the smallest frames.
                Fill(g,0x181415,74,38, 84,38, 60,65);
                Fill(g,0x181415,238,172, 240,183, 212,199);
                if(size>=48) {
                    Fill(g,0x181415,92,38, 98,38, 82,54);
                    Fill(g,0x181415,241,163, 243,168, 223,177);
                    Fill(g,0x181415,47,218, 37,218, 58,196);
                }
            }
        }
        return image;
    }
    static byte[] Frame(Bitmap image) {
        int n=image.Width;
        using (var stream=new MemoryStream())
        using (var w=new BinaryWriter(stream)) {
            if(n>=64) {
                image.Save(stream,ImageFormat.Png);
            } else {
                // A classic, bottom-up 32-bit DIB followed by a DWORD-aligned AND mask.
                int stride=((n+31)/32)*4;
                w.Write(40); w.Write(n); w.Write(n*2);
                w.Write((ushort)1); w.Write((ushort)32);
                w.Write(0); w.Write(n*n*4);
                w.Write(0); w.Write(0); w.Write(0); w.Write(0);
                byte[] mask=new byte[n*stride];
                for(int y=0;y<n;y++) for(int x=0;x<n;x++) {
                    var color=image.GetPixel(x,n-1-y);
                    w.Write(color.ToArgb());
                    if(color.A==0) mask[y*stride+(x/8)] |= (byte)(128>>(x%8));
                }
                w.Write(mask);
            }
            return stream.ToArray();
        }
    }
    public static void Write(string path,string preview) {
        int[] sizes={16,20,24,32,40,48,64,128,256};
        var images=new List<byte[]>();
        int offset=6+16*sizes.Length;
        using (var w=new BinaryWriter(File.Create(path))) {
            w.Write((ushort)0); w.Write((ushort)1); w.Write((ushort)sizes.Length);
            foreach(int n in sizes) using (var bmp=Draw(n)) {
                byte[] frame=Frame(bmp);
                w.Write((byte)(n%256)); w.Write((byte)(n%256)); w.Write((ushort)0);
                w.Write((ushort)1); w.Write((ushort)32); w.Write(frame.Length); w.Write(offset);
                offset+=frame.Length;
                images.Add(frame);
            }
            foreach(var frame in images) w.Write(frame);
        }
        if(!String.IsNullOrEmpty(preview)) using(var sheet=new Bitmap(600,280))
        using(var g=Graphics.FromImage(sheet)) {
            g.Clear(Color.FromArgb(32,31,31));
            using(var bmp=Draw(256)) g.DrawImageUnscaled(bmp,12,12);
            g.FillRectangle(Brushes.WhiteSmoke,280,140,320,140);
            int x=294;
            foreach(int n in new int[]{64,48,32,24,20,16}) using(var bmp=Draw(n)) {
                g.DrawImageUnscaled(bmp,x,70-n/2);
                g.DrawImageUnscaled(bmp,x,210-n/2);
                x+=n+17;
            }
            sheet.Save(preview,ImageFormat.Png);
        }
    }
}
'@
[ZampMark]::Write($Output,$Preview)
Get-Item -LiteralPath $Output | Select-Object Name, Length
