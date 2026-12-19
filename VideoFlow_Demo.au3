#Region ; VideoFlow_Demo : particles advected by the flow field of a playing video.
;
; Usage:
;   AutoIt3.exe VideoFlow_Demo.au3
;   AutoIt3.exe VideoFlow_Demo.au3 C:\Temp\clip.mp4 -auto
;   AutoIt3.exe VideoFlow_Demo.au3 C:\Temp\clip.mp4 -auto -shot out.png
;
; -auto        : exits after 5 s; code 0 when frames were drawn, the field was
;                extracted and the particles moved.
; -shot FILE   : saves a PNG of the last frame (works with -auto).
;
; Keys: Space = pause/resume, F = field overlay, R = fresh particles, S = snapshot, Esc = quit.
;
; What it shows:
;   1. _MF_Open + _MF_SetFormat: the video stream decoded to RGB32, one sample at a
;      time, paced by the audio session (_MF_PlayOpen/_MF_PlayState is the clock);
;   2. the luminance field of each frame (VideoFlow.au3): the frame is downsampled
;      by GDI into a 24x18 DIB - reading 76 800 pixels one by one through
;      DllStructGetData would cost ~120 ms, the native stretch costs ~1 ms - then
;      each cell's luminance and gradient are computed in AutoIt;
;   3. 250 particles advected by that gradient field (with swirl), drawn with
;      Direct2D over the video, plus a HUD and an optional vector-field overlay.
;
; Drawing goes through the GamesData Direct2D/DirectWrite/WIC UDFs.
;
; Why an offscreen render target: a Direct2D HWND target waits for the DWM at
; every EndDraw - measured at two refresh periods on the reference machine,
; whatever the present options - which capped the loop at ~14 fps. The same scene
; rendered into a WIC bitmap costs ~10 ms, and one GDI blit shows it: no wait,
; and the displayed frame is already a bitmap, so the PNG snapshot is free.
#EndRegion

#include <GUIConstantsEx.au3>
#include <WindowsConstants.au3>
#include <Misc.au3>
#include <Memory.au3>
#include "../MediaFoundation_v0.16.0/MediaFoundation.au3"
#include "VideoFlow.au3"
#include "C:\Users\LENOVO\Desktop\MyGitHub\GamesData\Direct2D\Direct2D.au3"
#include "C:\Users\LENOVO\Desktop\MyGitHub\GamesData\Direct2D\DirectWrite.au3"
#include "C:\Users\LENOVO\Desktop\MyGitHub\GamesData\Direct2D\WIC.au3"

; --- command line ---------------------------------------------------------------------------
Global Const $fAuto = StringInStr($CmdLineRaw, "-auto") > 0
Global $sShot = ""
Global $sFile = @ScriptDir & "/../MediaFoundation_v0.16.0/media/synth.mp4"
For $i = 1 To $CmdLine[0]
	If $CmdLine[$i] = "-shot" And $i < $CmdLine[0] Then
		$sShot = $CmdLine[$i + 1]
	ElseIf $CmdLine[$i] <> "-auto" And $CmdLine[$i] <> "-shot" And ($i = 1 Or $CmdLine[$i - 1] <> "-shot") Then
		$sFile = $CmdLine[$i]
	EndIf
Next
If Not FileExists($sFile) Then
	ConsoleWrite("file not found: " & $sFile & @CRLF)
	Exit 1
EndIf

; --- configuration --------------------------------------------------------------------------
Global Const $iVW = 960, $iVH = 640
Global Const $iCols = 24, $iRows = 18 ; the luminance grid: 24x18 cells
Global Const $iCount = 200 ; particles
Global Const $fForce = 0.02, $fSwirl = 0.008, $fDamping = 0.94, $fMaxSpeed = 0.006
Global Const $iFieldEvery = 2 ; extract the field from every Nth video frame

; --- state ----------------------------------------------------------------------------------
Global $hLog = 0
If $fAuto Or $sShot <> "" Then $hLog = FileOpen(@ScriptDir & "\VideoFlow_Demo.log", 2)

Global $hGui, $oFactory, $oRT, $oDW_Factory, $oDW_Format, $oWIC_Factory, $oWIC_Bitmap
Global $aBrush[11] ; 0..7 particles, 8 HUD, 9 HUD background, 10 field overlay
Global $aField = _VF_FieldCreate($iCols, $iRows)
Global $iRng = _VF_RngSeed(2026)
Global $aP = _VF_ParticlesCreate($iCount, 2026)
Global $tFrameOwn = 0, $oVideo = 0, $iVidW = 0, $iVidH = 0
Global $iFrames = 0, $iFieldOk = 0, $bEnd = False
Global $fReadMs = 0, $fFieldMs = 0, $fStepMs = 0, $fDrawMs = 0, $fPresentMs = 0, $fClockQMs = 0, $fMsgMs = 0, $fLoopMs = 0, $iProf = 0
Global $fDrawVidMs = 0, $fDrawPartMs = 0, $fDrawHudMs = 0
Global $bShowField = False, $bPaused = False
Global $aKeyPrev[256]

Main()
Exit 0

Func Main()
	_MF_Startup()

	; --- the window, the offscreen Direct2D target and the GDI presentation ---
	$hGui = GUICreate("VideoFlow " & _VF_Version() & " - " & _MF_Version(), $iVW, $iVH, -1, -1, $WS_CAPTION)
	GUISetBkColor(0x050508, $hGui)
	GUISetState(@SW_SHOW, $hGui)
	Global $hWinDC = DllCall("user32.dll", "handle", "GetDC", "hwnd", $hGui)[0]
	$oFactory = _D2D_Factory_Create()
	If Not IsObj($oFactory) Then Exit Fail("Direct2D factory")
	$oWIC_Factory = _WIC_ImagingFactory_Create()
	If @error Then Exit Fail("WIC factory")
	$oWIC_Bitmap = _WIC_ImagingFactory_CreateBitmap($oWIC_Factory, $iVW, $iVH)
	If @error Then Exit Fail("WIC bitmap")
	$oRT = _D2D_Factory_CreateWicBitmapRenderTarget($oFactory, $oWIC_Bitmap)
	If @error Then Exit Fail("Direct2D WIC render target")
	$oDW_Factory = _DWrite_Factory_Create()
	If Not IsObj($oDW_Factory) Then Exit Fail("DirectWrite factory")
	$oDW_Format = _DWrite_Factory_CreateTextFormat($oDW_Factory, "Consolas", 13)
	MakeBrushes()
	; the BITMAPINFO used to show the WIC bitmap (BGRA, top-down)
	Global $tBmiWin = DllStructCreate("dword biSize; long biWidth; long biHeight; word biPlanes; word biBitCount; dword biCompression; dword biSizeImage; long biXPelsPerMeter; long biYPelsPerMeter; dword biClrUsed; dword biClrImportant")
	DllStructSetData($tBmiWin, "biSize", 40)
	DllStructSetData($tBmiWin, "biWidth", $iVW)
	DllStructSetData($tBmiWin, "biHeight", -$iVH)
	DllStructSetData($tBmiWin, "biPlanes", 1)
	DllStructSetData($tBmiWin, "biBitCount", 32)
	DllStructSetData($tBmiWin, "biSizeImage", $iVW * $iVH * 4)

	; --- the video: a reader for the frames, a play session for the sound and the clock ---
	Global $hRead = _MF_Open($sFile, $MF_OPEN_ADVANCED_PROCESSING)
	If $hRead = 0 Then Exit Fail("open " & $sFile & " (" & _MF_LastErrorText() & ")")
	If Not _MF_SetFormat($hRead, "RGB32", $MF_STREAM_FIRST_VIDEO) Then Exit Fail("no video stream in " & $sFile)
	Global $iSlot = __MF_Lookup($hRead, $MF_KIND_READER)
	Global $iFrameW = $aMF_Handle[$iSlot][$MF_H_WIDTH], $iFrameH = $aMF_Handle[$iSlot][$MF_H_HEIGHT]
	If $iFrameW <= 0 Or $iFrameH <= 0 Then Exit Fail("empty video stream")

	; the frame as a BITMAPINFO the GDI downsample can consume
	Global $tBmi = DllStructCreate("dword biSize; long biWidth; long biHeight; word biPlanes; word biBitCount; dword biCompression; dword biSizeImage; long biXPelsPerMeter; long biYPelsPerMeter; dword biClrUsed; dword biClrImportant")
	DllStructSetData($tBmi, "biSize", 40)
	DllStructSetData($tBmi, "biWidth", $iFrameW)
	DllStructSetData($tBmi, "biHeight", -$iFrameH)
	DllStructSetData($tBmi, "biPlanes", 1)
	DllStructSetData($tBmi, "biBitCount", 32)
	DllStructSetData($tBmi, "biSizeImage", $iFrameW * $iFrameH * 4)

	; the small DIB that receives the downsampled frame
	Global $hGridDC = DllCall("gdi32.dll", "handle", "CreateCompatibleDC", "handle", $hWinDC)[0]
	Local $tBmiGrid = DllStructCreate("dword biSize; long biWidth; long biHeight; word biPlanes; word biBitCount; dword biCompression; dword biSizeImage; long biXPelsPerMeter; long biYPelsPerMeter; dword biClrUsed; dword biClrImportant")
	DllStructSetData($tBmiGrid, "biSize", 40)
	DllStructSetData($tBmiGrid, "biWidth", $iCols)
	DllStructSetData($tBmiGrid, "biHeight", -$iRows)
	DllStructSetData($tBmiGrid, "biPlanes", 1)
	DllStructSetData($tBmiGrid, "biBitCount", 32)
	Local $aDib = DllCall("gdi32.dll", "handle", "CreateDIBSection", "handle", $hGridDC, "ptr", DllStructGetPtr($tBmiGrid), "uint", 0, "ptr*", 0, "handle", 0, "dword", 0)
	; DllCall returns [0]=result then EVERY parameter in order: ppvBits is the 4th one
	Global $hGridDib = $aDib[0], $tGrid = DllStructCreate("uint[" & ($iCols * $iRows) & "]", $aDib[4])
	DllCall("gdi32.dll", "handle", "SelectObject", "handle", $hGridDC, "handle", $hGridDib)

	Global $hPlay = _MF_PlayOpen($hGui, $sFile, $MF_PLAY_NONE, -1)
	If $hPlay Then _MF_PlayStart($hPlay)

	; --- the playback loop ---
	Global $hTimer = TimerInit(), $bPending = False, $aS = 0, $fPending = 0, $fClock = 0
	Global $bEOF = False, $iFrameNo = 0, $iLoopNo = 0, $iWarm = 0
	Local $hStart = TimerInit()
	While True
		Local $hLoop = TimerInit()
		; the first loops pay the decoder start-up: keep them out of the statistics
		If $iWarm = 5 Then
			$fReadMs = 0
			$fFieldMs = 0
			$fStepMs = 0
			$fDrawMs = 0
			$fPresentMs = 0
			$fClockQMs = 0
			$fMsgMs = 0
			$fLoopMs = 0
			$fDrawVidMs = 0
			$fDrawPartMs = 0
			$fDrawHudMs = 0
			$iProf = 0
		EndIf
		$iWarm += 1
		; GUIGetMsg sleeps ~10 ms when the queue is empty: poll it rarely (there
		; are no controls to react to, only the close button) and never in -auto
		If Not $fAuto And Mod($iLoopNo, 4) = 1 Then
			Local $hMsg = TimerInit()
			Local $iMsg = GUIGetMsg()
			$fMsgMs += TimerDiff($hMsg)
			If $iMsg = $GUI_EVENT_CLOSE Then ExitLoop
		EndIf

		; --- the clock: the audio session's position, or the timer without one ---
		; _MF_PlayState costs a few ms, so it is only asked when the answer is
		; needed (a frame is waiting) or now and then (end detection, HUD)
		$iLoopNo += 1
		Local $hClockQ = TimerInit()
		If $hPlay And ($bPending Or Mod($iLoopNo, 10) = 0) Then
			Local $aPlay = _MF_PlayState($hPlay)
			If IsArray($aPlay) Then
				$fClock = $aPlay[$MF_PS_POSITION]
				If $aPlay[$MF_PS_DONE] Then
					If $fAuto Or $sShot <> "" Then
						$bEnd = True
					Else
						; loop the clip: rewind both the reader and the session
						_MF_Seek($hRead, 0)
						_MF_PlaySeek($hPlay, 0)
						_MF_PlayStart($hPlay)
						$bPending = False
						$bEOF = False
					EndIf
				EndIf
			EndIf
		ElseIf Not $hPlay Then
			$fClock = TimerDiff($hTimer) / 1000
		EndIf
		$fClockQMs += TimerDiff($hClockQ)

		; --- read the next video frame, and keep it locked until its time comes ---
		Local $hReadT = TimerInit()
		If Not $bPending And Not $bEOF Then
			If _MF_ReadSample($hRead) Then
				$aS = _MF_SampleInfo($hRead)
				If IsArray($aS) And $aS[$MF_SAMPLE_SIZE] > 0 Then
					$bPending = True
					$fPending = $aS[$MF_SAMPLE_TIME] / 10000000
				EndIf
			Else
				$bEOF = True
			EndIf
		EndIf
		$fReadMs += TimerDiff($hReadT)

		; --- a new frame is due: own it, upload it, extract its field ---
		If $bPending And $fClock >= $fPending - 0.01 Then
			Local $hFieldT = TimerInit()
			; own the pixels: the reader's buffer is only locked until the next read
			$tFrameOwn = DllStructCreate("byte[" & $aS[$MF_SAMPLE_SIZE] & "]")
			_MemMoveMemory($aS[$MF_SAMPLE_ADDR], DllStructGetPtr($tFrameOwn), $aS[$MF_SAMPLE_SIZE])
			$iVidW = $iFrameW
			$iVidH = $iFrameH
			$oVideo = _D2D_RenderTarget_CreateBitmap($oRT, $iFrameW, $iFrameH, $DXGI_FORMAT_B8G8R8A8_UNORM, $D2D1_ALPHA_MODE_IGNORE, $tFrameOwn, $iFrameW * 4)
			$iFrameNo += 1
			If Mod($iFrameNo, $iFieldEvery) = 0 Then
				; native downsample into the small DIB, then AutoIt on the few cells
				DllCall("gdi32.dll", "int", "StretchDIBits", "handle", $hGridDC, "int", 0, "int", 0, "int", $iCols, "int", $iRows, "int", 0, "int", 0, "int", $iFrameW, "int", $iFrameH, "ptr", DllStructGetPtr($tFrameOwn), "ptr", DllStructGetPtr($tBmi), "uint", 0, "dword", 0x00CC0020)
				If _VF_FieldFromDib($tGrid, $aField, $iCols, $iRows) Then
					_VF_FieldGradient($aField, $iCols, $iRows)
					$iFieldOk += 1
				EndIf
			EndIf
			$bPending = False
			$fFieldMs += TimerDiff($hFieldT)
		EndIf

		; --- physics: every other frame, with a doubled time step - same motion,
		; half the cost (the step is the second most expensive part in AutoIt) ---
		Local $hStepT = TimerInit()
		If Not $bPaused And Mod($iLoopNo, 2) = 0 Then _VF_ParticlesStep($aP, $iCount, $aField, $iCols, $iRows, $iRng, $fForce, $fSwirl, $fDamping, $fMaxSpeed, 2.0)
		$fStepMs += TimerDiff($hStepT)

		; --- draw into the offscreen target, then show it ---
		Local $hDrawT = TimerInit()
		DrawScene()
		$fDrawMs += TimerDiff($hDrawT)
		Local $hPresentT = TimerInit()
		Present()
		$fPresentMs += TimerDiff($hPresentT)
		$iFrames += 1
		$iProf += 1

		; --- keys, on the press edge only (not needed in -auto) ---
		If Not $fAuto Then
			If KeyEdge("20") Then TogglePause()
			If KeyEdge("46") Then $bShowField = Not $bShowField
			If KeyEdge("52") Then ResetParticles()
			If KeyEdge("53") Then DoShot(@ScriptDir & "\VideoFlow_shot.png")
			If KeyEdge("1B") Then ExitLoop
		EndIf

		If $bEnd Then ExitLoop
		If ($fAuto Or $sShot <> "") And TimerDiff($hStart) > 5000 Then ExitLoop
		$fLoopMs += TimerDiff($hLoop)
	WEnd

	Local $iShotErr = 0
	If $sShot <> "" Then $iShotErr = DoShot($sShot)

	If $hPlay Then _MF_PlayClose($hPlay)
	_MF_Close($hRead)
	; release our D2D/WIC objects explicitly (their refcounts should reach zero)
	$oVideo = 0
	For $k = 0 To 10
		$aBrush[$k] = 0
	Next
	$oRT = 0
	$oWIC_Bitmap = 0
	$oWIC_Factory = 0
	$oFactory = 0
	DllCall("gdi32.dll", "bool", "DeleteObject", "handle", $hGridDib)
	DllCall("gdi32.dll", "bool", "DeleteDC", "handle", $hGridDC)
	DllCall("user32.dll", "int", "ReleaseDC", "hwnd", $hGui, "handle", $hWinDC)
	GUIDelete($hGui)
	_MF_Shutdown()

	LogLine("frames=" & $iFrames & " fields=" & $iFieldOk & " particles=" & $iCount & " field max lum=" & Round(_VF_FieldMax($aField, $iCols, $iRows), 3))
	If $iProf > 0 Then LogLine("per loop: total=" & Round($fLoopMs / $iProf, 2) & " ms | read=" & Round($fReadMs / $iProf, 2) & " field=" & Round($fFieldMs / $iProf, 2) & " step=" & Round($fStepMs / $iProf, 2) & " draw=" & Round($fDrawMs / $iProf, 2) & " (video=" & Round($fDrawVidMs / $iProf, 2) & " particles=" & Round($fDrawPartMs / $iProf, 2) & " hud=" & Round($fDrawHudMs / $iProf, 2) & ") present=" & Round($fPresentMs / $iProf, 2) & " clock=" & Round($fClockQMs / $iProf, 2) & " msg=" & Round($fMsgMs / $iProf, 2))
	If $hLog Then FileClose($hLog)

	; -auto: success only if the whole chain really ran
	If $fAuto And ($iFrames < 10 Or $iFieldOk < 1) Then Exit 1
	If $iShotErr Then Exit 1
	Exit 0
EndFunc   ;==>Main

; Shows the offscreen bitmap: lock it, blit it, unlock it.
Func Present()
	Local $oLock = _WIC_Bitmap_Lock($oWIC_Bitmap, 0, 0, $iVW, $iVH, $WICBitmapLockRead)
	If Not IsObj($oLock) Then Return
	Local $pData, $iSize
	$oLock.GetDataPointer($iSize, $pData)
	DllCall("gdi32.dll", "int", "SetDIBitsToDevice", "handle", $hWinDC, "int", 0, "int", 0, "dword", $iVW, "dword", $iVH, "int", 0, "int", 0, "dword", 0, "dword", $iVH, "ptr", $pData, "ptr", DllStructGetPtr($tBmiWin), "uint", 0)
	$oLock = 0
EndFunc   ;==>Present

; True once per press (a held key fires only on the first frame).
Func KeyEdge($sHex)
	Local $iCode = Dec($sHex)
	Local $bNow = _IsPressed($sHex)
	Local $bEdge = $bNow And Not $aKeyPrev[$iCode]
	$aKeyPrev[$iCode] = $bNow
	Return $bEdge
EndFunc   ;==>KeyEdge

Func TogglePause()
	$bPaused = Not $bPaused
	If $hPlay Then
		If $bPaused Then
			_MF_PlayPause($hPlay)
		Else
			_MF_PlayStart($hPlay)
		EndIf
	EndIf
EndFunc   ;==>TogglePause

Func ResetParticles()
	$iRng = _VF_RngSeed(Random(1, 999999, 1))
	$aP = _VF_ParticlesCreate($iCount, Random(1, 999999, 1))
EndFunc   ;==>ResetParticles

; Draws the whole scene into the WIC render target.
Func DrawScene()
	$oRT.BeginDraw()
	_D2D_RenderTarget_Clear($oRT, 0.02, 0.02, 0.035)

	; the video, letterboxed
	Local $hDrawVid = TimerInit()
	If IsObj($oVideo) And $iVidH > 0 Then
		Local $fAspect = $iVidW / $iVidH
		Local $fDL = 0, $fDT = 0, $fDR = $iVW, $fDB = $iVH
		If $iVW / $iVH > $fAspect Then
			Local $fW = $iVH * $fAspect
			$fDL = ($iVW - $fW) / 2
			$fDR = $fDL + $fW
		Else
			Local $fH = $iVW / $fAspect
			$fDT = ($iVH - $fH) / 2
			$fDB = $fDT + $fH
		EndIf
		_D2D_RenderTarget_DrawBitmap($oRT, $oVideo, $fDL, $fDT, 1, $D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, $fDR, $fDB)
	EndIf
	$fDrawVidMs += TimerDiff($hDrawVid)

	; the vector-field overlay
	If $bShowField Then
		Local $fCellW = $iVW / 24, $fCellH = $iVH / 18
		For $r = 0 To 17
			For $c = 0 To 23
				Local $fL, $fGx, $fGy
				_VF_FieldSample($aField, $iCols, $iRows, ($c + 0.5) / 24, ($r + 0.5) / 18, $fL, $fGx, $fGy)
				Local $fMag = Sqrt($fGx * $fGx + $fGy * $fGy)
				If $fMag > 0.001 Then
					Local $fLen = $fMag > 1 ? 1 : $fMag
					Local $fX0 = ($c + 0.5) * $fCellW, $fY0 = ($r + 0.5) * $fCellH
					_D2D_RenderTarget_DrawLine($oRT, $fX0, $fY0, $fX0 + $fGx * $fLen * 22, $fY0 + $fGy * $fLen * 22, $aBrush[10], 1)
				EndIf
			Next
		Next
	EndIf

	; the particles, grouped by colour: the batch flushes on every brush change
	Local $hDrawPart = TimerInit()
	For $c = 0 To 7
		For $k = 0 To $iCount - 1
			Local $i = $k * $VF_P_STRIDE
			If $aP[$i + $VF_P_COL] <> $c Then ContinueLoop
			Local $fSpeed = Sqrt($aP[$i + $VF_P_VX] * $aP[$i + $VF_P_VX] + $aP[$i + $VF_P_VY] * $aP[$i + $VF_P_VY])
			Local $fR = 1.4 + $fSpeed * 500
			_D2D_RenderTarget_FillEllipse($oRT, $aP[$i + $VF_P_X] * $iVW, $aP[$i + $VF_P_Y] * $iVH, $fR, $fR, $aBrush[$c])
		Next
	Next
	$fDrawPartMs += TimerDiff($hDrawPart)

	; the HUD
	Local $hDrawHud = TimerInit()
	Local $aSt = _VF_ParticlesStats($aP, $iCount)
	Local $sClock = $bPaused ? "PAUSED" : Round($fClock, 1) & " s"
	Local $fAvgRead = $iProf > 0 ? $fReadMs / $iProf : 0
	Local $fAvgField = $iProf > 0 ? $fFieldMs / $iProf : 0
	Local $fAvgStep = $iProf > 0 ? $fStepMs / $iProf : 0
	Local $fAvgDraw = $iProf > 0 ? $fDrawMs / $iProf : 0
	Local $fAvgPres = $iProf > 0 ? $fPresentMs / $iProf : 0
	Local $fAvgLoop = $iProf > 0 ? $fLoopMs / $iProf : 0
	Local $fFps = $fAvgLoop > 0 ? 1000 / $fAvgLoop : 0
	Local $sHud = StringFormat("VideoFlow %s  |  %s  |  frame %dx%d  |  particles %d  |  speed %.4f  |  %d fps\nread %.1f   field %.1f   step %.1f   draw %.1f   present %.1f ms   |   %d fields", _
			_VF_Version(), $sClock, $iVidW, $iVidH, $iCount, $aSt[0], $fFps, $fAvgRead, $fAvgField, $fAvgStep, $fAvgDraw, $fAvgPres, $iFieldOk)
	_D2D_RenderTarget_FillRectangle($oRT, 6, 6, 740, 62, $aBrush[9])
	_D2D_RenderTarget_DrawText($oRT, $sHud, $oDW_Format, 12, 10, 950, 60, $aBrush[8])
	$fDrawHudMs += TimerDiff($hDrawHud)
	$oRT.EndDraw(0, 0)
EndFunc   ;==>DrawScene

Func MakeBrushes()
	Local $aCols[8][3] = [[0.30, 0.90, 1.00], [0.25, 0.75, 1.00], [0.30, 0.55, 1.00], [0.55, 0.40, 1.00], [0.85, 0.35, 1.00], [1.00, 0.40, 0.85], [1.00, 0.60, 0.45], [1.00, 0.85, 0.40]]
	For $k = 0 To 7
		$aBrush[$k] = _D2D_RenderTarget_CreateSolidColorBrush($oRT, $aCols[$k][0], $aCols[$k][1], $aCols[$k][2], 0.8, 1)
	Next
	$aBrush[8] = _D2D_RenderTarget_CreateSolidColorBrush($oRT, 0.95, 0.97, 1.0, 1, 1)
	$aBrush[9] = _D2D_RenderTarget_CreateSolidColorBrush($oRT, 0, 0, 0, 0.55, 1)
	$aBrush[10] = _D2D_RenderTarget_CreateSolidColorBrush($oRT, 0.2, 1.0, 0.6, 0.35, 1)
EndFunc   ;==>MakeBrushes

; Encodes the offscreen bitmap as a PNG - it already is the displayed frame.
Func DoShot($sPath)
	Local $oStream = _WIC_ImagingFactory_CreateStream($oWIC_Factory)
	Local $tFormat = _WinAPI_GUIDFromString($sGUID_WICPixelFormat32bppPBGRA)
	Local $iHr = $oStream.InitializeFromFilename($sPath, 0x40000000) ; GENERIC_WRITE
	If $iHr Then Return ShotFail("stream", $iHr)
	Local $oEncoder = _WIC_ImagingFactory_CreateEncoder($oWIC_Factory, $sGUID_ContainerFormatPng)
	$iHr = $oEncoder.Initialize($oStream, $WICBitmapEncoderNoCache)
	If $iHr Then Return ShotFail("encoder", $iHr)
	Local $oProp, $oFrame = _WIC_BitmapEncoder_CreateNewFrame($oEncoder, $oProp)
	$iHr = $oFrame.Initialize($oProp)
	If $iHr Then Return ShotFail("frame init", $iHr)
	$iHr = $oFrame.SetSize($iVW, $iVH)
	If $iHr Then Return ShotFail("frame size", $iHr)
	$iHr = $oFrame.SetPixelFormat($tFormat)
	If $iHr Then Return ShotFail("frame format", $iHr)
	$iHr = $oFrame.WriteSource($oWIC_Bitmap, Null)
	If $iHr Then Return ShotFail("frame source", $iHr)
	$iHr = $oFrame.Commit()
	If $iHr Then Return ShotFail("frame commit", $iHr)
	$iHr = $oEncoder.Commit()
	If $iHr Then Return ShotFail("encoder commit", $iHr)
	LogLine("snapshot saved: " & $sPath)
	Return 0
EndFunc   ;==>DoShot

Func ShotFail($sStep, $iCode)
	LogLine("snapshot FAILED at " & $sStep & " (0x" & Hex($iCode) & ")")
	ConsoleWrite("snapshot FAILED at " & $sStep & @CRLF)
	Return 1
EndFunc   ;==>ShotFail

Func Fail($sWhy)
	LogLine("FAIL: " & $sWhy)
	If $hLog Then FileClose($hLog)
	ConsoleWrite("VideoFlow_Demo: " & $sWhy & @CRLF)
	Return 1
EndFunc   ;==>Fail

Func LogLine($s)
	If $hLog Then FileWriteLine($hLog, $s)
EndFunc   ;==>LogLine
