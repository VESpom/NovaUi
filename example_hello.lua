-- NovaUI example: key screen (hello123), 3 tabs, a button and toggles.
local Library = loadstring(game:HttpGet("https://raw.githubusercontent.com/VESpom/NovaUi/main/source.lua"))()

-- CreateLib waits here until the key is right
local Window = Library.CreateLib("My Hub", "DarkTheme", {
	Subtitle = "v1.0",
	KeySystem = { Key = "hello123" },
})

-- tab 1
local Main = Window:NewTab("Main")
local Actions = Main:NewSection("Actions")
Actions:NewButton("Say hello", function()
	print("hello") -- your code goes here
end)
Actions:NewToggle("God mode", function(on)
	print("God mode", on) -- your code goes here
end)

-- tab 2
local Player = Window:NewTab("Player")
local Move = Player:NewSection("Movement")
Move:NewToggle("Fly", function(on)
	print("Fly", on)
end)
Move:NewToggle("Noclip", true, function(on) -- true = starts On
	print("Noclip", on)
end)

-- tab 3
local Misc = Window:NewTab("Misc")
local Extra = Misc:NewSection("Extra")
Extra:NewToggle("Show FPS", function(on)
	print("Show FPS", on)
end)
Extra:NewButton("Hide UI", function()
	Library:ToggleUI() -- on a phone the Menu button brings it back
end)
