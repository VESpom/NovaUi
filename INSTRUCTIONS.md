# NovaUI

Small dark UI for Roblox executors. Tabs, sections, elements.

## Getting Loadstring

```lua
local Library = loadstring(game:HttpGet("https://raw.githubusercontent.com/VESpom/NovaUi/main/source.lua"))()
```

## Quick start

Four lines. No tabs, no sections needed:

```lua
local Window = Library.CreateLib("My Hub", "DarkTheme")

Window:Button("Say hello", function() print("hello") end)
Window:Toggle("God mode", function(on) print(on) end)
Window:Slider("Speed", 100, function(v) print(v) end)
```

`Window:Button / Toggle / Slider / Input / Keybind / Dropdown / ColorPicker / Label` add to the newest tab. A tab called Main is made for you if there is none.

The info line is optional everywhere. These all work:

```lua
Section:NewButton("Name", function() end)
Section:NewButton("Name", "Info", function() end)
Section:NewToggle("Name", function(on) end)
Section:NewToggle("Name", true, function(on) end)   -- true = starts On
Section:NewSlider("Name", 100, function(v) end)     -- 0 to 100
Section:NewSlider("Name", 100, 10, function(v) end) -- 10 to 100
```

## Creating UI Library Window

```lua
local Window = Library.CreateLib("TITLE", "DarkTheme")
```

Themes:
- LightTheme
- DarkTheme
- GrapeTheme
- BloodTheme
- Ocean
- Midnight
- Sentinel
- Synapse

## Creating Tabs

```lua
local Tab = Window:NewTab("TabName")
```

## Creating Section

```lua
local Section = Tab:NewSection("Section Name")
```

## Update Section

```lua
Section:UpdateSection("Section New Title")
```

## Creating Labels

```lua
Section:NewLabel("LabelText")
```

## Update Label

```lua
label:UpdateLabel("New Text")
```

## Creating Buttons

```lua
Section:NewButton("ButtonText", "ButtonInfo", function()
    print("Clicked")
end)
```

## Update Button

Make sure your button is local when updating it.

```lua
button:UpdateButton("New Text")
```

## Creating Toggles

A toggle shows **On** or **Off** next to its box, so you never guess what a tick means.

```lua
Section:NewToggle("ToggleText", "ToggleInfo", function(state)
    if state then
        print("Toggle On")
    else
        print("Toggle Off")
    end
end)
```

## Updating Toggles

```lua
toggle:UpdateToggle("Toggle On")
```

## Creating Sliders

```lua
Section:NewSlider("SliderText", "SliderInfo", 500, 0, function(s) -- 500 (MaxValue) | 0 (MinValue)
    print(s)
end)
```

## Creating Textboxes

```lua
Section:NewTextBox("TextboxText", "TextboxInfo", function(txt)
    print(txt)
end)
```

## Creating Keybinds

```lua
Section:NewKeybind("KeybindText", "KeybindInfo", Enum.KeyCode.F, function()
    print("You just clicked the bind")
end)
```

## Toggling UI with Keybinds

```lua
Section:NewKeybind("KeybindText", "KeybindInfo", Enum.KeyCode.F, function()
    Library:ToggleUI()
end)
```

## Creating Dropdowns

```lua
Section:NewDropdown("DropdownText", "DropdownInfo", {"Option 1", "Option 2", "Option 3"}, function(currentOption)
    print(currentOption)
end)
```

## Dropdown Refresh

```lua
local dropdown = Section:NewDropdown("Dropdown", "Info", {"2019", "2020"}, function() end)

Section:NewButton("Update Dropdown", "Refreshes Dropdown", function()
    dropdown:Refresh({"2021", "2022"})
end)
```

## Creating Color Pickers

```lua
Section:NewColorPicker("Color Text", "Color Info", Color3.fromRGB(0, 0, 0), function(color)
    print(color)
end)
```

## Applying Custom Themes / Colors

Make a new table with your colors, then pass it instead of a theme name.

```lua
local colors = {
    SchemeColor = Color3.fromRGB(64, 64, 64),
    Background = Color3.fromRGB(0, 0, 0),
    Header = Color3.fromRGB(0, 0, 0),
    TextColor = Color3.fromRGB(255, 255, 255),
    ElementColor = Color3.fromRGB(20, 20, 20)
}

local Window = Library.CreateLib("TITLE", colors)
```

Change one color later:

```lua
Library:ChangeColor("Background", Color3.fromRGB(10, 10, 10))
```

## Phones and tablets

NovaUI notices a touch screen by itself:

- rows, tabs and the slider are taller, so they are easy to tap
- the window takes the room the screen has, and follows the screen when you rotate
- sections stack in one column on a narrow screen
- no hotkey boxes (there is no keyboard)
- a **Menu** button appears when the window is hidden, to bring it back

You do not need any code for this.

## Window options

```lua
local Window = Library.CreateLib("TITLE", "DarkTheme", {
    Subtitle = "v1.0",                  -- small text under the title, adds a green dot
    Size = Vector2.new(700, 430),
    Columns = 1,                        -- default 2: sections sit side by side
    Loader = false,                     -- skip the Enter card
    ToggleKey = Enum.KeyCode.RightShift,
    OnEnter = function(window) window:Notify("Hi", "Loaded") end,
    Hotkeys = false,                    -- hide the small key boxes on buttons and toggles
})
```

Sections are cards. Click the small button on a card header to fold it. The **Search tabs...** box on the left hides tabs that do not match.

## Logo

Shown on the Enter card and in the top bar. If it can not load, the first letter of the title stays and a warning is printed.

```lua
{ Image = 1234567890 }             -- a Roblox image id
{ Image = "logo.png" }             -- a png in your executor's workspace/NovaUI folder
{ Image = { User = "Local" } }     -- the avatar of whoever is playing
```

## Key screen

Leave `KeySystem` out and the Enter button opens the UI straight away. With it, Enter leads to a key box.

```lua
local Window = Library.CreateLib("TITLE", "DarkTheme", {
    KeySystem = {
        Key = "hello123",              -- or Keys = { "a", "b" }
        -- KeyHash = Library.HashKey("hello123"),   -- keep only a hash in your script
        -- Link = "https://discord.gg/yourinvite",  -- adds a Get Key button (copies the link)
        -- LinkText = "Get Key",
        -- Note = "Join our Discord to get a key",
        -- MaxAttempts = 5,            -- wrong keys before a timed lockout
        -- Validate = function(key) return key == "x", { plan = "pro" } end,
    },
})
```

- `CreateLib` waits until a valid key is entered, so the rest of your script does not run before that.
- **Remember my key** is on by default when the executor has `writefile` and `readfile`. A saved key is checked again each time, and it unlocks on Enter. If it stopped working you get a message and it does not count as an attempt. Turn it off with `RememberKey = false`.
- The saved key is plain text in your workspace folder.
- A check inside the script can always be edited out by whoever runs it. For real protection keep your code on your server and return it from `Validate`.

## Settings

Press the gear button in the top bar. It has themes and colors.
