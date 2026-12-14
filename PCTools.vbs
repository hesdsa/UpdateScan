' ===========================================================
'  PC 助手 silent launcher - starts the GUI with NO console.
'  Double-click this file (or the PC助手.lnk shortcut).
'  Keep this file in the same folder as PCTools.ps1.
' ===========================================================
Option Explicit
Dim fso, here, target, shell, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
here = fso.GetParentFolderName(WScript.ScriptFullName)
target = fso.BuildPath(here, "PCTools.ps1")

If Not fso.FileExists(target) Then
    MsgBox "PCTools.ps1 not found:" & vbCrLf & target, 16, "PC 助手"
    WScript.Quit 1
End If

cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & target & """"
Set shell = CreateObject("WScript.Shell")
shell.CurrentDirectory = here
' 0 = hidden window, False = do not wait
shell.Run cmd, 0, False
