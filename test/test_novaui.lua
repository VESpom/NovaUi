-- NovaUI tests on the strict Roblox mock (Lua 5.2 + bit32). Run with: python3 test/run_tests.py
-- Globals provided by the runner: SRC_DIR, py_sha256(str) -> hex, py_kdf(key, salt, rounds) -> hex

local M = require("mock_roblox")
M.install()

local function readFile(path)
	local f = assert(io.open(path, "rb"))
	local s = f:read("*a")
	f:close()
	return s
end

local srcText = readFile(SRC_DIR .. "/source.lua")
local TAIL = "\nreturn Library\n"
assert(srcText:sub(-#TAIL) == TAIL, "source.lua must end with 'return Library'")

-- The shipped file exposes no internals; the tests inject a hook just before the final return.
local HOOK = [[
Library.__test = {
	gate = gate, liveWindows = liveWindows, runGated = runGated, checkKey = checkKey,
	prepareKeySystem = prepareKeySystem, readableFill = readableFill, contrastRatio = contrastRatio,
	sha256 = sha256, deriveKey = deriveKey, constantTimeEquals = constantTimeEquals, parseKeyHash = parseKeyHash, isUnlocked = isUnlocked,
}
]]

local function loadLib(text)
	M.reset()
	local code = (text or srcText):sub(1, -#TAIL - 1) .. "\n" .. HOOK .. TAIL
	local f = assert(load(code, "=source"))
	local lib = f()
	return lib
end

----------------------------------------------------------------------
-- tiny harness
----------------------------------------------------------------------
local passed, failed, failures, currentTest = 0, 0, {}, "?"
local expectErrors = false

local function check(cond, msg)
	if cond then
		passed = passed + 1
	else
		failed = failed + 1
		table.insert(failures, currentTest .. ": " .. tostring(msg))
	end
end
local function eq(a, b, msg)
	check(a == b, tostring(msg) .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end
local function near(a, b, eps, msg)
	check(type(a) == "number" and math.abs(a - b) <= eps, tostring(msg) .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end
local function has(str, part, msg)
	check(type(str) == "string" and string.find(str, part, 1, true) ~= nil, tostring(msg) .. " (got '" .. tostring(str) .. "', want to contain '" .. part .. "')")
end
local function test(name, fn)
	currentTest = name
	expectErrors = false
	local ok, err = xpcall(fn, debug.traceback)
	if not ok then
		failed = failed + 1
		table.insert(failures, name .. ": CRASH " .. tostring(err))
	end
	if not expectErrors and #M.errors > 0 then
		failed = failed + 1
		table.insert(failures, name .. ": unexpected thread error: " .. M.errors[1])
	end
end

----------------------------------------------------------------------
-- instance helpers
----------------------------------------------------------------------
local function findByName(root, name)
	for _, d in ipairs(root:GetDescendants()) do
		if d.Name == name then
			return d
		end
	end
end
local function findByText(root, text)
	for _, d in ipairs(root:GetDescendants()) do
		if M.propsOf(d).Text == text then
			return d
		end
	end
end
local function currentGui()
	local kids = M.services.CoreGui:GetChildren()
	if #kids == 0 then
		kids = M.playerGui:GetChildren()
	end
	return kids[#kids]
end
local function btnIn(row)
	for _, d in ipairs(row:GetDescendants()) do
		if M.classOf(d) == "TextButton" then
			return d
		end
	end
end
local function uis()
	return M.services.UserInputService
end
local function visibleHolders(win)
	local n, which = 0, nil
	for _, tab in ipairs(win.Tabs) do
		if tab._holder.Visible then
			n = n + 1
			which = tab
		end
	end
	return n, which
end

-- Runs CreateLib in its own thread (it blocks while a key is required).
local function startKey(Lib, keysystem, extra)
	local r = { done = false }
	local opts = { KeySystem = keysystem }
	for k, v in pairs(extra or {}) do
		opts[k] = v
	end
	task.spawn(function()
		local ok, a, b = pcall(Lib.CreateLib, "Hub", "DarkTheme", opts)
		r.done, r.ok = true, ok
		if ok then
			r.win, r.payload = a, b
		else
			r.err = a
		end
	end)
	return r
end
local function keyUI(gui)
	return {
		box = findByName(gui, "KeyBox"),
		verify = findByText(gui, "Unlock") or findByText(gui, "Checking..."),
		msg = findByName(findByName(gui, "KeyStage"), "Message"),
		stage = findByName(gui, "KeyStage"),
	}
end
local function submit(gui, text)
	local ui = keyUI(gui)
	ui.box.Text = text
	ui.verify.Activated:Fire()
	return ui
end
local function enterThenKeyStage(gui)
	findByText(gui, "Enter").Activated:Fire()
	M.advance(0.5)
end

----------------------------------------------------------------------
-- 1. SHA-256 and key derivation against Python's hashlib
----------------------------------------------------------------------
test("sha256 official vectors", function()
	local Lib = loadLib()
	local sha = Lib.__test.sha256
	eq(sha(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "empty")
	eq(sha("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "abc")
	eq(sha("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"), "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", "448-bit")
end)

test("sha256 matches hashlib for every length 0..200 and binary data", function()
	local Lib = loadLib()
	local sha = Lib.__test.sha256
	for n = 0, 200 do
		local s = string.rep("a", n)
		if sha(s) ~= py_sha256(s) then
			check(false, "length " .. n .. " differs")
			return
		end
	end
	check(true, "lengths ok")
	local bytes = {}
	for i = 1, 3000 do
		bytes[i] = string.char((i * 73 + math.floor(i / 7)) % 256)
	end
	local blob = table.concat(bytes)
	eq(sha(blob), py_sha256(blob), "3000 bytes incl. values >= 128")
end)

test("deriveKey matches an independent Python implementation", function()
	local Lib = loadLib()
	local derive = Lib.__test.deriveKey
	for _, case in ipairs({
		{ "hello123", "00112233aabbccdd", 1 },
		{ "hello123", "00112233aabbccdd", 2 },
		{ "hello123", "00112233aabbccdd", 3 },
		{ "", "deadbeefdeadbeef", 50 },
		{ "pässwörd ✓", "0123456789abcdef0123", 1000 },
	}) do
		eq(derive(case[1], case[2], case[3]), py_kdf(case[1], case[2], case[3]), "kdf " .. case[1] .. "/" .. case[3])
	end
end)

test("HashKey format, determinism with a salt, fresh salt otherwise", function()
	local Lib = loadLib()
	local h = Lib.HashKey("hello123", "00112233aabbccdd")
	eq(h, "nv1$1000$00112233aabbccdd$" .. py_kdf("hello123", "00112233aabbccdd", 1000), "known salt")
	local a, b = Lib.HashKey("hello123"), Lib.HashKey("hello123")
	check(a ~= b, "random salts differ")
	check(string.match(a, "^nv1%$1000%$%x+%$%x+$") ~= nil, "format")
	check(Lib.__test.parseKeyHash(a) ~= nil, "parseable")
	check(not string.find(a, "hello123", 1, true), "plaintext is not in the hash string")
end)

test("parseKeyHash rejects malformed and abusive values", function()
	local Lib = loadLib()
	local p = Lib.__test.parseKeyHash
	local hex = string.rep("a", 64)
	check(p("nv1$1000$00112233$" .. hex) ~= nil, "valid")
	check(p(nil) == nil and p(5) == nil and p({}) == nil, "non-strings")
	check(p("nv1$0$00112233$" .. hex) == nil, "rounds 0")
	check(p("nv1$99999999$00112233$" .. hex) == nil, "huge rounds (DoS)")
	check(p("nv1$1000$001$" .. hex) == nil, "short salt")
	check(p("nv1$1000$00112233$" .. string.rep("a", 63)) == nil, "short hash")
	check(p("nv1$1000$00112233$" .. string.rep("g", 64)) == nil, "non-hex hash")
	check(p("nv2$1000$00112233$" .. hex) == nil, "wrong version")
end)

----------------------------------------------------------------------
-- 2. KeySystem config + checkKey (unit level)
----------------------------------------------------------------------
test("constantTimeEquals: exact match only, every position counts", function()
	local Lib = loadLib()
	local eqf = Lib.__test.constantTimeEquals
	local h = string.rep("ab12", 16)
	check(eqf(h, h), "equal")
	check(eqf("", ""), "both empty")
	for i = 1, #h do
		local flipped = h:sub(1, i - 1) .. (h:sub(i, i) == "a" and "b" or "a") .. h:sub(i + 1)
		if eqf(h, flipped) then
			check(false, "a difference at position " .. i .. " was missed")
			return
		end
	end
	check(true, "every single-character difference detected")
	check(not eqf(h, h .. "0") and not eqf(h .. "0", h) and not eqf(h, ""), "different lengths")
end)

test("prepareKeySystem + checkKey: plain key, wrong keys, case, whitespace", function()
	local Lib = loadLib()
	local T = Lib.__test
	local cfg = T.prepareKeySystem({ Key = "hello123" })
	check(not cfg.misconfigured, "configured")
	eq(#cfg.entries, 1, "one entry")
	check(T.checkKey(cfg, "hello123"), "right key")
	check(not T.checkKey(cfg, "hello124"), "wrong key")
	check(not T.checkKey(cfg, "HELLO123"), "case sensitive")
	check(not T.checkKey(cfg, "hello123 "), "no silent trimming at this layer")
	check(not T.checkKey(cfg, ""), "empty")
	check(not T.checkKey(cfg, string.rep("a", 300)), "over-long key rejected")
	check(cfg.entries[1].hex ~= "hello123", "stored as hash")
end)

test("prepareKeySystem: Keys list, KeyHash, KeyHashes", function()
	local Lib = loadLib()
	local T = Lib.__test
	local cfg = T.prepareKeySystem({ Keys = { "one", "two", "three" }, KeyHash = Lib.HashKey("four"), KeyHashes = { Lib.HashKey("five") } })
	eq(#cfg.entries, 5, "five entries")
	for _, k in ipairs({ "one", "two", "three", "four", "five" }) do
		check(T.checkKey(cfg, k), "accepts " .. k)
	end
	check(not T.checkKey(cfg, "six"), "rejects six")
end)

test("prepareKeySystem fails CLOSED when misconfigured", function()
	local Lib = loadLib()
	local T = Lib.__test
	for label, bad in pairs({
		nilcfg = false, empty = {}, emptyKey = { Key = "" }, numKey = { Key = 123 }, badHash = { KeyHash = "garbage" },
		badValidate = { Validate = "x" }, longKey = { Key = string.rep("k", 300) }, str = "hello123",
	}) do
		local cfg = T.prepareKeySystem(bad ~= false and bad or nil)
		check(cfg.misconfigured == true, label .. " is flagged misconfigured")
		check(not T.checkKey(cfg, "hello123") and not T.checkKey(cfg, ""), label .. " accepts nothing")
	end
	check(#M.warnings >= 8, "each problem warns")
end)

test("prepareKeySystem clamps MaxAttempts and Timeout", function()
	local Lib = loadLib()
	local T = Lib.__test
	eq(T.prepareKeySystem({ Key = "a", MaxAttempts = 0 }).maxAttempts, 1, "min attempts")
	eq(T.prepareKeySystem({ Key = "a", MaxAttempts = 999 }).maxAttempts, 20, "max attempts")
	eq(T.prepareKeySystem({ Key = "a", MaxAttempts = "x" }).maxAttempts, 5, "default attempts")
	eq(T.prepareKeySystem({ Key = "a", Timeout = 0 }).timeout, 2, "min timeout")
	eq(T.prepareKeySystem({ Key = "a", Timeout = 9999 }).timeout, 120, "max timeout")
end)

test("checkKey Validate: must return exactly true; errors and truthy strings fail", function()
	local Lib = loadLib()
	local T = Lib.__test
	local seen
	local cfg = T.prepareKeySystem({ Validate = function(k) seen = k return k == "good", "payload!" end })
	local ok, payload = T.checkKey(cfg, "good")
	check(ok and payload == "payload!", "true + payload")
	eq(seen, "good", "validate receives the key")
	check(not T.checkKey(cfg, "bad"), "false rejected")
	check(not T.checkKey(T.prepareKeySystem({ Validate = function() return "yes" end }), "x"), "truthy string rejected")
	check(not T.checkKey(T.prepareKeySystem({ Validate = function() return 1 end }), "x"), "truthy number rejected")
	check(not T.checkKey(T.prepareKeySystem({ Validate = function() return {} end }), "x"), "truthy table rejected")
	check(not T.checkKey(T.prepareKeySystem({ Validate = function() error("boom") end }), "x"), "error rejected")
	local found = false
	for _, w in ipairs(M.warnings) do
		if string.find(w, "KeySystem.Validate error", 1, true) then
			found = true
		end
	end
	check(found, "validate error is reported")
end)

test("runGated blocks callbacks while locked, runs them once unlocked", function()
	local Lib = loadLib()
	local T = Lib.__test
	local win = {}
	local n = 0
	T.runGated(win, function() n = n + 1 end)
	eq(n, 0, "locked: not run")
	T.gate[win] = true
	T.runGated(win, function(a) n = n + a end, 5)
	eq(n, 5, "unlocked: run with args")
end)

----------------------------------------------------------------------
-- 3. No key system: behaviour must be unchanged (loads immediately)
----------------------------------------------------------------------
test("no KeySystem: CreateLib returns at once, unlocked, one value", function()
	local Lib = loadLib()
	local win, extra = Lib.CreateLib("Hub", "DarkTheme")
	check(win ~= nil and extra == nil, "single return")
	check(Lib.__test.isUnlocked(win), "unlocked from the start")
	check(not findByName(win.Gui, "KeyStage").Visible, "key stage hidden")
end)

test("no KeySystem: Enter -> window (no fake loading), OnEnter once", function()
	local Lib = loadLib()
	local entered = 0
	local win = Lib.CreateLib("Hub", "DarkTheme", { OnEnter = function() entered = entered + 1 end })
	local gui = win.Gui
	M.advance(0.1)
	local card = findByName(gui, "Loader")
	check(card.Visible and not win._main.Visible, "card shown, window hidden")
	findByText(gui, "Enter").Activated:Fire()
	check(findByName(gui, "LoadStage") == nil, "no loading stage any more")
	M.advance(1)
	check(win._main.Visible and win.Visible, "window open")
	check(not card.Visible, "card gone")
	eq(entered, 1, "OnEnter once")
end)

test("no KeySystem: Return key presses Enter, only on the welcome stage", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	uis().InputBegan:Fire(M.input("Keyboard", "Return"), false)
	uis().InputBegan:Fire(M.input("Keyboard", "Return"), false) -- pressing again must not restart anything
	M.advance(1)
	check(win._main.Visible, "opened once")
end)

test("no KeySystem: Loader=false opens immediately", function()
	local Lib = loadLib()
	local entered = 0
	local win = Lib.CreateLib("Hub", "DarkTheme", { Loader = false, OnEnter = function() entered = entered + 1 end })
	check(win._main.Visible and win.Visible, "open at once")
	eq(entered, 1, "OnEnter ran")
	check(win._loader == nil, "no loader built")
end)

test("no KeySystem: callbacks run (not gated)", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	local hits = 0
	local b = tab:Button("Go", function() hits = hits + 1 end)
	btnIn(b.Instance).Activated:Fire()
	eq(hits, 1, "button callback")
	local state
	local t = tab:Toggle("T", false, function(v) state = v end)
	t:Set(true)
	eq(state, true, "toggle callback")
end)

----------------------------------------------------------------------
-- 4. Key system flow through the real UI
----------------------------------------------------------------------
local function keyScreen(extraOpts, keysystem)
	local Lib = loadLib()
	local r = startKey(Lib, keysystem or { Key = "hello123" }, extraOpts)
	M.advance(0.2)
	local gui = currentGui()
	return Lib, r, gui
end

test("KeySystem: CreateLib blocks, window stays hidden, key stage reached via Enter", function()
	local Lib, r, gui = keyScreen()
	check(not r.done, "still waiting")
	check(not Lib.__test.isUnlocked(Lib.__test.liveWindows[1]), "locked")
	check(findByName(gui, "Welcome").Visible and not findByName(gui, "KeyStage").Visible, "welcome first")
	enterThenKeyStage(gui)
	check(findByName(gui, "KeyStage").Visible and not findByName(gui, "Welcome").Visible, "key stage after Enter")
	check(not Lib.__test.liveWindows[1]._main.Visible, "main window hidden")
	M.advance(5)
	check(not r.done, "still waiting after 5s")
end)

test("KeySystem: right key hello123 unlocks, loads, returns the window", function()
	local Lib, r, gui = keyScreen()
	enterThenKeyStage(gui)
	local ui = submit(gui, "hello123")
	has(ui.msg.Text, "Key accepted", "success message")
	M.advance(0.3)
	check(r.done and r.ok and r.win ~= nil, "CreateLib returned")
	check(Lib.__test.isUnlocked(r.win), "unlocked")
	eq(r.payload, nil, "no payload for a plain key")
	M.advance(3)
	check(r.win._main.Visible and r.win.Visible, "window opened after loading")
	check(not findByName(gui, "Loader").Visible, "card gone")
end)

test("KeySystem: key is trimmed, wrong case and wrong keys rejected", function()
	local Lib, r, gui = keyScreen()
	enterThenKeyStage(gui)
	local ui = submit(gui, "HELLO123")
	has(ui.msg.Text, "Invalid key. 4 attempts left.", "case sensitive + counter")
	submit(gui, "hello12")
	has(ui.msg.Text, "3 attempts left", "counter 3")
	submit(gui, "")
	has(ui.msg.Text, "Type your key first.", "empty key message")
	submit(gui, "   ")
	has(ui.msg.Text, "Type your key first.", "blank key message")
	check(not r.done, "never unlocked")
	submit(gui, "  hello123  ")
	M.advance(0.3)
	check(r.done and r.ok, "trimmed key accepted")
end)

test("KeySystem: singular 'attempt' on the last try, then lockout", function()
	local Lib, r, gui = keyScreen()
	enterThenKeyStage(gui)
	local ui
	for i = 1, 4 do
		ui = submit(gui, "nope" .. i)
	end
	has(ui.msg.Text, "1 attempt left.", "singular")
	check(not string.find(ui.msg.Text, "attempts", 1, true), "no plural")
	ui = submit(gui, "nope5")
	has(ui.msg.Text, "Try again in 30s", "locked 30s")
	ui = submit(gui, "hello123")
	has(ui.msg.Text, "Too many wrong keys", "right key refused during lockout")
	check(not r.done and not Lib.__test.isUnlocked(Lib.__test.liveWindows[1]), "still locked")
	M.advance(10)
	has(ui.msg.Text, "Try again in 2", "countdown ticks (20s left)")
	M.advance(21)
	has(ui.msg.Text, "try again now", "lockout over")
	submit(gui, "hello123")
	M.advance(0.3)
	check(r.done and r.ok, "right key works after lockout")
end)

test("KeySystem: lockout doubles each time (30s then 60s)", function()
	local Lib, r, gui = keyScreen()
	enterThenKeyStage(gui)
	local ui
	for i = 1, 5 do
		ui = submit(gui, "x" .. i)
	end
	has(ui.msg.Text, "30s", "first lock 30s")
	M.advance(31)
	for i = 1, 5 do
		ui = submit(gui, "y" .. i)
	end
	has(ui.msg.Text, "60s", "second lock 60s")
	M.advance(30)
	ui = submit(gui, "hello123")
	has(ui.msg.Text, "Too many wrong keys", "still locked at 30s of 60s")
	check(not r.done, "not unlocked")
end)

test("KeySystem: MaxAttempts is honoured", function()
	local Lib, r, gui = keyScreen(nil, { Key = "hello123", MaxAttempts = 2 })
	enterThenKeyStage(gui)
	local ui = submit(gui, "a")
	has(ui.msg.Text, "1 attempt left", "one left")
	ui = submit(gui, "b")
	has(ui.msg.Text, "Too many wrong keys", "locked after 2")
end)

test("KeySystem: several Keys all work, hashed KeyHash works, plaintext absent from the UI", function()
	for _, case in ipairs({ { "alpha", { Keys = { "alpha", "beta" } } }, { "beta", { Keys = { "alpha", "beta" } } } }) do
		local Lib, r, gui = keyScreen(nil, case[2])
		enterThenKeyStage(gui)
		submit(gui, case[1])
		M.advance(0.3)
		check(r.done and r.ok, "key " .. case[1])
	end
	local Lib0 = loadLib()
	local hashed = Lib0.HashKey("s3cret-Key")
	local Lib, r, gui = keyScreen(nil, { KeyHash = hashed })
	enterThenKeyStage(gui)
	submit(gui, "s3cret-Key")
	M.advance(0.3)
	check(r.done and r.ok, "KeyHash key")
	for _, d in ipairs(gui:GetDescendants()) do
		for _, v in pairs(M.propsOf(d)) do
			if v == "s3cret-Key" and M.classOf(d) ~= "TextBox" then
				check(false, "plaintext key found in a " .. M.classOf(d))
			end
		end
	end
end)

test("KeySystem: Validate gets the key, returns payload to CreateLib", function()
	local got
	local Lib, r, gui = keyScreen(nil, { Validate = function(k) got = k return k == "abc", { token = 42 } end })
	enterThenKeyStage(gui)
	submit(gui, "zzz")
	check(not r.done, "wrong key rejected")
	submit(gui, "abc")
	M.advance(0.3)
	eq(got, "abc", "validate saw the trimmed key")
	check(r.done and r.ok and type(r.payload) == "table" and r.payload.token == 42, "payload returned")
end)

test("KeySystem: Validate returning a truthy non-true value does not unlock", function()
	local Lib, r, gui = keyScreen(nil, { Validate = function() return "yes" end })
	enterThenKeyStage(gui)
	local ui = submit(gui, "anything")
	has(ui.msg.Text, "Invalid key", "rejected")
	check(not r.done, "still locked")
end)

test("KeySystem: a crashing Validate rejects the key and the UI survives", function()
	local Lib, r, gui = keyScreen(nil, { Validate = function() error("server down") end })
	enterThenKeyStage(gui)
	local ui = submit(gui, "anything")
	has(ui.msg.Text, "Invalid key", "rejected")
	check(ui.box.Visible and findByText(gui, "Unlock") ~= nil, "UI still usable")
	check(not r.done, "locked")
end)

test("KeySystem: a slow Validate shows Checking..., and a hung one times out without unlocking", function()
	local Lib, r, gui = keyScreen(nil, { Timeout = 3, Validate = function() task.wait(10) return true end })
	enterThenKeyStage(gui)
	local ui = submit(gui, "anything")
	eq(findByText(gui, "Checking...") ~= nil, true, "button shows Checking...")
	has(ui.msg.Text, "Checking", "status shows checking")
	local before = findByText(gui, "Checking...")
	before.Activated:Fire() -- second click while busy must do nothing
	M.advance(3.5)
	has(ui.msg.Text, "No answer from the key server", "timeout message")
	check(findByText(gui, "Unlock") ~= nil, "button back to Unlock")
	M.advance(10) -- the abandoned check finally says true: it must NOT unlock
	check(not r.done and not Lib.__test.isUnlocked(Lib.__test.liveWindows[1]), "late answer is ignored")
end)

test("KeySystem: misconfigured key system stays locked and says so", function()
	local Lib, r, gui = keyScreen(nil, {})
	enterThenKeyStage(gui)
	local ui = keyUI(gui)
	has(ui.msg.Text, "not set up correctly", "shown on the key stage")
	submit(gui, "hello123")
	submit(gui, "")
	M.advance(5)
	check(not r.done and not Lib.__test.isUnlocked(Lib.__test.liveWindows[1]), "never opens")
end)

test("KeySystem: Loader=false skips Enter/loading but never skips the key", function()
	local Lib, r, gui = keyScreen({ Loader = false })
	check(findByName(gui, "KeyStage").Visible and not findByName(gui, "Welcome").Visible, "starts on the key stage")
	check(not r.done, "locked")
	submit(gui, "nope")
	check(not r.done, "wrong key")
	submit(gui, "hello123")
	M.advance(1.5)
	check(r.done and r.ok and r.win._main.Visible, "opens directly after the key")
end)

test("KeySystem: OnEnter does not fire before the key is accepted", function()
	local entered = 0
	local Lib, r, gui = keyScreen({ OnEnter = function() entered = entered + 1 end })
	enterThenKeyStage(gui)
	submit(gui, "bad")
	M.advance(5)
	eq(entered, 0, "no OnEnter while locked")
	submit(gui, "hello123")
	M.advance(4)
	eq(entered, 1, "OnEnter after unlock")
end)

test("KeySystem: closing the window while locked ends CreateLib with an error", function()
	local Lib, r, gui = keyScreen()
	M.genv.__NovaUI:Destroy()
	M.advance(0.5)
	check(r.done and r.ok == false, "CreateLib raised")
	has(tostring(r.err), "closed before a valid key", "clear message")
end)

test("KeySystem: RightShift / ToggleUI cannot reveal a locked window", function()
	local Lib, r, gui = keyScreen()
	local win = Lib.__test.liveWindows[1]
	uis().InputBegan:Fire(M.input("Keyboard", "RightShift"), false)
	M.advance(1)
	check(not win._main.Visible and not win.Visible, "RightShift ignored")
	Lib:ToggleUI()
	win:SetVisible(true)
	win:_expand()
	M.advance(1)
	check(not win._main.Visible and not win.Visible, "ToggleUI / SetVisible / _expand ignored")
end)

test("KeySystem: element callbacks are gated until the key is accepted", function()
	local Lib, r, gui = keyScreen({ Loader = false })
	local win = Lib.__test.liveWindows[1]
	local tab = win:Tab("Main")
	local hits = { button = 0, toggle = 0, slider = 0, input = 0, drop = 0, color = 0, key = 0 }
	local b = tab:Button("Go", function() hits.button = hits.button + 1 end)
	local t = tab:Toggle("T", false, function() hits.toggle = hits.toggle + 1 end)
	local s = tab:Slider("S", 0, 10, 5, function() hits.slider = hits.slider + 1 end)
	local i = tab:Input("I", "p", function() hits.input = hits.input + 1 end)
	local d = tab:Dropdown("D", { "a", "b" }, function() hits.drop = hits.drop + 1 end)
	local function pickItem(text)
		local buttons = {}
		for _, x in ipairs(d.Instance:GetDescendants()) do
			if M.classOf(x) == "TextButton" then
				table.insert(buttons, x)
			end
		end
		buttons[1].Activated:Fire() -- open the list
		for _, x in ipairs(buttons) do
			if M.propsOf(x).Text == text then
				x.Activated:Fire()
			end
		end
	end
	btnIn(b.Instance).Activated:Fire()
	t:Set(true)
	s:Set(7)
	pickItem("b")
	for _, k in ipairs({ "button", "toggle", "slider", "drop" }) do
		eq(hits[k], 0, "locked: " .. k .. " callback blocked")
	end
	submit(gui, "hello123")
	M.advance(0.3)
	btnIn(b.Instance).Activated:Fire()
	t:Set(false)
	s:Set(3)
	pickItem("a")
	eq(hits.button, 1, "button runs after unlock")
	eq(hits.toggle, 1, "toggle runs after unlock")
	eq(hits.slider, 1, "slider runs after unlock")
	check(hits.drop >= 1, "dropdown runs after unlock")
end)

test("handle in getgenv() exposes only Destroy; re-running replaces the old window", function()
	local Lib = loadLib()
	local w1 = Lib.CreateLib("A", "DarkTheme")
	local n = 0
	for k in pairs(M.genv.__NovaUI) do
		n = n + 1
		eq(k, "Destroy", "only Destroy is exposed")
	end
	eq(n, 1, "one field")
	local w2 = Lib.CreateLib("B", "DarkTheme")
	check(w1._destroyed and not w2._destroyed, "old window destroyed, new alive")
	M.genv.__NovaUI:Destroy()
	check(w2._destroyed, "handle destroys the window")
	check(M.genv.__NovaUI == nil, "handle cleared")
end)

test("the Library table does not expose any window", function()
	local Lib = loadLib()
	task.spawn(function()
		Lib.CreateLib("A", "DarkTheme", { KeySystem = { Key = "k" } })
	end)
	for k, v in pairs(Lib) do
		check(not (type(v) == "table" and rawget(v, "_main")), "Library." .. tostring(k) .. " is not a window")
	end
	check(rawget(Lib, "_windows") == nil and rawget(Lib, "_lastWindow") == nil, "no window registry on Library")
	M.advance(0.1)
end)

----------------------------------------------------------------------
-- 5. Smooth tab navigation
----------------------------------------------------------------------
local function tabsWindow()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local a, b, c = win:Tab("A"), win:Tab("B"), win:Tab("C")
	a:Label("a page")
	b:Label("b page")
	c:Label("c page")
	M.advance(1)
	return Lib, win, a, b, c
end
local TAB_TOP, TAB_H, TAB_GAP = 0, 34, 4
local function indicatorY(win)
	return win._tabIndicator.Position.Y.Offset
end

test("tabs: first tab shows in place, indicator on it", function()
	local _, win, a = tabsWindow()
	check(a._holder.Visible and a._holder.GroupTransparency == 0, "first page visible")
	check(win._tabIndicator.Visible, "indicator visible")
	near(indicatorY(win), TAB_TOP, 0.01, "indicator on tab 1")
	local n = visibleHolders(win)
	eq(n, 1, "one visible page")
end)

test("tabs: switching is animated, not instant", function()
	local _, win, a, b = tabsWindow()
	win:SelectTab(b)
	-- t = 0: nothing has jumped yet
	near(indicatorY(win), TAB_TOP, 0.01, "indicator has not teleported")
	eq(b._holder.GroupTransparency, 1, "new page starts transparent")
	check(b._holder.Visible, "new page is mounted so it can fade in")
	eq(b.Page.Position.Y.Offset, 0, "the page fades in place, it does not slide")
	M.advance(0.06)
	local y = indicatorY(win)
	check(y > TAB_TOP + 0.5 and y < TAB_TOP + TAB_H + TAB_GAP - 0.5, "indicator is mid-glide (" .. y .. ")")
	local fade = b._holder.GroupTransparency
	check(fade > 0 and fade < 1, "new page mid-fade (" .. fade .. ")")
	check(a._holder.GroupTransparency > 0 and a._holder.Visible, "old page still fading out, not cut")
	M.advance(0.6)
	near(indicatorY(win), TAB_TOP + TAB_H + TAB_GAP, 0.01, "indicator lands on tab 2")
	eq(b._holder.GroupTransparency, 0, "new page fully visible")
	near(b.Page.Position.Y.Offset, 0, 0.001, "new page settled")
	check(not a._holder.Visible, "old page unmounted")
	local n, which = visibleHolders(win)
	check(n == 1 and which == b, "exactly one visible page")
end)

test("tabs: pages never slide, in either direction", function()
	local _, win, a, b, c = tabsWindow()
	win:SelectTab(c)
	eq(c.Page.Position.Y.Offset, 0, "going down: no slide")
	M.advance(1)
	win:SelectTab(a)
	eq(a.Page.Position.Y.Offset, 0, "going up: no slide")
	M.advance(1)
end)

test("tabs: SelectTab by name works, unknown name warns and changes nothing", function()
	local _, win, a, b = tabsWindow()
	win:SelectTab("B")
	M.advance(1)
	check(win._selected == b, "by name")
	local before = #M.warnings
	win:SelectTab("Nope")
	check(#M.warnings == before + 1, "warned")
	M.advance(1)
	check(win._selected == b, "selection unchanged")
	check(select(1, visibleHolders(win)) == 1, "still one page")
end)

test("tabs: re-selecting the current tab does nothing (no restart flicker)", function()
	local _, win, a, b = tabsWindow()
	win:SelectTab(b)
	M.advance(1)
	local before = M.tweensCreated
	win:SelectTab(b)
	eq(M.tweensCreated, before, "no new tweens")
	eq(b._holder.GroupTransparency, 0, "still fully visible")
end)

test("tabs: rapid clicking always ends consistent", function()
	local _, win, a, b, c = tabsWindow()
	local seq = { b, c, a, b, c, b, a, c }
	for _, t in ipairs(seq) do
		win:SelectTab(t)
		M.advance(0.04)
	end
	M.advance(1)
	local n, which = visibleHolders(win)
	check(n == 1 and which == c, "one page, the last clicked")
	eq(c._holder.GroupTransparency, 0, "last page fully visible")
	near(c.Page.Position.Y.Offset, 0, 0.001, "last page settled")
	near(indicatorY(win), TAB_TOP + 2 * (TAB_H + TAB_GAP), 0.01, "indicator on the last tab")
end)

test("tabs: A -> B -> A quickly keeps A visible (pending hide is cancelled)", function()
	local _, win, a, b = tabsWindow()
	win:SelectTab(b)
	M.advance(0.05)
	win:SelectTab(a)
	M.advance(1)
	check(a._holder.Visible and a._holder.GroupTransparency == 0, "A visible")
	check(not b._holder.Visible, "B hidden")
end)

test("tabs: button text colours follow the selection", function()
	local _, win, a, b = tabsWindow()
	win:SelectTab(b)
	M.advance(0.5)
	check(b._button.TextColor3 == win.Theme.Text, "selected tab text is the normal text colour")
	check(a._button.TextColor3 == win.Theme.Muted, "other tab is muted")
end)

test("tabs: tab buttons are clickable and navigate", function()
	local _, win, a, b = tabsWindow()
	b._button.Activated:Fire()
	M.advance(1)
	check(win._selected == b and b._holder.Visible, "click navigated")
end)

test("tabs: a button in one tab can open another (Window:SelectTab)", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local main, other = win:Tab("Main"), win:Tab("Other")
	local btn = main:Button("Open", function() win:SelectTab("Other") end)
	btnIn(btn.Instance).Activated:Fire()
	M.advance(1)
	check(win._selected == other, "navigated from a callback")
end)

test("tabs: destroying mid-transition is clean", function()
	local _, win, a, b = tabsWindow()
	win:SelectTab(b)
	M.advance(0.05)
	win:Destroy()
	M.advance(2)
	check(win._destroyed, "destroyed")
end)

test("tabs: tab added after others still gets the right indicator slot", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local a = win:Tab("A")
	local last
	for i = 1, 5 do
		last = win:Tab("T" .. i)
	end
	win:SelectTab(last)
	M.advance(1)
	near(indicatorY(win), TAB_TOP + 5 * (TAB_H + TAB_GAP), 0.01, "6th tab slot")
end)

test("tabs: NewTab uses the same smooth navigation", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme", { Loader = false })
	local t1, t2 = win:NewTab("One"), win:NewTab("Two")
	local s = t1:NewSection("Sec")
	s:NewButton("B", "info", function() end)
	t2:NewSection("Sec2")
	win._tabsByName.Two._button.Activated:Fire()
	M.advance(0.05)
	local y = indicatorY(win)
	check(y > TAB_TOP and y < TAB_TOP + TAB_H + TAB_GAP, "animating")
	M.advance(1)
	check(win._selected == win._tabsByName.Two, "landed on Two")
end)

----------------------------------------------------------------------
-- 6. Enter screen: clearer + draggable
----------------------------------------------------------------------
local function placeButtonsForHitTest(gui)
	-- the mock has no layout engine, so give the widgets real screen rectangles
	local card = findByName(gui, "Loader")
	card.AbsolutePosition = M.Vector2.new(460, 200)
	card.AbsoluteSize = M.Vector2.new(340, 172)
	local enter = findByText(gui, "Enter")
	enter.AbsolutePosition = M.Vector2.new(478, 284)
	enter.AbsoluteSize = M.Vector2.new(304, 40)
	return card, enter
end

local function drag(card, fromX, fromY, toX, toY, kind)
	kind = kind or "MouseButton1"
	local began = M.input(kind, nil, fromX, fromY)
	card.InputBegan:Fire(began)
	if kind == "Touch" then
		-- Roblox hands the SAME input object to every event of one touch
		began.Position = { X = toX, Y = toY, Z = 0 }
		uis().InputChanged:Fire(began)
		uis().InputEnded:Fire(began)
		return
	end
	uis().InputChanged:Fire(M.input("MouseMovement", nil, toX, toY))
	uis().InputEnded:Fire(M.input(kind, nil, toX, toY))
end

test("enter screen: the Enter button is a solid accent button with a readable bold label", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	local enter = findByText(win.Gui, "Enter")
	check(enter ~= nil, "button found")
	check(enter.BackgroundTransparency == 0, "solid fill")
	check(Lib.__test.contrastRatio(enter.TextColor3, enter.BackgroundColor3) >= 4.5, "label contrast >= 4.5:1")
	check(enter.TextSize >= 14, "label size >= 14")
	eq(enter.Font.Name, "GothamBold", "bold font")
	check(findByText(win.Gui, "Drag to move  ·  RightShift hides the menu") == nil and findByName(win.Gui, "Hint") == nil, "no hint sentence on the Enter card")
end)

test("enter screen: hover and press change the Enter fill, leaving restores it", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	local enter = findByText(win.Gui, "Enter")
	local rest = enter.BackgroundColor3
	enter.MouseEnter:Fire()
	M.advance(0.3)
	check(enter.BackgroundColor3 ~= rest, "hover lightens")
	enter.MouseLeave:Fire()
	M.advance(0.3)
	check(enter.BackgroundColor3 == rest, "leave restores")
end)

test("login: every piece of text is readable (>= 4.5:1) on every theme, all stages", function()
	local names = { "LightTheme", "DarkTheme", "GrapeTheme", "BloodTheme", "Ocean", "Midnight", "Sentinel", "Synapse" }
	for _, name in ipairs(names) do
		local Lib = loadLib()
		local r
		task.spawn(function() r = pcall(Lib.CreateLib, "Hub", name, { KeySystem = { Key = "k", Link = "https://x.y" } }) end)
		M.advance(0.2)
		local gui = currentGui()
		local card = findByName(gui, "Loader")
		local function ratio(fg, bg)
			return Lib.__test.contrastRatio(fg, bg)
		end
		-- labels that sit directly on the card
		for _, label in ipairs({ "Title", "Subtitle", "KeyLabel", "Message", "CardClose" }) do
			local d = findByName(gui, label)
			check(d ~= nil, name .. ": " .. label .. " exists")
			if d then
				local r1 = ratio(d.TextColor3, card.BackgroundColor3)
				check(r1 >= 4.5, name .. ": " .. label .. " contrast " .. string.format("%.2f", r1))
			end
		end
		local box = findByName(gui, "KeyBox")
		check(ratio(box.TextColor3, box.BackgroundColor3) >= 7, name .. ": typed key text >= 7:1")
		check(ratio(box.PlaceholderColor3, box.BackgroundColor3) >= 4.5, name .. ": placeholder >= 4.5:1")
		local link = findByText(gui, "Get Key")
		check(ratio(link.TextColor3, link.BackgroundColor3) >= 7, name .. ": link button text >= 7:1")
		-- error + success message colours
		enterThenKeyStage(gui)
		local ui = submit(gui, "wrong")
		check(ratio(ui.msg.TextColor3, card.BackgroundColor3) >= 4.5, name .. ": error text contrast")
		submit(gui, "k")
		check(ratio(ui.msg.TextColor3, card.BackgroundColor3) >= 4.5, name .. ": success text contrast")
		M.genv.__NovaUI:Destroy()
		M.advance(0.5)
	end
end)

test("login: card matches the window, has the gradient border and a close button; no glow or fake loader", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	local card = findByName(win.Gui, "Loader")
	check(card.BackgroundColor3 == win.Theme.Background, "same surface as the window")
	local edge
	for _, ch in ipairs(card:GetChildren()) do
		if M.classOf(ch) == "UIStroke" then
			edge = ch
		end
	end
	check(edge ~= nil, "border exists")
	local hasGrad = false
	for _, ch in ipairs(edge:GetChildren()) do
		hasGrad = hasGrad or M.classOf(ch) == "UIGradient"
	end
	check(not hasGrad, "border is one flat dim line, no gradient")
	check(math.abs(edge.Color.R - edge.Color.B) < 0.03, "border is neutral grey, no accent colour")
	check(findByName(win.Gui, "Glow") == nil and findByName(win.Gui, "BarFill") == nil, "no glow, no loading bar")
	check(findByName(win.Gui, "CardClose") ~= nil, "close button present")
end)

test("enter screen: card can be dragged by its body", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	local card = placeButtonsForHitTest(win.Gui)
	local x0, y0 = card.Position.X.Offset, card.Position.Y.Offset
	drag(card, 500, 230, 560, 270) -- start on the title area, not on the button
	near(card.Position.X.Offset - x0, 60, 0.01, "moved 60px right")
	near(card.Position.Y.Offset - y0, 40, 0.01, "moved 40px down")
	uis().InputChanged:Fire(M.input("MouseMovement", nil, 900, 900)) -- after release: must not move
	near(card.Position.X.Offset - x0, 60, 0.01, "stops following after release")
end)

test("enter screen: pressing on the Enter button does not start a drag", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	local card = placeButtonsForHitTest(win.Gui)
	local x0 = card.Position.X.Offset
	drag(card, 600, 300, 700, 340) -- inside the button rectangle
	near(card.Position.X.Offset, x0, 0.001, "card did not move")
end)

test("enter screen: touch drag works", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	local card = placeButtonsForHitTest(win.Gui)
	local x0 = card.Position.X.Offset
	drag(card, 500, 230, 530, 230, "Touch")
	near(card.Position.X.Offset - x0, 30, 0.01, "moved with touch")
end)

test("enter screen: window opens where the card was dragged", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	local card = placeButtonsForHitTest(win.Gui)
	drag(card, 500, 230, 560, 280)
	local pos = card.Position
	findByText(win.Gui, "Enter").Activated:Fire()
	M.advance(3.5)
	check(win._main.Visible, "window open")
	check(win._main.Position == pos, "window opened at the dragged position")
end)

test("enter screen: key box and Unlock are not drag handles; the rest of the key card is", function()
	local Lib, r, gui = keyScreen()
	enterThenKeyStage(gui)
	local card = findByName(gui, "Loader")
	card.AbsolutePosition = M.Vector2.new(460, 200)
	card.AbsoluteSize = M.Vector2.new(340, 270)
	local ui = keyUI(gui)
	ui.box.AbsolutePosition = M.Vector2.new(478, 304)
	ui.box.AbsoluteSize = M.Vector2.new(304, 40)
	ui.verify.AbsolutePosition = M.Vector2.new(478, 354)
	ui.verify.AbsoluteSize = M.Vector2.new(304, 38)
	local x0 = card.Position.X.Offset
	drag(card, 600, 320, 680, 320) -- on the key box
	near(card.Position.X.Offset, x0, 0.001, "typing area does not drag")
	drag(card, 600, 370, 680, 370) -- on Unlock
	near(card.Position.X.Offset, x0, 0.001, "Unlock does not drag")
	drag(card, 600, 215, 640, 215) -- on the header
	near(card.Position.X.Offset - x0, 40, 0.01, "header drags")
end)

test("enter screen: dragging is blocked from leaving the viewport", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	local card = placeButtonsForHitTest(win.Gui)
	drag(card, 500, 230, 500 + 50000, 230)
	check(math.abs(card.Position.X.Offset) < 5000, "offset is bounded (" .. card.Position.X.Offset .. ")")
end)

test("enter screen: small screens scale the card down", function()
	local Lib = loadLib()
	M.camera.ViewportSize = M.Vector2.new(320, 480)
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	local scale = win._loaderScale.Scale
	check(scale < 1 and scale >= 0.5, "scaled to fit a 320px phone (" .. scale .. ")")
end)

test("enter screen: stages cross-fade and the card resizes smoothly to the key stage", function()
	local Lib, r, gui = keyScreen()
	local card = findByName(gui, "Loader")
	local h0 = card.Size.Y.Offset
	findByText(gui, "Enter").Activated:Fire()
	M.advance(0.05)
	local h1 = card.Size.Y.Offset
	check(h1 > h0 and h1 < 270, "card height mid-tween (" .. h1 .. ")")
	M.advance(0.5)
	eq(card.Size.Y.Offset, 270, "card is key-stage height")
	eq(findByName(gui, "KeyStage").GroupTransparency, 0, "key stage fully visible")
end)

test("enter screen: Link button copies the link when the executor can", function()
	local Lib = loadLib()
	local copied
	_G.setclipboard = function(s) copied = s end
	local r = startKey(Lib, { Key = "k", Link = "https://example.com/key", LinkText = "Get Key" })
	M.advance(0.2)
	local gui = currentGui()
	enterThenKeyStage(gui)
	local linkBtn = findByText(gui, "Get Key")
	check(linkBtn ~= nil, "link button shown")
	linkBtn.Activated:Fire()
	eq(copied, "https://example.com/key", "link copied")
	_G.setclipboard = nil
	linkBtn.Activated:Fire()
	has(keyUI(gui).msg.Text, "https://example.com/key", "fallback shows the link in the message")
end)

test("enter screen: Note replaces the subtitle on the key stage", function()
	local Lib, r, gui = keyScreen(nil, { Key = "k", Note = "Join our Discord for a key" })
	enterThenKeyStage(gui)
	check(findByText(gui, "Join our Discord for a key") ~= nil, "note shown")
end)

test("enter screen: destroying during each stage leaves no stray errors", function()
	for stage = 1, 4 do
		local Lib = loadLib()
		local r = startKey(Lib, { Key = "k" })
		M.advance(0.2)
		local gui = currentGui()
		if stage >= 2 then
			enterThenKeyStage(gui)
		end
		if stage >= 3 then
			submit(gui, "k")
			M.advance(0.7)
		end
		M.genv.__NovaUI:Destroy()
		M.advance(5)
		expectErrors = false
	end
end)

----------------------------------------------------------------------
-- 6b. Closing and hiding fold the window away (reverse of opening)
----------------------------------------------------------------------
local TOPBAR_H = 52

test("hide: collapses in two smooth phases, not instantly", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	local full = win._main.Size.Y.Offset
	win:SetVisible(false)
	near(win._main.Size.Y.Offset, full, 0.01, "nothing jumps at t=0")
	M.advance(0.1)
	local h = win._main.Size.Y.Offset
	check(h < full and h > TOPBAR_H, "folding (" .. h .. ")")
	M.advance(0.2)
	check(win._main.Size.Y.Offset < TOPBAR_H + 1 and win._main.Visible, "folded to the title bar, still visible")
	M.advance(0.3)
	check(not win._main.Visible, "hidden at the end")
end)

test("hide then quickly show again ends fully open", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	win:SetVisible(false)
	M.advance(0.1)
	win:SetVisible(true)
	M.advance(1.5)
	check(win._main.Visible and win.Visible, "visible")
	near(win._main.Size.Y.Offset, win._size.Y, 0.5, "full height")
end)

test("close button folds the window away, then destroys it", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	local gui = win.Gui
	findByName(gui, "Close").Activated:Fire()
	M.advance(0.1)
	check(not win._destroyed and win._main.Visible, "still animating at 0.1s")
	check(win._main.Size.Y.Offset < win._size.Y, "already shrinking")
	M.advance(0.5)
	check(win._destroyed, "destroyed after the animation")
	check(M.genv.__NovaUI == nil, "handle cleared")
end)

test("close: re-opening or double-closing during the animation does nothing weird", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	win:Close()
	win:Close()
	win:SetVisible(true)
	uis().InputBegan:Fire(M.input("Keyboard", "RightShift"), false)
	M.advance(1)
	check(win._destroyed, "still closes")
end)

test("close while hidden destroys at once", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	win:SetVisible(false)
	M.advance(1)
	win:Close()
	check(win._destroyed, "instant")
end)

test("Window:Destroy() stays instant", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	win:Destroy()
	check(win._destroyed, "instant")
end)

test("login card X button fades the card out; on a locked window CreateLib ends with the closed error", function()
	local Lib, r, gui = keyScreen()
	local card = findByName(gui, "Loader")
	findByName(gui, "CardClose").Activated:Fire()
	M.advance(0.1)
	check(not r.done and card.GroupTransparency > 0 and card.GroupTransparency < 1, "fading")
	M.advance(0.5)
	check(r.done and r.ok == false, "CreateLib raised")
	has(tostring(r.err), "closed before a valid key", "clear message")
end)

test("login card X button on an unlocked (no key) window just closes it", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.1)
	findByName(win.Gui, "CardClose").Activated:Fire()
	M.advance(0.5)
	check(win._destroyed, "closed")
end)

----------------------------------------------------------------------
-- 6c. Custom login image
----------------------------------------------------------------------
local PNG = "\137PNG\r\n\26\n" .. string.rep("x", 40)
local JPG = "\255\216\255\224" .. string.rep("y", 40)

-- Fake executor file API. Returns a table recording what happened.
local function fakeExecutor(data, opts)
	opts = opts or {}
	local rec = { files = {}, gets = 0, folders = {}, urls = {} }
	_G.writefile = function(path, content) rec.files[path] = content end
	_G.isfile = function(path) return rec.files[path] ~= nil end
	_G.makefolder = function(path) table.insert(rec.folders, path) end
	_G.getcustomasset = function(path) return "rbxasset://custom/" .. path end
	M.game.HttpGet = function(_, url)
		rec.gets = rec.gets + 1
		table.insert(rec.urls, url)
		if opts.wait then
			task.wait(opts.wait)
		end
		if opts.fail then
			error("HTTP 404")
		end
		return data
	end
	return rec
end
local function clearExecutor()
	_G.writefile, _G.isfile, _G.makefolder, _G.getcustomasset, _G.getsynasset = nil, nil, nil, nil, nil
	_G.request, _G.http_request = nil, nil
end
local function warned(part)
	for _, w in ipairs(M.warnings) do
		if string.find(w, part, 1, true) then
			return true
		end
	end
	return false
end
local function imageOf(win)
	return findByName(win.Gui, "LogoImage")
end

test("image: asset id (number, digits string, rbxassetid://) shows at once", function()
	for _, src in ipairs({ 12345, "12345", "rbxassetid://12345" }) do
		local Lib = loadLib()
		local win = Lib.CreateLib("Hub", "DarkTheme", { Image = src })
		local img = imageOf(win)
		check(img ~= nil, tostring(src) .. ": image label exists")
		eq(img.Image, "rbxassetid://12345", tostring(src) .. ": asset")
		eq(img.ImageTransparency, 1, "starts transparent (fades in)")
		M.advance(0.5)
		eq(img.ImageTransparency, 0, "faded in")
		eq(findByName(win.Gui, "LogoText").TextTransparency, 1, "letter faded out")
	end
end)

test("image: no Image option builds no image label and keeps the letter", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	eq(findByName(win.Gui, "LogoImage").Image, "", "no picture set")
	eq(findByName(win.Gui, "LogoImage").ImageTransparency, 1, "picture layer invisible")
	eq(findByName(win.Gui, "LogoText").TextTransparency, 0, "letter visible")
end)

test("image: unsafe or invalid sources are never fetched", function()
	for _, bad in ipairs({
		"file:///etc/passwd", "javascript:alert(1)", "ftp://example.com/a.png", "https://exa mple.com/a b.png",
		"data:image/png;base64,AAAA", "", {}, -5, 1.5, 0, true, "https://example.com/\"onerror=1",
		"rbxasset://../../secret.png", "../../etc/passwd",
	}) do
		local Lib = loadLib()
		local rec = fakeExecutor(PNG)
		local win = Lib.CreateLib("Hub", "DarkTheme", { Image = bad })
		M.advance(0.5)
		eq(rec.gets, 0, "no request for " .. tostring(bad))
		check(next(rec.files) == nil, "no file for " .. tostring(bad))
		eq(imageOf(win).Image, "", "no image for " .. tostring(bad))
		clearExecutor()
	end
end)

test("image: destroying the window before a slow download ends is clean", function()
	local Lib = loadLib()
	fakeExecutor(PNG, { wait = 2 })
	local win = Lib.CreateLib("Hub", "DarkTheme", { Image = "https://example.com/slow.png" })
	M.advance(0.5)
	local img = imageOf(win)
	win:Destroy()
	M.advance(5)
	check(win._destroyed, "destroyed without errors")
	eq(img.Image, "", "the late download does not touch the destroyed window")
	clearExecutor()
end)

test("image: works on the key screen too, and Logo is an alias", function()
	local Lib = loadLib()
	local r = startKey(Lib, { Key = "k" }, { Logo = 777 })
	M.advance(0.5)
	local gui = currentGui()
	eq(findByName(gui, "LogoImage").Image, "rbxassetid://777", "alias works with a key system")
	check(not r.done, "still locked")
end)

----------------------------------------------------------------------
-- 6d. Hotkeys: chips on buttons/toggles, shared capture, no annoyances
----------------------------------------------------------------------
local function press(code, processed)
	uis().InputBegan:Fire(M.input("Keyboard", code), processed or false)
end
local function mouseDown(kind, processed)
	uis().InputBegan:Fire(M.input(kind or "MouseButton1"), processed == nil and true or processed)
end
local function mouseUp(kind)
	uis().InputEnded:Fire(M.input(kind or "MouseButton1"))
end
local function chipOf(obj)
	return findByName(obj.Instance, "Hotkey")
end
local function hkWindow(extra)
	local Lib = loadLib()
	local opts = { Loader = false }
	for k, v in pairs(extra or {}) do
		opts[k] = v
	end
	local win = Lib.new(opts)
	local tab = win:Tab("Main")
	return Lib, win, tab
end
local KC = function(name) return Enum.KeyCode[name] end

test("hotkeys: every button and toggle gets a hotkey box showing None", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end)
	local t = tab:Toggle("Fly", false, function() end)
	check(chipOf(b) ~= nil and chipOf(t) ~= nil, "boxes present")
	eq(chipOf(b).Text, "None", "button box")
	eq(chipOf(t).Text, "None", "toggle box")
	eq(chipOf(b).Size.X.Offset, 46, "fixed width")
	eq(chipOf(b).Size.Y.Offset, 22, "fixed height")
end)

test("hotkeys: Hotkeys=false hides all boxes; Hotkey=false removes one entirely", function()
	local _, win, tab = hkWindow({ Hotkeys = false })
	local b = tab:Button("Go", function() end)
	check(chipOf(b) == nil, "no box when window disables them")
	local _, win2, tab2 = hkWindow()
	local b2 = tab2:Button("Go", function() end, { Hotkey = false })
	local t2 = tab2:Toggle("T", false, function() end, { Hotkey = false })
	check(chipOf(b2) == nil and chipOf(t2) == nil, "no box with Hotkey=false")
	eq(b2:SetHotkey(KC("F")), false, "SetHotkey refused when disabled")
	eq(b2:GetHotkey(), nil, "no key")
	press("F")
	eq(#win2._hotkeys, 0, "nothing registered")
end)

test("hotkeys: click box, press a key -> bound, then the key runs the button", function()
	local _, win, tab = hkWindow()
	local hits = 0
	local b = tab:Button("Go", function() hits = hits + 1 end)
	chipOf(b).Activated:Fire()
	eq(chipOf(b).Text, "...", "listening")
	press("F")
	eq(chipOf(b).Text, "F", "shows the key")
	eq(hits, 0, "the key press that binds does NOT also fire the button")
	press("F")
	eq(hits, 1, "hotkey fires the button")
	check(b:GetHotkey() == KC("F"), "GetHotkey")
	check(win._capture == nil, "capture finished")
end)

test("hotkeys: toggle hotkey flips the toggle and runs its callback", function()
	local _, win, tab = hkWindow()
	local states = {}
	local t = tab:Toggle("Fly", false, function(v) table.insert(states, v) end)
	chipOf(t).Activated:Fire()
	press("G")
	press("G")
	press("G")
	eq(#states, 2, "two flips")
	eq(states[1], true, "on")
	eq(states[2], false, "off")
	eq(t.Get(), false, "state matches")
end)

test("hotkeys: default Hotkey works at once; works without boxes too", function()
	local _, win, tab = hkWindow({ Hotkeys = false })
	local hits = 0
	tab:Button("Go", function() hits = hits + 1 end, { Hotkey = KC("H") })
	press("H")
	eq(hits, 1, "code-set hotkey works with Hotkeys=false")
	local _, win2, tab2 = hkWindow()
	local b = tab2:Button("Go", function() end, { Hotkey = KC("J") })
	eq(chipOf(b).Text, "J", "default shown in the box")
	local before = #M.warnings
	tab2:Button("Bad", function() end, { Hotkey = "F" })
	check(#M.warnings == before + 1, "non-KeyCode default warns")
end)

test("hotkeys: Escape cancels and keeps the old key (does not bind Escape)", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end, { Hotkey = KC("F") })
	chipOf(b).Activated:Fire()
	press("Escape")
	eq(chipOf(b).Text, "F", "restored")
	check(b:GetHotkey() == KC("F"), "key kept")
	check(win._capture == nil, "capture ended")
end)

test("hotkeys: M1 cancels (even though the GUI marks it processed) and keeps the key", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end, { Hotkey = KC("F") })
	chipOf(b).Activated:Fire()
	mouseDown("MouseButton1", true)
	eq(chipOf(b).Text, "F", "restored, not 'MouseButton1', not stuck on ...")
	check(b:GetHotkey() == KC("F"), "key kept")
	check(win._capture == nil, "capture ended")
	mouseUp()
end)

test("hotkeys: M2, M3 and touch also cancel", function()
	for _, kind in ipairs({ "MouseButton2", "MouseButton3", "Touch" }) do
		local _, win, tab = hkWindow()
		local b = tab:Button("Go", function() end)
		chipOf(b).Activated:Fire()
		mouseDown(kind)
		eq(chipOf(b).Text, "None", kind .. " cancelled")
		check(win._capture == nil, kind .. " capture ended")
		mouseUp(kind)
	end
end)

test("hotkeys: the click that cancels cannot press the toggle underneath it", function()
	local _, win, tab = hkWindow()
	local flips = 0
	local t = tab:Toggle("Fly", false, function() flips = flips + 1 end)
	local other = tab:Button("Go", function() end)
	chipOf(other).Activated:Fire()
	mouseDown() -- press anywhere cancels...
	local hit = btnIn(t.Instance)
	hit.Activated:Fire() -- ...and the release lands on the toggle
	eq(flips, 0, "toggle callback not run")
	eq(t.Get(), false, "toggle state not flipped (no desync)")
	mouseUp()
	hit.Activated:Fire() -- same frame as the release: still part of the cancelling click
	eq(flips, 0, "release-frame click still swallowed")
	M.advance(0.3)
	hit.Activated:Fire()
	eq(flips, 1, "clicks work normally afterwards")
	eq(t.Get(), true, "state flipped")
end)

test("hotkeys: clicking the box again while binding cancels instead of re-arming", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end)
	local chip = chipOf(b)
	chip.Activated:Fire()
	mouseDown() -- press on the box itself
	chip.Activated:Fire() -- its release
	eq(chip.Text, "None", "cancelled and not listening again")
	check(win._capture == nil, "no capture")
	mouseUp()
	M.advance(0.3)
	chip.Activated:Fire()
	eq(chip.Text, "...", "a fresh click starts a new bind")
end)

test("hotkeys: if the release event is lost, clicks are not blocked forever", function()
	local _, win, tab = hkWindow()
	local t = tab:Toggle("Fly", false, function() end)
	local b = tab:Button("Go", function() end)
	chipOf(b).Activated:Fire()
	mouseDown() -- no mouseUp ever arrives
	btnIn(t.Instance).Activated:Fire()
	eq(t.Get(), false, "swallowed at first")
	M.advance(6)
	btnIn(t.Instance).Activated:Fire()
	eq(t.Get(), true, "works again after 5s at most")
end)

test("hotkeys: Backspace and Delete clear the binding", function()
	for _, clear in ipairs({ "Backspace", "Delete" }) do
		local _, win, tab = hkWindow()
		local hits = 0
		local b = tab:Button("Go", function() hits = hits + 1 end, { Hotkey = KC("F") })
		chipOf(b).Activated:Fire()
		press(clear)
		eq(chipOf(b).Text, "None", clear .. " cleared")
		eq(b:GetHotkey(), nil, "no key")
		press("F")
		eq(hits, 0, "old key no longer fires")
	end
end)

test("hotkeys: a key used elsewhere is refused with 'Taken', old binding survives", function()
	local _, win, tab = hkWindow()
	local hitsA, hitsB = 0, 0
	local a = tab:Button("A", function() hitsA = hitsA + 1 end, { Hotkey = KC("F") })
	local b = tab:Toggle("B", false, function() hitsB = hitsB + 1 end, { Hotkey = KC("G") })
	chipOf(b).Activated:Fire()
	press("F")
	eq(chipOf(b).Text, "Taken", "flash")
	check(b:GetHotkey() == KC("G"), "B keeps G")
	check(a:GetHotkey() == KC("F"), "A keeps F")
	eq(hitsA, 0, "A not fired by the refused bind")
	M.advance(1.2)
	eq(chipOf(b).Text, "G", "box restored after the flash")
	chipOf(a).Activated:Fire()
	press("F") -- re-binding its own key is fine
	eq(chipOf(a).Text, "F", "own key accepted")
end)

test("hotkeys: the menu key (RightShift) cannot be bound and does NOT hide the window while binding", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end)
	M.advance(1)
	chipOf(b).Activated:Fire()
	press("RightShift")
	eq(chipOf(b).Text, "Taken", "refused")
	M.advance(0.5)
	check(win.Visible and win._main.Visible, "window still open")
	M.advance(1.2)
	press("RightShift")
	M.advance(1)
	check(not win.Visible, "RightShift hides it again once not binding")
end)

test("hotkeys: binding mode times out after 8 seconds", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end, { Hotkey = KC("F") })
	chipOf(b).Activated:Fire()
	M.advance(7)
	eq(chipOf(b).Text, "...", "still listening at 7s")
	M.advance(1.5)
	eq(chipOf(b).Text, "F", "restored at 8s")
	check(win._capture == nil, "capture cleared")
end)

test("hotkeys: starting a second bind cancels the first", function()
	local _, win, tab = hkWindow()
	local a = tab:Button("A", function() end, { Hotkey = KC("F") })
	local b = tab:Button("B", function() end)
	chipOf(a).Activated:Fire()
	chipOf(b).Activated:Fire()
	eq(chipOf(a).Text, "F", "first restored")
	eq(chipOf(b).Text, "...", "second listening")
	press("K")
	eq(chipOf(b).Text, "K", "key went to the second only")
	eq(chipOf(a).Text, "F", "first untouched")
end)

test("hotkeys: while binding, other hotkeys do not fire", function()
	local _, win, tab = hkWindow()
	local hits = 0
	tab:Button("A", function() hits = hits + 1 end, { Hotkey = KC("F") })
	local b = tab:Button("B", function() end)
	chipOf(b).Activated:Fire()
	press("F")
	eq(hits, 0, "A did not fire while B was binding")
end)

test("hotkeys: typing in a text box, or a processed key, never fires hotkeys", function()
	local _, win, tab = hkWindow()
	local hits = 0
	tab:Button("A", function() hits = hits + 1 end, { Hotkey = KC("F") })
	M.focused = { fake = "textbox" }
	press("F")
	eq(hits, 0, "text box focused")
	M.focused = nil
	press("F", true)
	eq(hits, 0, "processed by chat/other GUI")
	press("F")
	eq(hits, 1, "normal press works")
end)

test("hotkeys: hotkeys still work while the menu is hidden", function()
	local _, win, tab = hkWindow()
	local hits = 0
	tab:Button("A", function() hits = hits + 1 end, { Hotkey = KC("F") })
	win:SetVisible(false)
	M.advance(1)
	press("F")
	eq(hits, 1, "fires while hidden")
end)

test("hotkeys: locked (key system) windows ignore hotkeys, then work after unlock", function()
	local Lib, r, gui = keyScreen({ Loader = false })
	local win = Lib.__test.liveWindows[1]
	local tab = win:Tab("Main")
	local hits, state = 0, {}
	tab:Button("A", function() hits = hits + 1 end, { Hotkey = KC("F") })
	local t = tab:Toggle("T", false, function(v) table.insert(state, v) end, { Hotkey = KC("G") })
	press("F")
	press("G")
	eq(hits, 0, "button hotkey blocked")
	eq(#state, 0, "toggle hotkey blocked")
	eq(t.Get(), false, "toggle state not flipped while locked")
	submit(gui, "hello123")
	M.advance(0.3)
	press("F")
	press("G")
	eq(hits, 1, "button works after unlock")
	eq(#state, 1, "toggle works after unlock")
end)

test("hotkeys: closing windows ignore hotkeys", function()
	local _, win, tab = hkWindow()
	local hits = 0
	tab:Button("A", function() hits = hits + 1 end, { Hotkey = KC("F") })
	M.advance(1)
	win:Close()
	press("F")
	eq(hits, 0, "inert while closing")
	M.advance(1)
end)

test("hotkeys: SetHotkey / GetHotkey / OnHotkeyChanged", function()
	local _, win, tab = hkWindow()
	local log = {}
	local b = tab:Button("Go", function() end, { OnHotkeyChanged = function(k) table.insert(log, k and k.Name or "nil") end })
	eq(b:SetHotkey(KC("L")), true, "set")
	eq(chipOf(b).Text, "L", "box updated")
	eq(b:SetHotkey("L"), false, "string refused")
	check(b:GetHotkey() == KC("L"), "unchanged after refusal")
	eq(b:SetHotkey(nil), true, "cleared")
	eq(chipOf(b).Text, "None", "box updated")
	chipOf(b).Activated:Fire()
	press("M")
	eq(table.concat(log, ","), "L,nil,M", "callback sees API changes and box changes")
end)

test("hotkeys: GetHotkeys / SetHotkeys save and restore, duplicates get unique ids", function()
	local _, win, tab = hkWindow()
	local a = tab:Button("Go", function() end, { Hotkey = KC("F") })
	local b = tab:Button("Go", function() end, { Hotkey = KC("G") })
	local t = tab:Toggle("Fly", false, function() end)
	local saved = win:GetHotkeys()
	eq(saved["Main/Go"], "F", "first Go")
	eq(saved["Main/Go #2"], "G", "second Go")
	eq(saved["Main/Fly"], nil, "unbound not saved")
	win:SetHotkeys({ ["Main/Go"] = false, ["Main/Fly"] = "H" })
	eq(a:GetHotkey(), nil, "cleared by false")
	check(t:GetHotkey() == KC("H"), "set by name")
	check(b:GetHotkey() == KC("G"), "untouched entries stay")
	local before = #M.warnings
	win:SetHotkeys({ ["Main/Fly"] = "G" }) -- G belongs to Go #2
	check(#M.warnings == before + 1 and t:GetHotkey() == KC("H"), "conflict refused with a warning")
	win:SetHotkeys("nope")
	check(#M.warnings == before + 2, "bad argument warns")
end)

test("hotkeys: key names are short and readable in the box", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end)
	for code, want in pairs({ RightControl = "RCtrl", One = "1", Return = "Enter", LeftShift = "LShift", F5 = "F5", Space = "Space" }) do
		b:SetHotkey(KC(code))
		eq(chipOf(b).Text, want, code)
	end
end)

test("hotkeys: the button leaves room for its box, ignores a Style option, and the click still works", function()
	for _, style in ipairs({ "Default", "Pill", "Glow" }) do
		local _, win, tab = hkWindow()
		local hits = 0
		local b = tab:Button("Go", function() hits = hits + 1 end, { Style = style })
		check(chipOf(b) ~= nil, style .. ": box present")
		local hit = findByName(b.Instance, "Hit")
		check(hit ~= nil and hit.Size.X.Offset == -(46 + 6), style .. ": button leaves room for the box")
		hit.Activated:Fire()
		eq(hits, 1, style .. ": click works")
	end
	local _, win2, tab2 = hkWindow({ Hotkeys = false })
	local b2 = tab2:Button("Go", function() end)
	eq(findByName(b2.Instance, "Hit").Size.X.Offset, 0, "full width without boxes")
end)

test("hotkeys: toggle label leaves room for the box and the checkbox", function()
	local _, win, tab = hkWindow()
	local t = tab:Toggle("A long toggle name here", false, function() end)
	local label = findByName(t.Instance, "Label")
	eq(label.Size.X.Offset, -(30 + 28 + 6 + 46 + 8), "label width")
	local chip = chipOf(t)
	eq(chip.Position.X.Offset, -(26 + 6 + 28 + 6), "box sits left of the On/Off word")
	local _, win2, tab2 = hkWindow({ Hotkeys = false })
	local t2 = tab2:Toggle("x", false, function() end)
	eq(findByName(t2.Instance, "Label").Size.X.Offset, -(30 + 28 + 6), "layout without boxes: room for the On/Off word")
end)

test("hotkeys: Keybind element uses the same capture (M1/Esc cancel, clear, RightShift refused, no double fire)", function()
	local _, win, tab = hkWindow()
	local hits = 0
	local kb = tab:Keybind("Fly key", KC("F"), function() hits = hits + 1 end)
	local button = findByName(kb.Instance, "Key")
	press("F")
	eq(hits, 1, "default key fires")
	button.Activated:Fire()
	eq(button.Text, "...", "listening")
	mouseDown()
	eq(button.Text, "F", "M1 cancels (used to leave it stuck on ...)")
	mouseUp()
	M.advance(0.3)
	button.Activated:Fire()
	press("Escape")
	eq(button.Text, "F", "Esc cancels (used to bind Escape)")
	button.Activated:Fire()
	press("RightShift")
	eq(button.Text, "Taken", "refused")
	M.advance(0.5)
	check(win.Visible, "RightShift did not hide the window (used to)")
	M.advance(1.2)
	button.Activated:Fire()
	press("K")
	eq(button.Text, "K", "rebound")
	eq(hits, 1, "binding press did not fire the callback")
	press("K")
	eq(hits, 2, "new key fires")
	press("F")
	eq(hits, 2, "old key no longer fires")
	button.Activated:Fire()
	press("Backspace")
	eq(button.Text, "None", "cleared")
	press("K")
	eq(hits, 2, "cleared key no longer fires")
end)

test("hotkeys: a Keybind and a button box cannot share a key at runtime", function()
	local _, win, tab = hkWindow()
	local kb = tab:Keybind("Fly key", KC("F"), function() end)
	local b = tab:Button("Go", function() end)
	chipOf(b).Activated:Fire()
	press("F")
	eq(chipOf(b).Text, "Taken", "button box refused the Keybind's key")
end)

test("hotkeys: the NewButton/NewToggle API accepts the optional opts argument", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme", { Loader = false })
	local sec = win:NewTab("T"):NewSection("S")
	local hits, flips = 0, 0
	local b = sec:NewButton("B", "info", function() hits = hits + 1 end, { Hotkey = KC("H") })
	local t = sec:NewToggle("T", "info", function() flips = flips + 1 end, { Hotkey = KC("J") })
	press("H")
	press("J")
	eq(hits, 1, "button")
	eq(flips, 1, "toggle")
	check(b:GetHotkey() == KC("H") and t:GetHotkey() == KC("J"), "GetHotkey on these objects")
	check(b:SetHotkey(KC("K")), "SetHotkey on these objects")
	local plain = sec:NewButton("P", "info", function() end)
	check(plain:GetHotkey() == nil, "plain calls still work and get a box")
end)

test("hotkeys: destroying while binding is clean (timeout fires on a dead window)", function()
	local _, win, tab = hkWindow()
	local b = tab:Button("Go", function() end)
	chipOf(b).Activated:Fire()
	win:Destroy()
	M.advance(10)
	check(win._destroyed, "destroyed without errors")
end)

----------------------------------------------------------------------
-- 6e. Keep the window on screen
----------------------------------------------------------------------
local function centerOf(gui)
	local vp = M.camera.ViewportSize
	local pos = gui.Position
	return vp.X * pos.X.Scale + pos.X.Offset, vp.Y * pos.Y.Scale + pos.Y.Offset
end
local function isInside(win, gui, w, h)
	local vp = M.camera.ViewportSize
	local cx, cy = centerOf(gui)
	local eps = 0.6
	return cx - w / 2 >= 8 - eps and cx + w / 2 <= vp.X - 8 + eps and cy - h / 2 >= 8 - eps and cy + h / 2 <= vp.Y - 8 + eps
end
local function dragWindow(win, dx, dy)
	local bar = findByName(win.Gui, "TopBar")
	local cx, cy = centerOf(win._main)
	bar.InputBegan:Fire(M.input("MouseButton1", nil, cx, cy))
	uis().InputChanged:Fire(M.input("MouseMovement", nil, cx + dx, cy + dy))
end
local function release()
	uis().InputEnded:Fire(M.input("MouseButton1"))
end

test("edge: dragging past any edge only pushes back softly, and release glides it fully inside", function()
	for name, delta in pairs({ left = { -3000, 0 }, right = { 3000, 0 }, up = { 0, -3000 }, down = { 0, 3000 }, corner = { 3000, 3000 } }) do
		local Lib = loadLib()
		local win = Lib.new({ Loader = false })
		M.advance(1)
		local w, h = win._size.X * win._uiScale.Scale, win._size.Y * win._uiScale.Scale
		dragWindow(win, delta[1], delta[2])
		local cx, cy = centerOf(win._main)
		local vp = M.camera.ViewportSize
		check(cx >= w / 2 + 8 - 41 and cx <= vp.X - w / 2 - 8 + 41, name .. ": x overshoot is at most 40px")
		check(cy >= h / 2 + 8 - 41 and cy <= vp.Y - h / 2 - 8 + 41, name .. ": y overshoot is at most 40px")
		release()
		M.advance(0.6)
		check(isInside(win, win._main, w, h), name .. ": settled fully inside after release")
	end
end)

test("edge: release glides back (animated), it does not teleport", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	dragWindow(win, 3000, 0)
	local x0 = centerOf(win._main)
	release()
	local x1 = centerOf(win._main)
	near(x1, x0, 0.001, "nothing jumps at t=0")
	M.advance(0.05)
	local x2 = centerOf(win._main)
	check(x2 < x0 and x2 > x0 - 40, "mid-glide (" .. x0 .. " -> " .. x2 .. ")")
	M.advance(0.5)
end)

test("edge: BUG REPRODUCTION - window left half off-screen, closed and reopened, ends up inside", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false, KeepOnScreen = false })
	M.advance(1)
	-- the old behaviour allowed the centre at the very edge / above the top, title bar unreachable
	win._main.Position = UDim2.new(0.5, 640, 0.5, -400)
	win:SetVisible(false)
	M.advance(1)
	check(not isInside(win, win._main, win._size.X, win._size.Y), "precondition: it really is off-screen")
	local Lib2 = loadLib()
	local win2 = Lib2.new({ Loader = false })
	M.advance(1)
	win2._main.Position = UDim2.new(0.5, 640, 0.5, -400)
	win2:SetVisible(false)
	M.advance(1)
	win2:SetVisible(true)
	M.advance(1.2)
	check(isInside(win2, win2._main, win2._size.X, win2._size.Y), "reopened fully inside")
	local top = select(2, centerOf(win2._main)) - win2._size.Y / 2
	check(top >= 0, "title bar reachable (top = " .. top .. ")")
end)

test("edge: restoring a minimized window near the bottom edge keeps it inside", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	dragWindow(win, 0, 3000)
	release()
	M.advance(0.6)
	win:SetMinimized(true)
	M.advance(0.6)
	dragWindow(win, 0, 3000)
	release()
	M.advance(0.6)
	win:SetMinimized(false)
	M.advance(1)
	check(isInside(win, win._main, win._size.X, win._size.Y), "inside after restore")
end)

test("edge: shrinking the viewport pulls the window back in", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	dragWindow(win, 400, 200)
	release()
	M.advance(0.6)
	M.camera.ViewportSize = M.Vector2.new(900, 520)
	M.advance(1)
	local w, h = win._size.X * win._uiScale.Scale, win._size.Y * win._uiScale.Scale
	check(isInside(win, win._main, w, h), "inside the smaller viewport")
end)

test("edge: a window bigger than the viewport is centred on that axis", function()
	local Lib = loadLib()
	M.camera.ViewportSize = M.Vector2.new(300, 300)
	local win = Lib.new({ Loader = false, Size = M.Vector2.new(580, 380) })
	M.advance(1)
	win._uiScale.Scale = 1 -- force it larger than the screen
	dragWindow(win, 500, 500)
	release()
	M.advance(0.6)
	local cx, cy = centerOf(win._main)
	near(cx, 150, 0.6, "centred horizontally")
	near(cy, 150, 0.6, "centred vertically")
end)

test("edge: dragging again during the glide takes over (no fighting the tween)", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	dragWindow(win, 3000, 0)
	release()
	M.advance(0.05)
	local bar = findByName(win.Gui, "TopBar")
	local cx, cy = centerOf(win._main)
	bar.InputBegan:Fire(M.input("MouseButton1", nil, cx, cy))
	uis().InputChanged:Fire(M.input("MouseMovement", nil, cx - 100, cy))
	local held = centerOf(win._main)
	M.advance(0.3)
	near(centerOf(win._main), held, 0.5, "stays where the pointer put it while held")
	release()
	M.advance(0.5)
end)

test("edge: already-inside windows trigger no settle tween", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	M.advance(1)
	dragWindow(win, 20, 20)
	local before = M.tweensCreated
	release()
	eq(M.tweensCreated, before, "no tween when nothing needs fixing")
end)

test("edge: KeepOnScreen=false keeps the old centre-only behaviour", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false, KeepOnScreen = false })
	M.advance(1)
	dragWindow(win, 3000, 0)
	release()
	M.advance(1)
	local cx = centerOf(win._main)
	near(cx, M.camera.ViewportSize.X, 0.6, "centre allowed on the very edge, as before")
end)

test("edge: the login card is kept on screen the same way", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme")
	M.advance(0.2)
	local card = findByName(win.Gui, "Loader")
	card.AbsolutePosition = M.Vector2.new(460, 200)
	card.AbsoluteSize = M.Vector2.new(340, 172)
	card.InputBegan:Fire(M.input("MouseButton1", nil, 500, 230))
	uis().InputChanged:Fire(M.input("MouseMovement", nil, 9000, 230))
	release()
	M.advance(0.6)
	local cx = centerOf(card)
	local half = 340 / 2 * win._loaderScale.Scale
	check(cx + half <= M.camera.ViewportSize.X - 8 + 0.6, "card fully inside on the right")
end)

----------------------------------------------------------------------
-- 6b. Settings panel: gear, colours, themes, presets
----------------------------------------------------------------------
local function setWin(extra)
	local Lib = loadLib()
	local opts = { Loader = false }
	for k, v in pairs(extra or {}) do
		opts[k] = v
	end
	local win = Lib.new(opts)
	local tab = win:Tab("Main")
	tab:Button("Demo", function() end)
	win:SetVisible(true)
	M.advance(0.6)
	return Lib, win, tab
end
local function gear(win)
	return findByName(win._topBar, "Settings")
end
local function clickRow(win, text)
	win:_buildSettings()
	local page = win._settings.page
	local label = findByText(page, text)
	assert(label, "no control labelled " .. text)
	if M.classOf(label) == "TextButton" then
		label.Activated:Fire()
		return
	end
	local row = label
	while row.Parent.Name ~= "Body" do
		row = row.Parent
	end
	btnIn(row).Activated:Fire()
end
local function optionByText(root, text)
	for _, d in ipairs(root:GetDescendants()) do
		if M.classOf(d) == "TextButton" and d.Name == "Option" and M.propsOf(d).Text == text then
			return d
		end
	end
end
local function c3(r, g, b) return M.Color3.fromRGB(r, g, b) end

test("settings: gear button sits left of minimize and close, inside the top bar", function()
	local _, win = setWin()
	local g = gear(win)
	check(g ~= nil, "gear exists")
	eq(g.Position.X.Offset, -82, "left of minimize (-48)")
	check(g.Text ~= "", "has an icon")
	check(g.Position.X.Offset < findByName(win._topBar, "Minimize").Position.X.Offset, "order")
end)

test("settings: gear opens and closes the panel with a fade; page starts hidden", function()
	local _, win = setWin()
	check(win._settings == nil or win._settings.panel.Visible == false, "closed at start")
	gear(win).Activated:Fire()
	check(win:IsSettingsOpen(), "open flag")
	local panel = win._settings.panel
	check(panel.Visible, "visible")
	M.advance(0.5)
	near(panel.GroupTransparency, 0, 0.01, "fully faded in")
	gear(win).Activated:Fire()
	M.advance(0.05)
	check(panel.Visible, "still visible mid fade-out")
	M.advance(0.5)
	check(not panel.Visible and not win:IsSettingsOpen(), "closed")
end)

test("settings: rapid open/close/open never leaves the panel hidden while open", function()
	local _, win = setWin()
	for _ = 1, 5 do
		gear(win).Activated:Fire()
		M.advance(0.03)
	end
	M.advance(1)
	check(win:IsSettingsOpen() and win._settings.panel.Visible, "open after odd number of clicks")
	eq(win._settings.panel.GroupTransparency, 0, "opaque")
end)

test("settings: choosing a tab closes the settings", function()
	local _, win, tab = setWin()
	local tab2 = win:Tab("Other")
	gear(win).Activated:Fire()
	M.advance(0.5)
	win:SelectTab(tab2)
	check(not win:IsSettingsOpen(), "closed")
	win:SelectTab(tab2)
	gear(win).Activated:Fire()
	win:SelectTab(tab2) -- same tab still closes it
	check(not win:IsSettingsOpen(), "closed even if tab unchanged")
end)

test("settings: changing a colour picker recolours the live window", function()
	local _, win = setWin()
	win:SetSettingsOpen(true)
	local S = win._settings
	S.pickers.SchemeColor:Set(c3(255, 0, 0))
	eq(win._scheme.SchemeColor, c3(255, 0, 0), "scheme updated")
	eq(win.Theme.Accent, c3(255, 0, 0), "theme updated")
	local e = win._edge.Color
	check(math.abs(e.R - e.B) < 0.03, "border stays neutral when the accent changes (no glow)")
	S.pickers.Background:Set(c3(1, 2, 3))
	eq(win._main.BackgroundColor3, c3(1, 2, 3), "window background recoloured")
	S.pickers.TextColor:Set(c3(10, 200, 10))
	eq(findByName(win._topBar, "Title").TextColor3, c3(10, 200, 10), "title text recoloured")
end)

test("settings: Header and Element recolour independently even when they started equal (Ocean)", function()
	local _, win = setWin({ Scheme = { SchemeColor = c3(86, 76, 251), Background = c3(26, 32, 58), Header = c3(38, 45, 71), TextColor = c3(200, 200, 200), ElementColor = c3(38, 45, 71) } })
	local sidebar = findByName(win.Gui, "Sidebar")
	eq(sidebar.BackgroundColor3, c3(38, 45, 71), "start")
	local btn = findByName(win.Gui, "Button_Default") or findByName(win.Gui, "Card")
	win:SetSettingsOpen(true)
	win._settings.pickers.Header:Set(c3(90, 0, 0))
	eq(sidebar.BackgroundColor3, c3(90, 0, 0), "sidebar changed")
	eq(findByName(win.Gui, "TopBar").BackgroundColor3, c3(90, 0, 0), "topbar changed")
	if btn then
		check(btn.BackgroundColor3 ~= c3(90, 0, 0), "buttons/rows did NOT take the header colour")
	end
end)

test("settings: theme dropdown applies a full theme and the pickers follow", function()
	local _, win = setWin()
	win:SetSettingsOpen(true)
	local S = win._settings
	local opt = findByText(S.page, "BloodTheme")
	check(opt ~= nil, "theme listed")
	opt.Activated:Fire()
	eq(win._scheme.SchemeColor, c3(227, 27, 27), "accent from theme")
	eq(win._scheme.Background, c3(10, 10, 10), "background from theme")
	eq(S.pickers.SchemeColor:Get(), c3(227, 27, 27), "picker follows theme")
	eq(win._main.BackgroundColor3, c3(10, 10, 10), "window recoloured")
end)

test("settings: Reset colours returns to the window's starting scheme", function()
	local _, win = setWin()
	local start = win._scheme.SchemeColor
	win:SetSettingsOpen(true)
	win._settings.pickers.SchemeColor:Set(c3(255, 0, 0))
	clickRow(win, "Reset colours")
	eq(win._scheme.SchemeColor, start, "accent restored")
	eq(win._settings.pickers.SchemeColor:Get(), start, "picker restored")
end)

test("settings: keep-on-screen toggle changes behaviour live; the old Centre window button is gone", function()
	local _, win = setWin()
	win:SetSettingsOpen(true)
	win._settings.keepToggle:Set(false)
	eq(win._keepOnScreen, false, "off")
	win._main.Position = M.UDim2.new(0.5, 3000, 0.5, 0)
	win._settings.keepToggle:Set(true)
	M.advance(0.5)
	check(win._main.Position.X.Offset < 3000, "pulled back when turned on")
	local ok = pcall(clickRow, win, "Centre window")
	check(not ok, "no Centre window button any more")
end)

test("settings: ChangeColor still works and goes through the same recolour", function()
	local _, win = setWin()
	win:ChangeColor("SchemeColor", c3(5, 6, 7))
	eq(win.Theme.Accent, c3(5, 6, 7), "theme")
	win:ChangeColor("SchemeColor", c3(200, 0, 0))
	check(math.abs(win._edge.Color.R - win._edge.Color.B) < 0.03, "border does not take the accent")
	win:ChangeColor("Nope", c3(1, 1, 1))
end)

test("settings: destroying with the panel open is clean; late fade timers do nothing", function()
	local _, win = setWin()
	win:SetSettingsOpen(true)
	win:SetSettingsOpen(false)
	win:Destroy()
	M.advance(1)
	check(#M.errors == 0, "no errors")
end)

test("settings: gear and the panel stay readable (text contrast) on all 8 themes", function()
	for name in pairs({ DarkTheme = 1, LightTheme = 1, GrapeTheme = 1, BloodTheme = 1, Ocean = 1, Midnight = 1, Sentinel = 1, Synapse = 1 }) do
		local Lib = loadLib()
		local win = Lib.CreateLib("T", name, { Loader = false })
		win:NewTab("x")
		win:SetVisible(true)
		win:SetSettingsOpen(true)
		local panelBg = win._settings.panel.BackgroundColor3
		local ratio = Lib.__test.contrastRatio(win.Theme.Text, panelBg)
		check(ratio >= 3.5, name .. " settings text contrast " .. ratio)
	end
end)

----------------------------------------------------------------------
-- 6c. Backgrounds (video / image / pixels), glass, colour matching [beta]
----------------------------------------------------------------------
local function hex6(r, g, b) return string.format("%02x%02x%02x", r, g, b) end
local function pixelsOf(w, h, fn)
	local t = {}
	for y = 0, h - 1 do
		for x = 0, w - 1 do
			t[#t + 1] = hex6(fn(x, y))
		end
	end
	return { W = w, H = h, Data = table.concat(t) }
end
local function bgWin(extra)
	local Lib, win, tab = setWin(extra)
	tab:Button("Alpha", function() end)
	tab:Toggle("Beta", false, function() end)
	M.advance(0.3)
	return Lib, win, tab
end
local function lerpC(a, b, t) return M.Color3.new(a.R + (b.R - a.R) * t, a.G + (b.G - a.G) * t, a.B + (b.B - a.B) * t) end
local function cards(win)
	local out = {}
	for _, d in ipairs(win._main:GetDescendants()) do
		if (d.Name == "Hit" or d.Name == "Card") and M.classOf(d) ~= "TextLabel" then out[#out + 1] = d end
	end
	return out
end
local function clearFs() _G.writefile, _G.readfile, _G.isfile, _G.makefolder, _G.isfolder, _G.getcustomasset, _G.request = nil, nil, nil, nil, nil, nil, nil end

----------------------------------------------------------------------
-- 6d. Image alternatives that need no downloads (Pixels, rbxthumb, fallback list) + tool fixtures
----------------------------------------------------------------------
local FIXDIR = (package.searchpath("mock_roblox", package.path) or ""):gsub("mock_roblox%.lua$", "") .. "fixtures/"
local function fixture(name) return assert(load(readFile(FIXDIR .. name)))() end
local function logoWin(img)
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme", { Image = img })
	M.advance(0.6)
	return Lib, win
end

test("image alt: avatar / game / group / asset thumbnails need no executor", function()
	clearExecutor()
	local cases = { { { User = 1 }, "AvatarHeadShot" }, { { Game = 2 }, "GameIcon" }, { { Group = 3 }, "GroupIcon" }, { { Asset = 4 }, "Asset" } }
	for _, c in ipairs(cases) do
		local _, win = logoWin(c[1])
		local img = findByName(win.Gui, "LogoImage")
		check(img.Image:find("rbxthumb://type=" .. c[2] .. "&id=", 1, true), "thumb for " .. c[2] .. ": " .. tostring(img.Image))
	end
	local _, bad = logoWin({ User = -5 })
	eq(findByName(bad.Gui, "LogoImage").Image, "", "negative id refused")
	local _, bad2 = logoWin({ User = "abc" })
	eq(findByName(bad2.Gui, "LogoImage").Image, "", "non-number refused")
end)

test("image alt: rbxthumb strings pass, look-alikes and injections do not", function()
	clearExecutor()
	local _, ok = logoWin("rbxthumb://type=Asset&id=123&w=150&h=150")
	check(findByName(ok.Gui, "LogoImage").Image:find("rbxthumb://", 1, true), "accepted")
	for _, bad in ipairs({ "rbxthumb://type=Asset&id=x", "rbxthumb://type=Asset&id=1 http://evil", "rbxthumb://../x", "rbxthumb://type=Asset&id=1\n" }) do
		local _, w = logoWin(bad)
		eq(findByName(w.Gui, "LogoImage").Image, "", "refused: " .. bad)
	end
end)

----------------------------------------------------------------------
-- 7. Regression: the examples and native API from the repo
----------------------------------------------------------------------
local function runExample(file, expectReturn)
	local Lib = loadLib()
	local src = readFile(SRC_DIR .. "/" .. file)
	_G.loadstring = load
	M.game.HttpGet = function()
		local code = srcText:sub(1, -#TAIL - 1) .. "\n" .. HOOK .. TAIL
		return code
	end
	local chunk = assert(load(src, "=" .. file))
	-- examples pull the library through loadstring(HttpGet(...)): give them a fresh copy each time
	task.spawn(chunk)
	M.advance(0.5)
	return Lib
end

test("regression: example.lua runs unchanged and survives clicking everything", function()
	runExample("example.lua")
	local gui = currentGui()
	check(gui ~= nil, "window built")
	local enter = findByText(gui, "Enter")
	check(enter ~= nil, "enter screen up")
	enter.Activated:Fire()
	M.advance(4)
	-- click every button, toggle everything via its TextButton
	local clicked = 0
	for _, d in ipairs(gui:GetDescendants()) do
		if M.classOf(d) == "TextButton" and d.Name ~= "Hit" then
			d.Activated:Fire()
			clicked = clicked + 1
		end
	end
	M.advance(1)
	check(clicked > 5, "clicked several controls (" .. clicked .. ")")
end)

test("example_keysystem.lua: locked until hello123, then builds its tabs", function()
	local Lib = loadLib()
	_G.loadstring = load
	M.game.HttpGet = function()
		return srcText:sub(1, -#TAIL - 1) .. "\n" .. HOOK .. TAIL
	end
	local built = false
	task.spawn(assert(load(readFile(SRC_DIR .. "/example_keysystem.lua"), "=example_keysystem.lua")))
	M.advance(0.3)
	local gui = currentGui()
	check(gui ~= nil and findByName(gui, "Loader") ~= nil, "login card shown")
	check(findByText(gui, "Hello") == nil, "the example's own button does not exist yet")
	findByText(gui, "Enter").Activated:Fire()
	M.advance(0.5)
	submit(gui, "wrong")
	M.advance(0.5)
	check(findByText(gui, "Hello") == nil, "still nothing after a wrong key")
	submit(gui, "hello123")
	M.advance(4)
	check(findByText(gui, "Hello") ~= nil, "tabs/buttons built after the right key")
end)

test("example_hello.lua: locked until hello123, then 3 tabs with a button and toggles", function()
	local Lib = loadLib()
	_G.loadstring = load
	M.game.HttpGet = function()
		return srcText:sub(1, -#TAIL - 1) .. "\n" .. HOOK .. TAIL
	end
	task.spawn(assert(load(readFile(SRC_DIR .. "/example_hello.lua"), "=example_hello.lua")))
	M.advance(0.3)
	local gui = currentGui()
	findByText(gui, "Enter").Activated:Fire()
	M.advance(0.5)
	submit(gui, "nope")
	M.advance(0.5)
	check(findByText(gui, "Say hello") == nil, "locked after a wrong key")
	submit(gui, "hello123")
	M.advance(4)
	check(findByText(gui, "Say hello") ~= nil and findByText(gui, "God mode") ~= nil, "button and toggle built")
	check(findByText(gui, "Player") ~= nil and findByText(gui, "Misc") ~= nil and findByText(gui, "Main") ~= nil, "3 tabs")
end)

test("regression: example_native.lua runs unchanged", function()
	local Lib = loadLib()
	-- it requires a ModuleScript: serve the library through game:GetService("ReplicatedStorage")
	M.services.ReplicatedStorage = {
		WaitForChild = function()
			local code = srcText:sub(1, -#TAIL - 1) .. "\n" .. HOOK .. TAIL
			return assert(load(code, "=source"))()
		end,
	}
	_G.require = function(x) return x end
	local src = readFile(SRC_DIR .. "/example_native.lua")
	task.spawn(assert(load(src, "=example_native.lua")))
	M.advance(0.5)
	local gui = currentGui()
	check(gui ~= nil, "native window built")
	findByText(gui, "Enter").Activated:Fire()
	M.advance(4)
	local nav
	for _, d in ipairs(gui:GetDescendants()) do
		if string.find(M.propsOf(d).Text or "", "Open settings tab", 1, true) then
			nav = d
			while M.classOf(nav) ~= "TextButton" do
				nav = nav.Parent
			end
		end
	end
	check(nav ~= nil, "nav button present")
	nav.Activated:Fire()
	M.advance(1)
	_G.require = nil
end)

test("regression: simple API surface still complete", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "Ocean", { Loader = false })
	local tab = win:NewTab("T")
	local sec = tab:NewSection("S")
	sec:UpdateSection("S2")
	local lbl = sec:NewLabel("L")
	lbl:UpdateLabel("L2")
	local btn = sec:NewButton("B", "i", function() end)
	btn:UpdateButton("B2")
	local tog = sec:NewToggle("T", "i", function() end)
	tog:UpdateToggle("T2", true)
	sec:NewSlider("S", "i", 100, 0, function() end)
	sec:NewTextBox("X", "i", function() end)
	sec:NewKeybind("K", "i", Enum.KeyCode.F, function() end)
	local dd = sec:NewDropdown("D", "i", { "a", "b" }, function() end)
	dd:Refresh({ "c" })
	sec:NewColorPicker("C", "i", Color3.new(1, 0, 0), function() end)
	Lib:ChangeColor("SchemeColor", Color3.fromRGB(10, 200, 90))
	Lib:ToggleUI()
	M.advance(1)
	Lib:ToggleUI()
	M.advance(1)
	check(win.Visible, "ToggleUI round trip")
end)

----------------------------------------------------------------------
-- 8. Round 3: presets save every element, executor blame, folder backgrounds, UNC test
----------------------------------------------------------------------
local function wipeExec()
	for _, n in ipairs({ "writefile", "readfile", "isfile", "isfolder", "makefolder", "listfiles", "delfile", "getcustomasset", "getsynasset", "setclipboard", "toclipboard", "request", "http_request" }) do
		_G[n] = nil
	end
end

-- a fuller fake executor: in-memory files and folders, with switches to break individual functions
local function fullExec(broken)
	broken = broken or {}
	wipeExec()
	local ex = { fs = {}, folders = {}, clip = nil }
	local function guard(name, fn)
		if broken[name] == "missing" then
			return nil
		end
		return function(...)
			if broken[name] then
				error(broken[name], 0)
			end
			return fn(...)
		end
	end
	_G.writefile = guard("writefile", function(path, data) ex.fs[path] = data end)
	_G.readfile = guard("readfile", function(path)
		if ex.fs[path] == nil then error("cannot find file " .. path, 0) end
		return ex.fs[path]
	end)
	_G.isfile = guard("isfile", function(path) return ex.fs[path] ~= nil end)
	_G.isfolder = guard("isfolder", function(path) return ex.folders[path] == true end)
	_G.makefolder = guard("makefolder", function(path) ex.folders[path] = true end)
	_G.listfiles = guard("listfiles", function(dir)
		local out = {}
		for path in pairs(ex.fs) do
			if string.sub(path, 1, #dir + 1) == dir .. "/" then
				table.insert(out, (string.gsub(path, "/", "\\"))) -- some executors answer with backslashes
			end
		end
		return out
	end)
	_G.delfile = guard("delfile", function(path) ex.fs[path] = nil end)
	_G.getcustomasset = guard("getcustomasset", function(path)
		if ex.fs[path] == nil then error("file does not exist", 0) end
		return "rbxasset://custom/" .. path
	end)
	_G.setclipboard = guard("setclipboard", function(text) ex.clip = text end)
	return ex
end

-- executor blame ---------------------------------------------------------------------------------
-- folder backgrounds -----------------------------------------------------------------------------
test("unc_test.lua: the standalone script loads the library and prints the report (and blames the executor when it cannot)", function()
	local ex = fullExec()
	local script = readFile(SRC_DIR .. "/unc_test.lua")
	local lines = {}
	local savedLoadstring = _G.loadstring
	local realPrint = print
	print = function(text) table.insert(lines, tostring(text)) end
	_G.loadstring = function(code)
		return load(code, "=chunk")
	end
	M.game.HttpGet = function() return srcText end
	local ok, report = pcall(assert(load(script, "=unc_test")))
	print = realPrint
	check(ok, "script ran: " .. tostring(report))
	check(type(report) == "table" and report.Healthy, "healthy report returned: " .. tostring(type(report) == "table" and report.Summary or report))
	check(#lines >= 15 and lines[1]:find("%[NovaUI UNC%]"), "printed the lines")
	for name in pairs(ex.fs) do check(not name:find("_unc_test", 1, true), "leftover " .. name) end

	-- HttpGet refused: the script says it is the executor's problem and stops
	M.game.HttpGet = function() error("HttpGet is not allowed", 0) end
	local before = #M.warnings
	local ok2, r2 = pcall(assert(load(script, "=unc_test")))
	check(ok2 and r2 == nil, "stops quietly")
	check(M.warnings[#M.warnings] and M.warnings[#M.warnings]:find("executor / network problem, not NovaUI", 1, true), "blames the executor: " .. tostring(M.warnings[#M.warnings]))

	-- no loadstring at all
	M.game.HttpGet = function() return srcText end
	_G.loadstring = nil
	local ok3 = pcall(assert(load(script, "=unc_test")))
	check(ok3, "no crash without loadstring")
	check(M.warnings[#M.warnings]:find("no loadstring", 1, true), "says loadstring is missing")
	_G.loadstring = savedLoadstring
	wipeExec()
end)

-- UNC test ---------------------------------------------------------------------------------------
test("unc: a healthy executor passes every check and leaves no test files behind", function()
	local ex = fullExec()
	local Lib = loadLib()
	local report = Lib.UNCTest({ Quiet = true })
	eq(report.Counts.FAIL, 0, "no failures: " .. report.Summary)
	check(report.Healthy, "healthy: " .. report.Summary)
	for name, _ in pairs(ex.fs) do
		check(not string.find(name, "_unc_test", 1, true), "leftover " .. name)
	end
	for _, f in ipairs(report.Features) do
		check(f.Ok, "feature ok: " .. f.Name .. " " .. f.Note)
	end
	wipeExec()
end)

test("unc: each broken function is named, with the executor blamed and the cause in plain words", function()
	local cases = {
		{ "writefile", "file extension not allowed", "writefile", "refuses this kind of file" },
		{ "readfile", "permission denied", "readfile", "blocked" },
		{ "isfile", "attempt to call a nil value", "isfile", "does not really implement" },
		{ "listfiles", "no such directory", "listfiles", "could not use the path" },
		{ "getcustomasset", "boom", "getcustomasset (png)", "raised an error" },
	}
	for _, c in ipairs(cases) do
		fullExec({ [c[1]] = c[2] })
		local Lib = loadLib()
		local report = Lib.UNCTest({ Quiet = true })
		local row
		for _, r in ipairs(report.Results) do
			if r.Name == c[3] then row = r end
		end
		check(row ~= nil, c[1] .. ": row exists")
		eq(row.Status, "FAIL", c[1] .. ": status")
		check(row.Note:find("executor function '" .. c[1] .. "'", 1, true), c[1] .. ": names the function: " .. row.Note)
		check(row.Note:find(c[4], 1, true), c[1] .. ": hint: " .. row.Note)
		check(row.Note:find(c[2], 1, true), c[1] .. ": raw error kept: " .. row.Note)
		check(not report.Healthy, c[1] .. ": not healthy")
		check(report.Summary:find("not NovaUI", 1, true), c[1] .. ": summary blames the executor")
	end
	wipeExec()
end)

test("unc: a missing function is MISSING, optional ones do not make the report unhealthy", function()
	fullExec({ setclipboard = "missing", delfile = "missing" })
	local Lib = loadLib()
	local report = Lib.UNCTest({ Quiet = true })
	local seen = {}
	for _, r in ipairs(report.Results) do seen[r.Name] = r end
	eq(seen.setclipboard.Status, "MISSING", "clipboard missing")
	eq(seen.delfile.Status, "MISSING", "delfile missing")
	check(seen.delfile.Note:find("_unc_test", 1, true), "tells where the leftovers are")
	check(report.Healthy, "optional gaps are not problems: " .. report.Summary)
	wipeExec()
	fullExec({ writefile = "missing" })
	local report2 = Lib.UNCTest({ Quiet = true })
	check(not report2.Healthy, "writefile is required")
	local dependent = 0
	for _, r in ipairs(report2.Results) do
		if r.Status == "SKIP" and r.Note:find("needs writefile", 1, true) then dependent = dependent + 1 end
	end
	check(dependent >= 4, "dependent checks are skipped, not blamed on other functions")
	wipeExec()
end)

test("unc: silent bugs are caught (binary mangled, isfile lying, listfiles without the file, empty asset)", function()
	local ex = fullExec()
	local realRead = _G.readfile
	_G.readfile = function(path)
		local data = realRead(path)
		if string.find(path, ".bin", 1, true) then return (string.gsub(data, "\r\n", "\n")) end
		return data
	end
	local Lib = loadLib()
	local report = Lib.UNCTest({ Quiet = true })
	local row
	for _, r in ipairs(report.Results) do if r.Name == "readfile (binary)" then row = r end end
	eq(row.Status, "FAIL", "binary mangling found")
	check(row.Note:find("mangles", 1, true), row.Note)

	fullExec()
	_G.isfile = function() return false end
	local r2 = Lib.UNCTest({ Quiet = true })
	for _, r in ipairs(r2.Results) do if r.Name == "isfile" then row = r end end
	eq(row.Status, "FAIL", "isfile lie found")

	fullExec()
	_G.listfiles = function() return {} end
	local r3 = Lib.UNCTest({ Quiet = true })
	for _, r in ipairs(r3.Results) do if r.Name == "listfiles" then row = r end end
	eq(row.Status, "FAIL", "listing without the file found")

	fullExec()
	_G.getcustomasset = function() return "" end
	local r4 = Lib.UNCTest({ Quiet = true })
	for _, r in ipairs(r4.Results) do if r.Name == "getcustomasset (webm)" then row = r end end
	eq(row.Status, "FAIL", "empty asset found")
	wipeExec()
end)

test("unc: only the file type that is refused fails (webm refused, png fine)", function()
	fullExec()
	local real = _G.getcustomasset
	_G.getcustomasset = function(path)
		if string.find(path, ".webm", 1, true) then error("file type not allowed", 0) end
		return real(path)
	end
	local Lib = loadLib()
	local report = Lib.UNCTest({ Quiet = true })
	local st = {}
	for _, r in ipairs(report.Results) do st[r.Name] = r.Status end
	eq(st["getcustomasset (png)"], "PASS", "png ok")
	eq(st["getcustomasset (webm)"], "FAIL", "webm refused")
	local logoOk
	for _, f in ipairs(report.Features) do
		if f.Name:find("Logo from a png in workspace/NovaUI", 1, true) then logoOk = f.Ok end
	end
	check(logoOk == true, "a refused webm does not limit the png logo feature")
	wipeExec()
end)

test("unc: printing goes through Print, one line per check, and leftovers are cleaned even after failures", function()
	local ex = fullExec({ getcustomasset = "boom" })
	local lines = {}
	local Lib = loadLib()
	Lib.UNCTest({ Print = function(t) table.insert(lines, t) end })
	check(#lines >= 15, "many lines: " .. #lines)
	check(lines[1]:find("%[NovaUI UNC%]"), "prefixed")
	for name in pairs(ex.fs) do check(not name:find("_unc_test", 1, true), "leftover " .. name) end
	wipeExec()
end)

test("unc: the settings button runs the check and shows the summary", function()
	fullExec({ writefile = "access denied" })
	local _, win = setWin()
	win:SetSettingsOpen(true)
	clickRow(win, "Run executor check")
	local found = false
	for _, d in ipairs(win._settings.page:GetDescendants()) do
		if type(M.propsOf(d).Text) == "string" and M.propsOf(d).Text:find("UNC check:", 1, true) and M.propsOf(d).Text:find("writefile", 1, true) then found = true end
	end
	check(found, "summary names writefile")
	wipeExec()
end)

----------------------------------------------------------------------
-- 10. Round 5: the only presets left are BACKGROUND presets (+ auto-load); User = "Local"; _class fix
----------------------------------------------------------------------

-- the real Roblox error the user hit: library code must never read the mock's private fields
test("real Roblox: no library code reads Instance internals (_class / _props ...) that only the mock has", function()
	local code = srcText:gsub("%-%-[^\n]*", "")
	for _, field in ipairs({ "%._class", "%._props", "%._children", "%._signals" }) do
		check(not code:find(field), "source.lua never reads " .. field:sub(2))
	end
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	tab:Section("A")
	tab:Toggle("T", false, function() end)
	tab:Slider("S", 0, 10, 1, function() end)
	tab:Dropdown("D", { "x", "y" }, function() end)
	win:SetVisible(true)
	M.advance(0.6)
	local bad, why = pcall(function() return win._main._class end)
	check(not bad and tostring(why):find("not a valid member", 1, true), "the mock now fails like real Roblox on _class")
end)

test("presets removed: no look presets, export/import or element state saving remain", function()
	local Lib, win = setWin()
	win:SetSettingsOpen(true)
	for _, d in ipairs(win._settings.page:GetDescendants()) do
		local text = M.propsOf(d).Text
		if type(text) == "string" then
			check(text ~= "Save preset" and not text:find("Export look", 1, true) and not text:find("Look code", 1, true), "old control gone: " .. text)
		end
		check(M.propsOf(d).PlaceholderText ~= "paste a code, press Enter", "no import box")
	end
	eq(Lib._applyLook, nil, "_applyLook")
	eq(Lib._captureState, nil, "_captureState")
	eq(Lib._addState, nil, "_addState")
	eq(Lib._applyElements, nil, "_applyElements")
	check(type(win.GetHotkeys) == "function" and type(win.SetHotkeys) == "function", "the hotkey API for scripts stays")
	local win2 = Lib.new({ Loader = false, PresetCallbacks = false })
	check(win2 ~= nil, "the old PresetCallbacks option is harmless")
end)

-- User = "Local": the person in game instead of one fixed user id ---------------------------------
test("image User: a fixed id, or \"Local\" for whoever is playing", function()
	clearExecutor()
	local function thumbOf(img)
		local _, w = logoWin(img)
		return findByName(w.Gui, "LogoImage").Image
	end
	eq(thumbOf({ User = 1234 }), "rbxthumb://type=AvatarHeadShot&id=1234&w=150&h=150", "fixed user id")
	eq(thumbOf({ User = "1234" }), "rbxthumb://type=AvatarHeadShot&id=1234&w=150&h=150", "fixed id as text")
	for _, word in ipairs({ "Local", "local", "LocalPlayer", "ME", "Player", true }) do
		eq(thumbOf({ User = word }), "rbxthumb://type=AvatarHeadShot&id=424242&w=150&h=150", "the local player: " .. tostring(word))
	end
	eq(thumbOf({ User = "abc" }), "", "other text is still refused")
	eq(thumbOf({ User = -5 }), "", "negative ids are still refused")
	eq(thumbOf({ User = false }), "", "false is not the local player")
	eq(thumbOf({ Game = "Local" }), "", "only User understands Local")
end)

test("image User: with no local player (server, Studio edit mode) \"Local\" fails softly", function()
	clearExecutor()
	local Lib2 = loadLib()
	M.services.Players.LocalPlayer = nil
	local win2 = Lib2.CreateLib("Hub", "DarkTheme", { Image = { User = "Local" } })
	M.advance(0.6)
	eq(findByName(win2.Gui, "LogoImage").Image, "", "no image, no crash")
	check(win2 ~= nil, "the window still builds")
end)

----------------------------------------------------------------------
-- 11. New look: search, columns, section cards, key memory, Enter card
----------------------------------------------------------------------
test("search: finds tabs, sections and single elements across the whole window", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local a, b, c = win:Tab("Main"), win:Tab("Player"), win:Tab("Misc")
	a:Section("Combat")
	a:Button("Kill all", function() end)
	a:Toggle("God mode", false, function() end)
	b:Section("Movement")
	b:Toggle("Fly", false, function() end)
	b:Toggle("Noclip", false, function() end)
	c:Section("Extra")
	c:Toggle("Show FPS", false, function() end)
	local function row(tab, name)
		return findByName(tab.Page, name)
	end
	win._search.Text = "noclip"
	M.advance(0.1)
	check(not a._button.Visible and b._button.Visible and not c._button.Visible, "only the tab holding the element stays")
	eq(win._selected, b, "the window jumps to that tab")
	local rows = {}
	for _, d in ipairs(b.Page:GetDescendants()) do
		if d.Name == "Toggle" then rows[#rows + 1] = d end
	end
	check(not rows[1].Visible and rows[2].Visible, "inside it only the matching element shows (Fly hidden, Noclip shown)")
	win._search.Text = "combat"
	M.advance(0.1)
	check(a._button.Visible and not b._button.Visible, "a section title finds its tab")
	win._search.Text = "FPS"
	M.advance(0.1)
	check(c._button.Visible and not a._button.Visible, "any case matches")
	eq(win._selected, c, "jumped to Misc")
	win._search.Text = "Player"
	M.advance(0.1)
	check(b._button.Visible, "the tab name still matches")
	for _, d in ipairs(b.Page:GetDescendants()) do
		if d.Name == "Toggle" then check(d.Visible, "tab-name match shows everything inside") end
	end
	win._search.Text = ""
	M.advance(0.1)
	check(a._button.Visible and b._button.Visible and c._button.Visible, "all tabs back")
	for _, d in ipairs(b.Page:GetDescendants()) do
		if d.Name == "Toggle" then check(d.Visible, "all elements back") end
	end
	win._search.Text = "zzz"
	M.advance(0.1)
	check(not a._button.Visible and not b._button.Visible and not c._button.Visible, "no match, nothing shown")
	check(not win._tabIndicator.Visible, "and no highlight")
	eq(win._search.PlaceholderText, "Search everything...", "placeholder says it searches everything")
end)

test("flat look: no gradients anywhere, small square corners only, no accent-coloured outlines", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false, Subtitle = "v1" })
	local tab = win:Tab("Main")
	tab:Section("A")
	tab:Button("b", function() end)
	tab:Toggle("t", true, function() end)
	tab:Slider("s", 0, 10, 5, function() end)
	tab:Input("i", "x", function() end)
	tab:Keybind("k", Enum.KeyCode.F, function() end)
	tab:Dropdown("d", { "a" }, function() end)
	win:SetSettingsOpen(true)
	local grads, bigCorner, accentLines = 0, 0, 0
	for _, d in ipairs(win.Gui:GetDescendants()) do
		local c = M.classOf(d)
		if c == "UIGradient" then
			grads = grads + 1
		elseif c == "UICorner" then
			local r = M.propsOf(d).CornerRadius
			if r.Offset > 6 or r.Scale > 0 then
				bigCorner = bigCorner + 1
			end
		end
	end
	eq(grads, 0, "no UIGradient")
	eq(bigCorner, 0, "no corner above 6px and no round pills")
end)

test("toggle: the state is written out (On / Off) and follows every change", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	local tg = tab:Toggle("Fly", false, function() end)
	local word = findByName(tg.Instance, "State")
	eq(word.Text, "Off", "starts Off")
	tg:Set(true)
	M.advance(0.3)
	eq(word.Text, "On", "On after Set")
	findByName(tg.Instance, "Hit").Activated:Fire()
	M.advance(0.3)
	eq(word.Text, "Off", "Off after a tap")
	local on = tab:Toggle("Noclip", true, function() end)
	eq(findByName(on.Instance, "State").Text, "On", "a toggle can start On")
end)

test("simple API: the info text is optional everywhere, and short forms work", function()
	local Lib = loadLib()
	local win = Lib.CreateLib("Hub", "DarkTheme", { Loader = false })
	local s = win:NewTab("Main"):NewSection("S")
	local got = {}
	s:NewButton("B1", function() got.b1 = true end)
	s:NewButton("B2", "info", function() got.b2 = true end)
	local t1 = s:NewToggle("T1", function(on) got.t1 = on end)
	local t2 = s:NewToggle("T2", true, function(on) got.t2 = on end)
	local t3 = s:NewToggle("T3", "info", function(on) got.t3 = on end)
	local sl1 = s:NewSlider("S1", 100, function(v) got.s1 = v end)
	local sl2 = s:NewSlider("S2", 100, 10, function(v) got.s2 = v end)
	local sl3 = s:NewSlider("S3", "info", 100, 0, function(v) got.s3 = v end)
	s:NewTextBox("I1", function(x) got.i1 = x end)
	s:NewKeybind("K1", function() got.k1 = true end)
	s:NewKeybind("K2", Enum.KeyCode.F, function() got.k2 = true end)
	s:NewDropdown("D1", { "a", "b" }, function(v) got.d1 = v end)
	s:NewColorPicker("C1", Color3.fromRGB(1, 2, 3), function(c) got.c1 = c end)
	for _, name in ipairs({ "B1", "B2", "T1", "T2", "T3", "S1", "S2", "S3", "I1", "K1", "K2", "D1", "C1" }) do
		check(findByText(win.Gui, name) ~= nil, name .. " exists")
	end
	local function tap(name)
		local label = findByText(win.Gui, name)
		local d = label
		while d and d.Name ~= "Hit" do
			d = d.Parent
		end
		d.Activated:Fire()
	end
	tap("B1")
	check(got.b1, "B1 runs without an info line")
	tap("T1")
	eq(got.t1, true, "T1 toggles")
	check(t2.Get(), "T2 started On")
	eq(sl1.Get(), 0, "slider 0..100 starts at 0")
	eq(sl2.Get(), 10, "slider 10..100 starts at 10")
	eq(sl3.Get(), 0, "slider with info still works")
	t1:Set(false, true)
	t2:Set(false)
	eq(got.t2, false, "Set fires the callback")
end)

test("native short forms: Toggle / Slider / Input / Keybind without extra arguments", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	local g = {}
	local t = tab:Toggle("T", function(on) g.t = on end)
	local s = tab:Slider("S", 0, 50, function(v) g.s = v end)
	tab:Input("I", function(x) g.i = x end)
	tab:Keybind("K", function() g.k = true end)
	eq(t.Get(), false, "Toggle(name, fn) starts Off")
	s:Set(20)
	eq(g.s, 20, "Slider(name, min, max, fn) reports values")
	t:Set(true)
	eq(g.t, true, "toggle callback")
end)

test("window shortcuts: Window:Button / Toggle / Slider need no tab and no section", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local ran = false
	win:Button("Quick", function() ran = true end)
	win:Toggle("Quick toggle", function() end)
	eq(#win.Tabs, 1, "a Main tab was made")
	eq(win.Tabs[1].Name, "Main", "named Main")
	check(findByText(win.Gui, "Quick") ~= nil and findByText(win.Gui, "Quick toggle") ~= nil, "both are there")
	local sl = win:Slider("Speed", 100, function() end)
	local sl2 = win:Slider("Zoom", 100, 10, function() end)
	eq(sl.Get(), 0, "Window:Slider(name, 100, fn) is 0 to 100")
	eq(sl2.Get(), 10, "Window:Slider(name, 100, 10, fn) is 10 to 100")
	sl:Set(500)
	eq(sl.Get(), 100, "and 100 is the top")
	local other = win:Tab("Other")
	win:Label("on the newest tab")
	check(findByText(other.Page, "on the newest tab") ~= nil, "shortcuts add to the newest tab")
end)

test("mobile: bigger rows and buttons, no hotkey boxes, one column, window fits the screen, Menu button", function()
	local Lib = loadLib()
	local uis = M.services.UserInputService
	uis.TouchEnabled, uis.KeyboardEnabled = true, false
	M.camera.ViewportSize = M.Vector2.new(640, 360)
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	tab:Section("S")
	local b = tab:Button("Tap me", function() end)
	local tg = tab:Toggle("Switch", false, function() end)
	local sl = tab:Slider("Level", 0, 10, 5, function() end)
	check(b.Instance.Size.Y.Offset >= 40 and tg.Instance.Size.Y.Offset >= 40, "button and toggle rows are at least 40px tall")
	check(findByName(sl.Instance, "Track").Size.Y.Offset >= 28, "slider track is easy to grab")
	check(findByName(b.Instance, "Hotkey") == nil and findByName(tg.Instance, "Hotkey") == nil, "no hotkey boxes without a keyboard")
	check(win.Tabs[1]._button.Size.Y.Offset >= 40, "sidebar tabs are tappable")
	eq(tab.Page:FindFirstChild("Column2"), nil, "one column on a narrow screen")
	check(win._size.X <= 640 - 24 and win._size.Y <= 360 - 24, "the window fits the screen without shrinking the text")
	check(findByName(win.Gui, "Close").Size.X.Offset >= 36, "round window buttons are bigger")
	local launcher = findByName(win.Gui, "Launcher")
	check(launcher ~= nil and not launcher.Visible, "Menu button exists, hidden while the window is open")
	win:SetVisible(false)
	M.advance(1)
	check(launcher.Visible, "Menu button shows once the window is hidden")
	launcher.Activated:Fire()
	M.advance(1)
	check(win.Visible and not launcher.Visible, "tapping Menu brings the window back")
	M.camera.ViewportSize = M.Vector2.new(560, 320)
	M.advance(0.1)
	check(win._size.X <= 560 - 24, "rotating / resizing refits the window")
	uis.TouchEnabled, uis.KeyboardEnabled = nil, nil
	M.camera.ViewportSize = M.Vector2.new(1280, 720)
end)

test("desktop is unchanged: no Menu button, hotkey boxes present, two columns", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	tab:Section("S")
	local b = tab:Button("Go", function() end)
	check(findByName(win.Gui, "Launcher") == nil, "no Menu button on desktop")
	check(findByName(b.Instance, "Hotkey") ~= nil, "hotkey box present")
	check(tab.Page:FindFirstChild("Column2") ~= nil, "two columns")
end)

test("columns: a new section goes to the shorter column; Columns = 1 stacks them", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	local s1 = tab:Section("One")
	tab:Button("a", function() end)
	tab:Button("b", function() end)
	local s2 = tab:Section("Two")
	tab:Label("x")
	local s3 = tab:Section("Three")
	tab:Toggle("t", false, function() end)
	eq(s1.Instance.Parent.Name, "Column1", "first card left")
	eq(s2.Instance.Parent.Name, "Column2", "second card right")
	eq(s3.Instance.Parent.Name, "Column2", "third card joins the shorter (right) column")
	local win2 = Lib.new({ Loader = false, Columns = 1 })
	local tab2 = win2:Tab("Main")
	local c1, c2 = tab2:Section("One"), tab2:Section("Two")
	check(c1.Instance.Parent == tab2.Page and c2.Instance.Parent == tab2.Page, "one column: cards sit on the page")
end)

test("sections: header, fold button, rename; a tab with no Section gets a card without header", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false })
	local tab = win:Tab("Main")
	local h = tab:Section("Combat")
	tab:Button("a", function() end)
	local card = h.Instance
	local body, fold = findByName(card, "Body"), findByName(card, "Fold")
	check(findByName(card, "Header") ~= nil and findByText(card, "Combat") ~= nil, "titled header")
	fold.Activated:Fire()
	check(not body.Visible, "folded")
	eq(fold.Text, "+", "fold shows +")
	fold.Activated:Fire()
	check(body.Visible, "opened again")
	h:Set("Renamed")
	check(findByText(card, "Renamed") ~= nil, "renamed")
	local bare = win:Tab("Bare")
	bare:Label("hi")
	check(findByName(bare.Page, "Header") == nil and findByName(bare.Page, "Body") ~= nil, "card without header")
	local s = win:NewTab("Nav"):NewSection("Via API")
	s:NewButton("x", "y", function() end)
	check(findByText(win._main, "Via API") ~= nil, "NewSection makes a titled card")
end)

test("window: logo, title, subtitle with dot, and the page title follows tabs and settings", function()
	local Lib = loadLib()
	local win = Lib.new({ Loader = false, Title = "Zed", Subtitle = "v2" })
	local a, b = win:Tab("Main"), win:Tab("Other")
	eq(findByName(win._topBar, "LogoText").Text, "Z", "first letter logo")
	check(findByName(win._topBar, "Subtitle") ~= nil and findByName(win._topBar, "StatusDot") ~= nil, "subtitle + status dot")
	eq(win._pageTitle.Text, "Main", "page title is the tab")
	win:SelectTab(b)
	eq(win._pageTitle.Text, "Other", "page title follows")
	win:SetSettingsOpen(true)
	eq(win._pageTitle.Text, "Settings", "settings shows its own title")
	win:SetSettingsOpen(false)
	eq(win._pageTitle.Text, "Other", "back to the tab")
	local win2 = Lib.new({ Loader = false, Title = "Zed" })
	check(findByName(win2._topBar, "Subtitle") == nil and findByName(win2._topBar, "StatusDot") == nil, "no subtitle, no dot")
end)

test("enter screen: the card fades in, and the key stage puts Get Key beside Unlock", function()
	local Lib, r, gui = keyScreen(nil, { Key = "k", Link = "https://x.y", LinkText = "Get Key" })
	local card = findByName(gui, "Loader")
	check(card.GroupTransparency > 0, "starts faded")
	M.advance(0.5)
	eq(card.GroupTransparency, 0, "fully visible")
	local link, unlock = findByText(gui, "Get Key"), findByText(gui, "Unlock")
	eq(link.Position.X.Offset, 0, "Get Key on the left")
	check(unlock.Position.X.Offset > link.Position.X.Offset + link.Size.X.Offset, "Unlock on the right of it")
	local Lib2, r2, gui2 = keyScreen(nil, { Key = "k" })
	eq(findByText(gui2, "Unlock").Size.X.Offset, 304, "no link: Unlock is full width")
end)

-- remember my key ------------------------------------------------------------------------
local KEYFILE = "NovaUI/key_hub.txt"
local function rememberWin(files, keysystem, extra)
	local Lib = loadLib()
	local ex = fullExec()
	for name, data in pairs(files or {}) do
		ex.fs[name] = data
	end
	local r = startKey(Lib, keysystem or { Key = "hello123" }, extra)
	M.advance(0.2)
	return Lib, ex, r, currentGui()
end

test("remember key: the box is on by default and a correct key is saved", function()
	local Lib, ex, r, gui = rememberWin()
	enterThenKeyStage(gui)
	check(findByName(gui, "Remember") ~= nil, "checkbox shown")
	submit(gui, "hello123")
	M.advance(1.5)
	check(r.done and r.ok, "unlocked")
	eq(ex.fs[KEYFILE], "hello123", "key saved")
	wipeExec()
end)

test("remember key: a valid saved key unlocks on Enter without typing", function()
	local Lib, ex, r, gui = rememberWin({ [KEYFILE] = "hello123" })
	findByText(gui, "Enter").Activated:Fire()
	M.advance(2)
	check(r.done and r.ok, "unlocked straight from the file")
	check(r.win.Visible, "window open")
	wipeExec()
end)

test("remember key: a wrong saved key is explained and does not count as a failed attempt", function()
	local Lib, ex, r, gui = rememberWin({ [KEYFILE] = "old" }, { Key = "hello123", MaxAttempts = 3 })
	findByText(gui, "Enter").Activated:Fire()
	M.advance(1)
	check(not r.done, "still locked")
	local ui = keyUI(gui)
	has(ui.msg.Text, "saved key stopped working", "plain-words message")
	submit(gui, "bad1")
	M.advance(0.3)
	submit(gui, "bad2")
	M.advance(0.3)
	has(keyUI(gui).msg.Text, "1 attempt left", "only the two typed keys counted")
	wipeExec()
end)

test("remember key: unticking it clears an old saved key instead of saving the new one", function()
	local Lib, ex, r, gui = rememberWin({ [KEYFILE] = "old" })
	findByText(gui, "Enter").Activated:Fire()
	M.advance(1)
	findByName(gui, "Remember").Activated:Fire()
	submit(gui, "hello123")
	M.advance(1.5)
	check(r.done and r.ok, "unlocked")
	eq(ex.fs[KEYFILE], "", "old key cleared, nothing saved")
	wipeExec()
end)

test("remember key: no file functions, or RememberKey = false, means no checkbox and no file", function()
	wipeExec()
	local Lib, r, gui = keyScreen()
	enterThenKeyStage(gui)
	check(findByName(gui, "Remember") == nil, "no checkbox without writefile/readfile")
	local Lib2, ex, r2, gui2 = rememberWin(nil, nil, { RememberKey = false })
	enterThenKeyStage(gui2)
	check(findByName(gui2, "Remember") == nil, "RememberKey = false hides it")
	submit(gui2, "hello123")
	M.advance(1.5)
	check(ex.fs[KEYFILE] == nil, "nothing written")
	wipeExec()
end)

test("remember key: a failing writefile is blamed on the executor and the unlock still works", function()
	local Lib = loadLib()
	local ex = fullExec({ writefile = "boom" })
	local r = startKey(Lib, { Key = "hello123" })
	M.advance(0.2)
	local gui = currentGui()
	enterThenKeyStage(gui)
	submit(gui, "hello123")
	M.advance(1.5)
	check(r.done and r.ok, "unlocked anyway")
	check(warned("writefile"), "the executor function is named")
	wipeExec()
end)

test("balanced colours: no big accent blocks; text readable on the quiet highlight, header and Enter button on all themes", function()
	local names = { "LightTheme", "DarkTheme", "GrapeTheme", "BloodTheme", "Ocean", "Midnight", "Sentinel", "Synapse" }
	local function gradStart(d)
		for _, ch in ipairs(d:GetChildren()) do
			if M.classOf(ch) == "UIGradient" then
				return ch.Color.Keypoints[1].Value
			end
		end
	end
	for _, name in ipairs(names) do
		local Lib = loadLib()
		local win = Lib.CreateLib("Hub", name, { Loader = false })
		local tab = win:NewTab("Main")
		tab:NewSection("Combat")
		win:SelectTab(win.Tabs[1])
		M.advance(0.5)
		local cr = Lib.__test.contrastRatio
		local fill = win._tabIndicator.BackgroundColor3
		check(cr(win.Tabs[1]._button.TextColor3, fill) >= 4.5, name .. ": selected tab text on its row")
		check(gradStart(win._tabIndicator) == nil, name .. ": no gradient on the selected row")
		local header = findByName(win._main, "Header")
		local hfill = header.BackgroundColor3
		check(cr(findByName(header, "Title").TextColor3, hfill) >= 4.5, name .. ": section title on header")
		check(findByName(header, "Bar") == nil and findByName(win._tabIndicator, "Chevron") == nil, name .. ": no vertical bars")
		-- the accent never becomes the fill of the header or the selected row
		check(hfill ~= win.Theme.Accent and fill ~= win.Theme.Accent, name .. ": accent is not a big fill")
	end
	for _, name in ipairs(names) do
		local Lib = loadLib()
		task.spawn(function() pcall(Lib.CreateLib, "Hub", name, {}) end)
		M.advance(0.2)
		local enter = findByText(currentGui(), "Enter")
		local accent
		for _, ch in ipairs(enter:GetChildren()) do
			if M.classOf(ch) == "UIStroke" then
				accent = ch.Color
			end
		end
		check(accent ~= nil and enter.BackgroundColor3 ~= accent and Lib.__test.contrastRatio(enter.TextColor3, enter.BackgroundColor3) >= 4.5, name .. ": Enter is a quiet button with readable text")
		clearExecutor()
	end
end)

----------------------------------------------------------------------
print(string.format("RESULT passed=%d failed=%d", passed, failed))
for _, f in ipairs(failures) do
	print("FAIL " .. f)
end
return failed
