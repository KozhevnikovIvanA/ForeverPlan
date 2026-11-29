' Starts fp_poll.ps1 with no window (so nothing flashes over the game every 5 minutes).
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & dir & "\fp_poll.ps1""", 0, False
