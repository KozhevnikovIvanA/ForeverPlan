' Starts fp_gear.ps1 with no window (it watches for /reload and looks up gear for the Group panel).
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & dir & "\fp_gear.ps1""", 0, False
