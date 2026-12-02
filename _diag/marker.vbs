Set fso = CreateObject("Scripting.FileSystemObject")
Set f = fso.OpenTextFile("C:\Users\26876\Desktop\dsh2web\_diag\marker.log", 8, True)
MyPath = WScript.ScriptFullName
f.WriteLine Now & " marker from " & MyPath
f.Close