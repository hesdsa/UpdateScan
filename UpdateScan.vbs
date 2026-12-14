' ===========================================================
'  UpdateScan silent launcher - starts the GUI with NO console.
'  Double-click this file (or the UpdateScan.lnk shortcut).
'  Keep this file in the same folder as UpdateScanGUI.ps1.
' ===========================================================
Option Explicit
Dim fso, here, target, shell, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
here = fso.GetParentFolderName(WScript.ScriptFullName)
Set shell = CreateObject("WScript.Shell")
shell.CurrentDirectory = here
target = fso.BuildPath(here, "UpdateScan.exe")
If fso.FileExists(target) Then
    shell.Run """" & target & """", 1, False
    WScript.Quit 0
End If
target = fso.BuildPath(here, "UpdateScanGUI.ps1")

If Not fso.FileExists(target) Then
    MsgBox "UpdateScanGUI.ps1 not found:" & vbCrLf & target, 16, "UpdateScan"
    WScript.Quit 1
End If

cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & target & """"
Set shell = CreateObject("WScript.Shell")
shell.CurrentDirectory = here
' 0 = hidden window, False = do not wait
shell.Run cmd, 0, False
