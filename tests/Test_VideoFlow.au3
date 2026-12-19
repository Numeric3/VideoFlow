#Region ; Test_VideoFlow : headless unit tests of the VideoFlow core.
;
; Usage:  AutoIt3.exe Test_VideoFlow.au3
; Exit:   0 = all checks passed, 1 = at least one failure.
; A detailed log is written next to this script (Test_VideoFlow.log).
#EndRegion

#include "../VideoFlow.au3"

Global $iPass = 0, $iFail = 0
Global $hLog = FileOpen(@ScriptDir & "\Test_VideoFlow.log", 2)

LogLine("VideoFlow " & _VF_Version() & " - " & (@AutoItX64 ? "x64" : "x86") & " - AutoIt " & @AutoItVersion)

; ---------------------------------------------------------------- RNG
Local $iR1 = _VF_RngSeed(42), $iR2 = _VF_RngSeed(42)
Local $bSame = True
For $k = 1 To 10
	If _VF_RngNext($iR1) <> _VF_RngNext($iR2) Then $bSame = False
Next
Check($bSame, "RNG: the same seed gives the same sequence")

Local $iR3 = _VF_RngSeed(43)
Check(_VF_RngNext($iR3) <> _VF_RngNext(_VF_RngSeed(42)), "RNG: a different seed gives a different sequence")

Local $iR4 = _VF_RngSeed(7), $bRange = True
For $k = 1 To 1000
	Local $iV = _VF_RngNext($iR4)
	If $iV < 0 Or $iV > 4294967295 Then $bRange = False
Next
Check($bRange, "RNG: 1000 values stay in 0..0xFFFFFFFF")

Local $iR5 = _VF_RngSeed(7), $bFloat = True
For $k = 1 To 1000
	Local $fV = _VF_RngFloat($iR5)
	If $fV < 0 Or $fV >= 1 Then $bFloat = False
Next
Check($bFloat, "RNG: 1000 floats stay in [0, 1)")

Check(_VF_RngSeed(0) <> 0, "RNG: seed 0 is replaced by a non-zero state")

Local $iR6 = _VF_RngSeed(99), $bRange2 = True
For $k = 1 To 1000
	Local $fV = _VF_RngRange($iR6, -5, 5)
	If $fV < -5 Or $fV >= 5 Then $bRange2 = False
Next
Check($bRange2, "RNG: _VF_RngRange stays in [-5, 5)")

; ---------------------------------------------------------------- field
Local $iCols = 8, $iRows = 4, $iCells = $iCols * $iRows
Local $tDib = DllStructCreate("uint[" & $iCells & "]")

; all white -> luminance 1 everywhere, zero gradient
For $k = 1 To $iCells
	DllStructSetData($tDib, 1, 0xFFFFFFFF, $k)
Next
Local $aField = _VF_FieldCreate($iCols, $iRows)
Check(_VF_FieldFromDib($tDib, $aField, $iCols, $iRows) = 1, "Field: from a white DIB")
CheckNear($aField[0 * $VF_F_STRIDE + $VF_F_LUM], 1, 0.001, "Field: white is luminance 1")
Check(_VF_FieldGradient($aField, $iCols, $iRows) = 1, "Field: gradient of a flat picture")
CheckNear($aField[($iRows / 2 * $iCols + 4) * $VF_F_STRIDE + $VF_F_GX], 0, 1e-9, "Field: flat picture has zero GX")
CheckNear($aField[($iRows / 2 * $iCols + 4) * $VF_F_STRIDE + $VF_F_GY], 0, 1e-9, "Field: flat picture has zero GY")

; left half black, right half white -> positive GX at the border, zero GY
For $r = 0 To $iRows - 1
	For $c = 0 To $iCols - 1
		DllStructSetData($tDib, 1, $c < $iCols / 2 ? 0xFF000000 : 0xFFFFFFFF, $r * $iCols + $c + 1)
	Next
Next
_VF_FieldFromDib($tDib, $aField, $iCols, $iRows)
_VF_FieldGradient($aField, $iCols, $iRows)
CheckNear($aField[0 * $VF_F_STRIDE + $VF_F_LUM], 0, 0.001, "Field: black is luminance 0")
Check($aField[(1 * $iCols + 3) * $VF_F_STRIDE + $VF_F_GX] > 0, "Field: GX > 0 on a dark-to-light left edge")
CheckNear($aField[(1 * $iCols + 3) * $VF_F_STRIDE + $VF_F_GX], 0.5, 1e-9, "Field: GX is +0.5 on the left of the edge")
CheckNear($aField[(1 * $iCols + 4) * $VF_F_STRIDE + $VF_F_GX], 0.5, 1e-9, "Field: GX is +0.5 on the right of the edge")
CheckNear($aField[(1 * $iCols + 0) * $VF_F_STRIDE + $VF_F_GX], 0, 1e-9, "Field: GX is 0 far from the edge")
CheckNear($aField[(1 * $iCols + 3) * $VF_F_STRIDE + $VF_F_GY], 0, 1e-9, "Field: vertical edge has zero GY")
CheckNear(_VF_FieldMax($aField, $iCols, $iRows), 1, 0.001, "Field: max luminance is 1")

; top half black, bottom half white -> positive GY at the border
For $r = 0 To $iRows - 1
	For $c = 0 To $iCols - 1
		DllStructSetData($tDib, 1, $r < $iRows / 2 ? 0xFF000000 : 0xFFFFFFFF, $r * $iCols + $c + 1)
	Next
Next
_VF_FieldFromDib($tDib, $aField, $iCols, $iRows)
_VF_FieldGradient($aField, $iCols, $iRows)
Check($aField[(1 * $iCols + 2) * $VF_F_STRIDE + $VF_F_GY] > 0, "Field: GY > 0 on a dark-to-light top edge")
CheckNear($aField[(1 * $iCols + 2) * $VF_F_STRIDE + $VF_F_GX], 0, 1e-9, "Field: horizontal edge has zero GX")

; ---------------------------------------------------------------- sampling
; a 2x2 field with the four corners 0, 0.25, 0.5, 0.75
Local $aF2[2 * 2 * $VF_F_STRIDE]
$aF2[0 * $VF_F_STRIDE] = 0
$aF2[1 * $VF_F_STRIDE] = 0.25
$aF2[2 * $VF_F_STRIDE] = 0.5
$aF2[3 * $VF_F_STRIDE] = 0.75
Local $fL, $fX, $fY
_VF_FieldSample($aF2, 2, 2, 0, 0, $fL, $fX, $fY)
CheckNear($fL, 0, 1e-9, "Sample: corner (0,0)")
_VF_FieldSample($aF2, 2, 2, 1, 0, $fL, $fX, $fY)
CheckNear($fL, 0.25, 1e-9, "Sample: corner (1,0)")
_VF_FieldSample($aF2, 2, 2, 0, 1, $fL, $fX, $fY)
CheckNear($fL, 0.5, 1e-9, "Sample: corner (0,1)")
_VF_FieldSample($aF2, 2, 2, 1, 1, $fL, $fX, $fY)
CheckNear($fL, 0.75, 1e-9, "Sample: corner (1,1)")
_VF_FieldSample($aF2, 2, 2, 0.5, 0, $fL, $fX, $fY)
CheckNear($fL, 0.125, 1e-9, "Sample: midpoint is the average")
_VF_FieldSample($aF2, 2, 2, -3, 7, $fL, $fX, $fY)
CheckNear($fL, 0.5, 1e-9, "Sample: positions are clamped to (0,1)")

; ---------------------------------------------------------------- particles
Local $iCount = 100
Local $aP = _VF_ParticlesCreate($iCount, 1234)
Check(UBound($aP) = $iCount * $VF_P_STRIDE, "Particles: flat array of count * stride")
Local $bInit = True
For $k = 0 To $iCount - 1
	Local $i = $k * $VF_P_STRIDE
	If $aP[$i + $VF_P_X] < 0 Or $aP[$i + $VF_P_X] >= 1 Then $bInit = False
	If $aP[$i + $VF_P_Y] < 0 Or $aP[$i + $VF_P_Y] >= 1 Then $bInit = False
	If $aP[$i + $VF_P_LIFE] <= 0 Or $aP[$i + $VF_P_LIFE] > $aP[$i + $VF_P_LIFE0] Then $bInit = False
	If $aP[$i + $VF_P_COL] < 0 Or $aP[$i + $VF_P_COL] > 7 Then $bInit = False
Next
Check($bInit, "Particles: initial positions, lives and colours are valid")

; determinism: two identical systems stepped 50 times must stay identical
Local $aPA = _VF_ParticlesCreate($iCount, 777), $aPB = _VF_ParticlesCreate($iCount, 777)
Local $iRA = _VF_RngSeed(5), $iRB = _VF_RngSeed(5)
For $s = 1 To 50
	_VF_ParticlesStep($aPA, $iCount, $aField, $iCols, $iRows, $iRA, 0.5, 0.2)
	_VF_ParticlesStep($aPB, $iCount, $aField, $iCols, $iRows, $iRB, 0.5, 0.2)
Next
Local $bDet = True
For $k = 0 To UBound($aPA) - 1
	If $aPA[$k] <> $aPB[$k] Then $bDet = False
Next
Check($bDet, "Particles: same seed and same steps give the same state")

; bounds and invariants after many steps with a strong field
Local $iR7 = _VF_RngSeed(11), $bInv = True
For $s = 1 To 300
	_VF_ParticlesStep($aP, $iCount, $aField, $iCols, $iRows, $iR7, 1.0, 0.5, 0.92)
Next
For $k = 0 To $iCount - 1
	Local $i = $k * $VF_P_STRIDE
	If $aP[$i + $VF_P_X] < 0 Or $aP[$i + $VF_P_X] >= 1 Then $bInv = False
	If $aP[$i + $VF_P_Y] < 0 Or $aP[$i + $VF_P_Y] >= 1 Then $bInv = False
	If $aP[$i + $VF_P_LIFE] <= 0 Then $bInv = False
	If Sqrt($aP[$i + $VF_P_VX] ^ 2 + $aP[$i + $VF_P_VY] ^ 2) > 0.0200001 Then $bInv = False
Next
Check($bInv, "Particles: positions, lives and the speed clamp hold after 300 steps")

; damping: with a flat field, speed only decreases
Local $aFlat = _VF_FieldCreate(4, 4), $aPD = _VF_ParticlesCreate(20, 99), $iR8 = _VF_RngSeed(3)
_VF_FieldGradient($aFlat, 4, 4)
Local $aSt0 = _VF_ParticlesStats($aPD, 20)
Local $fSpeed0 = $aSt0[0]
For $s = 1 To 10
	_VF_ParticlesStep($aPD, 20, $aFlat, 4, 4, $iR8, 0, 0, 0.5)
Next
Local $aSt1 = _VF_ParticlesStats($aPD, 20)
Check($aSt1[0] <= $fSpeed0, "Particles: damping never increases the speed in a flat field")

; respawn: a particle with 1 step of life left is reborn with a full life
Local $aPR[1 * $VF_P_STRIDE]
$aPR[$VF_P_X] = 0.5
$aPR[$VF_P_Y] = 0.5
$aPR[$VF_P_LIFE] = 1
$aPR[$VF_P_LIFE0] = 1
Local $iR9 = _VF_RngSeed(8)
_VF_ParticlesStep($aPR, 1, $aField, $iCols, $iRows, $iR9)
Check($aPR[$VF_P_LIFE] > 1, "Particles: a dead particle is respawned with a fresh life")
Check($aPR[$VF_P_X] >= 0 And $aPR[$VF_P_X] < 1, "Particles: a respawned particle is inside the unit square")

; stats
Local $aSt = _VF_ParticlesStats($aP, $iCount)
Check(UBound($aSt) = 2, "Stats: two values returned")
Check($aSt[0] >= 0 And $aSt[1] >= 0, "Stats: speed and life ratio are non-negative")

; argument checks
Local $aBad = _VF_ParticlesCreate(0, 1)
Check(@error = 1 And Not IsArray($aBad), "Args: a zero count is refused")
_VF_FieldSample($aF2, 1, 1, 0, 0, $fL, $fX, $fY)
Check(@error = 1, "Args: a 1x1 field is refused")

; the step follows the field: a uniform positive GX pushes every particle right
Local $aFUniform = _VF_FieldCreate(4, 4)
For $k = 0 To 4 * 4 - 1
	$aFUniform[$k * $VF_F_STRIDE + $VF_F_GX] = 1
Next
Local $aPU = _VF_ParticlesCreate(10, 5), $iRU = _VF_RngSeed(1)
_VF_ParticlesStep($aPU, 10, $aFUniform, 4, 4, $iRU, 1.0, 0.0, 1.0, 100)
Local $bRight = True
For $k = 0 To 9
	If $aPU[$k * $VF_P_STRIDE + $VF_P_VX] <= 0 Then $bRight = False
Next
Check($bRight, "Particles: a uniform positive GX pushes every particle right")

; ---------------------------------------------------------------- summary
LogLine("")
LogLine($iPass & " passed, " & $iFail & " failed")
FileClose($hLog)
ConsoleWrite($iPass & " passed, " & $iFail & " failed" & @CRLF)
Exit $iFail > 0 ? 1 : 0

Func Check($bCond, $sName)
	If $bCond Then
		$iPass += 1
		LogLine("PASS  " & $sName)
	Else
		$iFail += 1
		LogLine("FAIL  " & $sName)
	EndIf
EndFunc   ;==>Check

Func CheckNear($fA, $fB, $fTol, $sName)
	Check(Abs($fA - $fB) <= $fTol, $sName & "  [" & Round($fA, 5) & " ~ " & Round($fB, 5) & "]")
EndFunc   ;==>CheckNear

Func LogLine($s)
	FileWriteLine($hLog, $s)
EndFunc   ;==>LogLine
