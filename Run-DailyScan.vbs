' UpdateScan silent daily scan launcher (SW_HIDE = 0, zero PowerShell console flash)
Option Explicit
Dim fso, sh, dir, ps1, i, arg, extra, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = fso.BuildPath(dir, "Check-Updates.ps1")
If Not fso.FileExists(ps1) Then WScript.Quit 2

extra = ""
For i = 0 To WScript.Arguments.Count - 1
    arg = WScript.Arguments(i)
    If arg = "-Install" Or arg = "-CleanJunk" Or arg = "-OnceDaily" Then
        extra = extra & " " & arg
    End If
Next
If InStr(1, extra, "-OnceDaily", 1) = 0 Then
    extra = " -OnceDaily" & extra
End If

cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """" & extra
WScript.Quit sh.Run(cmd, 0, True)
