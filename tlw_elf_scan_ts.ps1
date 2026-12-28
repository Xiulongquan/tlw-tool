# tlw_elf_scan_ts.ps1 - locate the Time.timeScale slot offset in libunity.so
#
# Time.timeScale is NOT a plain static float. It is a field of the TimeManager
# object, which is obtained through a pointer array:
#
#   get_TimeManager:                  (array access helper)
#       MOV  w0, #7                   ADRP x8, <page>
#       B    array_access             ADD  x8, x8, #imm
#                                     LDR  x0, [x8, x0, LSL #3]   ; [7]
#                                     RET
#
#   get_timeScale:
#       BL   get_TimeManager          ; x0 = TimeManager*
#       LDR  s0, [x0, #0x1ac]         ; Time.timeScale
#       RET
#
# So the slot address is  array_base + index*8  and the value lives at
# *(slot) + 0x1ac.
#
# Usage:
#   powershell -File tlw_elf_scan_ts.ps1 libunity.so
#   powershell -File tlw_elf_scan_ts.ps1 libunity.so -List

param(
    [Parameter(Mandatory=$true, Position=0)]
    [string]$Path,
    [switch]$List
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Host "ERROR: file not found: $Path" -ForegroundColor Red
    exit 1
}

$full = (Resolve-Path -LiteralPath $Path).Path

$src = @'
using System;
using System.Collections.Generic;
using System.IO;

public class ElfScanTs
{
    public class Slot
    {
        public long ArrayBase;
        public int  Index;
        public long SlotVa;
        public long GetterVa;
        public Slot(long ab, int idx, long slot, long getter)
        { ArrayBase = ab; Index = idx; SlotVa = slot; GetterVa = getter; }
    }

    static long R32(byte[] b, int o)
    {
        return (long)((uint)(b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)));
    }
    static long R64(byte[] b, int o)
    {
        long lo = R32(b, o);
        long hi = R32(b, o + 4);
        return lo | (hi << 32);
    }
    static int R16(byte[] b, int o)
    {
        return b[o] | (b[o + 1] << 8);
    }

    static long BranchTarget(long insn, long va)
    {
        long imm26 = insn & 0x3FFFFFF;
        if ((imm26 & 0x2000000) != 0) imm26 -= 0x4000000;
        return va + imm26 * 4;
    }

    static bool TryMovImm(long insn, out int rd, out int imm)
    {
        rd = (int)(insn & 0x1F);
        imm = (int)((insn >> 5) & 0xFFFF);
        return (insn & 0xFF800000L) == 0x52800000L;
    }

    public static string Run(string path, out List<Slot> slots, out string err)
    {
        slots = new List<Slot>();
        err = null;

        byte[] b;
        try { b = File.ReadAllBytes(path); }
        catch (Exception e) { err = "read failed: " + e.Message; return null; }

        if (b.Length < 64 || b[0] != 0x7F || b[1] != 0x45 || b[2] != 0x4C || b[3] != 0x46)
        { err = "not an ELF file"; return null; }
        if (b[4] != 2) { err = "not ELF64"; return null; }

        int phoff = (int)R64(b, 0x20);
        int phentsz = R16(b, 0x36);
        int phnum = R16(b, 0x38);

        var loadOff = new List<long>();
        var loadVa = new List<long>();
        var loadSz = new List<long>();
        var loadFl = new List<long>();

        for (int i = 0; i < phnum; i++)
        {
            int o = phoff + i * phentsz;
            if (o + 56 > b.Length) break;
            if (R32(b, o) != 1) continue;
            loadOff.Add(R64(b, o + 8));
            loadVa.Add(R64(b, o + 16));
            loadSz.Add(R64(b, o + 32));
            loadFl.Add(R32(b, o + 4));
        }
        if (loadOff.Count == 0) { err = "no PT_LOAD"; return null; }

        Func<long, long> vaToOff = va =>
        {
            for (int i = 0; i < loadOff.Count; i++)
                if (va >= loadVa[i] && va < loadVa[i] + loadSz[i])
                    return loadOff[i] + (va - loadVa[i]);
            return -1L;
        };

        // ---- step 1: find timeScale getters: LDR s0,[x0,#0x1ac] ; RET ----
        var getters = new List<long>();

        for (int s = 0; s < loadOff.Count; s++)
        {
            if ((loadFl[s] & 1) == 0) continue;
            long start = loadOff[s];
            long size = loadSz[s];
            if (start + size > b.Length) size = b.Length - start;
            int n = (int)(size / 4);

            for (int i = 0; i + 1 < n; i++)
            {
                long insn = R32(b, (int)(start + i * 4));
                if ((insn & 0xFFC00000L) != 0xBD400000L) continue;   // LDR s
                int rt = (int)(insn & 0x1F);
                int rn = (int)((insn >> 5) & 0x1F);
                long imm12 = (insn >> 10) & 0xFFF;
                if (rt != 0 || rn != 0) continue;                    // s0, [x0]
                if (imm12 != 107) continue;                          // +0x1ac
                // The getter may be:
                //   LDR s0,[x0,#0x1ac] ; RET
                // or
                //   LDR s0,[x0,#0x1ac] ; LDR x30,[sp,#..] ; RET
                // so look ahead a few instructions for the RET.
                bool endsRet = false;
                for (int j = 1; j <= 4 && i + j < n; j++)
                {
                    long nxt = R32(b, (int)(start + (i + j) * 4));
                    if (nxt == 0xD65F03C0L) { endsRet = true; break; }
                    // a branch before RET means this is not a simple getter
                    if ((nxt & 0xFC000000L) == 0x14000000L) break;
                }
                if (endsRet)
                    getters.Add(loadVa[s] + i * 4);
            }
        }

        // ---- step 2: follow the BL to get_TimeManager, decode the index ----
        foreach (long gva in getters)
        {
            long goff = vaToOff(gva);
            if (goff < 0) continue;

            long blTarget = -1;
            for (int k = 1; k <= 8; k++)
            {
                long o = goff - k * 4;
                if (o < 0) break;
                long insn = R32(b, (int)o);
                if ((insn & 0xFC000000L) == 0x94000000L)   // BL
                {
                    blTarget = BranchTarget(insn, gva - k * 4);
                    break;
                }
            }
            if (blTarget < 0) continue;

            long t = blTarget;
            int idx = -1;
            for (int guard = 0; guard < 8; guard++)
            {
                long o = vaToOff(t);
                if (o < 0) break;
                long insn = R32(b, (int)o);
                int rd, imm;
                if (TryMovImm(insn, out rd, out imm) && rd == 0)
                {
                    idx = imm;
                    long nxt = R32(b, (int)(o + 4));
                    if ((nxt & 0xFC000000L) == 0x14000000L)
                        t = BranchTarget(nxt, t + 4);
                    break;
                }
                if ((insn & 0xFC000000L) == 0x14000000L) { t = BranchTarget(insn, t); continue; }
                break;
            }
            if (idx < 0) continue;

            // ---- step 3: decode array access ----
            long ao = vaToOff(t);
            if (ao < 0) continue;
            long page = 0;
            long arrBase = -1;
            for (int k = 0; k < 8; k++)
            {
                long insn = R32(b, (int)(ao + k * 4));
                long cur = t + k * 4;
                if ((insn & 0x9F000000L) == 0x90000000L)   // ADRP
                {
                    long immlo = (insn >> 29) & 0x3;
                    long immhi = (insn >> 5) & 0x7FFFF;
                    long im = (immhi << 2) | immlo;
                    if ((im & 0x100000L) != 0) im -= 0x200000L;
                    page = (cur & ~0xFFFL) + (im << 12);
                    continue;
                }
                if ((insn & 0xFFC00000L) == 0x91000000L)   // ADD xd, xn, #imm12
                {
                    long imm12 = (insn >> 10) & 0xFFF;
                    arrBase = page + imm12;
                    continue;
                }
                // LDR x0,[x8,x0,LSL #3]
                if ((insn & 0xFFE00000L) == 0xF8600000L)
                {
                    int rt = (int)(insn & 0x1F);
                    int rn = (int)((insn >> 5) & 0x1F);
                    int rm = (int)((insn >> 16) & 0x1F);
                    long shift = (insn >> 12) & 1;
                    if (rt == 0 && rn == 8 && rm == 0 && shift == 1 && arrBase >= 0)
                    {
                        long slot = arrBase + (long)idx * 8;
                        slots.Add(new Slot(arrBase, idx, slot, gva));
                    }
                }
            }
        }

        return "ok";
    }
}
'@

try {
    Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop
} catch {
    if ($_.Exception.Message -notmatch 'already exists') {
        Write-Host "ERROR: failed to compile helper" -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
}

$slots = $null
$err = $null
$r = [ElfScanTs]::Run($full, [ref]$slots, [ref]$err)

if ($r -ne 'ok') {
    Write-Host "ERROR: $err" -ForegroundColor Red
    exit 1
}

if ($List) {
    Write-Host "timeScale slot candidates: $($slots.Count)" -ForegroundColor Cyan
    foreach ($s in $slots) {
        Write-Host ("  slot=0x{0:x}  arr=0x{1:x}  idx={2}  getter=0x{3:x}" -f $s.SlotVa, $s.ArrayBase, $s.Index, $s.GetterVa) -ForegroundColor DarkGray
    }
}

if ($slots.Count -eq 0) {
    Write-Host "ERROR: could not locate Time.timeScale slot" -ForegroundColor Red
    exit 1
}

$uniq = $slots | Sort-Object SlotVa -Unique
$best = $uniq[0].SlotVa
$out = "0x" + $best.ToString('x')
Write-Host "slot offset: $out" -ForegroundColor Green
Write-Output $out
