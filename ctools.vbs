' Startet ctools.ps1 komplett ohne Konsolen- oder Windows-Terminal-Fenster
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
arg = ""
If WScript.Arguments.Count > 0 Then
    arg = " """ & Replace(WScript.Arguments(0), """", "") & """"
End If
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & dir & "\ctools.ps1""" & arg
sh.Run cmd, 0, False
