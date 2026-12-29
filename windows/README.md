# Blink for Windows

Under development. Nothing here can unlock a PC yet.

If your PC has an infrared camera, use Windows Hello. It senses depth and is safer than Blink will be. Blink is meant for PCs with a normal webcam.

## What works

`Blink/Rules.cs` decides who matches one of the saved scans and what counts as a blink. The rules are the same as in `macos/app/Face.swift`, and so are their tests. GitHub runs the tests on Windows after every push. To run them yourself, with the .NET 8 SDK:

```
dotnet run --project Blink -- --check
```

## What is missing

1. Reading the webcam and describing faces. Windows has no call that does this, so it needs a face model that runs on the PC, for example with ONNX Runtime. The match limits in `Rules.cs` were measured with Apple's model and have to be measured again for the new one.
2. The setup window, with up to 3 scans.
3. A credential provider, which is a small plug-in that Windows loads into its sign-in screen. The Mac version types the password from a normal program, and Windows does not let normal programs type on that screen.
4. Storing the password encrypted, so that only the credential provider can use it.

A faulty credential provider can get in the way of signing in. It will be tested in a virtual machine first, and Windows keeps its own password tile next to it.
