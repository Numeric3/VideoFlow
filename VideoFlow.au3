#Region ; VideoFlow : a video-reactive particle engine.
;
; The core library: everything here is pure AutoIt, with no GUI and no drawing,
; so it can be unit-tested headless (see tests\Test_VideoFlow.au3).
;
;   1. a deterministic 32-bit xorshift RNG (_VF_Rng*), so a run is reproducible;
;   2. a luminance field built from a video frame (_VF_Field*): the frame is
;      downsampled by GDI into a small DIB, each cell is one luminance value,
;      then a Sobel-like central difference gives the gradient of each cell;
;   3. a particle system (_VF_Particles*) advected by that gradient field
;      (with an optional swirl), stored as a flat SoA array for speed.
;
; Why a flat array: AutoIt indexes 2D arrays through a slower path, and the
; per-particle hot loop touches the same seven values every frame - a flat
; array with explicit strides is measurably faster and stays cache-friendly.
#EndRegion

#include-once

Global Const $VF_VERSION = "1.0.0"

; particle layout: 7 values per particle in one flat array
Global Const $VF_P_STRIDE = 7
Global Const $VF_P_X = 0 ; position, normalised 0..1
Global Const $VF_P_Y = 1
Global Const $VF_P_VX = 2 ; velocity, normalised units per step
Global Const $VF_P_VY = 3
Global Const $VF_P_LIFE = 4 ; remaining life, in steps
Global Const $VF_P_LIFE0 = 5 ; life at birth
Global Const $VF_P_COL = 6 ; colour index 0..7

; field layout: 3 values per cell in one flat array
Global Const $VF_F_STRIDE = 3
Global Const $VF_F_LUM = 0 ; luminance 0..1
Global Const $VF_F_GX = 1 ; horizontal gradient, in luminance per cell
Global Const $VF_F_GY = 2 ; vertical gradient

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_Version
; Description ...: Returns the version of the VideoFlow core.
; Syntax ........: _VF_Version()
; Return values .: The version string, e.g. "1.0.0".
; Author ........: Numeric1
; ===============================================================================================================================
Func _VF_Version()
	Return $VF_VERSION
EndFunc   ;==>_VF_Version

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_RngSeed
; Description ...: Normalises a seed for the xorshift generator (zero is not a valid state).
; Syntax ........: _VF_RngSeed([$iSeed = 1])
; Parameters ....: $iSeed - Any integer. Default: 1.
; Return values .: A non-zero 32-bit state to pass ByRef to _VF_RngNext / _VF_RngFloat / _VF_RngRange.
; Author ........: Numeric1
; Remarks .......: The generator is a 32-bit xorshift (13, 17, 5): fast, deterministic and
;                  good enough for particle scattering - it is NOT cryptographic.
;                  AutoIt bit operations work on signed 32-bit values: a result with bit 31
;                  set comes back negative (and the literal 0xFFFFFFFF is -1), so the state
;                  is normalised back to 0..0xFFFFFFFF after every operation - otherwise the
;                  right shift would sign-extend and _VF_RngFloat could return negative.
; ===============================================================================================================================
Func _VF_RngSeed($iSeed = 1)
	Local $iState = BitAND($iSeed, 0x7FFFFFFF)
	If $iState = 0 Then $iState = 0x9E3779B9
	Return $iState
EndFunc   ;==>_VF_RngSeed

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_RngNext
; Description ...: Advances the generator and returns the next 32-bit value.
; Syntax ........: _VF_RngNext(Byref $iState)
; Parameters ....: $iState - The state, updated in place (see _VF_RngSeed).
; Return values .: An integer in 0..0xFFFFFFFF.
; Author ........: Numeric1
; ===============================================================================================================================
Func _VF_RngNext(ByRef $iState)
	Local $i = $iState
	$i = BitXOR($i, BitShift($i, -13))
	$i = BitAND($i, 0x7FFFFFFF) + BitAND(BitShift($i, 31), 1) * 2147483648
	$i = BitXOR($i, BitShift($i, 17))
	$i = BitAND($i, 0x7FFFFFFF) + BitAND(BitShift($i, 31), 1) * 2147483648
	$i = BitXOR($i, BitShift($i, -5))
	$i = BitAND($i, 0x7FFFFFFF) + BitAND(BitShift($i, 31), 1) * 2147483648
	$iState = $i
	Return $i
EndFunc   ;==>_VF_RngNext

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_RngFloat
; Description ...: Returns the next value as a float.
; Syntax ........: _VF_RngFloat(Byref $iState)
; Parameters ....: $iState - The state, updated in place.
; Return values .: A float in [0, 1).
; Author ........: Numeric1
; ===============================================================================================================================
Func _VF_RngFloat(ByRef $iState)
	Return _VF_RngNext($iState) / 4294967296
EndFunc   ;==>_VF_RngFloat

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_RngRange
; Description ...: Returns the next value mapped to a float range.
; Syntax ........: _VF_RngRange(Byref $iState, $fMin, $fMax)
; Parameters ....: $iState - The state, updated in place.
;                  $fMin   - Lower bound (inclusive).
;                  $fMax   - Upper bound (exclusive).
; Return values .: A float in [$fMin, $fMax).
; Author ........: Numeric1
; ===============================================================================================================================
Func _VF_RngRange(ByRef $iState, $fMin, $fMax)
	Return $fMin + ($fMax - $fMin) * _VF_RngFloat($iState)
EndFunc   ;==>_VF_RngRange

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_FieldCreate
; Description ...: Creates an empty luminance/gradient field.
; Syntax ........: _VF_FieldCreate($iCols, $iRows)
; Parameters ....: $iCols - Grid width, cells.
;                  $iRows - Grid height, cells.
; Return values .: Success: the flat field array ($iCols * $iRows * $VF_F_STRIDE), zeros.
;                  Failure: an empty array, with @error set to 1 for a bad size.
; Author ........: Numeric1
; Related .......: _VF_FieldFromDib, _VF_FieldGradient
; ===============================================================================================================================
Func _VF_FieldCreate($iCols, $iRows)
	If $iCols < 2 Or $iRows < 2 Then Return SetError(1, 0, 0)
	Local $aField[$iCols * $iRows * $VF_F_STRIDE]
	Return $aField
EndFunc   ;==>_VF_FieldCreate

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_FieldFromDib
; Description ...: Fills the luminance channel from a top-down 32 bpp BGRA DIB.
; Syntax ........: _VF_FieldFromDib($tDib, $aField, $iCols, $iRows)
; Parameters ....: $tDib  - DllStruct "uint[...]" over the DIB bits, one row after the other.
;                  $aField - The field, ByRef, updated in place.
;                  $iCols - Grid width, matching the DIB width.
;                  $iRows - Grid height, matching the DIB height.
; Return values .: Success: 1. Failure: 0 with @error set (1 bad arguments, 2 struct access).
; Author ........: Numeric1
; Remarks .......: The DIB is expected at the FIELD resolution: the caller lets GDI
;                  (StretchDIBits) downsample the video frame into a small DIB first - reading
;                  every pixel through DllStructGetData would cost ~1.6 us per pixel, far too
;                  slow per frame. Luminance = ITU-R BT.601 (0.299 R + 0.587 G + 0.114 B).
; ===============================================================================================================================
Func _VF_FieldFromDib($tDib, ByRef $aField, $iCols, $iRows)
	If $iCols < 2 Or $iRows < 2 Then Return SetError(1, 0, 0)
	If UBound($aField) < $iCols * $iRows * $VF_F_STRIDE Then Return SetError(1, 0, 0)
	For $r = 0 To $iRows - 1
		Local $iRow = $r * $iCols
		For $c = 0 To $iCols - 1
			Local $iV = DllStructGetData($tDib, 1, $iRow + $c + 1)
			Local $iB = BitAND($iV, 0xFF), $iG = BitAND(BitShift($iV, 8), 0xFF), $iR = BitAND(BitShift($iV, 16), 0xFF)
			$aField[($iRow + $c) * $VF_F_STRIDE + $VF_F_LUM] = ($iR * 299 + $iG * 587 + $iB * 114) / 255000
		Next
	Next
	If @error Then Return SetError(2, @error, 0)
	Return 1
EndFunc   ;==>_VF_FieldFromDib

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_FieldGradient
; Description ...: Computes the gradient of the luminance channel (central differences).
; Syntax ........: _VF_FieldGradient(Byref $aField, $iCols, $iRows)
; Parameters ....: $aField - The field, updated in place.
;                  $iCols  - Grid width.
;                  $iRows  - Grid height.
; Return values .: Success: 1. Failure: 0 with @error set to 1 for bad arguments.
; Author ........: Numeric1
; Remarks .......: Edges use a one-sided difference; the result is in luminance per
;                  cell, so its magnitude grows with the contrast of the picture.
; ===============================================================================================================================
Func _VF_FieldGradient(ByRef $aField, $iCols, $iRows)
	If $iCols < 2 Or $iRows < 2 Then Return SetError(1, 0, 0)
	If UBound($aField) < $iCols * $iRows * $VF_F_STRIDE Then Return SetError(1, 0, 0)
	For $r = 0 To $iRows - 1
		Local $iRow = $r * $iCols
		Local $iR0 = $r > 0 ? $r - 1 : $r, $iR1 = $r < $iRows - 1 ? $r + 1 : $r
		Local $iRd = $iR1 - $iR0
		For $c = 0 To $iCols - 1
			Local $iC0 = $c > 0 ? $c - 1 : $c, $iC1 = $c < $iCols - 1 ? $c + 1 : $c
			Local $iCd = $iC1 - $iC0
			Local $i = ($iRow + $c) * $VF_F_STRIDE
			$aField[$i + $VF_F_GX] = ($aField[($iRow + $iC1) * $VF_F_STRIDE + $VF_F_LUM] - $aField[($iRow + $iC0) * $VF_F_STRIDE + $VF_F_LUM]) / $iCd
			$aField[$i + $VF_F_GY] = ($aField[($iR1 * $iCols + $c) * $VF_F_STRIDE + $VF_F_LUM] - $aField[($iR0 * $iCols + $c) * $VF_F_STRIDE + $VF_F_LUM]) / $iRd
		Next
	Next
	Return 1
EndFunc   ;==>_VF_FieldGradient

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_FieldMax
; Description ...: Returns the highest luminance of the field.
; Syntax ........: _VF_FieldMax($aField, $iCols, $iRows)
; Parameters ....: $aField - The field.
;                  $iCols  - Grid width.
;                  $iRows  - Grid height.
; Return values .: The maximum luminance (0..1), or 0 for an empty field.
; Author ........: Numeric1
; ===============================================================================================================================
Func _VF_FieldMax($aField, $iCols, $iRows)
	Local $fMax = 0
	For $k = 0 To $iCols * $iRows - 1
		Local $f = $aField[$k * $VF_F_STRIDE + $VF_F_LUM]
		If $f > $fMax Then $fMax = $f
	Next
	Return $fMax
EndFunc   ;==>_VF_FieldMax

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_FieldSample
; Description ...: Bilinear sample of the field at a normalised position.
; Syntax ........: _VF_FieldSample($aField, $iCols, $iRows, $fX, $fY, Byref $fLum, Byref $fGx, Byref $fGy)
; Parameters ....: $aField - The field.
;                  $iCols  - Grid width.
;                  $iRows  - Grid height.
;                  $fX     - Horizontal position, 0..1 (clamped).
;                  $fY     - Vertical position, 0..1 (clamped).
;                  $fLum   - Receives the interpolated luminance.
;                  $fGx    - Receives the interpolated horizontal gradient.
;                  $fGy    - Receives the interpolated vertical gradient.
; Return values .: Success: 1. Failure: 0 with @error set to 1 for bad arguments.
; Author ........: Numeric1
; Remarks .......: The three channels are interpolated from the four surrounding
;                  cells, so particles move smoothly across cell borders.
; ===============================================================================================================================
Func _VF_FieldSample($aField, $iCols, $iRows, $fX, $fY, ByRef $fLum, ByRef $fGx, ByRef $fGy)
	If $iCols < 2 Or $iRows < 2 Then Return SetError(1, 0, 0)
	If $fX < 0 Then
		$fX = 0
	ElseIf $fX > 1 Then
		$fX = 1
	EndIf
	If $fY < 0 Then
		$fY = 0
	ElseIf $fY > 1 Then
		$fY = 1
	EndIf
	Local $fC = $fX * ($iCols - 1), $fR = $fY * ($iRows - 1)
	Local $iC0 = Int($fC), $iR0 = Int($fR)
	Local $iC1 = $iC0 < $iCols - 1 ? $iC0 + 1 : $iC0
	Local $iR1 = $iR0 < $iRows - 1 ? $iR0 + 1 : $iR0
	Local $fTx = $fC - $iC0, $fTy = $fR - $iR0
	Local $i00 = ($iR0 * $iCols + $iC0) * $VF_F_STRIDE
	Local $i01 = ($iR0 * $iCols + $iC1) * $VF_F_STRIDE
	Local $i10 = ($iR1 * $iCols + $iC0) * $VF_F_STRIDE
	Local $i11 = ($iR1 * $iCols + $iC1) * $VF_F_STRIDE
	Local $fW00 = (1 - $fTx) * (1 - $fTy), $fW01 = $fTx * (1 - $fTy), $fW10 = (1 - $fTx) * $fTy, $fW11 = $fTx * $fTy
	$fLum = $aField[$i00 + $VF_F_LUM] * $fW00 + $aField[$i01 + $VF_F_LUM] * $fW01 + $aField[$i10 + $VF_F_LUM] * $fW10 + $aField[$i11 + $VF_F_LUM] * $fW11
	$fGx = $aField[$i00 + $VF_F_GX] * $fW00 + $aField[$i01 + $VF_F_GX] * $fW01 + $aField[$i10 + $VF_F_GX] * $fW10 + $aField[$i11 + $VF_F_GX] * $fW11
	$fGy = $aField[$i00 + $VF_F_GY] * $fW00 + $aField[$i01 + $VF_F_GY] * $fW01 + $aField[$i10 + $VF_F_GY] * $fW10 + $aField[$i11 + $VF_F_GY] * $fW11
	Return 1
EndFunc   ;==>_VF_FieldSample

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_ParticlesCreate
; Description ...: Creates a particle system scattered over the unit square.
; Syntax ........: _VF_ParticlesCreate($iCount, $iSeed)
; Parameters ....: $iCount - Number of particles.
;                  $iSeed  - RNG seed: the same seed and the same steps give the same state.
; Return values .: Success: the flat particle array ($iCount * $VF_P_STRIDE).
;                  Failure: an empty array, with @error set to 1 for a bad count.
; Author ........: Numeric1
; Related .......: _VF_ParticlesStep, _VF_P_STRIDE
; ===============================================================================================================================
Func _VF_ParticlesCreate($iCount, $iSeed)
	If $iCount < 1 Then Return SetError(1, 0, 0)
	Local $aP[$iCount * $VF_P_STRIDE]
	Local $iRng = _VF_RngSeed($iSeed)
	For $k = 0 To $iCount - 1
		Local $i = $k * $VF_P_STRIDE
		$aP[$i + $VF_P_X] = _VF_RngFloat($iRng)
		$aP[$i + $VF_P_Y] = _VF_RngFloat($iRng)
		$aP[$i + $VF_P_LIFE0] = 40 + Int(_VF_RngFloat($iRng) * 80)
		$aP[$i + $VF_P_LIFE] = _VF_RngFloat($iRng) * $aP[$i + $VF_P_LIFE0]
		$aP[$i + $VF_P_COL] = Int(_VF_RngFloat($iRng) * 8)
	Next
	Return $aP
EndFunc   ;==>_VF_ParticlesCreate

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_ParticlesStep
; Description ...: Advances the system one step: advect, damp, age and respawn.
; Syntax ........: _VF_ParticlesStep(Byref $aP, $iCount, $aField, $iCols, $iRows, Byref $iRng[, $fForce = 1.0[, $fSwirl = 0.0[, $fDamping = 0.92[, $fMaxSpeed = 0.02[, $fDt = 1.0]]]]])
; Parameters ....: $aP        - The particle array, updated in place.
;                  $iCount    - Number of particles.
;                  $aField    - The luminance/gradient field.
;                  $iCols     - Grid width used to build the field.
;                  $iRows     - Grid height used to build the field.
;                  $iRng      - RNG state, updated in place (keeps runs reproducible).
;                  $fForce    - Gradient attraction. Default: 1.0.
;                  $fSwirl    - Tangential force (perpendicular to the gradient). Default: 0.
;                  $fDamping  - Velocity kept per step, 0..1. Default: 0.92.
;                  $fMaxSpeed - Speed clamp, normalised units per step. Default: 0.02.
;                  $fDt       - Time step. Default: 1.0.
; Return values .: Success: 1. Failure: 0 with @error set to 1 for bad arguments.
; Author ........: Numeric1
; Remarks .......: Positions wrap around the edges (the unit square is a torus), so the
;                  particles never pile up on a border. A dead particle is respawned at a
;                  random position with a fresh life and colour, consuming the same RNG.
;                  Performance choices, measured on the reference machine: the (force, swirl)
;                  pair is computed once per CELL into a small array instead of once per
;                  particle, and the field is sampled at the nearest cell - the field is
;                  already a smoothly downsampled picture, so the bilinear version cost 2.5x
;                  more for no visible gain (500 particles: 18 ms vs 45 ms a step).
; ===============================================================================================================================
Func _VF_ParticlesStep(ByRef $aP, $iCount, $aField, $iCols, $iRows, ByRef $iRng, $fForce = 1.0, $fSwirl = 0.0, $fDamping = 0.92, $fMaxSpeed = 0.02, $fDt = 1.0)
	If $iCount < 1 Then Return SetError(1, 0, 0)
	If UBound($aP) < $iCount * $VF_P_STRIDE Then Return SetError(1, 0, 0)
	Local $iCells = $iCols * $iRows
	If UBound($aField) < $iCells * $VF_F_STRIDE Then Return SetError(1, 0, 0)
	; the acceleration per cell, computed once
	Local $aFx[$iCells], $aFy[$iCells]
	For $cell = 0 To $iCells - 1
		Local $fGx = $aField[$cell * $VF_F_STRIDE + $VF_F_GX], $fGy = $aField[$cell * $VF_F_STRIDE + $VF_F_GY]
		$aFx[$cell] = $fGx * $fForce - $fGy * $fSwirl
		$aFy[$cell] = $fGy * $fForce + $fGx * $fSwirl
	Next
	Local $fScaleX = $iCols - 1, $fScaleY = $iRows - 1
	For $k = 0 To $iCount - 1
		Local $i = $k * $VF_P_STRIDE
		Local $iC = Int($aP[$i + $VF_P_X] * $fScaleX + 0.5), $iR = Int($aP[$i + $VF_P_Y] * $fScaleY + 0.5)
		If $iC < 0 Then
			$iC = 0
		ElseIf $iC > $fScaleX Then
			$iC = $fScaleX
		EndIf
		If $iR < 0 Then
			$iR = 0
		ElseIf $iR > $fScaleY Then
			$iR = $fScaleY
		EndIf
		Local $iCell = $iR * $iCols + $iC
		Local $fVx = ($aP[$i + $VF_P_VX] + $aFx[$iCell] * $fDt) * $fDamping
		Local $fVy = ($aP[$i + $VF_P_VY] + $aFy[$iCell] * $fDt) * $fDamping
		Local $fSpeed = Sqrt($fVx * $fVx + $fVy * $fVy)
		If $fSpeed > $fMaxSpeed Then
			$fVx = $fVx / $fSpeed * $fMaxSpeed
			$fVy = $fVy / $fSpeed * $fMaxSpeed
		EndIf
		Local $fX = $aP[$i + $VF_P_X] + $fVx * $fDt
		Local $fY = $aP[$i + $VF_P_Y] + $fVy * $fDt
		If $fX < 0 Then
			$fX += 1
		ElseIf $fX >= 1 Then
			$fX -= 1
		EndIf
		If $fY < 0 Then
			$fY += 1
		ElseIf $fY >= 1 Then
			$fY -= 1
		EndIf
		Local $iLife = $aP[$i + $VF_P_LIFE] - 1
		If $iLife <= 0 Then
			$fX = _VF_RngFloat($iRng)
			$fY = _VF_RngFloat($iRng)
			$fVx = 0
			$fVy = 0
			$iLife = 40 + Int(_VF_RngFloat($iRng) * 80)
			$aP[$i + $VF_P_LIFE0] = $iLife
			$aP[$i + $VF_P_COL] = Int(_VF_RngFloat($iRng) * 8)
		EndIf
		$aP[$i + $VF_P_X] = $fX
		$aP[$i + $VF_P_Y] = $fY
		$aP[$i + $VF_P_VX] = $fVx
		$aP[$i + $VF_P_VY] = $fVy
		$aP[$i + $VF_P_LIFE] = $iLife
	Next
	Return 1
EndFunc   ;==>_VF_ParticlesStep

; #FUNCTION# ====================================================================================================================
; Name ..........: _VF_ParticlesStats
; Description ...: Averages speed and remaining life over the system, for a HUD.
; Syntax ........: _VF_ParticlesStats($aP, $iCount)
; Parameters ....: $aP     - The particle array.
;                  $iCount - Number of particles.
; Return values .: Success: array [average speed, average remaining life ratio].
;                  Failure: an empty array, with @error set to 1 for bad arguments.
; Author ........: Numeric1
; ===============================================================================================================================
Func _VF_ParticlesStats($aP, $iCount)
	If $iCount < 1 Then Return SetError(1, 0, 0)
	Local $fSpeed = 0, $fLife = 0
	For $k = 0 To $iCount - 1
		Local $i = $k * $VF_P_STRIDE
		$fSpeed += Sqrt($aP[$i + $VF_P_VX] * $aP[$i + $VF_P_VX] + $aP[$i + $VF_P_VY] * $aP[$i + $VF_P_VY])
		If $aP[$i + $VF_P_LIFE0] > 0 Then $fLife += $aP[$i + $VF_P_LIFE] / $aP[$i + $VF_P_LIFE0]
	Next
	Local $aOut[2] = [$fSpeed / $iCount, $fLife / $iCount]
	Return $aOut
EndFunc   ;==>_VF_ParticlesStats
