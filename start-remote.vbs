' DSH remote access launcher: starts the supervisor loop with no visible window.
' Double-click this file once after a reboot (or when remote access is down).
' The Startup-folder entry uses the same supervisor, so it also re-runs at logon.
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
base = fso.GetParentFolderName(WScript.ScriptFullName)
sh.Run "cmd /c """ & base & "\scripts\supervise.cmd""", 0, False
