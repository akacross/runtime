# Chat gate: hiding a server line for the client only

MoonLoader hands each incoming chat line to scripts one after another - not
reliably in load order. A script that returns `false` from `onServerMessage`
hides the line from the client **and from every script after it**; a returned
`{color, text}` is what those later scripts read. Verified in game.

So a mod that hides or recolours a line starves whichever mods come after it. That is how
autobind's hidden `/stats` reply kept PE-MENU from logging in, and how
PE-MENU's kept wanted from learning the lawyer job.

`chat_gate.lua` is a small host script, loaded by `import()`. A mod marks a
line instead of consuming it; the line reaches every other mod as the server
sent it, and the gate hides or rewrites it at the moment samp.dll adds it to
the chat window - after every script has handled the RPC, whatever order
MoonLoader used.

That moment is a hook: `chat_hook.lua` re-points the one call in samp.dll's
chat-message handler that adds the line (`CChat::AddClientMessage`). Script
order cannot be used instead: MoonLoader does not dispatch an incoming RPC to
scripts in load order (proved in game on 2026-10-05; a gate acting in
`onReceiveRpc` sometimes ran before the mods marking the line).

autobind, vstorage and wanted all hide their lines this way.

## Hiding a line

```lua
local sampev = require('samp.events')

-- Optional: if the gate files are missing, fall back to the old behaviour.
local ok, gateM = pcall(require, 'akacross.chat_gate_client')
local gate = ok and gateM.new() or nil

function sampev.onServerMessage(color, text)
    if text:find('^%* You are now on duty') then
        -- Hidden from the client only; every other mod still sees it.
        if gate and gate:hide(color, text) then return end
        return false -- no gate: hide it the old way
    end
end

function main()
    while not isSampAvailable() do wait(100) end
    while true do
        wait(0)
        if gate then gate:pump() end -- connects the gate; main loop only
    end
end
```

## Rewriting a line

```lua
if gate and gate:replace(color, text, newColor, newText) then return end
return {newColor, newText} -- fallback
```

## Routing an existing handler

A mod that already returns `false` or `{color, text}` passes its result
through `route()`. This is what autobind, vstorage and wanted do:

```lua
function sampev.onServerMessage(color, text)
    local result = myHandler(color, text) -- nil, false, or {color, text}
    if gate then return gate:route(color, text, result) end
    return result
end
```

`route()` sends a hide or rewrite to the gate when the gate can take it and
returns `nil`; otherwise it returns `result` unchanged.

## Client API

| Method | Behavior |
|---|---|
| `gateM.new()` | A client for this script. |
| `gate:pump()` | Connect or reconnect. Main loop only. Returns true when connected. |
| `gate:hide(color, text)` | Hide this line from the client. False: the gate cannot take it; hide it yourself. |
| `gate:replace(color, text, newColor, newText)` | Show the client the new line instead. False: rewrite it yourself. |
| `gate:route(color, text, result)` | What `onServerMessage` should return for a handler result. |
| `gate:connected()` | Whether a live gate is connected. |

## Rules

- **`pump()` only from the main loop, never from an event.** Connecting
  mid-line would load the gate too late to see that line, so `hide()` and
  `replace()` never connect; they return false until `pump()` has.
- **Always keep the fallback.** `hide()` and `replace()` return false whenever
  the gate cannot take the line: it is missing, reloading, or not hooked (an
  unsupported samp.dll). Then do what you always did. A broken gate costs
  exactly the old behaviour, never a line shown that should be hidden.
- **Mark the line exactly as `onServerMessage` received it.** The gate matches
  on colour and text. If you would edit the text first, mark the original.
- **Incoming chat only.** Dialogs, textdraws and other events still need
  `return false`.

## Behaviour

- **Hide beats rewrite.** If any script hides a line, the client does not see
  it. Between rewrites, the last mark made wins.
- **Marks expire with their line.** Every line samp.dll shows settles all
  pending marks. A line that never got that far (a script returned `false`, so
  it was hidden anyway) can affect only the next line, and only if that line
  is identical.
- **Script order does not matter.** The gate acts after every script.
- **Supported builds.** Only samp.dll builds whose bytes `chat_hook.lua`
  checks are hooked: 0.3.7-R1, 0.3.7-R3-1, 0.3.7-R5 and 0.3.DL-R1 (chat_hook
  0.2.0; each verified against its own DLL - the handler is the same function
  in all four, so one stub serves them). The hook also stands down if the call it
  patches already points somewhere else (another mod hooked it first). In
  both cases the gate refuses marks and mods hide lines the old way;
  `/chatgate` says why.
- **Unloading.** The gate puts the original call back in `onScriptTerminate`,
  before its Lua state (which holds the hook's callback) closes. A reload
  keeps the script id, so each load bumps the SAMPFUNCS global
  `akacross_chat_gate_epoch` and clients reconnect when it changes.

## Checking it in game

`/chatgate` prints the gate's version, load number and hook state, and counts
of lines seen, marks received, lines hidden and rewritten, and stale marks.
Marks matching hidden plus rewritten, with no stale marks, means it is
working. The last mark that did not match its line is shown with that line;
the first such miss is also logged (info). Everything the client saw is in
SA-MP's `chatlog.txt`, so a hidden line is one missing from it.

## Shipping it in a mod

Add the four files to the mod's self-heal list and declare the client as an
optional module, as `wanted.lua` and `vstorage.lua` do:

```lua
{name = 'akacross.chat_gate_client', var = 'chatGateM', required = false},
```

```lua
'akacross/chat_gate_client.lua', 'akacross/chat_gate.lua', 'akacross/chat_gate_core.lua',
'akacross/chat_hook.lua',
```

## Files

| File | Role |
|---|---|
| `chat_gate.lua` | The host script: `EXPORTS`, the hook's callback, the epoch, `/chatgate`. |
| `chat_gate_core.lua` | Pure matching rules: marks, settle, hide beats rewrite. |
| `chat_gate_client.lua` | What mods call: connect, epoch check, `route()`. |
| `chat_hook.lua` | The samp.dll hook: build checks, the stub, install and uninstall. |
| `test/chat_gate_test.lua` | Rules, client guards, and the host with scripts in any order. |
| `test/chat_hook_test.lua` | Stub bytes and the pre-patch checks against a fake image. |
| `test/chat_hook_stub/run.sh` | Builds and runs the stub as samp.dll calls it (mingw + wine). |
